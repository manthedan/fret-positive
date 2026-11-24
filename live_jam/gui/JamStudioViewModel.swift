import Foundation
import SwiftUI
import AVFoundation
import CoreAudio
import AppKit

// MARK: - Studio Presets & Debrief Model

struct JamPreset: Identifiable, Hashable {
    let id = UUID()
    let name: String
    let subtitle: String
    let style: JamStyle
    let bpm: Double
    let keyName: String
    let chords: String

    static let all: [JamPreset] = [
        JamPreset(name: "Chicago Indie Orchestra", subtitle: "Sufjan-style marching strings, horns & flute", style: .orchestra, bpm: 126, keyName: "D", chords: "D | Am | C | G"),
        JamPreset(name: "Cinematic Pop Ballad", subtitle: "Voice-led strings + split-bar turnaround", style: .orchestra, bpm: 96, keyName: "C", chords: "C | G/B | Am7 | F G"),
        JamPreset(name: "Indie Acoustic Anthem", subtitle: "Soaring 4-chord acoustic folk-orchestra", style: .orchestra, bpm: 108, keyName: "Em", chords: "Em | C | G | D"),
        JamPreset(name: "Dorian Funk Pocket", subtitle: "Tight SoCal kit + electric bass + horn stabs", style: .funk, bpm: 115, keyName: "Am", chords: "Am7 | D7"),
        JamPreset(name: "12-Bar Blues Shuffle", subtitle: "Triplet shuffle I7-IV7-V7 turnaround", style: .blues, bpm: 105, keyName: "E", chords: ""),
        JamPreset(name: "Neo-Soul Jazz", subtitle: "Laid-back Rhodes + Upright Bass + split II-V", style: .neosoul, bpm: 92, keyName: "C", chords: "Fmaj7 | Em7 | Dm7 G7 | Cmaj7"),
    ]
}

struct JamDebrief: Identifiable {
    let id = UUID()
    let barsPlayed: Int
    let pickedOnsets: Int
    let styleName: String
    let keyOrChart: String
    let bpm: Double
    let medianOffsetMs: Double?
    let iqrLowMs: Double?
    let iqrHighMs: Double?
    let pocketFeel: String
    let compingBars: Int
    let leadBars: Int
    let spaceBars: Int
    let answersCount: Int
    let breakdownsCount: Int
    let sharedEnding: Bool
    let sessionDir: URL?
}

enum StudioPhase: Equatable {
    case idle
    case starting
    case calibrating(stage: String, beat: Int, total: Int)
    case countingIn(beat: Int, total: Int)
    case jamming
    case soloMonitor
}

enum StageDisplayMode: String, CaseIterable {
    case teleprompter = "Chords"
    case rousseau = "Piano Glow"
}

private final class AtomicCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set(_ v: Bool) { lock.lock(); value = v; lock.unlock() }
    func get() -> Bool { lock.lock(); let v = value; lock.unlock(); return v }
}

private final class HudThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var lastUptime = 0.0
    func shouldEmit(minInterval: Double) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        defer { lock.unlock() }
        if now - lastUptime < minInterval { return false }
        lastUptime = now
        return true
    }
}

private struct SoloLoggedEvent: Codable {
    let kind: String
    let commitTimeSec: Double
    let onsetTimeSec: Double?
    let midi: Int?
    let noteName: String?
    let velocity: Double?
    let confidence: Double?
    let chord: String?
}

// MARK: - MainActor ViewModel Driving LiveJamEngine Directly

@MainActor
final class JamStudioViewModel: ObservableObject {
    // Configuration
    @Published var style: JamStyle = .orchestra
    @Published var bpm: Double = 126.0
    @Published var keyName: String = "D"
    @Published var chordsText: String = "D | Am | C | G"
    @Published var recordSession: Bool = true
    @Published var couchMode: Bool = false
    @Published var stageDisplayMode: StageDisplayMode = .teleprompter
    let rousseauVis = RousseauVisualizerState()

    // Live Bus Activity LEDs (lights up whenever a bus triggers a note!)
    @Published var activeBusTracks: Set<String> = []

    // Mixer State (0.0 ... 1.5 gain scale)
    @Published var drumsVolume: Double = 1.0 { didSet { activeEngine?.setBusGainScale(track: "drums", scale: Float(drumsVolume)) } }
    @Published var bassVolume: Double = 1.0  { didSet { activeEngine?.setBusGainScale(track: "bass", scale: Float(bassVolume)) } }
    @Published var keysVolume: Double = 1.0  { didSet { activeEngine?.setBusGainScale(track: "keys", scale: Float(keysVolume)) } }
    @Published var hornsVolume: Double = 1.0 { didSet { activeEngine?.setBusGainScale(track: "horns", scale: Float(hornsVolume)) } }
    @Published var windsVolume: Double = 1.0 { didSet { activeEngine?.setBusGainScale(track: "winds", scale: Float(windsVolume)) } }

    @Published var drumsMuted: Bool = false { didSet { activeEngine?.setDrumsMuted(drumsMuted) } }
    @Published var bassMuted: Bool = false  { didSet { activeEngine?.setBassMuted(bassMuted) } }
    @Published var keysMuted: Bool = false  { didSet { activeEngine?.setKeysMuted(keysMuted) } }
    @Published var hornsMuted: Bool = false { didSet { activeEngine?.setHornsMuted(hornsMuted) } }
    @Published var windsMuted: Bool = false { didSet { activeEngine?.setWindsMuted(windsMuted) } }

    // Live Instrument Labels
    @Published var drumSourceLabel: String = "Studio SoCal Kit"
    @Published var bassSourceLabel: String = "Upright Jazz Bass (Logic EXS)"
    @Published var keysSourceLabel: String = "String Ensemble (Logic EXS)"
    @Published var hornsSourceLabel: String = "French Horns Legato (Logic EXS)"
    @Published var windsSourceLabel: String = "Flute Solo Legato (Logic EXS)"

    // Hardware & Calibration
    @Published var outputDeviceName: String = "Default Output"
    @Published var isBluetooth: Bool = false
    @Published var availableInputDevices: [AudioInputDeviceInfo] = []
    /// `nil` = Smart Auto (automatically uses Mac Built-In Mic or USB Interface when AirPods are active!)
    @Published var selectedInputDeviceID: AudioDeviceID? = nil
    @Published var resolvedInputName: String = "MacBook Microphone"
    @Published var avoidedBluetoothMicName: String? = nil
    @Published var calibratedNoiseThresh: Double = 0.008
    @Published var calibratedOffsetSec: Double = 0.015
    @Published var hasCalibrated: Bool = false
    @Published var calibrationSummary: String = "Not calibrated (using route default)"

    // Live Stage Telemetry
    @Published var phase: StudioPhase = .idle
    @Published var currentBar: Int = 1
    @Published var currentBeat: Int = 0
    @Published var currentChord: String = "D"
    @Published var nextChord: String = "Am"
    @Published var micLevel: Double = 0.0
    @Published var micDb: Double = -60.0
    @Published var playerRole: String = "READY"
    @Published var bandMode: String = "STANDBY"
    @Published var bandTier: Int = 1
    @Published var bandReason: String = "Pick a progression and press Jam to start."
    @Published var cueFeed: [String] = []
    @Published var errorBanner: String? = nil
    @Published var isDetectingChords: Bool = false
    @Published var debrief: JamDebrief? = nil

    // Internal engine ownership
    private var activeEngine: LiveJamEngine?
    private var activeBrainForClock: LiveBandBrain?
    private var activeSessionDir: URL?
    private var soloRecordedEvents: [SoloLoggedEvent] = []
    private var visualClockTimer: Timer?
    private var jamClockStartHostSec: Double = 0.0
    private var jamAudibleDelaySec: Double = 0.012
    private var trackLastActiveHost: [String: Double] = [:]
    private nonisolated let cancelFlag = AtomicCancelFlag()
    private nonisolated let hudThrottle = HudThrottle()
    private var tapTimes: [Double] = []
    private let workQueue = DispatchQueue(label: "livejam.gui.work", qos: .userInitiated)

    init() {
        refreshOutputDevice()
        syncIdlePreviewChords()
    }

    var isLiveOrBusy: Bool { phase != .idle }

    var parsedChart: ChordChart? {
        let trimmed = chordsText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        return ChordChart.parse(trimmed)
    }

    var isChordTextValid: Bool {
        let trimmed = chordsText.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || ChordChart.parse(trimmed) != nil
    }

    var displayedChartBars: [String] {
        if let chart = parsedChart {
            return chart.bars.map { $0.displayLabel }
        }
        switch style {
        case .orchestra:
            let (root, _, _) = parseKeyName(keyName)
            let b = LiveBandBrain(bpm: bpm, style: .orchestra, rootMidi: root, keyName: keyName)
            return (0..<4).map { b.activeChordLabel(barIdx: $0) }
        case .blues:
            let (root, _, _) = parseKeyName(keyName)
            let b = LiveBandBrain(bpm: bpm, style: .blues, rootMidi: root, keyName: keyName)
            return [0, 4, 8, 11].map { b.activeChordLabel(barIdx: $0) }
        case .funk, .neosoul:
            let (root, _, _) = parseKeyName(keyName)
            let b = LiveBandBrain(bpm: bpm, style: style, rootMidi: root, keyName: keyName)
            return (0..<2).map { b.activeChordLabel(barIdx: $0) }
        }
    }

    var activeBarIndexInChart: Int {
        let count = max(1, displayedChartBars.count)
        return max(0, (currentBar - 1) % count)
    }

    func refreshOutputDevice() {
        let info = inspectDefaultOutputDevice()
        outputDeviceName = info.outputName
        isBluetooth = info.isBluetooth
        // Auto-enable Couch Mode (speaker bleed guard) when playing on built-in MacBook Speakers!
        couchMode = info.outputName.localizedCaseInsensitiveContains("Speakers")
        availableInputDevices = listAudioInputDevices()
        let (resolved, avoided) = resolvePreferredInputDevice(devices: availableInputDevices, requestedID: selectedInputDeviceID)
        resolvedInputName = resolved?.name ?? "Default Mic"
        avoidedBluetoothMicName = avoided
        if !hasCalibrated {
            calibratedOffsetSec = info.defaultOffsetSec
            calibrationSummary = String(format: "Route default (%.0f ms%@)", info.defaultOffsetSec * 1000.0, info.isBluetooth ? " BT" : "")
        }
    }

    func selectInputDevice(_ id: AudioDeviceID?) {
        selectedInputDeviceID = id
        let (resolved, avoided) = resolvePreferredInputDevice(devices: availableInputDevices, requestedID: id)
        resolvedInputName = resolved?.name ?? "Default Mic"
        avoidedBluetoothMicName = avoided
    }

    func selectStyle(_ newStyle: JamStyle) {
        guard phase == .idle else { return }
        style = newStyle
        switch newStyle {
        case .orchestra:
            bpm = 126
            keyName = "D"
            chordsText = "D | Am | C | G"
            drumSourceLabel = "Studio SoCal Kit"
            bassSourceLabel = "Upright Jazz Bass (Logic EXS)"
            keysSourceLabel = "String Ensemble (Logic EXS)"
            hornsSourceLabel = "French Horns Legato (Logic EXS)"
            windsSourceLabel = "Flute Solo Legato (Logic EXS)"
        case .funk:
            bpm = 115
            keyName = "Am"
            chordsText = "Am7 | D7"
            drumSourceLabel = "Studio SoCal Kit"
            bassSourceLabel = "Fingerstyle Bass (Logic EXS)"
            keysSourceLabel = "Rhodes EP"
            hornsSourceLabel = "Full Brass Staccato (Logic EXS)"
            windsSourceLabel = "Standby"
        case .blues:
            bpm = 105
            keyName = "E"
            chordsText = ""
            drumSourceLabel = "Studio SoCal Kit"
            bassSourceLabel = "Fingerstyle Bass (Logic EXS)"
            keysSourceLabel = "Rhodes EP"
            hornsSourceLabel = "Full Brass Staccato (Logic EXS)"
            windsSourceLabel = "Standby"
        case .neosoul:
            bpm = 92
            keyName = "Em"
            chordsText = "Em9 | A9"
            drumSourceLabel = "Studio SoCal Kit"
            bassSourceLabel = "Upright Jazz Bass (Logic EXS)"
            keysSourceLabel = "Rhodes EP"
            hornsSourceLabel = "Standby"
            windsSourceLabel = "Standby"
        }
        syncIdlePreviewChords()
    }

    func applyPreset(_ preset: JamPreset) {
        guard phase == .idle else { return }
        selectStyle(preset.style)
        bpm = preset.bpm
        keyName = preset.keyName
        chordsText = preset.chords
        syncIdlePreviewChords()
        pushFeed("Loaded preset: \(preset.name)")
    }

    func syncIdlePreviewChords() {
        let bars = displayedChartBars
        currentChord = bars.first ?? keyName
        nextChord = bars.count > 1 ? bars[1] : currentChord
    }

    func tapTempo() {
        let now = ProcessInfo.processInfo.systemUptime
        if let last = tapTimes.last, now - last > 2.0 {
            tapTimes.removeAll()
        }
        tapTimes.append(now)
        if tapTimes.count > 6 { tapTimes.removeFirst() }
        if tapTimes.count >= 2 {
            var diffs: [Double] = []
            for i in 1..<tapTimes.count { diffs.append(tapTimes[i] - tapTimes[i - 1]) }
            let meanDiff = diffs.reduce(0, +) / Double(diffs.count)
            if meanDiff > 0.25 {
                let newBpm = max(60, min(180, (60.0 / meanDiff).rounded()))
                if phase == .idle { bpm = newBpm }
            }
        }
    }

    // MARK: - On-Device Local Audio File -> Auto Chord Detection

    func detectChordsFromFile(url: URL) {
        guard phase == .idle else { return }
        isDetectingChords = true
        errorBanner = nil
        let targetBpm = bpm
        workQueue.async { [weak self] in
            do {
                let file = try AVAudioFile(forReading: url)
                let sr = file.processingFormat.sampleRate
                let totalFrames = AVAudioFrameCount(file.length)
                guard totalFrames > 0,
                      let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: totalFrames) else {
                    throw NSError(domain: "Detect", code: 1, userInfo: [NSLocalizedDescriptionKey: "Audio file is empty."])
                }
                try file.read(into: buf)
                guard let ch0 = buf.floatChannelData?[0] else {
                    throw NSError(domain: "Detect", code: 2, userInfo: [NSLocalizedDescriptionKey: "Unsupported audio channel format."])
                }
                let samples = Array(UnsafeBufferPointer(start: ch0, count: Int(totalFrames)))
                let (chart, _, cycleLen) = ChordChart.detect(fromMono: samples, sampleRate: sr, bpm: targetBpm)
                Task { @MainActor [weak self] in
                    guard let self = self else { return }
                    self.chordsText = chart.summaryString
                    self.syncIdlePreviewChords()
                    self.isDetectingChords = false
                    self.pushFeed("Detected \(cycleLen)-bar chart from \(url.lastPathComponent): \(chart.summaryString)")
                }
            } catch {
                Task { @MainActor [weak self] in
                    self?.isDetectingChords = false
                    self?.errorBanner = "Could not detect chords: \(error.localizedDescription)"
                }
            }
        }
    }

    func openAudioFilePicker() {
        let panel = NSOpenPanel()
        panel.title = "Choose a Local Audio File for On-Device Chord Detection"
        panel.allowedContentTypes = [.wav, .aiff, .mp3, .mpeg4Audio, .audio]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            detectChordsFromFile(url: url)
        }
    }

    // MARK: - Visual 4-Click Calibration

    func runCalibrationOnly() {
        guard phase == .idle else { return }
        errorBanner = nil
        setCancelFlag(false)
        phase = .calibrating(stage: "Starting audio engine...", beat: 0, total: 4)
        let curStyle = style
        let curBpm = bpm
        let reqInputID = selectedInputDeviceID
        let fallbackOffset = inspectDefaultOutputDevice().defaultOffsetSec

        let cancel = cancelFlag
        workQueue.async { [weak self] in
            guard let self = self else { return }
            let engine = LiveJamEngine()
            engine.suppressConsoleLogs = true
            engine.onCalibrationStep = { [weak self] stage, beat, total in
                Task { @MainActor [weak self] in
                    let label: String
                    switch stage {
                    case "noise":    label = "Hold quiet (measuring room floor)..."
                    case "count_in": label = "Get ready — count-in \(beat) of \(total)"
                    case "tap":      label = "STRUM MUTED STRINGS / CLAP (\(beat) of \(total))!"
                    default:         label = "Calibration complete!"
                    }
                    self?.phase = .calibrating(stage: label, beat: beat, total: total)
                }
            }
            do {
                _ = try engine.setupAudio(recordDir: nil, style: curStyle, attachMicTap: true, preferredInputDeviceID: reqInputID)
                Task { @MainActor [weak self] in self?.activeEngine = engine }
                let (nt, off, matched) = engine.runInteractiveCalibration(bpm: curBpm, routeFallbackOffsetSec: fallbackOffset) {
                    cancel.get()
                }
                engine.stop(reason: "calibration_complete")
                Task { @MainActor [weak self] in
                    guard let self = self else { return }
                    self.activeEngine = nil
                    self.phase = .idle
                    if !cancel.get() {
                        self.calibratedNoiseThresh = nt
                        self.calibratedOffsetSec = off
                        self.hasCalibrated = (matched >= 2)
                        self.calibrationSummary = String(format: "%d/4 hits matched • %.0f ms offset • gate %.4f", matched, off * 1000.0, nt)
                        self.pushFeed("Calibrated (\(matched)/4 hits): \(Int((off * 1000.0).rounded())) ms offset")
                    }
                }
            } catch {
                engine.stop(reason: "calibration_error")
                Task { @MainActor [weak self] in
                    self?.activeEngine = nil
                    self?.phase = .idle
                    self?.errorBanner = error.localizedDescription
                }
            }
        }
    }

    // MARK: - Start / Stop Live Jam

    func startJam() {
        guard phase == .idle else { return }
        guard isChordTextValid else {
            errorBanner = "Invalid chord progression. Try something like: D | Am | C | G"
            return
        }
        errorBanner = nil
        debrief = nil
        cueFeed.removeAll()
        setCancelFlag(false)
        phase = .starting
        currentBar = 1
        currentBeat = 0
        bandMode = "COUNT-IN"
        bandReason = "4-beat count-in..."

        let curStyle = style
        let curBpm = bpm
        let curKey = keyName
        let customChart = parsedChart
        let useCouchMode = couchMode
        let noiseGate = useCouchMode ? max(calibratedNoiseThresh, 0.042) : calibratedNoiseThresh
        let latOffset = calibratedOffsetSec
        let shouldRecord = recordSession
        let reqInputID = selectedInputDeviceID

        let mixerSnapshot = (
            dVol: Float(drumsVolume), bVol: Float(bassVolume), kVol: Float(keysVolume), hVol: Float(hornsVolume), wVol: Float(windsVolume),
            dMute: drumsMuted, bMute: bassMuted, kMute: keysMuted, hMute: hornsMuted, wMute: windsMuted
        )

        let sessionDir: URL?
        if shouldRecord {
            let df = DateFormatter()
            df.dateFormat = "yyyyMMdd_HHmmss"
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            sessionDir = docs.appendingPathComponent("LiveJamSessions").appendingPathComponent("jam_\(df.string(from: Date()))")
        } else {
            sessionDir = nil
        }
        activeSessionDir = sessionDir

        let cancel = cancelFlag
        let throttle = hudThrottle
        workQueue.async { [weak self] in
            guard let self = self else { return }
            let engine = LiveJamEngine()
            engine.suppressConsoleLogs = true
            engine.couchMode = useCouchMode
            do {
                let sr = try engine.setupAudio(recordDir: sessionDir, style: curStyle, attachMicTap: true, preferredInputDeviceID: reqInputID)
                let (rootMidi, resolvedKey, _) = parseKeyName(curKey)
                let ear = LiveMusicalEar(bpm: curBpm, style: curStyle, sampleRate: sr, silenceThresh: noiseGate, latencyOffsetSec: latOffset)
                let brain = LiveBandBrain(bpm: curBpm, style: curStyle, rootMidi: rootMidi, keyName: resolvedKey, chordChart: customChart)
                engine.ear = ear
                engine.brain = brain
                engine.polyTracker = PolyphonicGuitarTracker(sampleRate: sr, noiseFloorRMS: noiseGate)

                // Apply initial mixer levels & mutes
                engine.setBusGainScale(track: "drums", scale: mixerSnapshot.dVol)
                engine.setBusGainScale(track: "bass", scale: mixerSnapshot.bVol)
                engine.setBusGainScale(track: "keys", scale: mixerSnapshot.kVol)
                engine.setBusGainScale(track: "horns", scale: mixerSnapshot.hVol)
                engine.setBusGainScale(track: "winds", scale: mixerSnapshot.wVol)
                if mixerSnapshot.dMute { engine.setDrumsMuted(true) }
                if mixerSnapshot.bMute { engine.setBassMuted(true) }
                if mixerSnapshot.kMute { engine.setKeysMuted(true) }
                if mixerSnapshot.hMute { engine.setHornsMuted(true) }
                if mixerSnapshot.wMute { engine.setWindsMuted(true) }

                let labels = (engine.drumSourceLabel, engine.bassSourceLabel, engine.keysSourceLabel, engine.hornsSourceLabel, engine.windsSourceLabel, engine.inputDeviceLabel, engine.avoidedBluetoothMicName)

                engine.onCountInBeat = { [weak self] beat, total in
                    Task { @MainActor [weak self] in
                        self?.phase = .countingIn(beat: beat, total: total)
                        self?.currentBeat = beat - 1
                    }
                }

                engine.onJamClockStarted = { [weak self, weak brain] startHost, outDelay in
                    Task { @MainActor [weak self] in
                        guard let self = self else { return }
                        self.activeBrainForClock = brain
                        self.startVisualAudioClock(startHostSec: startHost, audibleDelaySec: outDelay)
                    }
                }

                engine.onGuitarVisualEvents = { [weak self] events, jamStartHost in
                    Task { @MainActor [weak self] in
                        guard let self = self, self.phase == .jamming else { return }
                        self.rousseauVis.ingest(events: events, jamStartHostSec: jamStartHost)
                    }
                }

                engine.onTrackActivity = { [weak self] track in
                    let now = ProcessInfo.processInfo.systemUptime
                    Task { @MainActor [weak self] in
                        guard let self = self, self.phase == .jamming else { return }
                        self.trackLastActiveHost[track] = now
                        self.activeBusTracks.insert(track)
                    }
                }

                engine.onRouteChanged = { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.pushFeed("Audio route changed — stopped cleanly")
                        self?.stopJam(reason: "route_changed")
                    }
                }

                engine.onEndingComplete = { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.stopJam(reason: "shared_ending_complete")
                    }
                }

                // Mic tap updates ONLY mic meter, player role & band arrangement decisions (NEVER chord/beat clock!)
                engine.onHudUpdate = { [weak self] ef, dec in
                    guard throttle.shouldEmit(minInterval: 0.035) else { return }
                    let normMic = min(1.0, max(0.0, (ef.rmsDb + 54.0) / 44.0))
                    let db = ef.rmsDb
                    let role = ef.role.uppercased()
                    let modeStr = (dec?.mode ?? "groove").uppercased()
                    let tier = dec?.tier ?? 1
                    let reason = dec?.reason ?? ""

                    Task { @MainActor [weak self] in
                        guard let self = self, self.phase == .jamming else { return }
                        self.micLevel = normMic
                        self.micDb = db
                        self.playerRole = role
                        self.bandMode = modeStr
                        self.bandTier = tier
                        if !reason.isEmpty { self.bandReason = reason }
                    }
                }

                Task { @MainActor [weak self] in
                    guard let self = self else { return }
                    self.activeEngine = engine
                    self.drumSourceLabel = labels.0
                    self.bassSourceLabel = labels.1
                    self.keysSourceLabel = labels.2
                    self.hornsSourceLabel = labels.3
                    self.windsSourceLabel = labels.4
                    self.resolvedInputName = labels.5
                    self.avoidedBluetoothMicName = labels.6
                    if let btMic = labels.6 {
                        self.pushFeed("Mic auto-set to \(labels.5) (kept \(btMic) in hi-fi stereo!)")
                    }
                }

                engine.startLiveJam { cancel.get() }

                if cancel.get() {
                    engine.stop(reason: "cancelled_during_countin")
                    Task { @MainActor [weak self] in
                        self?.activeEngine = nil
                        self?.phase = .idle
                    }
                    return
                }

                Task { @MainActor [weak self] in
                    guard let self = self else { return }
                    self.phase = .jamming
                    self.bandMode = "GROOVE"
                    self.bandReason = "Band locked in — play naturally!"
                    self.pushFeed("Live jam started (\(curStyle.rawValue.uppercased()) @ \(Int(curBpm)) BPM)")
                }
            } catch {
                engine.stop(reason: "setup_failed")
                Task { @MainActor [weak self] in
                    self?.activeEngine = nil
                    self?.phase = .idle
                    self?.errorBanner = error.localizedDescription
                }
            }
        }
    }

    // MARK: - Solo Acoustic Guitar Rousseau Piano Monitor (Mic Only, Zero Backing Band!)

    func toggleSoloPianoMonitor() {
        if phase == .soloMonitor {
            stopJam(reason: "solo_monitor_stop")
            return
        }
        guard phase == .idle else { return }
        errorBanner = nil
        stageDisplayMode = .rousseau
        rousseauVis.reset()
        phase = .soloMonitor
        let reqInputID = selectedInputDeviceID
        let gate = calibratedNoiseThresh
        let shouldRecord = recordSession
        let throttle = hudThrottle
        soloRecordedEvents.removeAll(keepingCapacity: true)

        let soloDir: URL?
        if shouldRecord {
            let df = DateFormatter()
            df.dateFormat = "yyyyMMdd_HHmmss"
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            soloDir = docs.appendingPathComponent("LiveJamSessions").appendingPathComponent("solo_\(df.string(from: Date()))")
        } else {
            soloDir = nil
        }
        activeSessionDir = soloDir

        workQueue.async { [weak self] in
            guard let self = self else { return }
            let engine = LiveJamEngine()
            engine.suppressConsoleLogs = true
            do {
                // Wire ear, polyTracker, and visual callbacks atomically on sessionQueue BEFORE enabling analysis!
                let soloGate = min(gate, 0.004)
                let _ = try engine.startMicOnlyMonitor(recordDir: soloDir, preferredInputDeviceID: reqInputID) { sr in
                    engine.ear = LiveMusicalEar(bpm: 120.0, style: .orchestra, sampleRate: sr, silenceThresh: soloGate, latencyOffsetSec: 0.0)
                    engine.polyTracker = PolyphonicGuitarTracker(sampleRate: sr, noiseFloorRMS: soloGate)
                    engine.onHudUpdate = { [weak self] ef, _ in
                        guard throttle.shouldEmit(minInterval: 0.03) else { return }
                        let normMic = min(1.0, max(0.0, (ef.rmsDb + 54.0) / 44.0))
                        let db = ef.rmsDb
                        let role = ef.role.uppercased()
                        Task { @MainActor [weak self] in
                            guard let self = self, self.phase == .soloMonitor else { return }
                            self.micLevel = normMic
                            self.micDb = db
                            self.playerRole = role
                        }
                    }
                    engine.onGuitarVisualEvents = { [weak self] events, jamStartHost in
                        Task { @MainActor [weak self] in
                            guard let self = self, self.phase == .soloMonitor else { return }
                            self.rousseauVis.ingest(events: events, jamStartHostSec: jamStartHost)
                            if shouldRecord {
                                for ev in events {
                                    switch ev.kind {
                                    case .onsetPulse(let s):
                                        self.soloRecordedEvents.append(SoloLoggedEvent(kind: "onsetPulse", commitTimeSec: ev.commitTimeSec, onsetTimeSec: nil, midi: nil, noteName: nil, velocity: s, confidence: nil, chord: nil))
                                    case .noteOn(_, let m, let onsetSec, let vel, let conf):
                                        self.soloRecordedEvents.append(SoloLoggedEvent(kind: "noteOn", commitTimeSec: ev.commitTimeSec, onsetTimeSec: onsetSec, midi: m, noteName: RousseauVisualizerState.midiNoteName(m), velocity: vel, confidence: conf, chord: nil))
                                    case .noteOff(_, let m):
                                        self.soloRecordedEvents.append(SoloLoggedEvent(kind: "noteOff", commitTimeSec: ev.commitTimeSec, onsetTimeSec: nil, midi: m, noteName: RousseauVisualizerState.midiNoteName(m), velocity: nil, confidence: nil, chord: nil))
                                    case .chordUpdate(let ch):
                                        self.soloRecordedEvents.append(SoloLoggedEvent(kind: "chordUpdate", commitTimeSec: ev.commitTimeSec, onsetTimeSec: nil, midi: nil, noteName: nil, velocity: nil, confidence: nil, chord: ch))
                                    }
                                }
                            }
                        }
                    }
                }
                let inLabel = engine.inputDeviceLabel
                Task { @MainActor [weak self] in
                    guard let self = self else { return }
                    self.activeEngine = engine
                    self.resolvedInputName = inLabel
                    self.rousseauVis.detectedSubLabel = "Solo Mic: \(inLabel)\(soloDir != nil ? " • REC" : "") — pluck or strum!"
                    self.startSoloDecayTimer()
                    self.pushFeed("Solo Piano Glow listening on \(inLabel)\(soloDir != nil ? " (recording WAV)" : "")")
                }
            } catch {
                engine.stop(reason: "solo_monitor_failed")
                Task { @MainActor [weak self] in
                    self?.activeEngine = nil
                    self?.phase = .idle
                    self?.errorBanner = error.localizedDescription
                }
            }
        }
    }

    func currentAudibleJamSec() -> Double {
        guard phase == .jamming else { return 0.0 }
        return max(0.0, ProcessInfo.processInfo.systemUptime - jamClockStartHostSec - jamAudibleDelaySec)
    }

    private func startSoloDecayTimer() {
        stopVisualAudioClock()
        visualClockTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.rousseauVis.prune(now: ProcessInfo.processInfo.systemUptime)
            }
        }
    }

    func stopJam(reason: String = "user_quit") {
        setCancelFlag(true)
        stopVisualAudioClock()
        activeBrainForClock = nil
        activeBusTracks.removeAll()
        trackLastActiveHost.removeAll()
        rousseauVis.reset()
        guard let engine = activeEngine else {
            phase = .idle
            return
        }
        activeEngine = nil
        let wasJamming = (phase == .jamming)
        let wasSolo = (phase == .soloMonitor)
        let savedDir = activeSessionDir
        let savedSoloEvents = soloRecordedEvents
        soloRecordedEvents.removeAll(keepingCapacity: true)
        phase = .idle
        micLevel = 0.0
        playerRole = "READY"
        bandMode = "STANDBY"

        workQueue.async { [weak self] in
            let stats = engine.midiStatsSnapshot()
            engine.stop(reason: reason)
            if wasSolo, let dir = savedDir {
                let enc = JSONEncoder()
                enc.outputFormatting = [.prettyPrinted]
                if let data = try? enc.encode(savedSoloEvents) {
                    try? data.write(to: dir.appendingPathComponent("solo_events.json"))
                }
                let noteCount = savedSoloEvents.filter { $0.kind == "noteOn" }.count
                Task { @MainActor [weak self] in
                    self?.pushFeed("Saved Solo Glow -> \(dir.lastPathComponent) (\(noteCount) notes)")
                }
                return
            }
            guard wasJamming, let ear = engine.ear, let brain = engine.brain else { return }
            _ = ear.finalizeRemaining()

            let bars = ear.barSummaries
            let onsets = ear.allOnsets
            var med: Double? = nil
            var p25: Double? = nil
            var p75: Double? = nil
            var feel = "Not enough hits to measure pocket"
            if !onsets.isEmpty {
                let sorted = onsets.map { $0.offsetMs }.sorted()
                med = sorted[sorted.count / 2]
                p25 = sorted[sorted.count / 4]
                p75 = sorted[(sorted.count * 3) / 4]
                if let m = med {
                    feel = m > 8 ? "Laid-back behind the beat" : (m < -8 ? "Pushing ahead of the beat" : "Dead-center in the pocket")
                }
            }

            if let dir = savedDir {
                struct GuiSessionDump: Codable {
                    let bpm: Double
                    let key: String
                    let style: String
                    let chart: String?
                    let latencyOffsetMs: Double
                    let midiStats: MidiVoiceStats?
                    let decisions: [BandDecision]
                    let barSummaries: [BarSummary]
                    let events: [ScheduledMIDIEvent]
                }
                let dump = GuiSessionDump(
                    bpm: brain.bpm,
                    key: brain.keyName,
                    style: brain.style.rawValue,
                    chart: brain.chordChart?.summaryString,
                    latencyOffsetMs: ear.latencyOffsetSec * 1000.0,
                    midiStats: stats,
                    decisions: brain.decisions,
                    barSummaries: bars,
                    events: brain.allScheduledEvents
                )
                let enc = JSONEncoder()
                enc.outputFormatting = [.prettyPrinted]
                if let data = try? enc.encode(dump) {
                    try? data.write(to: dir.appendingPathComponent("session_events.json"))
                }
            }

            let summary = JamDebrief(
                barsPlayed: bars.count,
                pickedOnsets: onsets.count,
                styleName: brain.style.rawValue.capitalized,
                keyOrChart: brain.chordChart?.summaryString ?? brain.keyName,
                bpm: brain.bpm,
                medianOffsetMs: med,
                iqrLowMs: p25,
                iqrHighMs: p75,
                pocketFeel: feel,
                compingBars: bars.filter { $0.dominantRole == "comping" }.count,
                leadBars: bars.filter { $0.dominantRole == "lead" }.count,
                spaceBars: bars.filter { $0.dominantRole == "silent" }.count,
                answersCount: brain.decisions.filter { $0.mode == "riff_quote" || $0.mode == "lick_answer" }.count,
                breakdownsCount: brain.decisions.filter { $0.mode == "breakdown" }.count,
                sharedEnding: brain.endingCompleted,
                sessionDir: savedDir
            )
            Task { @MainActor [weak self] in
                if summary.barsPlayed > 0 || summary.pickedOnsets > 0 {
                    self?.debrief = summary
                }
            }
        }
    }

    // MARK: - Live Band Cues

    func cueNodAnswer() {
        guard phase == .jamming, let eng = activeEngine else { return }
        let now = eng.currentJamTimeSec()
        eng.sessionQueue.async { [weak self, weak eng] in
            guard let msg = eng?.brain?.requestNodAnswer(nowJamSec: now) else { return }
            Task { @MainActor [weak self] in self?.pushFeed("NOD: \(msg)") }
        }
    }

    func cueBreakdown() {
        guard phase == .jamming, let eng = activeEngine else { return }
        let now = eng.currentJamTimeSec()
        eng.sessionQueue.async { [weak self, weak eng] in
            guard let msg = eng?.brain?.requestBreakdown(nowJamSec: now) else { return }
            Task { @MainActor [weak self] in self?.pushFeed("BREAKDOWN: \(msg)") }
        }
    }

    func cueSharedEnding() {
        guard phase == .jamming, let eng = activeEngine else { return }
        let now = eng.currentJamTimeSec()
        eng.sessionQueue.async { [weak self, weak eng] in
            guard let msg = eng?.brain?.requestEnding(nowJamSec: now) else { return }
            Task { @MainActor [weak self] in self?.pushFeed("FINALE: \(msg)") }
        }
    }

    func cueResetRiff() {
        guard phase == .jamming, let eng = activeEngine else { return }
        eng.sessionQueue.async { [weak self, weak eng] in
            eng?.brain?.resetRiffMemory()
            Task { @MainActor [weak self] in self?.pushFeed("Riff & lick memory cleared") }
        }
    }

    private func startVisualAudioClock(startHostSec: Double, audibleDelaySec: Double) {
        stopVisualAudioClock()
        jamClockStartHostSec = startHostSec
        jamAudibleDelaySec = audibleDelaySec
        // 60 FPS high-precision visual sync locked directly to the audible CoreAudio output clock!
        visualClockTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tickVisualAudioClock()
            }
        }
        tickVisualAudioClock()
    }

    private func stopVisualAudioClock() {
        visualClockTimer?.invalidate()
        visualClockTimer = nil
    }

    private func tickVisualAudioClock() {
        guard phase == .jamming, let brain = activeBrainForClock else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let audibleSec = max(0.0, now - jamClockStartHostSec - jamAudibleDelaySec)
        let barIdx = Int(floor(audibleSec / brain.barSec))
        let beatInBar = (audibleSec - Double(barIdx) * brain.barSec) / brain.beatSec
        let newBar = barIdx + 1
        let newBeat = min(3, max(0, Int(floor(beatInBar))))
        let newCurChord = brain.activeChordLabel(barIdx: barIdx, beatInBar: beatInBar)
        let newNxtChord = brain.nextBarChordLabel(barIdx: barIdx)

        if currentBar != newBar { currentBar = newBar }
        if currentBeat != newBeat { currentBeat = newBeat }
        if currentChord != newCurChord { currentChord = newCurChord }
        if nextChord != newNxtChord { nextChord = newNxtChord }

        // Prune expired Rousseau visualizer ribbons/particles & expire bus activity LEDs
        rousseauVis.prune(now: now)
        if !activeBusTracks.isEmpty {
            let expired = activeBusTracks.filter { (now - (trackLastActiveHost[$0] ?? 0)) > 0.22 }
            for t in expired { activeBusTracks.remove(t) }
        }
    }

    private func pushFeed(_ text: String) {
        cueFeed.insert(text, at: 0)
        if cueFeed.count > 6 { cueFeed.removeLast() }
    }

    private func setCancelFlag(_ value: Bool) {
        cancelFlag.set(value)
    }

    private func isCancelRequested() -> Bool {
        return cancelFlag.get()
    }
}
