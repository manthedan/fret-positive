import Foundation
import SwiftUI
import AVFoundation
import CoreAudio
import AppKit
import os
import Synchronization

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
        JamPreset(name: "Dorian Funk Pocket", subtitle: "Tight studio kit + electric bass + horn stabs", style: .funk, bpm: 115, keyName: "Am", chords: "Am7 | D7"),
        JamPreset(name: "12-Bar Blues Shuffle", subtitle: "Triplet shuffle I7-IV7-V7 turnaround", style: .blues, bpm: 105, keyName: "E", chords: ""),
        JamPreset(name: "Neo-Soul Jazz", subtitle: "Laid-back Rhodes + Upright Bass + split II-V", style: .neosoul, bpm: 92, keyName: "C", chords: "Fmaj7 | Em7 | Dm7 G7 | Cmaj7"),
    ]
}

struct JamDebrief: Identifiable {
    let id = UUID()
    let barsPlayed: Int
    let pickedOnsets: Int
    let style: JamStyle
    let styleName: String
    let keyOrChart: String
    let bpm: Double
    let durationSec: Double
    let medianOffsetMs: Double?
    let iqrLowMs: Double?
    let iqrHighMs: Double?
    let pocketFeel: String
    let offsetHistogram: [Int]
    let compingBars: Int
    let leadBars: Int
    let spaceBars: Int
    let answersCount: Int
    let breakdownsCount: Int
    let sharedEnding: Bool
    let sessionDir: URL?
}

enum CalibrationStep: Equatable {
    case warmup, noise, countIn, tap, done
}

enum StudioPhase: Equatable {
    case idle
    case starting
    case calibrating(step: CalibrationStep, beat: Int, total: Int)
    case countingIn(beat: Int, total: Int)
    case jamming
    case soloMonitor
}

enum StageDisplayMode: String, CaseIterable {
    case teleprompter = "Stage"
    case rousseau = "Piano"
    case fretboard = "Fretboard"

    var label: String { rawValue }

    var symbol: String {
        switch self {
        case .teleprompter: return "circle.circle"
        case .rousseau:     return "pianokeys"
        case .fretboard:    return "rectangle.split.3x3"
        }
    }

    var help: String {
        switch self {
        case .teleprompter: return "Stage: the soundhole, chord and beat (P)"
        case .rousseau:     return "Piano: your guitar's notes light a concert keyboard (P)"
        case .fretboard:    return "Fretboard: your guitar's notes ring on a six-string neck (P)"
        }
    }

    init?(stored: String) {
        if stored == "Piano Glow" { self = .rousseau; return }
        self.init(rawValue: stored)
    }
}

enum SoloVisualizerMode: String, CaseIterable {
    case piano = "Piano"
    case fretboard = "Fretboard"

    var label: String { rawValue }
    var symbol: String { self == .piano ? "pianokeys" : "rectangle.split.3x3" }

    var help: String {
        self == .piano
            ? "Piano: every note you play lights its key (P)"
            : "Fretboard: every note you play rings on its string and fret (P)"
    }
}

struct ChartBar: Identifiable, Equatable {
    let id: Int
    let first: String
    let second: String?

    var label: String { second.map { "\(first) \($0)" } ?? first }
}

struct StageCaption: Equatable, Identifiable {
    enum Tone: Equatable {
        case info, cue, moment, success
    }
    let id: Int
    let text: String
    let symbol: String
    let tone: Tone
}

enum BandCue: String {
    case nod, breakdown, ending, reset
}

private final class AtomicCancelFlag: Sendable {
    private let cancelled = Atomic(false)

    func cancel() {
        cancelled.store(true, ordering: .releasing)
    }

    func isCancelled() -> Bool {
        cancelled.load(ordering: .acquiring)
    }
}

/// A HAL call can already be queued when removal completes: its never-reused cookie then resolves to nothing.
private let hardwareListeners = ListenerCookieRegistry<AudioObjectPropertySelector>()

private let hardwareChangeProc: AudioObjectPropertyListenerProc = { _, _, _, context in
    hardwareListeners.callback(for: Int(bitPattern: context))?()
    return noErr
}

private func hardwareListenerAddress(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
}

private func removeHardwareListener(cookie: Int, selector: AudioObjectPropertySelector) -> Bool {
    var addr = hardwareListenerAddress(selector)
    return AudioObjectRemovePropertyListener(AudioObjectID(kAudioObjectSystemObject), &addr, hardwareChangeProc,
                                             UnsafeMutableRawPointer(bitPattern: cookie)) == noErr
}

private final class LifetimeBox: @unchecked Sendable {
    var visualClockTimer: Timer?
    var captionExpiry: Task<Void, Never>?
    private var hardwareCookie: Int?
    private var registeredSelectors: [AudioObjectPropertySelector] = []

    func addHardwareListeners(for selectors: [AudioObjectPropertySelector], onChange: @escaping @Sendable () -> Void) {
        guard hardwareCookie == nil else { return }
        hardwareListeners.sweepOrphans(removeListener: removeHardwareListener)
        let cookie = hardwareListeners.register(onChange)
        hardwareCookie = cookie
        registeredSelectors = selectors.filter { selector in
            var addr = hardwareListenerAddress(selector)
            return AudioObjectAddPropertyListener(AudioObjectID(kAudioObjectSystemObject), &addr, hardwareChangeProc,
                                                  UnsafeMutableRawPointer(bitPattern: cookie)) == noErr
        }
    }

    func removeHardwareListeners() {
        guard let cookie = hardwareCookie else { return }
        hardwareListeners.retire(cookie: cookie, keys: registeredSelectors, removeListener: removeHardwareListener)
        hardwareCookie = nil
        registeredSelectors = []
    }
}

private final class EngineWork: @unchecked Sendable {
    let queue = DispatchQueue(label: "livejam.gui.work", qos: .userInitiated)
    private var workEngine: LiveJamEngine?

    func launch(selectedChannel: Int?) -> LiveJamEngine {
        dispatchPrecondition(condition: .onQueue(queue))
        workEngine?.stop(reason: "superseded")
        let engine = LiveJamEngine(selectedChannel: selectedChannel)
        workEngine = engine
        return engine
    }

    func take() -> LiveJamEngine? {
        dispatchPrecondition(condition: .onQueue(queue))
        defer { workEngine = nil }
        return workEngine
    }
}

private struct RouteCalibration {
    let route: CalibrationRoute
    let gate: Double
    let offset: Double
    let hits: Int

    func monitorGate(for engine: LiveJamEngine) -> Double {
        route.isInput(uid: engine.boundInputUID, channel: engine.micRing.selectedChannel) ? min(gate, 0.004) : 0.004
    }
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

    /// Each time is mapped onto the take timeline on its own: a note struck just before a capture gap stays in front of it.
    init(_ event: GuitarVisualEvent, timeline: TakeTimelineMap) {
        commitTimeSec = timeline.takeSeconds(event.commitTimeSec)
        var onset: Double? = nil, note: Int? = nil, level: Double? = nil, conf: Double? = nil, label: String? = nil
        switch event.kind {
        case .onsetPulse(let strength):
            kind = "onsetPulse"
            level = strength
        case .noteOn(_, let m, let onsetSec, let vel, let c):
            kind = "noteOn"
            (onset, note, level, conf) = (timeline.takeSeconds(onsetSec), m, vel, c)
        case .noteOff(_, let m):
            kind = "noteOff"
            note = m
        case .chordUpdate(let ch):
            kind = "chordUpdate"
            label = ch
        }
        onsetTimeSec = onset
        midi = note
        noteName = note.map { RousseauVisualizerState.midiNoteName($0) }
        velocity = level
        confidence = conf
        chord = label
    }
}

@MainActor
final class JamStudioViewModel: ObservableObject {
    @Published var style: JamStyle = .orchestra {
        didSet {
            // Patch subtitles ALWAYS follow the style, whichever path changed it.
            if oldValue != style { applyStyleLabels(style) }
            persist()
        }
    }
    @Published var bpm: Double = 126.0 {
        didSet {
            if bpm != oldValue { cancelChordDetection() }
            if phase == .idle { signal.setIdle(bpm: bpm) }
            persist()
        }
    }
    @Published var keyName: String = "D" { didSet { rebuildChart(); persist() } }
    @Published var chordsText: String = "D | Am | C | G" {
        didSet {
            if oldValue != chordsText { chartRevision &+= 1; cancelChordDetection() }
            rebuildChart()
            persist()
        }
    }
    @Published var recordSession: Bool = true { didSet { persist() } }
    @Published var couchMode: Bool = false
    @Published var showDiagrams: Bool = true { didSet { persist() } }
    /// A reading aid only: band and chart stay in concert pitch; grip diagrams move to the shape played behind the capo.
    @Published var capoFret: Int = 0 {
        didSet {
            let clamped = min(7, max(0, capoFret))
            if clamped != capoFret { capoFret = clamped; return }
            persist()
        }
    }
    @Published var stageDisplayMode: StageDisplayMode = .teleprompter { didSet { persist() } }
    @Published var soloVisualizer: SoloVisualizerMode = .piano { didSet { persist() } }
    @Published var showShortcuts: Bool = false
    @Published var isEditingChartText: Bool = false

    let rousseauVis = RousseauVisualizerState()

    @Published var drumsVolume: Double = 1.0 { didSet { activeEngine?.setBusGainScale(track: "drums", scale: Float(drumsVolume)); persist() } }
    @Published var bassVolume: Double = 1.0  { didSet { activeEngine?.setBusGainScale(track: "bass", scale: Float(bassVolume)); persist() } }
    @Published var keysVolume: Double = 1.0  { didSet { activeEngine?.setBusGainScale(track: "keys", scale: Float(keysVolume)); persist() } }
    @Published var hornsVolume: Double = 1.0 { didSet { activeEngine?.setBusGainScale(track: "horns", scale: Float(hornsVolume)); persist() } }
    @Published var windsVolume: Double = 1.0 { didSet { activeEngine?.setBusGainScale(track: "winds", scale: Float(windsVolume)); persist() } }

    // The engine hears the effective mute: muted, or left out of another strip's solo. Solo never rewrites the mutes.
    @Published var drumsMuted: Bool = false { didSet { pushEffectiveMute(0) } }
    @Published var bassMuted: Bool = false  { didSet { pushEffectiveMute(1) } }
    @Published var keysMuted: Bool = false  { didSet { pushEffectiveMute(2) } }
    @Published var hornsMuted: Bool = false { didSet { pushEffectiveMute(3) } }
    @Published var windsMuted: Bool = false { didSet { pushEffectiveMute(4) } }
    @Published private(set) var soloedPlayers: Set<Int> = []

    @Published var drumSourceLabel: String = JamStudioViewModel.expectedDrumKitLabel
    @Published var bassSourceLabel: String = "Upright Jazz Bass"
    @Published var keysSourceLabel: String = "String Ensemble"
    @Published var hornsSourceLabel: String = "French Horns Legato"
    @Published var windsSourceLabel: String = "Flute Solo Legato"

    @Published var outputDeviceName: String = "Default Output"
    @Published var isBluetooth: Bool = false {
        // An uncalibrated route always carries ITS OWN estimate (Bluetooth ≈ 145 ms, never the wired 15 ms).
        didSet { if oldValue != isBluetooth, !hasCalibrated { calibratedOffsetSec = routeDefaultOffsetSec } }
    }
    @Published var availableInputDevices: [AudioInputDeviceInfo] = []
    @Published private(set) var selectedInputChannel: Int?
    @Published private(set) var resolvedInputChannelCount = 0

    func selectInputChannel(_ channel: Int?) {
        guard phase == .idle, channel != selectedInputChannel else { return }
        let restart = isMicTesting
        if restart { stopMicTest() }
        selectedInputChannel = channel
        showCalibration(for: currentCalibrationRoute(), fallback: routeDefaultOffsetSec)
        if restart { startMicTest() }
    }

    @Published var selectedInputDeviceID: AudioDeviceID? = nil
    @Published var resolvedInputName: String = "MacBook Microphone"
    @Published var avoidedBluetoothMicName: String? = nil
    @Published private(set) var isMicTesting: Bool = false
    private var micTestEngine: LiveJamEngine?
    @Published var calibratedNoiseThresh: Double = 0.008
    @Published var calibratedOffsetSec: Double = 0.015
    @Published var hasCalibrated: Bool = false {
        didSet { if oldValue, !hasCalibrated { calibratedOffsetSec = routeDefaultOffsetSec } }
    }
    /// A measurement never follows you to a different output or microphone.
    private var measurement: RouteCalibration?
    @Published var calibrationSummary: String = "Not calibrated (using route default)"

    @Published var phase: StudioPhase = .idle
    @Published var currentBar: Int = 1
    @Published var currentBeat: Int = 0
    @Published var currentChord: String = "D"
    @Published var nextChord: String = "Am"
    @Published var playerRole: String = "READY"
    @Published var bandMode: String = "STANDBY"
    @Published var bandTier: Int = 1
    @Published var bandReason: String = "Pick a progression and press Space to jam."
    @Published var caption: StageCaption? = nil
    @Published var cueFeed: [String] = []
    @Published var cuePulse: [BandCue: Int] = [:]
    @Published var tapPulse: Int = 0
    @Published var errorBanner: String? = nil
    @Published var isDetectingChords: Bool = false
    @Published var debrief: JamDebrief? = nil
    @Published private(set) var chartBars: [ChartBar] = []
    @Published private(set) var isChordTextValid: Bool = true

    let signal = StageSignal()

    private var activeEngine: LiveJamEngine?
    private var activeBrainForClock: LiveBandBrain?
    private var activeSessionDir: URL?
    private var soloEventLog = TakeEventLog<SoloLoggedEvent>()
    private nonisolated let lifetime = LifetimeBox()
    private var jamClockStartHostSec: Double = 0.0
    private var jamAudibleDelaySec: Double = 0.012
    /// One flag per start: a stop only ever cancels the session that was live when it was pressed.
    private var cancelFlag = AtomicCancelFlag()
    /// Bumped by every start and stop: a completion holding an older value may not publish an engine or show a debrief.
    private var sessionGeneration: UInt64 = 0
    private var micTestGeneration: UInt64 = 0
    private var micTestCancel = AtomicCancelFlag()
    /// Bumped on every chart edit, so a slow chord detection never overwrites what was typed meanwhile.
    private var chartRevision: UInt64 = 0
    /// The recorder really has `mic_dry.wav` open: false if it could not be created or a write failed, never merely "armed".
    @Published private(set) var isRecordingActiveToDisk: Bool = false
    private nonisolated let hudThrottle = HudThrottle()
    private var tapTimes: [Double] = []
    /// Every engine start and stop runs here, one at a time, in the order it was asked for.
    private let engineWork = EngineWork()
    private var pendingTeardowns = 0
    private var terminating = false
    private let analysisQueue = DispatchQueue(label: "livejam.gui.analysis", qos: .userInitiated)
    @Published private var permissionIntent: AtomicCancelFlag?
    private var detectionCancel: AtomicCancelFlag?
    private var deviceRefreshScheduled = false
    private var deviceRefreshOwed = false
    private var captionCounter = 0
    private var isRestoring = false
    private var lastAutoCouchOutput: String? = nil
    private let defaults = UserDefaults.standard

    init() {
        restorePreferences()
        applyStyleLabels(style)
        refreshOutputDevice()
        rebuildChart()
        signal.setIdle(bpm: bpm)
        installHardwareListeners()
        let parent = Self.sessionsParent
        engineWork.queue.async { recoverSessionRecordings(in: parent) }
    }

    deinit {
        let box = lifetime
        box.removeHardwareListeners()
        box.captionExpiry?.cancel()
        // A Timer must be invalidated on the thread it was scheduled on.
        if Thread.isMainThread {
            box.visualClockTimer?.invalidate()
        } else {
            DispatchQueue.main.async { box.visualClockTimer?.invalidate() }
        }
    }

    var isLiveOrBusy: Bool { phase != .idle || permissionIntent != nil }

    var isRecordingLive: Bool { isRecordingActiveToDisk && (phase == .jamming || phase == .soloMonitor) }

    enum SoloRecordingStatus { case off, starting, saving, stopped }
    var soloRecordingStatus: SoloRecordingStatus {
        guard recordSession else { return .off }
        if isRecordingActiveToDisk { return .saving }
        return activeEngine != nil ? .stopped : .starting
    }

    private func beginSession() -> (generation: UInt64, cancel: AtomicCancelFlag) {
        cancelFlag.cancel()
        let cancel = AtomicCancelFlag()
        cancelFlag = cancel
        sessionGeneration &+= 1
        return (sessionGeneration, cancel)
    }

    private func isCurrentSession(_ generation: UInt64) -> Bool { sessionGeneration == generation }

    private nonisolated static func writeJSON<T: Encodable>(_ value: T, to url: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted]
            try enc.encode(value).write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    var errorBannerOffersMicSettings: Bool { errorBanner == micPermissionBlockedMessage(.denied) }

    func openMicrophoneSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") else { return }
        NSWorkspace.shared.open(url)
    }

    private func micPermissionGranted(_ intent: AtomicCancelFlag, orRetry retry: @escaping @MainActor @Sendable (JamStudioViewModel) -> Void) -> Bool {
        if let previous = permissionIntent {
            previous.cancel()
            permissionIntent = nil
        }
        let permission = currentMicPermission()
        switch permission {
        case .authorized:
            return true
        case .notDetermined:
            permissionIntent = intent
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                Task { @MainActor [weak self] in
                    guard let self, self.permissionIntent === intent else { return }
                    self.permissionIntent = nil
                    guard !intent.isCancelled(), !self.terminating else { return }
                    if granted {
                        retry(self)
                    } else {
                        self.errorBanner = micPermissionBlockedMessage(currentMicPermission())
                    }
                }
            }
            return false
        case .denied, .restricted:
            errorBanner = micPermissionBlockedMessage(permission)
            return false
        }
    }

    var routeDefaultOffsetSec: Double { isBluetooth ? 0.145 : 0.015 }

    var latencyMs: Int {
        Int(((hasCalibrated ? calibratedOffsetSec : routeDefaultOffsetSec) * 1000.0).rounded())
    }

    var latencyShortLabel: String { "\(hasCalibrated ? "" : "~")\(latencyMs) ms" }

    var latencyLabel: String {
        if hasCalibrated { return "Calibrated · \(latencyMs) ms" }
        let route: String
        if isBluetooth {
            route = "Bluetooth"
        } else if outputDeviceName.localizedCaseInsensitiveContains("Speakers") {
            route = "speakers"
        } else {
            route = "wired"
        }
        return "Estimated ~\(latencyMs) ms (\(route))"
    }

    var theme: StageTheme { StageTheme.forStyle(style) }

    var stageVisualizer: SoloVisualizerMode? {
        switch phase {
        case .soloMonitor: return soloVisualizer
        case .idle, .jamming, .countingIn:
            switch stageDisplayMode {
            case .teleprompter: return nil
            case .rousseau:     return .piano
            case .fretboard:    return .fretboard
            }
        case .starting, .calibrating: return nil
        }
    }

    var parsedChart: ChordChart? {
        let trimmed = chordsText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        return ChordChart.parse(trimmed)
    }

    var usesBuiltInChanges: Bool {
        chordsText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var activeBarIndexInChart: Int {
        let count = max(1, chartBars.count)
        return max(0, (currentBar - 1) % count)
    }

    var activePreset: JamPreset? {
        let chords = chordsText.trimmingCharacters(in: .whitespacesAndNewlines)
        return JamPreset.all.first {
            $0.style == style && Int($0.bpm) == Int(bpm) && $0.chords == chords && ($0.keyName == keyName || !$0.chords.isEmpty)
        }
    }

    func elapsedJamSeconds() -> Double {
        guard phase == .jamming else { return 0.0 }
        let f = signal.frame()
        let fromBars = (Double(max(0, currentBar - 1)) * 4.0 + Double(max(0, currentBeat))) * 60.0 / max(30.0, bpm)
        return max(f.clock == .live ? f.jamSeconds : 0.0, fromBars)
    }

    private func rebuildChart() {
        guard !isRestoring else { return }
        let trimmed = chordsText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            chartBars = builtInChartBars()
            isChordTextValid = true
        } else if let chart = ChordChart.parse(trimmed) {
            chartBars = chart.bars.enumerated().map { idx, bar in
                ChartBar(id: idx, first: bar.first.displayName, second: bar.second?.displayName)
            }
            isChordTextValid = true
        } else {
            isChordTextValid = false
            // A relaunch into half-typed text has no last good chart yet: draw the built-in changes, never zero bars.
            if chartBars.isEmpty { chartBars = builtInChartBars() }
        }
        if phase == .idle { syncIdlePreviewChords() }
    }

    private func builtInChartBars() -> [ChartBar] {
        let (root, resolvedKey, _) = parseKeyName(keyName)
        let oracle = LiveBandBrain(bpm: bpm, style: style, rootMidi: root, keyName: resolvedKey)
        let cycle: Int
        switch style {
        case .orchestra: cycle = 4
        case .blues:     cycle = 12
        case .funk, .neosoul: cycle = 2
        }
        return (0..<cycle).map { ChartBar(id: $0, first: oracle.activeChordLabel(barIdx: $0), second: nil) }
    }

    var chartMatchesBuiltIn: Bool {
        if usesBuiltInChanges { return true }
        guard isChordTextValid else { return false }
        let builtIn = builtInChartBars()
        guard builtIn.count == chartBars.count else { return false }
        return zip(builtIn, chartBars).allSatisfy { $0.first == $1.first && $1.second == nil }
    }

    /// Split bars: beats 1-2 sound the first chord (next = the second), beats 3-4 the second (next = the following bar).
    func chartChords(barIdx: Int, beat: Int) -> (current: String, next: String)? {
        guard !chartBars.isEmpty else { return nil }
        let n = chartBars.count
        let bar = chartBars[((barIdx % n) + n) % n]
        let following = chartBars[((barIdx + 1) % n + n) % n].first
        if let second = bar.second {
            return beat >= 2 ? (second, following) : (bar.first, second)
        }
        return (bar.first, following)
    }

    var isAnticipatingChange: Bool {
        guard phase == .jamming, nextChord != currentChord else { return false }
        if currentBeat == 3 { return true }
        let split = chartBars.indices.contains(activeBarIndexInChart) && chartBars[activeBarIndexInChart].second != nil
        return split && currentBeat == 1
    }

    private var chordLookahead: (barsHeld: Int, chord: String?) {
        let n = chartBars.count
        guard n > 0 else { return (0, nil) }
        var beat = currentBeat
        if case .countingIn = phase { beat = 0 }
        let idx = activeBarIndexInChart
        let bar = chartBars[idx]
        let inSecondHalf = bar.second != nil && beat >= 2
        let cur = inSecondHalf ? (bar.second ?? bar.first) : bar.first
        if !inSecondHalf, let second = bar.second, second != cur { return (0, second) }
        for k in 1...n {
            let b = chartBars[(idx + k) % n]
            if b.first != cur { return (k - 1, b.first) }
            if let s = b.second, s != cur { return (k - 1, s) }
        }
        return (n, nil)
    }

    var barsUntilChordChange: Int { chordLookahead.barsHeld }

    struct ChordLookahead: Equatable {
        let title: String
        var detail: String? = nil
        let chord: String?
        let isHold: Bool
    }

    var lookahead: ChordLookahead {
        let (held, chord) = chordLookahead
        guard let chord = chord else {
            return ChordLookahead(title: "HOLD · WHOLE LOOP", chord: nil, isHold: true)
        }
        let n = max(1, chartBars.count)
        let idx = activeBarIndexInChart
        if held <= 0 {
            let upcoming = phase == .jamming ? nextChord : chord
            if phase == .jamming, chartBars.indices.contains(idx), chartBars[idx].second != nil {
                let left = currentBeat >= 2 ? 4 - currentBeat : 2 - currentBeat
                return ChordLookahead(title: "NEXT · \(left) \(left == 1 ? "BEAT" : "BEATS")", chord: upcoming, isHold: false)
            }
            return ChordLookahead(title: "NEXT", chord: upcoming, isHold: false)
        }
        let arrival = (idx + held + 1) % n + 1
        return ChordLookahead(title: "\(ChordParts(chord).plain) AT BAR \(arrival)",
                              detail: "HOLD · \(held) \(held == 1 ? "BAR" : "BARS")",
                              chord: chord, isHold: true)
    }

    var barPositionCaption: String {
        "BAR \(activeBarIndexInChart + 1) OF \(max(1, chartBars.count))"
    }

    var loopNumber: Int { (max(1, currentBar) - 1) / max(1, chartBars.count) + 1 }

    func displayChordForGrip(_ label: String) -> String {
        guard capoFret > 0 else { return label }
        return ChordChart.transposingChord(label, bySemitones: -capoFret, spelling: ChordSymbol.noteNames)
    }

    var capoBadge: String? { capoFret > 0 ? "CAPO \(capoFret)" : nil }

    func capoShapeCaption(for label: String) -> String? {
        guard capoFret > 0, ChordSymbol.parse(label) != nil else { return nil }
        return "\(ChordParts(displayChordForGrip(label)).plain) shape"
    }

    func capoPlayCaption(for label: String) -> String? {
        guard capoFret > 0, ChordSymbol.parse(label) != nil else { return nil }
        let played = displayChordForGrip(label)
        let name = ChordParts(played).plain
        guard let shape = GuitarShapes.shape(for: played), shape.baseFret > 1 else { return "Play \(name) shape" }
        return "Play \(name) \(shape.barre != nil ? "barre" : "shape") · fr \(shape.baseFret + capoFret)"
    }

    func capoFretCaption(for label: String) -> String? {
        guard capoFret > 0, let shape = GuitarShapes.shape(for: displayChordForGrip(label)) else { return nil }
        let base = shape.baseFret
        guard base > 1 else { return nil }
        return "\(base) above capo"
    }

    func previewJamPosition(bar: Int, beat: Int) {
        currentBar = max(1, bar)
        currentBeat = min(3, max(0, beat))
        if let c = chartChords(barIdx: currentBar - 1, beat: currentBeat) {
            currentChord = c.current
            nextChord = c.next
        }
    }

    func syncIdlePreviewChords() {
        let cur = chartBars.first?.first ?? keyName
        let nxt: String
        if let split = chartBars.first?.second {
            nxt = split
        } else {
            nxt = chartBars.count > 1 ? chartBars[1].first : cur
        }
        if currentChord != cur { currentChord = cur }
        if nextChord != nxt { nextChord = nxt }
    }

    private func writeChart(_ labels: [String]) {
        var text = labels.joined(separator: " | ")
        if labels.count == 1, text.contains(" ") { text += " |" }
        chordsText = text
    }

    func setBar(at index: Int, label: String) {
        guard phase == .idle else { return }
        var labels = chartBars.map { $0.label }
        guard labels.indices.contains(index) else { return }
        let tokens = label.split(whereSeparator: { $0 == " " || $0 == "," }).map(String.init)
        guard (1...2).contains(tokens.count), tokens.allSatisfy({ ChordSymbol.parse($0) != nil }) else { return }
        labels[index] = tokens.joined(separator: " ")
        writeChart(labels)
    }

    func insertBar(after index: Int) {
        guard phase == .idle else { return }
        var labels = chartBars.map { $0.label }
        guard !labels.isEmpty, labels.count < 64 else { return }
        let i = min(max(index, 0), labels.count - 1)
        labels.insert(chartBars[i].second ?? chartBars[i].first, at: i + 1)
        writeChart(labels)
    }

    func removeBar(at index: Int) {
        guard phase == .idle else { return }
        var labels = chartBars.map { $0.label }
        guard labels.count > 1, labels.indices.contains(index) else { return }
        labels.remove(at: index)
        writeChart(labels)
    }

    func resetToBuiltInChanges() {
        guard phase == .idle else { return }
        chordsText = ""
    }

    var homeChordRootPC: Int? {
        chartBars.first.flatMap { ChordSymbol.parse($0.first)?.rootPC }
    }

    /// Sharp keys spell with sharps, flat keys with flats (E major gets D♯ and G♯m7♭5, never E♭ and A♭m7♭5).
    private func spelling(forHomeRootPC rootPC: Int) -> [String] {
        let sharps = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
        let flats = ["C", "Db", "D", "Eb", "E", "F", "Gb", "G", "Ab", "A", "Bb", "B"]
        let home = chartBars.first.flatMap { ChordSymbol.parse($0.first) }
        let minorQualities: [ChordQuality] = [.minor, .minor7, .dim, .halfDim]
        let minorish = home.map { minorQualities.contains($0.quality) } ?? false
        let keyPC = ((minorish ? rootPC + 3 : rootPC) % 12 + 12) % 12      // relative major
        return [0, 7, 2, 9, 4, 11, 6].contains(keyPC) ? sharps : flats
    }

    func homeRootName(_ rootPC: Int) -> String {
        spelling(forHomeRootPC: rootPC)[((rootPC % 12) + 12) % 12]
    }

    func transposeChart(toHomeRootPC rootPC: Int) {
        guard phase == .idle, !usesBuiltInChanges, let home = homeChordRootPC else { return }
        let shift = ((rootPC - home) % 12 + 12) % 12
        guard shift != 0,
              let moved = ChordChart.transposing(chordsText, bySemitones: shift, spelling: spelling(forHomeRootPC: rootPC)) else { return }
        chordsText = moved
    }

    @discardableResult
    func refreshOutputDevice() -> AudioDeviceInfo {
        let info = inspectDefaultOutputDevice()
        outputDeviceName = info.outputName
        isBluetooth = info.isBluetooth
        // Auto Couch Mode only on a route change to the built-in speakers, so a refresh never clobbers a manual toggle.
        if lastAutoCouchOutput != info.outputName {
            lastAutoCouchOutput = info.outputName
            couchMode = info.outputName.localizedCaseInsensitiveContains("Speakers")
        }
        availableInputDevices = listAudioInputDevices()
        if let chosen = selectedInputDeviceID, !availableInputDevices.contains(where: { $0.id == chosen }) {
            selectedInputDeviceID = nil
        }
        let (resolved, avoided) = resolvePreferredInputDevice(devices: availableInputDevices, requestedID: selectedInputDeviceID)
        resolvedInputChannelCount = resolved?.channelCount ?? 0
        if let selectedInputChannel, selectedInputChannel >= resolvedInputChannelCount { self.selectedInputChannel = nil }
        resolvedInputName = resolved?.name ?? "Default Mic"
        avoidedBluetoothMicName = avoided
        showCalibration(for: currentCalibrationRoute(), fallback: info.defaultOffsetSec)
        return info
    }

    func selectInputDevice(_ id: AudioDeviceID?) {
        guard phase == .idle else { return }
        let restartMicTest = isMicTesting && id != selectedInputDeviceID
        if restartMicTest { stopMicTest() }
        if id != selectedInputDeviceID { selectedInputChannel = nil }
        selectedInputDeviceID = id
        let (resolved, avoided) = resolvePreferredInputDevice(devices: availableInputDevices, requestedID: id)
        resolvedInputChannelCount = resolved?.channelCount ?? 0
        if let selectedInputChannel, selectedInputChannel >= resolvedInputChannelCount { self.selectedInputChannel = nil }
        resolvedInputName = resolved?.name ?? "Default Mic"
        avoidedBluetoothMicName = avoided
        showCalibration(for: currentCalibrationRoute(), fallback: routeDefaultOffsetSec)
        if restartMicTest { startMicTest() }
    }

    private func currentCalibrationRoute() -> CalibrationRoute? {
        let input = resolvePreferredInputDevice(devices: availableInputDevices, requestedID: selectedInputDeviceID).0
        return CalibrationRoute(
            outputUID: audioDeviceUID(defaultAudioDevice(kAudioHardwarePropertyDefaultOutputDevice)),
            inputUID: input.flatMap { audioDeviceUID($0.id) },
            inputChannel: selectedInputChannel
        )
    }

    private func showCalibration(for route: CalibrationRoute?, fallback: Double) {
        if let measurement, measurement.route == route {
            hasCalibrated = measurement.hits >= 2
            calibratedOffsetSec = hasCalibrated ? measurement.offset : fallback
            calibratedNoiseThresh = measurement.gate
            calibrationSummary = String(format: "%d/4 hits matched • %.0f ms offset • gate %.4f", measurement.hits, calibratedOffsetSec * 1000, measurement.gate)
        } else {
            hasCalibrated = false
            calibratedOffsetSec = fallback
            calibratedNoiseThresh = 0.008
            calibrationSummary = String(format: "Route default (%.0f ms%@)", fallback * 1000, isBluetooth ? " BT" : "")
        }
    }

    private func installHardwareListeners() {
        let selectors = [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDevices]
        lifetime.addHardwareListeners(for: selectors) { [weak self] in
            Task { @MainActor [weak self] in self?.hardwareDidChange() }
        }
    }

    /// One unplug arrives as a burst: coalesce, then refresh unless the microphone is in use (the refresh is then owed).
    private func hardwareDidChange() {
        guard !deviceRefreshScheduled else { return }
        deviceRefreshScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let self else { return }
            self.deviceRefreshScheduled = false
            self.deviceRefreshOwed = true
            self.settleOwedDeviceRefresh()
        }
    }

    private func settleOwedDeviceRefresh() {
        guard deviceRefreshOwed, phase == .idle, !isMicTesting else { return }
        deviceRefreshOwed = false
        refreshOutputDevice()
    }

    static func shortDeviceName(_ name: String) -> String {
        var n = name
        for apostrophe in ["’s ", "'s "] {
            if let r = n.range(of: apostrophe) { n = String(n[r.upperBound...]) }
        }
        n = n.replacingOccurrences(of: "MacBook Pro", with: "MacBook")
        n = n.replacingOccurrences(of: "MacBook Air", with: "MacBook")
        n = n.replacingOccurrences(of: "Microphone", with: "Mic")
        return n.trimmingCharacters(in: .whitespaces)
    }

    static let expectedDrumKitLabel: String =
        LiveJamEngine.resolveStudioKitURL().map(DrumSourceLabel.externalKit) ?? DrumSourceLabel.builtInAcoustic

    static func patchLabels(for s: JamStyle) -> [String] {
        let kit = expectedDrumKitLabel
        switch s {
        case .orchestra: return [kit, "Upright Jazz Bass", "String Ensemble", "French Horns Legato", "Flute Solo Legato"]
        case .funk:      return [kit, "Electric Bass", "Rhodes EP", "Funk Brass Stabs", "Standby"]
        case .blues:     return [kit, "Electric Bass", "Rhodes EP", "Blues Brass Stabs", "Standby"]
        case .neosoul:   return [kit, "Upright Jazz Bass", "Rhodes EP", "Standby", "Standby"]
        }
    }

    private func applyStyleLabels(_ s: JamStyle) {
        let p = JamStudioViewModel.patchLabels(for: s)
        drumSourceLabel = p[0]
        bassSourceLabel = p[1]
        keysSourceLabel = p[2]
        hornsSourceLabel = p[3]
        windsSourceLabel = p[4]
    }

    private func applyEngineLabels(_ engineLabels: [String], style s: JamStyle) {
        let defaults = JamStudioViewModel.patchLabels(for: s)
        func resolve(_ i: Int) -> String {
            if defaults[i] == "Standby" { return "Standby" }
            let e = engineLabels[i]
            return e.contains("GM") ? e : defaults[i]
        }
        drumSourceLabel = engineLabels[0]
        bassSourceLabel = resolve(1)
        keysSourceLabel = resolve(2)
        hornsSourceLabel = resolve(3)
        windsSourceLabel = resolve(4)
    }

    func selectStyle(_ newStyle: JamStyle) {
        guard phase == .idle else { return }
        style = newStyle
        switch newStyle {
        case .orchestra:
            bpm = 126
            keyName = "D"
            chordsText = "D | Am | C | G"
        case .funk:
            bpm = 115
            keyName = "Am"
            chordsText = "Am7 | D7"
        case .blues:
            bpm = 105
            keyName = "E"
            chordsText = ""
        case .neosoul:
            bpm = 92
            keyName = "Em"
            chordsText = "Em9 | A9"
        }
        applyStyleLabels(newStyle)
        rebuildChart()
    }

    func applyPreset(_ preset: JamPreset) {
        guard phase == .idle else { return }
        selectStyle(preset.style)
        bpm = preset.bpm
        keyName = preset.keyName
        chordsText = preset.chords
        applyStyleLabels(preset.style)
        rebuildChart()
        say("Loaded \(preset.name)", symbol: "music.note.list", tone: .success)
    }

    func nudgeTempo(by delta: Double) {
        guard phase == .idle else { return }
        bpm = max(60, min(180, (bpm + delta).rounded()))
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
        if phase == .idle {
            signal.kickIdleBeat()
            tapPulse &+= 1
        }
    }

    var activePlayerIndices: [Int] {
        let labels = [drumSourceLabel, bassSourceLabel, keysSourceLabel, hornsSourceLabel, windsSourceLabel]
        return labels.indices.filter { labels[$0] != "Standby" && labels[$0] != "Off" }
    }

    func toggleMute(player index: Int) {
        guard activePlayerIndices.contains(index) else { return }
        switch index {
        case 0: drumsMuted.toggle()
        case 1: bassMuted.toggle()
        case 2: keysMuted.toggle()
        case 3: hornsMuted.toggle()
        case 4: windsMuted.toggle()
        default: break
        }
    }

    func isMuted(player index: Int) -> Bool {
        switch index {
        case 0: return drumsMuted
        case 1: return bassMuted
        case 2: return keysMuted
        case 3: return hornsMuted
        case 4: return windsMuted
        default: return false
        }
    }

    private var liveSolos: Set<Int> { soloedPlayers.intersection(activePlayerIndices) }

    func isSoloed(player index: Int) -> Bool { liveSolos.contains(index) }

    func isSilenced(player index: Int) -> Bool {
        if isMuted(player: index) { return true }
        let solos = liveSolos
        return !solos.isEmpty && !solos.contains(index)
    }

    func toggleSolo(player index: Int) {
        guard activePlayerIndices.contains(index) else { return }
        if soloedPlayers.contains(index) { soloedPlayers.remove(index) } else { soloedPlayers.insert(index) }
        for i in 0..<5 { pushEffectiveMute(i) }
    }

    private func pushEffectiveMute(_ index: Int) {
        guard let engine = activeEngine else { return }
        engine.setTrackMuted(StageSignal.trackNames[index], isSilenced(player: index))
    }

    private var soundingSection: (name: String, plural: Bool) {
        let active = activePlayerIndices
        let sounding = active.filter { !isSilenced(player: $0) }
        if sounding.count == active.count { return ("The whole band", false) }
        if sounding.isEmpty { return ("The band (muted)", false) }
        if sounding.count == 1, let only = sounding.first {
            let orch = style == .orchestra
            let names = [orch ? "percussion" : "drums", "bass", orch ? "strings" : "keys", "horns", "flute"]
            return ("The \(names[only])", only == 0 && !orch || only == 2 || only == 3)
        }
        if sounding.contains(0), sounding.contains(1), sounding.allSatisfy({ $0 <= 2 }) {
            return ("The rhythm section", false)
        }
        return ("The rest of the band", false)
    }

    static let breakdownNarration = "Rhythm section laid out — take the space"

    func stemAwareNarration(_ text: String) -> String {
        let silenced = activePlayerIndices.filter { isSilenced(player: $0) }
        guard !silenced.isEmpty else { return text }
        let section = soundingSection
        let lower = text.lowercased()
        if lower.contains("whole band") {
            let verb = section.plural ? "are" : "is"
            let lead = lower.hasPrefix("slam") ? "Slam! " : ""
            return "\(lead)\(section.name) \(verb) back in"
        }
        let credits: [Int: [String]] = [
            0: ["drummer", "drum", "tom fill", "hi-hat"],
            1: ["bass"],
            2: ["rhodes", "string", "keys"],
            3: ["horn", "brass"],
            4: ["flute", "winds"],
        ]
        let creditsSilentStem = silenced.contains { idx in (credits[idx] ?? []).contains { lower.contains($0) } }
        guard creditsSilentStem else { return text }
        let nod = lower.hasPrefix("nod") ? "Nod — " : ""
        if lower.contains("answer") || lower.contains("quot") || lower.contains("flourish") || lower.contains("punch") {
            let who = section.name == "The whole band" || section.name == "The rest of the band" ? "Band" : section.name
            return "\(nod)\(who) answered your lick"
        }
        if lower.contains("breakdown") { return "\(nod)\(JamStudioViewModel.breakdownNarration)" }
        return "\(nod)\(section.name) \(section.plural ? "are" : "is") with you"
    }

    func cycleLens() {
        switch phase {
        case .soloMonitor:
            soloVisualizer = (soloVisualizer == .piano) ? .fretboard : .piano
        case .idle, .jamming:
            let all = StageDisplayMode.allCases
            let idx = all.firstIndex(of: stageDisplayMode) ?? 0
            stageDisplayMode = all[(idx + 1) % all.count]
        default:
            break
        }
    }

    func toggleRecording() {
        switch phase {
        case .idle:
            recordSession.toggle()
        case .soloMonitor:
            recordSession.toggle()
            stopJam(reason: "solo_take_restart")
            toggleSoloPianoMonitor(keepingVisualizer: true)
        default:
            break
        }
    }

    var canChangeCouchMode: Bool { phase == .idle || phase == .soloMonitor }

    func toggleCouchMode() {
        guard phase == .idle || phase == .soloMonitor else { return }
        couchMode.toggle()
    }

    func say(_ text: String, symbol: String = "sparkle", tone: StageCaption.Tone = .info, hold: Double = 4.5) {
        captionCounter += 1
        let id = captionCounter
        caption = StageCaption(id: id, text: text, symbol: symbol, tone: tone)
        cueFeed.insert(text, at: 0)
        if cueFeed.count > 6 { cueFeed.removeLast() }
        lifetime.captionExpiry?.cancel()
        lifetime.captionExpiry = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(hold * 1_000_000_000))
            guard !Task.isCancelled, let self = self, self.caption?.id == id else { return }
            self.caption = nil
        }
    }

    private func persist() {
        guard !isRestoring else { return }
        defaults.set(style.rawValue, forKey: "lj.style")
        defaults.set(bpm, forKey: "lj.bpm")
        defaults.set(keyName, forKey: "lj.key")
        defaults.set(chordsText, forKey: "lj.chords")
        defaults.set(recordSession, forKey: "lj.record")
        defaults.set(showDiagrams, forKey: "lj.diagrams")
        defaults.set(capoFret, forKey: "lj.capo")
        defaults.set(stageDisplayMode.rawValue, forKey: "lj.lens")
        defaults.set(soloVisualizer.rawValue, forKey: "lj.sololens")
        defaults.set([drumsVolume, bassVolume, keysVolume, hornsVolume, windsVolume], forKey: "lj.mix")
    }

    private func restorePreferences() {
        guard let raw = defaults.string(forKey: "lj.style"), let saved = JamStyle(rawValue: raw) else { return }
        isRestoring = true
        style = saved
        let savedBpm = defaults.double(forKey: "lj.bpm")
        if savedBpm >= 60, savedBpm <= 180 { bpm = savedBpm }
        if let k = defaults.string(forKey: "lj.key"), parseKeyName(k).recognized { keyName = k }
        if let c = defaults.string(forKey: "lj.chords") { chordsText = c }
        if defaults.object(forKey: "lj.record") != nil { recordSession = defaults.bool(forKey: "lj.record") }
        if defaults.object(forKey: "lj.diagrams") != nil { showDiagrams = defaults.bool(forKey: "lj.diagrams") }
        let savedCapo = defaults.integer(forKey: "lj.capo")
        if (0...7).contains(savedCapo) { capoFret = savedCapo }
        if let lens = defaults.string(forKey: "lj.lens"), let mode = StageDisplayMode(stored: lens) { stageDisplayMode = mode }
        if let lens = defaults.string(forKey: "lj.sololens"), let mode = SoloVisualizerMode(rawValue: lens) { soloVisualizer = mode }
        if let mix = defaults.array(forKey: "lj.mix") as? [Double], mix.count == 5 {
            let clamp: (Double) -> Double = { min(1.4, max(0.0, $0)) }
            drumsVolume = clamp(mix[0]); bassVolume = clamp(mix[1]); keysVolume = clamp(mix[2])
            hornsVolume = clamp(mix[3]); windsVolume = clamp(mix[4])
        }
        isRestoring = false
    }

    private func cancelChordDetection() {
        detectionCancel?.cancel()
        detectionCancel = nil
        if isDetectingChords { isDetectingChords = false }
    }

    func detectChordsFromFile(url: URL) {
        guard phase == .idle, !isDetectingChords else { return }
        let cancel = AtomicCancelFlag()
        detectionCancel = cancel
        isDetectingChords = true
        errorBanner = nil
        let targetBpm = bpm
        let revision = chartRevision
        let fileName = url.lastPathComponent
        analysisQueue.async { [weak self] in
            let outcome = Result { () -> (chart: ChordChart, cycleLen: Int)? in
                let audio = try loadMonoAudioBounded(url: url, maxDurationSec: AudioImportLimits.chordDetectMaxSec, cancelCheck: cancel.isCancelled)
                return ChordChart.detect(fromMono: audio.samples, sampleRate: audio.sampleRate, bpm: targetBpm, cancelCheck: cancel.isCancelled)
                    .map { (chart: $0.chart, cycleLen: $0.cycleLen) }
            }
            Task { @MainActor [weak self] in
                guard let self, self.detectionCancel === cancel, self.chartRevision == revision, self.bpm == targetBpm else { return }
                self.detectionCancel = nil
                self.isDetectingChords = false
                guard self.phase == .idle else { return }
                switch outcome {
                case .failure(let error):
                    self.errorBanner = "Could not detect chords: \(error.localizedDescription)"
                case .success(.none):
                    self.errorBanner = "No chords found in \(fileName): insufficient tonal evidence at \(Int(targetBpm)) BPM."
                case .success(.some(let found)):
                    self.isEditingChartText = false
                    self.chordsText = found.chart.summaryString
                    self.say("Heard a \(found.cycleLen)-bar progression in \(fileName)", symbol: "waveform.badge.magnifyingglass", tone: .success, hold: 6.0)
                }
            }
        }
    }

    func openAudioFilePicker() {
        guard phase == .idle, !isDetectingChords else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose a Local Audio File for On-Device Chord Detection"
        panel.allowedContentTypes = [.wav, .aiff, .mp3, .mpeg4Audio, .audio]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            detectChordsFromFile(url: url)
        }
    }

    func runCalibrationOnly() {
        guard !terminating, phase == .idle else { return }
        stopMicTest()
        let (generation, cancel) = beginSession()
        guard micPermissionGranted(cancel, orRetry: { $0.runCalibrationOnly() }) else { return }
        errorBanner = nil
        isEditingChartText = false
        phase = .calibrating(step: .warmup, beat: 0, total: 4)
        signal.freeze()
        let curStyle = style
        let curBpm = bpm
        let reqInputID = selectedInputDeviceID
        let channel = selectedInputChannel
        let fallbackOffset = inspectDefaultOutputDevice().defaultOffsetSec

        let signal = self.signal
        let work = engineWork
        engineWork.queue.async { [weak self] in
            if cancel.isCancelled() {
                return
            }
            let engine = work.launch(selectedChannel: channel)
            engine.suppressConsoleLogs = true
            engine.onCalibrationStep = { [weak self] stage, beat, total in
                guard !cancel.isCancelled() else { return }
                let step: CalibrationStep
                switch stage {
                case "noise":    step = .noise
                case "count_in": step = .countIn
                case "tap":      step = .tap
                default:         step = .done
                }
                switch step {
                case .countIn, .tap: signal.step(index: beat - 1, beatSec: 60.0 / curBpm)
                default:             signal.freeze()
                }
                Task { @MainActor [weak self] in
                    guard let self, self.isCurrentSession(generation), case .calibrating = self.phase else { return }
                    self.phase = .calibrating(step: step, beat: beat, total: total)
                }
            }
            do {
                _ = try engine.setupAudio(recordDir: nil, style: curStyle, attachMicTap: true, preferredInputDeviceID: reqInputID) { _ in
                    engine.onRouteChanged = { [weak self] in
                        cancel.cancel()
                        Task { @MainActor [weak self] in
                            guard let self, self.isCurrentSession(generation) else { return }
                            self.stopJam(reason: "calibration_route_changed")
                            self.refreshOutputDevice()
                            self.say("Audio route changed. Calibrate again on the new route.", symbol: "headphones")
                        }
                    }
                    engine.onWarning = { [weak self] message in
                        Task { @MainActor [weak self] in
                            guard let self, self.isCurrentSession(generation) else { return }
                            self.say(message, symbol: "exclamationmark.triangle.fill")
                        }
                    }
                }
                if cancel.isCancelled() {
                    engine.stop(reason: "cancelled_during_setup")
                    return
                }
                let measuredRoute = CalibrationRoute(engine: engine)
                Task { @MainActor [weak self] in
                    guard let self, self.isCurrentSession(generation) else { return }
                    self.activeEngine = engine
                }
                let (nt, off, matched) = engine.runInteractiveCalibration(bpm: curBpm, routeFallbackOffsetSec: fallbackOffset) {
                    cancel.isCancelled()
                }
                engine.stop(reason: "calibration_complete")
                _ = work.take()
                guard !cancel.isCancelled() else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.activeEngine === engine { self.activeEngine = nil }
                    guard self.isCurrentSession(generation) else { return }
                    self.phase = .idle
                    self.signal.setIdle(bpm: self.bpm)
                    self.measurement = measuredRoute.map { route in
                        RouteCalibration(route: route, gate: nt, offset: off, hits: matched)
                    }
                    self.showCalibration(for: measuredRoute, fallback: fallbackOffset)
                    if self.hasCalibrated {
                        self.say("Calibrated — \(matched)/4 hits, \(Int((off * 1000.0).rounded())) ms round trip", symbol: "checkmark.seal.fill", tone: .success)
                    } else {
                        self.say("Only heard \(matched)/4 hits — keeping the route default. Try again a little louder.", symbol: "exclamationmark.circle", tone: .info, hold: 6.0)
                    }
                    self.deviceRefreshOwed = true
                    self.settleOwedDeviceRefresh()
                }
            } catch {
                engine.stop(reason: "calibration_error")
                _ = work.take()
                Task { @MainActor [weak self] in
                    guard let self, self.isCurrentSession(generation) else { return }
                    self.activeEngine = nil
                    self.phase = .idle
                    self.signal.setIdle(bpm: self.bpm)
                    self.errorBanner = error.localizedDescription
                }
            }
        }
    }

    private static var sessionsParent: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        return docs.appendingPathComponent("FretPositiveSessions")
    }

    private func makeSessionDir(prefix: String) -> URL? {
        do {
            return try uniqueSessionDirectoryURL(parent: Self.sessionsParent, prefix: prefix)
        } catch {
            errorBanner = "Recording is unavailable: \(error.localizedDescription)"
            return nil
        }
    }

    func startJam() {
        guard !terminating, phase == .idle else { return }
        cancelChordDetection()
        guard isChordTextValid else {
            errorBanner = "Invalid chord progression. Try something like: D | Am | C | G"
            return
        }
        stopMicTest()
        let (generation, cancel) = beginSession()
        guard micPermissionGranted(cancel, orRetry: { $0.startJam() }) else { return }
        // Read the output route now, not from the last idle refresh: AirPods that just connected are ~130 ms later.
        let outputNow = refreshOutputDevice()
        errorBanner = nil
        debrief = nil
        isEditingChartText = false
        cueFeed.removeAll()
        caption = nil
        phase = .starting
        signal.freeze()
        rousseauVis.reset()
        currentBar = 1
        currentBeat = 0
        syncIdlePreviewChords()
        bandMode = "COUNT-IN"
        bandTier = 1
        bandReason = "Four clicks, then you're in."

        let curStyle = style
        let curBpm = bpm
        let curKey = keyName
        let customChart = parsedChart
        let useCouchMode = couchMode
        let measurement = self.measurement
        let fallbackOffset = outputNow.defaultOffsetSec
        let shouldRecord = recordSession
        let reqInputID = selectedInputDeviceID
        let channel = selectedInputChannel

        let initialMixer = mixerSettings

        let sessionDir: URL? = shouldRecord ? makeSessionDir(prefix: "jam") : nil
        activeSessionDir = sessionDir

        let throttle = hudThrottle
        let signal = self.signal
        let work = engineWork
        engineWork.queue.async { [weak self] in
            if cancel.isCancelled() {
                if let dir = sessionDir { discardEmptyTakeDirectory(dir) }
                return
            }
            let engine = work.launch(selectedChannel: channel)
            engine.suppressConsoleLogs = true
            engine.couchMode = useCouchMode
            do {
                // Every module and callback is wired before the microphone starts, on the engine's own queues.
                _ = try engine.setupAudio(recordDir: sessionDir, style: curStyle, attachMicTap: true, preferredInputDeviceID: reqInputID) { sr in
                    let (rootMidi, resolvedKey, _) = parseKeyName(curKey)
                    let brain = LiveBandBrain(bpm: curBpm, style: curStyle, rootMidi: rootMidi, keyName: resolvedKey, chordChart: customChart)
                    let calibration = measurement.flatMap { $0.route == CalibrationRoute(engine: engine) ? $0 : nil }
                    let gate = calibration?.gate ?? 0.008
                    let noiseGate = useCouchMode ? max(gate, 0.042) : gate
                    engine.ear = LiveMusicalEar(bpm: curBpm, style: curStyle, sampleRate: sr, silenceThresh: noiseGate, latencyOffsetSec: calibration.flatMap { $0.hits >= 2 ? $0.offset : nil } ?? fallbackOffset)
                    engine.brain = brain
                    engine.polyTracker = PolyphonicGuitarTracker(sampleRate: sr, noiseFloorRMS: noiseGate)

                    engine.onInputLevel = { level in
                        signal.ingestEar(level: level, onset: false, onsetStrength: 0, role: 0, pitchMidi: nil, pitchConf: 0)
                    }
                    engine.onCountInBeat = { [weak self] beat, total in
                        guard !cancel.isCancelled() else { return }
                        signal.step(index: beat - 1, beatSec: 60.0 / curBpm)
                        Task { @MainActor [weak self] in
                            guard let self, self.isCurrentSession(generation), self.phase != .idle else { return }
                            self.phase = .countingIn(beat: beat, total: total)
                            self.currentBeat = beat - 1
                        }
                    }

                    engine.onJamClockStarted = { [weak self, weak brain] startHost, outDelay in
                        guard !cancel.isCancelled() else { return }
                        let delay = min(0.35, max(0.0, outDelay))
                        signal.goLive(jamStartUptime: startHost, beatSec: 60.0 / curBpm, visualLatencySec: delay)
                        Task { @MainActor [weak self] in
                            guard let self, self.isCurrentSession(generation) else { return }
                            self.activeBrainForClock = brain
                            self.startVisualAudioClock(startHostSec: startHost, audibleDelaySec: delay)
                        }
                    }

                    engine.onGuitarVisualEvents = { [weak self] events, jamStartHost in
                        guard !cancel.isCancelled() else { return }
                        for ev in events {
                            if case .onsetPulse(let strength) = ev.kind { signal.pluck(strength: strength) }
                        }
                        Task { @MainActor [weak self] in
                            guard let self, self.isCurrentSession(generation), self.phase == .jamming else { return }
                            self.rousseauVis.ingest(events: events, jamStartHostSec: jamStartHost)
                        }
                    }

                    // Lock-only, never the main thread. The MIDI pump commits each note ~45 ms before it sounds.
                    engine.onTrackActivity = { track in
                        guard !cancel.isCancelled() else { return }
                        signal.noteOn(track: track, velocity: 104, soundUptime: ProcessInfo.processInfo.systemUptime + 0.045)
                    }

                    engine.onRouteChanged = { [weak self] in
                        Task { @MainActor [weak self] in
                            guard let self, self.isCurrentSession(generation) else { return }
                            self.stopJam(reason: "route_changed")
                            self.refreshOutputDevice()
                            self.say("Audio route changed — stopped cleanly", symbol: "headphones", tone: .info, hold: 6.0)
                        }
                    }

                    engine.onEndingComplete = { [weak self] in
                        Task { @MainActor [weak self] in
                            guard let self, self.isCurrentSession(generation) else { return }
                            self.stopJam(reason: "shared_ending_complete")
                        }
                    }

                    engine.onWarning = { [weak self, weak engine] message in
                        let stillRecording = engine?.isRecordingActive ?? false
                        Task { @MainActor [weak self] in
                            guard let self, self.isCurrentSession(generation) else { return }
                            if !stillRecording { self.isRecordingActiveToDisk = false }
                            self.say(message, symbol: "exclamationmark.triangle.fill", tone: .info, hold: 8.0)
                        }
                    }

                    engine.onHudUpdate = { [weak self] ef, dec in
                        guard !cancel.isCancelled() else { return }
                        let normMic = min(1.0, max(0.0, (ef.rmsDb + 54.0) / 44.0))
                        let roleCode = ef.role == "lead" ? 2 : (ef.role == "comping" ? 1 : 0)
                        signal.ingestEar(level: normMic, onset: false, onsetStrength: 0.0, role: roleCode, pitchMidi: ef.f0Midi, pitchConf: ef.f0Conf)

                        guard throttle.shouldEmit(minInterval: 0.05) else { return }
                        let role = ef.role.uppercased()
                        let modeStr = (dec?.mode ?? "groove").uppercased()
                        let tier = dec?.tier ?? 1
                        let reason = dec?.reason ?? ""
                        Task { @MainActor [weak self] in
                            guard let self, self.isCurrentSession(generation) else { return }
                            self.applyHud(role: role, mode: modeStr, tier: tier, reason: reason)
                        }
                    }
                }

                if cancel.isCancelled() {
                    engine.stop(reason: "cancelled_during_setup")
                    return
                }

                for bus in initialMixer {
                    engine.setBusGainScale(track: bus.track, scale: bus.gain)
                    if bus.muted {
                        engine.setTrackMuted(bus.track, true)
                    }
                }

                let engineLabels = [engine.drumSourceLabel, engine.bassSourceLabel, engine.keysSourceLabel, engine.hornsSourceLabel, engine.windsSourceLabel]
                let inputLabel = engine.inputDeviceLabel
                let avoidedBT = engine.avoidedBluetoothMicName

                Task { @MainActor [weak self] in
                    guard let self, self.isCurrentSession(generation) else { return }
                    self.activeEngine = engine
                    for bus in self.mixerSettings {
                        engine.setBusGainScale(track: bus.track, scale: bus.gain)
                        engine.setTrackMuted(bus.track, bus.muted)
                    }
                    self.isRecordingActiveToDisk = engine.isRecordingActive
                    self.showCalibration(for: CalibrationRoute(engine: engine), fallback: fallbackOffset)
                    self.applyEngineLabels(engineLabels, style: curStyle)
                    self.resolvedInputName = inputLabel
                    self.avoidedBluetoothMicName = avoidedBT
                    if let btMic = avoidedBT {
                        self.say("Listening on \(JamStudioViewModel.shortDeviceName(inputLabel)) — \(JamStudioViewModel.shortDeviceName(btMic)) stays in hi-fi stereo",
                                 symbol: "airpodspro", tone: .success)
                    }
                }

                engine.startLiveJam { cancel.isCancelled() }

                if cancel.isCancelled() {
                    engine.stop(reason: "cancelled_during_countin")
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if self.activeEngine === engine { self.activeEngine = nil }
                    }
                    return
                }

                Task { @MainActor [weak self] in
                    guard let self, self.activeEngine === engine, self.isCurrentSession(generation) else { return }
                    self.phase = .jamming
                    self.bandMode = "GROOVE"
                    self.playerRole = "SILENT"
                    self.bandReason = "Band locked in — play naturally."
                    self.cueFeed.insert("Live jam started (\(curStyle.rawValue.uppercased()) @ \(Int(curBpm)) BPM)", at: 0)
                    self.tickVisualAudioClock()
                }
            } catch {
                engine.stop(reason: "setup_failed")
                _ = work.take()
                if let dir = sessionDir { discardEmptyTakeDirectory(dir) }
                Task { @MainActor [weak self] in
                    guard let self, self.isCurrentSession(generation) else { return }
                    self.activeEngine = nil
                    if self.activeSessionDir == sessionDir { self.activeSessionDir = nil }
                    self.phase = .idle
                    self.signal.setIdle(bpm: self.bpm)
                    self.errorBanner = error.localizedDescription
                }
            }
        }
    }

    private var mixerSettings: [(track: String, gain: Float, muted: Bool)] {
        let volumes = [drumsVolume, bassVolume, keysVolume, hornsVolume, windsVolume]
        return StageSignal.trackNames.enumerated().map { index, track in
            (track, Float(volumes[index]), isSilenced(player: index))
        }
    }

    private func applyHud(role: String, mode: String, tier: Int, reason: String) {
        guard phase == .jamming else { return }
        if playerRole != role { playerRole = role }
        let previousMode = bandMode
        let previousTier = bandTier
        if bandTier != tier { bandTier = tier }
        if !reason.isEmpty, bandReason != reason { bandReason = reason }
        guard previousMode != mode || previousTier != tier else { return }
        if bandMode != mode { bandMode = mode }

        let mood: StageSignal.BandMood
        switch mode {
        case "LICK_ANSWER", "RIFF_QUOTE": mood = .answer
        case "BREAKDOWN":                 mood = .breakdown
        case "SLAM_IN":                   mood = .slam
        case "ENDING":                    mood = .ending
        default:                          mood = .groove
        }
        signal.setArrangement(tier: tier, mood: mood)

        guard previousMode != mode else {
            if tier > previousTier, tier >= 3, mode == "GROOVE" { signal.fire(.lift) }
            return
        }
        switch mode {
        case "LICK_ANSWER":
            signal.fire(.answer)
            say(stemAwareNarration(reason.isEmpty ? "The band answered your lick" : reason), symbol: "quote.bubble.fill", tone: .moment)
        case "RIFF_QUOTE":
            signal.fire(.answer)
            say(stemAwareNarration(reason.isEmpty ? "The drummer quoted your riff" : reason), symbol: "quote.bubble.fill", tone: .moment)
        case "BREAKDOWN":
            signal.fire(.breakdown)
            say(JamStudioViewModel.breakdownNarration, symbol: "arrow.down.to.line", tone: .moment)
        case "SLAM_IN":
            signal.fire(.slam)
            say(stemAwareNarration("Slam! The whole band is back in"), symbol: "bolt.fill", tone: .moment)
        case "ENDING":
            signal.fire(.finale)
            say("Shared ending — land it together", symbol: "flag.checkered", tone: .moment, hold: 8.0)
        default:
            break
        }
    }

    func toggleSoloPianoMonitor(keepingVisualizer: Bool = false) {
        if phase == .soloMonitor {
            stopJam(reason: "solo_monitor_stop")
            return
        }
        guard !terminating, phase == .idle else { return }
        stopMicTest()
        let (generation, cancel) = beginSession()
        guard micPermissionGranted(cancel, orRetry: { $0.toggleSoloPianoMonitor(keepingVisualizer: keepingVisualizer) }) else { return }
        if !keepingVisualizer {
            switch stageDisplayMode {
            case .rousseau:     if soloVisualizer != .piano { soloVisualizer = .piano }
            case .fretboard:    if soloVisualizer != .fretboard { soloVisualizer = .fretboard }
            case .teleprompter: break
            }
        }
        errorBanner = nil
        isEditingChartText = false
        caption = nil
        rousseauVis.reset(keepingChordTrail: keepingVisualizer)
        phase = .soloMonitor
        signal.goSolo()
        let reqInputID = selectedInputDeviceID
        let channel = selectedInputChannel
        let measurement = self.measurement
        let shouldRecord = recordSession
        let throttle = hudThrottle
        let signal = self.signal
        let soloLog = TakeEventLog<SoloLoggedEvent>()
        soloEventLog = soloLog

        let soloDir: URL? = shouldRecord ? makeSessionDir(prefix: "solo") : nil
        activeSessionDir = soloDir

        let work = engineWork
        engineWork.queue.async { [weak self] in
            if cancel.isCancelled() {
                if let dir = soloDir { discardEmptyTakeDirectory(dir) }
                return
            }
            let engine = work.launch(selectedChannel: channel)
            engine.suppressConsoleLogs = true
            do {
                _ = try engine.startMicOnlyMonitor(recordDir: soloDir, preferredInputDeviceID: reqInputID) { sr in
                    let soloGate = measurement?.monitorGate(for: engine) ?? 0.004
                    engine.ear = LiveMusicalEar(bpm: 120.0, style: .orchestra, sampleRate: sr, silenceThresh: soloGate, latencyOffsetSec: 0.0)
                    engine.polyTracker = PolyphonicGuitarTracker(sampleRate: sr, noiseFloorRMS: soloGate)
                    engine.onHudUpdate = { [weak self] ef, _ in
                        guard !cancel.isCancelled() else { return }
                        let normMic = min(1.0, max(0.0, (ef.rmsDb + 54.0) / 44.0))
                        signal.ingestEar(level: normMic, onset: false, onsetStrength: 0.0, role: 0, pitchMidi: nil, pitchConf: 0.0)
                        guard throttle.shouldEmit(minInterval: 0.1) else { return }
                        let role = ef.role.uppercased()
                        Task { @MainActor [weak self] in
                            guard let self, self.isCurrentSession(generation), self.phase == .soloMonitor else { return }
                            if self.playerRole != role { self.playerRole = role }
                        }
                    }
                    engine.onGuitarVisualEvents = { [weak self, weak engine] events, streamStartHost in
                        // Logged on the engine's session queue, not after a hop to the main actor: Stop must not miss the last notes.
                        if shouldRecord, let timeline = engine?.takeTimelineMap() {
                            soloLog.append(contentsOf: events.map { SoloLoggedEvent($0, timeline: timeline) })
                        }
                        guard !cancel.isCancelled() else { return }
                        for ev in events {
                            if case .onsetPulse(let strength) = ev.kind { signal.pluck(strength: strength) }
                        }
                        Task { @MainActor [weak self] in
                            guard let self, self.isCurrentSession(generation), self.phase == .soloMonitor else { return }
                            self.rousseauVis.ingest(events: events, jamStartHostSec: streamStartHost)
                        }
                    }
                    engine.onRouteChanged = { [weak self] in
                        Task { @MainActor [weak self] in
                            guard let self, self.isCurrentSession(generation), self.phase == .soloMonitor else { return }
                            self.stopJam(reason: "route_changed")
                            self.refreshOutputDevice()
                            self.say("Audio route changed — Solo Glow stopped cleanly", symbol: "headphones", tone: .info, hold: 6.0)
                        }
                    }
                    engine.onWarning = { [weak self, weak engine] message in
                        let stillRecording = engine?.isRecordingActive ?? false
                        Task { @MainActor [weak self] in
                            guard let self, self.isCurrentSession(generation) else { return }
                            if !stillRecording { self.isRecordingActiveToDisk = false }
                            self.errorBanner = [self.errorBanner, message].compactMap { $0 }.joined(separator: "\n")
                        }
                    }
                }
                if cancel.isCancelled() {
                    engine.stop(reason: "cancelled_during_setup")
                    return
                }
                let inLabel = engine.inputDeviceLabel
                let avoidedBT = engine.avoidedBluetoothMicName
                Task { @MainActor [weak self] in
                    guard let self, self.isCurrentSession(generation), self.phase == .soloMonitor else { return }
                    self.activeEngine = engine
                    self.isRecordingActiveToDisk = engine.isRecordingActive
                    self.resolvedInputName = inLabel
                    self.avoidedBluetoothMicName = avoidedBT
                    self.startVisualClock(hz: 30) { studio in
                        studio.rousseauVis.prune(now: ProcessInfo.processInfo.systemUptime)
                    }
                }
            } catch {
                engine.stop(reason: "solo_monitor_failed")
                _ = work.take()
                if let dir = soloDir { discardEmptyTakeDirectory(dir) }
                Task { @MainActor [weak self] in
                    guard let self, self.isCurrentSession(generation) else { return }
                    self.activeEngine = nil
                    if self.activeSessionDir == soloDir { self.activeSessionDir = nil }
                    self.phase = .idle
                    self.signal.setIdle(bpm: self.bpm)
                    self.errorBanner = error.localizedDescription
                }
            }
        }
    }

    func jamFromSoloChordTrail() {
        let trail = rousseauVis.recentChords
        guard phase == .soloMonitor, !trail.isEmpty else { return }
        stopJam(reason: "solo_jam_these")
        chordsText = trail.joined(separator: " | ")
        if let home = trail.first.flatMap({ ChordSymbol.parse($0) }) {
            let minorish: [ChordQuality] = [.minor, .minor7, .dim, .halfDim]
            let name = ChordSymbol.noteNames[home.rootPC % 12] + (minorish.contains(home.quality) ? "m" : "")
            if parseKeyName(name).recognized { keyName = name }
        }
        stageDisplayMode = .teleprompter
        say("Chart set from your playing — press Space to bring the band in", symbol: "sparkles", tone: .success, hold: 7.0)
    }

    var isInputLevelLive: Bool {
        if isMicTesting { return true }
        switch phase {
        case .jamming, .soloMonitor, .countingIn, .calibrating: return true
        case .idle, .starting: return false
        }
    }

    func toggleMicTest() {
        if isMicTesting || permissionIntent === micTestCancel { stopMicTest() } else { startMicTest() }
    }

    func previewMicTest() { isMicTesting = true }

    func startMicTest() {
        guard !terminating, phase == .idle, !isMicTesting else { return }
        cancelFlag.cancel()
        micTestGeneration &+= 1
        let generation = micTestGeneration
        let cancel = AtomicCancelFlag()
        micTestCancel = cancel
        guard micPermissionGranted(cancel, orRetry: { $0.startMicTest() }) else { return }
        isMicTesting = true
        errorBanner = nil
        let reqInputID = selectedInputDeviceID
        let channel = selectedInputChannel
        let measurement = self.measurement
        let signal = self.signal
        let work = engineWork
        engineWork.queue.async { [weak self] in
            if cancel.isCancelled() {
                return
            }
            let engine = work.launch(selectedChannel: channel)
            engine.suppressConsoleLogs = true
            do {
                _ = try engine.startMicOnlyMonitor(recordDir: nil, preferredInputDeviceID: reqInputID) { sr in
                    let gate = measurement?.monitorGate(for: engine) ?? 0.004
                    engine.ear = LiveMusicalEar(bpm: 120.0, style: .orchestra, sampleRate: sr, silenceThresh: gate, latencyOffsetSec: 0.0)
                    engine.onHudUpdate = { ef, _ in
                        guard !cancel.isCancelled() else { return }
                        let normMic = min(1.0, max(0.0, (ef.rmsDb + 54.0) / 44.0))
                        signal.ingestEar(level: normMic, onset: false, onsetStrength: 0.0, role: 0, pitchMidi: nil, pitchConf: 0.0)
                    }
                    engine.onRouteChanged = { [weak self] in
                        Task { @MainActor [weak self] in
                            guard let self, self.micTestGeneration == generation else { return }
                            self.deviceRefreshOwed = true
                            self.stopMicTest()
                        }
                    }
                }
                if cancel.isCancelled() {
                    engine.stop(reason: "cancelled_during_setup")
                    return
                }
                let inLabel = engine.inputDeviceLabel
                Task { @MainActor [weak self] in
                    guard let self, self.micTestGeneration == generation, self.isMicTesting, self.phase == .idle else {
                        return
                    }
                    self.micTestEngine = engine
                    self.resolvedInputName = inLabel
                }
            } catch {
                engine.stop(reason: "mic_test_failed")
                _ = work.take()
                Task { @MainActor [weak self] in
                    guard let self, self.micTestGeneration == generation else { return }
                    self.isMicTesting = false
                    self.errorBanner = error.localizedDescription
                }
            }
        }
    }

    func stopMicTest() {
        if permissionIntent === micTestCancel { permissionIntent = nil }
        micTestGeneration &+= 1
        micTestCancel.cancel()
        guard isMicTesting || micTestEngine != nil else { return }
        isMicTesting = false
        micTestEngine = nil
        pendingTeardowns += 1
        let work = engineWork
        engineWork.queue.async { [self] in
            work.take()?.stop(reason: "mic_test_stop")
            Task { @MainActor in self.pendingTeardowns -= 1 }
        }
        settleOwedDeviceRefresh()
    }

    func stopJamForTermination(completion: @escaping @MainActor @Sendable () -> Void) -> Bool {
        terminating = true
        permissionIntent?.cancel()
        permissionIntent = nil
        guard phase != .idle || activeEngine != nil || micTestEngine != nil || isMicTesting || pendingTeardowns > 0 else { return false }
        stopJam(reason: "app_quit")
        // `engineWork.queue` is serial: this runs after the teardown `stopJam` just queued.
        engineWork.queue.async {
            Task { @MainActor in completion() }
        }
        return true
    }

    func stopJam(reason: String = "user_quit") {
        stopMicTest()
        permissionIntent = nil
        cancelFlag.cancel()
        sessionGeneration &+= 1
        let stopGeneration = sessionGeneration
        stopVisualAudioClock()
        activeBrainForClock = nil
        let wasSolo = (phase == .soloMonitor)
        let hadSession = activeEngine != nil || phase != .idle
        activeEngine = nil
        isRecordingActiveToDisk = false
        let savedDir = activeSessionDir
        activeSessionDir = nil
        let soloLog = soloEventLog
        rousseauVis.reset(keepingChordTrail: reason == "solo_take_restart")
        phase = .idle
        signal.setIdle(bpm: bpm)
        playerRole = "READY"
        bandMode = "STANDBY"
        bandTier = 1
        bandReason = "Pick a progression and press Space to jam."
        currentBar = 1
        currentBeat = 0
        syncIdlePreviewChords()
        settleOwedDeviceRefresh()
        guard hadSession else { return }

        pendingTeardowns += 1
        let work = engineWork
        engineWork.queue.async { [self] in
            defer { Task { @MainActor in self.pendingTeardowns -= 1 } }
            guard let engine = work.take() else {
                if let dir = savedDir { discardEmptyTakeDirectory(dir) }
                return
            }
            // Runs inside `stop()`, once the WAV is closed and before CoreAudio teardown, which can stall on a vanishing device.
            func persist(_ result: RecordingResult) {
                let stats = engine.midiStatsSnapshot()
                if wasSolo {
                    let savedSoloEvents = soloLog.drain()
                    guard let dir = savedDir else { return }
                    if result.failedError == nil, result.droppedFrames == 0,
                       sessionEndedBeforeBarOne(framesWritten: result.framesWritten, barsCompleted: 0, eventsLogged: savedSoloEvents.count) {
                        discardEmptyTakeDirectory(dir)
                        return
                    }
                    var failedJSON: [String] = []
                    if !Self.writeJSON(savedSoloEvents, to: dir.appendingPathComponent("solo_events.json")) {
                        failedJSON.append("solo_events.json")
                    }
                    if let dropout = result.dropoutInfo, !Self.writeJSON(dropout, to: dir.appendingPathComponent("audio_dropout.json")) {
                        failedJSON.append("audio_dropout.json")
                    }
                    let noteCount = savedSoloEvents.filter { $0.kind == "noteOn" }.count
                    Task { @MainActor [weak self] in
                        self?.reportSave(result, dir: dir, generation: stopGeneration, failedJSON: failedJSON,
                                         success: "Saved Solo Glow take — \(noteCount) notes → \(dir.lastPathComponent)")
                    }
                    return
                }
                guard let ear = engine.ear, let brain = engine.brain else {
                    if let dir = savedDir {
                        if result.failedError != nil || result.droppedFrames > 0 {
                            Task { @MainActor in self.reportSave(result, dir: dir, generation: stopGeneration, failedJSON: [], success: "") }
                        } else { discardEmptyTakeDirectory(dir) }
                    }
                    return
                }
                _ = ear.finalizeRemaining()

                let bars = ear.barSummaries
                let onsets = ear.allOnsets
                if result.failedError == nil,
                   sessionEndedBeforeBarOne(framesWritten: result.framesWritten, barsCompleted: bars.count, eventsLogged: brain.allScheduledEvents.count) {
                    if let dir = savedDir { discardEmptyTakeDirectory(dir) }
                    return
                }
                var med: Double? = nil
                var p25: Double? = nil
                var p75: Double? = nil
                var feel = "Not enough hits to measure pocket"
                var histogram = [Int](repeating: 0, count: 24)
                if !onsets.isEmpty {
                    let sorted = onsets.map { $0.offsetMs }.sorted()
                    med = sorted[sorted.count / 2]
                    p25 = sorted[sorted.count / 4]
                    p75 = sorted[(sorted.count * 3) / 4]
                    if let m = med {
                        feel = m > 8 ? "Laid-back behind the beat" : (m < -8 ? "Pushing ahead of the beat" : "Dead-center in the pocket")
                    }
                    for off in sorted {
                        let bin = Int(floor((off + 60.0) / 5.0))
                        histogram[min(23, max(0, bin))] += 1
                    }
                }

                var sessionJSONSaved = true
                if let dir = savedDir {
                    struct GuiSessionDump: Codable {
                        let bpm: Double
                        let key: String
                        let style: String
                        let chart: String?
                        let latencyOffsetMs: Double
                        let midiStats: MidiVoiceStats?
                        let audioDropout: AudioDropoutInfo?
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
                        audioDropout: result.dropoutInfo,
                        decisions: brain.decisions,
                        barSummaries: bars,
                        events: brain.allScheduledEvents
                    )
                    sessionJSONSaved = JamStudioViewModel.writeJSON(dump, to: dir.appendingPathComponent("session_events.json"))
                }

                let summary = JamDebrief(
                    barsPlayed: bars.count,
                    pickedOnsets: onsets.count,
                    style: brain.style,
                    styleName: brain.style.rawValue.capitalized,
                    keyOrChart: brain.chordChart?.summaryString ?? brain.keyName,
                    bpm: brain.bpm,
                    durationSec: Double(bars.count) * brain.barSec,
                    medianOffsetMs: med,
                    iqrLowMs: p25,
                    iqrHighMs: p75,
                    pocketFeel: feel,
                    offsetHistogram: histogram,
                    compingBars: bars.filter { $0.dominantRole == "comping" }.count,
                    leadBars: bars.filter { $0.dominantRole == "lead" }.count,
                    spaceBars: bars.filter { $0.dominantRole == "silent" }.count,
                    answersCount: brain.decisions.filter { $0.mode == "riff_quote" || $0.mode == "lick_answer" }.count,
                    breakdownsCount: brain.decisions.filter { $0.mode == "breakdown" }.count,
                    sharedEnding: brain.endingCompleted,
                    sessionDir: sessionJSONSaved && result.savedAudio ? savedDir : nil
                )
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let current = self.isCurrentSession(stopGeneration)
                    if let dir = savedDir {
                        self.reportSave(result, dir: dir, generation: stopGeneration, failedJSON: sessionJSONSaved ? [] : ["session_events.json"],
                                        success: "Saved session → \(dir.lastPathComponent)")
                    }
                    if current && (summary.barsPlayed > 0 || summary.pickedOnsets > 0) {
                        self.debrief = summary
                    }
                }
            }
            var persisted = false
            let result = engine.stop(reason: reason) { result in
                persisted = true
                persist(result)
            }
            if !persisted { persist(result) }
        }
    }

    func reportDropFailure(reason: String?) {
        errorBanner = "Couldn't open the dropped file" + (reason.map { ": \($0)" } ?? ". Drop an audio file from Finder.")
    }

    private func reportSave(_ result: RecordingResult, dir: URL, generation: UInt64, failedJSON: [String], success: String) {
        guard let message = result.saveMessage(for: dir.lastPathComponent, currentGeneration: isCurrentSession(generation),
                                               failedJSON: failedJSON, success: success) else { return }
        if message.warning {
            errorBanner = [errorBanner, message.text].compactMap { $0 }.joined(separator: "\n")
        } else {
            say(message.text, symbol: "checkmark.circle.fill", tone: .success, hold: 6)
        }
    }

    func sendCue(_ cue: BandCue) {
        guard phase == .jamming, let engine = activeEngine else {
            return
        }
        let generation = sessionGeneration
        cuePulse[cue, default: 0] += 1
        if cue == .nod {
            signal.fire(.nod)
        }
        engine.sessionQueue.async { [weak self, weak engine] in
            guard let engine, !engine.isStopped else {
                return
            }
            let message: String
            let symbol: String
            let now = engine.currentJamTimeSecLocked()
            switch cue {
            case .nod:
                guard let reply = engine.brain?.requestNodAnswer(nowJamSec: now) else {
                    return
                }
                message = "Nod — \(reply)"
                symbol = "hand.wave.fill"
            case .breakdown:
                guard let reply = engine.brain?.requestBreakdown(nowJamSec: now) else {
                    return
                }
                message = reply.replacingOccurrences(of: " -> ", with: " — ")
                symbol = "arrow.down.to.line"
            case .ending:
                guard let reply = engine.brain?.requestEnding(nowJamSec: now) else {
                    return
                }
                message = "Finale — \(reply)"
                symbol = "flag.checkered"
            case .reset:
                engine.brain?.resetRiffMemory()
                message = "Riff & lick memory cleared"
                symbol = "arrow.counterclockwise"
            }
            Task { @MainActor [weak self] in
                guard let self, isCurrentSession(generation) else {
                    return
                }
                say(message, symbol: symbol, tone: .cue)
            }
        }
    }

    private func startVisualAudioClock(startHostSec: Double, audibleDelaySec: Double) {
        jamClockStartHostSec = startHostSec
        jamAudibleDelaySec = audibleDelaySec
        startVisualClock(hz: 60) { $0.tickVisualAudioClock() }
        tickVisualAudioClock()
    }

    private func startVisualClock(hz: Double, tick: @escaping @Sendable @MainActor (JamStudioViewModel) -> Void) {
        stopVisualAudioClock()
        let timer = Timer(timeInterval: 1 / hz, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                if let self {
                    tick(self)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        lifetime.visualClockTimer = timer
    }

    private func stopVisualAudioClock() {
        lifetime.visualClockTimer?.invalidate()
        lifetime.visualClockTimer = nil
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
        var newNxtChord = brain.nextBarChordLabel(barIdx: barIdx)
        if !usesBuiltInChanges, !chartBars.isEmpty, newBeat < 2,
           let second = chartBars[barIdx % chartBars.count].second {
            newNxtChord = second
        }

        if currentBar != newBar { currentBar = newBar }
        if currentBeat != newBeat { currentBeat = newBeat }
        if currentChord != newCurChord { currentChord = newCurChord }
        if nextChord != newNxtChord { nextChord = newNxtChord }

        rousseauVis.prune(now: now)
    }
}
