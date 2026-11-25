import Foundation
import SwiftUI
import AVFoundation
import CoreAudio
import AppKit
import os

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
    /// Histogram of pick timing vs. the grid: 24 bins of 5 ms spanning -60 ms (ahead) ... +60 ms (behind).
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
    /// Solo Glow: mic only, zero backing band — the guitar lights up the piano or the fretboard.
    case soloMonitor
}

/// The stage lens: one stage frame, three ways to look at the jam — the soundhole teleprompter, the
/// Rousseau piano, or the vibrating six-string fretboard.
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

    /// Reads a saved lens, including the name the piano lens was stored under before there were three.
    init?(stored: String) {
        if stored == "Piano Glow" { self = .rousseau; return }
        self.init(rawValue: stored)
    }
}

/// What the guitar lights up in Solo Glow — and the two note visualizers behind the Piano / Fretboard lenses.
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

/// One bar of the chart as the stage shows it (split bars carry two chords).
struct ChartBar: Identifiable, Equatable {
    let id: Int
    let first: String
    let second: String?

    var label: String { second.map { "\(first) \($0)" } ?? first }
}

/// The single line of narration under the stage: band reasoning, cue confirmations, band moments.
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

private final class AtomicCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set(_ v: Bool) { lock.lock(); value = v; lock.unlock() }
    func get() -> Bool { lock.lock(); let v = value; lock.unlock(); return v }
}

/// HAL can already have queued a call when removal completes: the proc looks its never-reused cookie up in
/// the registry (which holds the closure for the duration of that call), so a late call finds nothing.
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
        // A removal the HAL refused earlier gets another chance before anything new is registered.
        hardwareListeners.sweepOrphans(removeListener: removeHardwareListener)
        let cookie = hardwareListeners.register(onChange)
        hardwareCookie = cookie
        registeredSelectors = selectors.filter { selector in
            var addr = hardwareListenerAddress(selector)
            return AudioObjectAddPropertyListener(AudioObjectID(kAudioObjectSystemObject), &addr, hardwareChangeProc,
                                                  UnsafeMutableRawPointer(bitPattern: cookie)) == noErr
        }
    }

    /// The callback is retired whether or not the HAL lets every listener go. A listener it would not remove
    /// keeps a cookie that resolves to nothing and is retried (a bounded number of times) by later sweeps —
    /// it no longer pins the closure, the cookie and this box's bookkeeping for the life of the process.
    func removeHardwareListeners() {
        guard let cookie = hardwareCookie else { return }
        hardwareListeners.retire(cookie: cookie, keys: registeredSelectors, removeListener: removeHardwareListener)
        hardwareCookie = nil
        registeredSelectors = []
    }
}

/// The serial queue owns the hardware lease even before the main actor publishes an engine.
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

    /// The measured noise gate applies only to the microphone path — device AND channel — it was measured on.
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

    /// `timeline` moves the tracker's times onto the take's timeline — the one `mic_dry.wav` is written on —
    /// so a logged note lines up with the audio. Each time is mapped on its own: a note confirmed just after
    /// a capture gap but struck just before it keeps its onset in front of the silence.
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

// MARK: - MainActor ViewModel Driving LiveJamEngine Directly

@MainActor
final class JamStudioViewModel: ObservableObject {
    // Configuration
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
    /// Speaker-bleed guard: raises the pick gate and trims the band when the Mac's own speakers are the output.
    @Published var couchMode: Bool = false
    @Published var showDiagrams: Bool = true { didSet { persist() } }
    /// Capo position (0 = off … 7). Purely a reading aid: the band and the chart stay in concert pitch,
    /// only the grip diagrams move down to the shape the hand really plays behind the capo.
    @Published var capoFret: Int = 0 {
        didSet {
            let clamped = min(7, max(0, capoFret))
            if clamped != capoFret { capoFret = clamped; return }
            persist()
        }
    }
    @Published var stageDisplayMode: StageDisplayMode = .teleprompter { didSet { persist() } }
    /// Solo Glow's own lens. Switching it never touches the microphone or the take in progress.
    @Published var soloVisualizer: SoloVisualizerMode = .piano { didSet { persist() } }
    @Published var showShortcuts: Bool = false
    @Published var isEditingChartText: Bool = false

    /// 120 Hz note state (ribbons, key glow, LED horizon) fed by the hybrid JIT-MPE + SuperFlux tracker.
    /// The piano and the fretboard are two renderings of this one state.
    let rousseauVis = RousseauVisualizerState()

    // Mixer State (0.0 ... 1.5 gain scale)
    @Published var drumsVolume: Double = 1.0 { didSet { activeEngine?.setBusGainScale(track: "drums", scale: Float(drumsVolume)); persist() } }
    @Published var bassVolume: Double = 1.0  { didSet { activeEngine?.setBusGainScale(track: "bass", scale: Float(bassVolume)); persist() } }
    @Published var keysVolume: Double = 1.0  { didSet { activeEngine?.setBusGainScale(track: "keys", scale: Float(keysVolume)); persist() } }
    @Published var hornsVolume: Double = 1.0 { didSet { activeEngine?.setBusGainScale(track: "horns", scale: Float(hornsVolume)); persist() } }
    @Published var windsVolume: Double = 1.0 { didSet { activeEngine?.setBusGainScale(track: "winds", scale: Float(windsVolume)); persist() } }

    // Explicit mutes (the `M` buttons). What the engine hears is the *effective* mute: a strip is silent
    // when it is muted, or when another strip is soloed and it is not.
    @Published var drumsMuted: Bool = false { didSet { pushEffectiveMute(0) } }
    @Published var bassMuted: Bool = false  { didSet { pushEffectiveMute(1) } }
    @Published var keysMuted: Bool = false  { didSet { pushEffectiveMute(2) } }
    @Published var hornsMuted: Bool = false { didSet { pushEffectiveMute(3) } }
    @Published var windsMuted: Bool = false { didSet { pushEffectiveMute(4) } }
    /// Soloed strips (the `S` buttons). Solo never rewrites the mutes above, so un-soloing restores them.
    @Published private(set) var soloedPlayers: Set<Int> = []

    // Live Instrument Patch Labels (always synced to `style`; refined with what the engine really loaded)
    @Published var drumSourceLabel: String = JamStudioViewModel.expectedDrumKitLabel
    @Published var bassSourceLabel: String = "Upright Jazz Bass"
    @Published var keysSourceLabel: String = "String Ensemble"
    @Published var hornsSourceLabel: String = "French Horns Legato"
    @Published var windsSourceLabel: String = "Flute Solo Legato"

    // Hardware & Calibration
    @Published var outputDeviceName: String = "Default Output"
    @Published var isBluetooth: Bool = false {
        // An uncalibrated route always carries ITS OWN estimate (Bluetooth ≈ 145 ms, never the wired 15 ms).
        didSet { if oldValue != isBluetooth, !hasCalibrated { calibratedOffsetSec = routeDefaultOffsetSec } }
    }
    @Published var availableInputDevices: [AudioInputDeviceInfo] = []
    /// `nil` = Smart Auto (automatically uses Mac Built-In Mic or USB Interface when AirPods are active!)
    @Published private(set) var selectedInputChannel: Int?
    @Published private(set) var resolvedInputChannelCount = 0

    func selectInputChannel(_ channel: Int?) {
        guard phase == .idle, channel != selectedInputChannel else { return }
        let restart = isMicTesting
        if restart { stopMicTest() }
        selectedInputChannel = channel
        // Another channel is another microphone path: a calibration measured on the old one is not shown for it.
        showCalibration(for: currentCalibrationRoute(), fallback: routeDefaultOffsetSec)
        if restart { startMicTest() }
    }

    @Published var selectedInputDeviceID: AudioDeviceID? = nil
    @Published var resolvedInputName: String = "MacBook Microphone"
    @Published var avoidedBluetoothMicName: String? = nil
    /// Audio Route popover "Test mic": the input is open only to drive the level bar (no band, no take).
    @Published private(set) var isMicTesting: Bool = false
    private var micTestEngine: LiveJamEngine?
    @Published var calibratedNoiseThresh: Double = 0.008
    @Published var calibratedOffsetSec: Double = 0.015
    @Published var hasCalibrated: Bool = false {
        didSet { if oldValue, !hasCalibrated { calibratedOffsetSec = routeDefaultOffsetSec } }
    }
    /// The route a calibration was measured on: a measurement never follows you to a different output or mic.
    private var measurement: RouteCalibration?
    @Published var calibrationSummary: String = "Not calibrated (using route default)"

    // Live Stage Telemetry (discrete — only published when the value actually changes)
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

    /// Continuous realtime telemetry (mic envelope, beat clock, band note-ons) sampled by the render loop.
    let signal = StageSignal()

    // Internal engine ownership
    private var activeEngine: LiveJamEngine?
    private var activeBrainForClock: LiveBandBrain?
    private var activeSessionDir: URL?
    /// The current Solo Glow take's event log: appended on the engine's session queue, drained by `stopJam`
    /// after the engine has stopped. Every take gets its own instance.
    private var soloEventLog = TakeEventLog<SoloLoggedEvent>()
    private nonisolated let lifetime = LifetimeBox()
    private var visualClockTimer: Timer? {
        get { lifetime.visualClockTimer }
        set { lifetime.visualClockTimer = newValue }
    }
    private var jamClockStartHostSec: Double = 0.0
    private var jamAudibleDelaySec: Double = 0.012
    /// One flag per start: a stop only ever cancels the session that was live when it was pressed.
    private var cancelFlag = AtomicCancelFlag()
    /// Bumped by every start AND every stop. A completion that captured an older value belongs to a session
    /// that is over: it may not publish an engine, stop the jam or show a debrief.
    private var sessionGeneration: UInt64 = 0
    private var micTestGeneration: UInt64 = 0
    private var micTestCancel = AtomicCancelFlag()
    /// Bumped on every chart edit, so a slow chord detection never overwrites what was typed meanwhile.
    private var chartRevision: UInt64 = 0
    /// Audio is reaching `mic_dry.wav` right now: the session's recorder really has the file open. False if it
    /// could not be created, and false from the moment a write fails mid-take — never merely "recording is armed".
    @Published private(set) var isRecordingActiveToDisk: Bool = false
    private nonisolated let hudThrottle = HudThrottle()
    private var tapTimes: [Double] = []
    /// Every engine start and stop runs here, one at a time, in the order it was asked for.
    private let engineWork = EngineWork()
    private var workQueue: DispatchQueue { engineWork.queue }
    private var pendingTeardowns = 0
    private var terminating = false
    /// File decoding + chord detection: never in front of a session start or stop.
    private let analysisQueue = DispatchQueue(label: "livejam.gui.analysis", qos: .userInitiated)
    @Published private var permissionIntent: AtomicCancelFlag?
    private var hasPendingMicIntent: Bool { permissionIntent != nil }
    private var detectionCancel: AtomicCancelFlag?
    private var deviceRefreshScheduled = false
    private var deviceRefreshOwed = false
    private var captionCounter = 0
    private var captionExpiry: Task<Void, Never>? {
        get { lifetime.captionExpiry }
        set { lifetime.captionExpiry = newValue }
    }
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
        workQueue.async { recoverSessionRecordings(in: parent) }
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

    var isLiveOrBusy: Bool { phase != .idle || hasPendingMicIntent }

    /// Audio is being written to disk right now (the only state that earns a live red dot): the take's
    /// recorder is really open, not merely "recording was switched on".
    var isRecordingLive: Bool { isRecordingActiveToDisk && (phase == .jamming || phase == .soloMonitor) }

    /// What Solo Glow's footer may honestly say about the take.
    enum SoloRecordingStatus { case off, starting, saving, stopped }
    var soloRecordingStatus: SoloRecordingStatus {
        guard recordSession else { return .off }
        if isRecordingActiveToDisk { return .saving }
        // The engine is up and recording is armed, yet nothing is being written: the file could not be
        // created, or a write failed mid-take.
        return activeEngine != nil ? .stopped : .starting
    }

    // MARK: - Session identity (stale completions can never touch a newer session)

    /// Every start gets a fresh cancel flag and generation; whatever is still running for an older session
    /// sees both as stale.
    private func beginSession() -> (generation: UInt64, cancel: AtomicCancelFlag) {
        cancelFlag.set(true)
        let cancel = AtomicCancelFlag()
        cancelFlag = cancel
        sessionGeneration &+= 1
        return (sessionGeneration, cancel)
    }

    private func isCurrentSession(_ generation: UInt64) -> Bool { sessionGeneration == generation }

    /// Encodes and writes atomically. False — never a silent `try?` — when the file did not reach the disk.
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

    // MARK: - Microphone permission (never parks a queue behind the system prompt)

    /// The banner on screen is "microphone access is turned off" — the one error System Settings can fix.
    var errorBannerOffersMicSettings: Bool { errorBanner == micPermissionBlockedMessage(.denied) }

    func openMicrophoneSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") else { return }
        NSWorkspace.shared.open(url)
    }

    /// True when the microphone may be opened right now. Otherwise explains why — denied (fixable in
    /// Settings) and restricted (not fixable) read differently — or shows the system prompt and re-runs
    /// `retry` once access is granted. Nothing waits: the work queue never stalls behind the prompt.
    private func micPermissionGranted(_ intent: AtomicCancelFlag, orRetry retry: @escaping @MainActor @Sendable (JamStudioViewModel) -> Void) -> Bool {
        // Authorization can change before an earlier completion reaches the main actor.
        if let previous = permissionIntent {
            previous.set(true)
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
                    guard !intent.get(), !self.terminating else { return }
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

    // MARK: - Latency read-out (one number, one sentence, everywhere)

    /// Round-trip estimate for the current output before any calibration.
    var routeDefaultOffsetSec: Double { isBluetooth ? 0.145 : 0.015 }

    var latencyMs: Int {
        Int(((hasCalibrated ? calibratedOffsetSec : routeDefaultOffsetSec) * 1000.0).rounded())
    }

    /// Capsule read-out: `24 ms` once measured, `~145 ms` while it is still the route estimate.
    var latencyShortLabel: String { "\(hasCalibrated ? "" : "~")\(latencyMs) ms" }

    /// Popover read-out: `Calibrated · 24 ms` or `Estimated ~145 ms (Bluetooth)`.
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

    /// The note visualizer filling the stage frame right now (`nil` = the soundhole).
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

    /// Elapsed jam time. Runs on the audible clock while live, and stays honest when only the bar
    /// counter is known (design-time previews): bar 5 is never "0:00".
    func elapsedJamSeconds() -> Double {
        guard phase == .jamming else { return 0.0 }
        let f = signal.frame()
        let fromBars = (Double(max(0, currentBar - 1)) * 4.0 + Double(max(0, currentBeat))) * 60.0 / max(30.0, bpm)
        return max(f.clock == .live ? f.jamSeconds : 0.0, fromBars)
    }

    // MARK: - Chart (cached; rebuilt only when style / key / text change)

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
            // Keep showing the last good chart while the text is mid-edit.
            isChordTextValid = false
        }
        if phase == .idle { syncIdlePreviewChords() }
    }

    /// The changes the band plays when no chart is typed (one cycle, in the chosen key).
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

    /// True when the lane already shows the style's own changes — whether the text field is empty or the
    /// same chords happen to be typed out — so "↺ Built-in" would change nothing and stays hidden.
    var chartMatchesBuiltIn: Bool {
        if usesBuiltInChanges { return true }
        guard isChordTextValid else { return false }
        let builtIn = builtInChartBars()
        guard builtIn.count == chartBars.count else { return false }
        return zip(builtIn, chartBars).allSatisfy { $0.first == $1.first && $1.second == nil }
    }

    /// Current / next chord for a position in the chart, honouring split bars: beats 1–2 sound the first
    /// chord (next = the second), beats 3–4 sound the second (next = the following bar).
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

    /// The chord that is about to change is flagged one beat ahead: beat 4 of a bar, or beat 2 of a split bar.
    var isAnticipatingChange: Bool {
        guard phase == .jamming, nextChord != currentChord else { return false }
        if currentBeat == 3 { return true }
        let split = chartBars.indices.contains(activeBarIndexInChart) && chartBars[activeBarIndexInChart].second != nil
        return split && currentBeat == 1
    }

    // MARK: - Smart repeat lookahead (what the right flank and the glow header announce)

    /// The next *different* chord and how many whole bars the current one still rings before it.
    /// A 12-bar blues at bar 1 reads `(3, "A7")`: never "NEXT → E7" under an E7.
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

    /// Whole bars after this one that still hold the current chord (0 = it changes on the very next bar).
    var barsUntilChordChange: Int { chordLookahead.barsHeld }

    /// One read-out for every "what comes next" label on stage.
    struct ChordLookahead: Equatable {
        /// `NEXT`, `NEXT · 2 BEATS` (inside a split bar), `A7 AT BAR 5` (the arrival of a held chord's
        /// successor) or `HOLD · WHOLE LOOP`. An arrow follows whenever `chord` is set.
        let title: String
        /// The quiet companion of an arrival cue: `HOLD · 3 BARS`.
        var detail: String? = nil
        /// The chord (and grip) to prepare; `nil` when the loop never leaves the current chord.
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
            // The live clock's own next chord wins while the band plays (it knows the ending).
            let upcoming = phase == .jamming ? nextChord : chord
            // A split bar changes chord after two beats, not at the bar line: say so.
            if phase == .jamming, chartBars.indices.contains(idx), chartBars[idx].second != nil {
                let left = currentBeat >= 2 ? 4 - currentBeat : 2 - currentBeat
                return ChordLookahead(title: "NEXT · \(left) \(left == 1 ? "BEAT" : "BEATS")", chord: upcoming, isHold: false)
            }
            return ChordLookahead(title: "NEXT", chord: upcoming, isHold: false)
        }
        // A repeated chord: name the arrival ("A7 AT BAR 5") instead of leaving the player to count.
        let arrival = (idx + held + 1) % n + 1
        return ChordLookahead(title: "\(ChordParts(chord).plain) AT BAR \(arrival)",
                              detail: "HOLD · \(held) \(held == 1 ? "BAR" : "BARS")",
                              chord: chord, isHold: true)
    }

    /// `BAR 1 OF 4`: where the loop is, counted inside the chart (the loop number lives in the narration strip).
    var barPositionCaption: String {
        "BAR \(activeBarIndexInChart + 1) OF \(max(1, chartBars.count))"
    }

    /// 1-based pass through the chart (`Loop 2`).
    var loopNumber: Int { (max(1, currentBar) - 1) / max(1, chartBars.count) + 1 }

    // MARK: - Capo (grips only — the band never transposes)

    /// The shape the hand plays behind the capo for a concert-pitch chord: `D` with a capo on 2 → `C`.
    func displayChordForGrip(_ label: String) -> String {
        guard capoFret > 0, ChordSymbol.parse(label) != nil else { return label }
        func moved(_ note: Substring) -> String? {
            guard let (pc, used) = ChordSymbol.parseNotePC(String(note)) else { return nil }
            return ChordSymbol.noteNames[((pc - capoFret) % 12 + 12) % 12] + note.dropFirst(used)
        }
        // Only a real slash bass moves on its own: the "/9" of C6/9 belongs to the chord.
        let parts = ChordSymbol.splitSlashBass(label)
        guard let main = moved(Substring(parts.main)) else { return label }
        if let bass = parts.bass.flatMap({ moved(Substring($0)) }) { return main + "/" + bass }
        return main
    }

    /// `CAPO 2` while a capo is on, otherwise nothing to show.
    var capoBadge: String? { capoFret > 0 ? "CAPO \(capoFret)" : nil }

    /// `C shape` — the played shape as a noun, for sentences (the key hint, the glow header's voicing line).
    func capoShapeCaption(for label: String) -> String? {
        guard capoFret > 0, ChordSymbol.parse(label) != nil else { return nil }
        return "\(ChordParts(displayChordForGrip(label)).plain) shape"
    }

    /// The instruction under a capo'd grip: `Play C shape` for an open shape, and for a shape that sits
    /// up the neck the physical fret it starts on — `Play Gm barre · fr 5` (the number the diagram shows).
    func capoPlayCaption(for label: String) -> String? {
        guard capoFret > 0, ChordSymbol.parse(label) != nil else { return nil }
        let played = displayChordForGrip(label)
        let name = ChordParts(played).plain
        guard let shape = GuitarShapes.shape(for: played), shape.baseFret > 1 else { return "Play \(name) shape" }
        return "Play \(name) \(shape.barre != nil ? "barre" : "shape") · fr \(shape.baseFret + capoFret)"
    }

    /// `3 above capo` — the same position counted from the capo, a quiet second line under
    /// `capoPlayCaption`. `nil` for open-position shapes (they start right at the capo) and with no capo.
    func capoFretCaption(for label: String) -> String? {
        guard capoFret > 0, let shape = GuitarShapes.shape(for: displayChordForGrip(label)) else { return nil }
        let base = shape.baseFret
        guard base > 1 else { return nil }
        return "\(base) above capo"
    }

    /// Design-time / test helper: place the stage at a bar and beat with the chords the chart dictates,
    /// so the hero chord, NEXT and the lit half of a split bar can never disagree.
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

    // MARK: - Interactive chart editing (bar cells)

    private func writeChart(_ labels: [String]) {
        var text = labels.joined(separator: " | ")
        // A lone split bar needs a bar line, otherwise "F G" would read as two one-chord bars.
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

    /// Pitch class of the chart's home chord (its first bar), if it parses.
    var homeChordRootPC: Int? {
        chartBars.first.flatMap { ChordSymbol.parse($0.first)?.rootPC }
    }

    /// Note names for a chart whose home chord sits on `rootPC`: sharp keys spell with sharps, flat keys
    /// with flats (so E major gets B/D♯ and G♯m7♭5, never B/E♭ and A♭m7♭5).
    private func spelling(forHomeRootPC rootPC: Int) -> [String] {
        let sharps = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
        let flats = ["C", "Db", "D", "Eb", "E", "F", "Gb", "G", "Ab", "A", "Bb", "B"]
        let home = chartBars.first.flatMap { ChordSymbol.parse($0.first) }
        let minorQualities: [ChordQuality] = [.minor, .minor7, .dim, .halfDim]
        let minorish = home.map { minorQualities.contains($0.quality) } ?? false
        let keyPC = ((minorish ? rootPC + 3 : rootPC) % 12 + 12) % 12      // relative major
        return [0, 7, 2, 9, 4, 11, 6].contains(keyPC) ? sharps : flats
    }

    /// How the home-chord picker names a root (the same spelling the transposed chart will use).
    func homeRootName(_ rootPC: Int) -> String {
        spelling(forHomeRootPC: rootPC)[((rootPC % 12) + 12) % 12]
    }

    /// Moves the whole typed chart so its home chord lands on `rootPC` (qualities and slash basses follow).
    func transposeChart(toHomeRootPC rootPC: Int) {
        guard phase == .idle, !usesBuiltInChanges, let home = homeChordRootPC else { return }
        let shift = ((rootPC - home) % 12 + 12) % 12
        guard shift != 0 else { return }
        let names = spelling(forHomeRootPC: rootPC)
        func moved(_ note: Substring) -> String? {
            guard let (pc, used) = ChordSymbol.parseNotePC(String(note)) else { return nil }
            return names[(pc + shift) % 12] + note.dropFirst(used)
        }
        func movedChord(_ token: String) -> String {
            guard token != "%", ChordSymbol.parse(token) != nil else { return token }
            let parts = ChordSymbol.splitSlashBass(token)
            guard let main = moved(Substring(parts.main)) else { return token }
            if let bass = parts.bass.flatMap({ moved(Substring($0)) }) { return main + "/" + bass }
            return main
        }
        var out = ""
        var token = ""
        for ch in chordsText {
            if ch == "|" || ch == "," || ch.isWhitespace {
                out += movedChord(token) + String(ch)
                token = ""
            } else {
                token.append(ch)
            }
        }
        out += movedChord(token)
        guard ChordChart.parse(out) != nil else { return }
        chordsText = out
    }

    // MARK: - Devices

    @discardableResult
    func refreshOutputDevice() -> AudioDeviceInfo {
        let info = inspectDefaultOutputDevice()
        outputDeviceName = info.outputName
        isBluetooth = info.isBluetooth
        // Auto-enable Couch Mode (speaker bleed guard) when the route becomes the built-in MacBook Speakers.
        // Only on a route change, so a manual toggle is never clobbered by a refresh.
        if lastAutoCouchOutput != info.outputName {
            lastAutoCouchOutput = info.outputName
            couchMode = info.outputName.localizedCaseInsensitiveContains("Speakers")
        }
        availableInputDevices = listAudioInputDevices()
        // The chosen microphone was unplugged: fall back to Smart Auto instead of pointing at a dead device ID.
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
        // Test Mic is listening on the OLD microphone. Close it and reopen it on the new one, so the level
        // bar never shows a device other than the one that is ticked.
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

    /// The (output, microphone) pair the next session will run on, by CoreAudio UID.
    private func currentCalibrationRoute() -> CalibrationRoute? {
        let input = resolvePreferredInputDevice(devices: availableInputDevices, requestedID: selectedInputDeviceID).0
        return CalibrationRoute(
            outputUID: audioDeviceUID(getDefaultOutputDeviceID()),
            inputUID: input.flatMap { audioDeviceUID($0.id) },
            inputChannel: selectedInputChannel
        )
    }

    /// A calibration belongs to the route it was measured on (speakers ≠ AirPods by ~130 ms, and a USB
    /// interface's input path is not the built-in mic's).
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

    /// Idle-time hardware awareness: the default output / input changed, or a device was plugged or pulled.
    /// (A live session is covered by its engine's own route-change stop.)
    private func installHardwareListeners() {
        let selectors = [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDevices]
        lifetime.addHardwareListeners(for: selectors) { [weak self] in
            Task { @MainActor [weak self] in self?.hardwareDidChange() }
        }
    }

    /// One unplug arrives as a burst of notifications: coalesce them, then refresh the route read-out if the
    /// microphone is not in use. While it is, the refresh is owed until the session ends.
    private func hardwareDidChange() {
        guard !deviceRefreshScheduled else { return }
        deviceRefreshScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let self = self else { return }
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

    /// "MacBook Pro Microphone" → "MacBook Mic", "Dana’s AirPods Pro" → "AirPods Pro".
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

    // MARK: - Style, presets, tempo

    /// The drum kit the engine will load on this Mac: an external studio kit when one is installed, otherwise
    /// the built-in acoustic kit. Shown until an engine reports what it actually loaded.
    static let expectedDrumKitLabel: String =
        LiveJamEngine.resolveStudioKitURL().map(DrumSourceLabel.externalKit) ?? DrumSourceLabel.builtInAcoustic

    /// Drums, bass, keys, horns, winds — the patch each player uses in this style.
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

    /// What the engine actually loaded: the style's patch name, unless it had to fall back to Apple GM sounds.
    /// The drum bus always shows the engine's own label (external studio kit, built-in kit or Apple GM).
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

    /// Mixer buses that play in this style, left to right (Orchestra 5 · Funk/Blues 4 · Neo-Soul 3).
    /// Players that sit a style out are simply not on stage: no strip, no hotkey.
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

    /// The explicit `M` state of a strip.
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

    /// Soloed strips that are actually on stage in this style.
    private var liveSolos: Set<Int> { soloedPlayers.intersection(activePlayerIndices) }

    func isSoloed(player index: Int) -> Bool { liveSolos.contains(index) }

    /// What the audience hears: muted, or left out of somebody else's solo.
    func isSilenced(player index: Int) -> Bool {
        if isMuted(player: index) { return true }
        let solos = liveSolos
        return !solos.isEmpty && !solos.contains(index)
    }

    /// `S`: solo a strip (several can be soloed together). The other strips fall silent through the
    /// engine's ordinary mute path and come back exactly as they were when the solo is released.
    func toggleSolo(player index: Int) {
        guard activePlayerIndices.contains(index) else { return }
        if soloedPlayers.contains(index) { soloedPlayers.remove(index) } else { soloedPlayers.insert(index) }
        for i in 0..<5 { pushEffectiveMute(i) }
    }

    private func pushEffectiveMute(_ index: Int) {
        guard let engine = activeEngine else { return }
        let silent = isSilenced(player: index)
        switch index {
        case 0: engine.setDrumsMuted(silent)
        case 1: engine.setBassMuted(silent)
        case 2: engine.setKeysMuted(silent)
        case 3: engine.setHornsMuted(silent)
        case 4: engine.setWindsMuted(silent)
        default: break
        }
    }

    // MARK: - Stem-aware narration (never credit a player you cannot hear)

    /// "The rhythm section" / "The drums" / "The rest of the band" — whoever is still sounding.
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

    /// The narration while the band is in a breakdown. The latched Breakdown pad already names the mode,
    /// so this line says what it means for the player instead of repeating the word.
    static let breakdownNarration = "Rhythm section laid out — take the space"

    /// Rewrites a band line so it only credits stems that are audible: with the horns muted,
    /// "Slam! The whole band is back in" becomes "Slam! The rhythm section is back in".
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

    /// `P`: Stage → Piano → Fretboard while there is a band; Piano ⇄ Fretboard in Solo Glow.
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

    /// Rec is a choice for the next take. During Solo Glow, flipping it starts a fresh take right away
    /// (the take in progress is saved first), so the toggle always tells the truth.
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

    /// Speaker-Bleed Guard (Couch Mode) is applied when a jam starts, so it can be changed any time the
    /// band is not playing.
    var canChangeCouchMode: Bool { phase == .idle || phase == .soloMonitor }

    func toggleCouchMode() {
        guard phase == .idle || phase == .soloMonitor else { return }
        couchMode.toggle()
    }

    // MARK: - Captions & feed

    func say(_ text: String, symbol: String = "sparkle", tone: StageCaption.Tone = .info, hold: Double = 4.5) {
        captionCounter += 1
        let id = captionCounter
        caption = StageCaption(id: id, text: text, symbol: symbol, tone: tone)
        cueFeed.insert(text, at: 0)
        if cueFeed.count > 6 { cueFeed.removeLast() }
        captionExpiry?.cancel()
        captionExpiry = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(hold * 1_000_000_000))
            guard !Task.isCancelled, let self = self, self.caption?.id == id else { return }
            self.caption = nil
        }
    }

    // MARK: - Preferences (the studio reopens the way you left it)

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

    // MARK: - On-Device Local Audio File -> Auto Chord Detection

    private func cancelChordDetection() {
        detectionCancel?.set(true)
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
            // Bounded, validated decode (any channel count, capped length) shared with the CLI.
            let outcome = Result { () -> (chart: ChordChart, cycleLen: Int)? in
                let audio = try loadMonoAudioBounded(url: url, maxDurationSec: AudioImportLimits.chordDetectMaxSec, cancelCheck: cancel.get)
                return ChordChart.detect(fromMono: audio.samples, sampleRate: audio.sampleRate, bpm: targetBpm, cancelCheck: cancel.get)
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

    // MARK: - Visual 4-Click Calibration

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
        workQueue.async { [weak self] in
            if cancel.get() { return }
            let engine = work.launch(selectedChannel: channel)
            engine.suppressConsoleLogs = true
            engine.onCalibrationStep = { [weak self] stage, beat, total in
                guard !cancel.get() else { return }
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
                    guard let self = self, self.isCurrentSession(generation), case .calibrating = self.phase else { return }
                    self.phase = .calibrating(step: step, beat: beat, total: total)
                }
            }
            do {
                _ = try engine.setupAudio(recordDir: nil, style: curStyle, attachMicTap: true, preferredInputDeviceID: reqInputID) { _ in
                    engine.onRouteChanged = { [weak self] in
                        cancel.set(true)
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
                if cancel.get() { engine.stop(reason: "cancelled_during_setup"); return }
                let measuredRoute = CalibrationRoute(engine: engine)
                Task { @MainActor [weak self] in
                    guard let self = self, self.isCurrentSession(generation) else { return }
                    self.activeEngine = engine
                }
                let (nt, off, matched) = engine.runInteractiveCalibration(bpm: curBpm, routeFallbackOffsetSec: fallbackOffset) {
                    cancel.get()
                }
                engine.stop(reason: "calibration_complete")
                _ = work.take()
                guard !cancel.get() else { return }
                Task { @MainActor [weak self] in
                    guard let self = self else { return }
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
                    // The route may have changed while the clicks were playing.
                    self.deviceRefreshOwed = true
                    self.settleOwedDeviceRefresh()
                }
            } catch {
                engine.stop(reason: "calibration_error")
                _ = work.take()
                Task { @MainActor [weak self] in
                    guard let self = self, self.isCurrentSession(generation) else { return }
                    self.activeEngine = nil
                    self.phase = .idle
                    self.signal.setIdle(bpm: self.bpm)
                    self.errorBanner = error.localizedDescription
                }
            }
        }
    }

    // MARK: - Start / Stop Live Jam

    /// A folder name no other take can have, even two takes started within the same second.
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
        // Read the output route NOW, not from the last idle refresh: AirPods that connected a moment ago are
        // ~130 ms later than the speakers the cached read-out (and Couch Mode) were worked out for.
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
        // Couch Mode: speakers bleed into the mic, so the pick gate rides above the band's own sound.
        let measurement = self.measurement
        let fallbackOffset = outputNow.defaultOffsetSec
        let shouldRecord = recordSession
        let reqInputID = selectedInputDeviceID
        let channel = selectedInputChannel

        let mixerSnapshot = (
            dVol: Float(drumsVolume), bVol: Float(bassVolume), kVol: Float(keysVolume), hVol: Float(hornsVolume), wVol: Float(windsVolume),
            dMute: isSilenced(player: 0), bMute: isSilenced(player: 1), kMute: isSilenced(player: 2),
            hMute: isSilenced(player: 3), wMute: isSilenced(player: 4)
        )

        let sessionDir: URL? = shouldRecord ? makeSessionDir(prefix: "jam") : nil
        activeSessionDir = sessionDir

        let throttle = hudThrottle
        let signal = self.signal
        let work = engineWork
        workQueue.async { [weak self] in
            if cancel.get() {
                // Stopped before the engine was even built: there is no take, so there is no take folder.
                if let dir = sessionDir { discardEmptyTakeDirectory(dir) }
                return
            }
            let engine = work.launch(selectedChannel: channel)
            engine.suppressConsoleLogs = true
            engine.couchMode = useCouchMode
            do {
                // Every module and callback is wired BEFORE the microphone starts, under the engine's own
                // queues: nothing is assigned to a running engine from this thread.
                _ = try engine.setupAudio(recordDir: sessionDir, style: curStyle, attachMicTap: true, preferredInputDeviceID: reqInputID) { sr in
                    let (rootMidi, resolvedKey, _) = parseKeyName(curKey)
                    let brain = LiveBandBrain(bpm: curBpm, style: curStyle, rootMidi: rootMidi, keyName: resolvedKey, chordChart: customChart)
                    let calibration = measurement.flatMap { $0.route == CalibrationRoute(engine: engine) ? $0 : nil }
                    let gate = calibration?.gate ?? 0.008
                    let noiseGate = useCouchMode ? max(gate, 0.042) : gate
                    engine.ear = LiveMusicalEar(bpm: curBpm, style: curStyle, sampleRate: sr, silenceThresh: noiseGate, latencyOffsetSec: calibration.flatMap { $0.hits >= 2 ? $0.offset : nil } ?? fallbackOffset)
                    engine.brain = brain
                    // Hybrid JIT-MPE + SuperFlux polyphonic guitar tracker (drives the Piano / Fretboard lenses + pick ripples)
                    engine.polyTracker = PolyphonicGuitarTracker(sampleRate: sr, noiseFloorRMS: noiseGate)

                    engine.onInputLevel = { level in
                        signal.ingestEar(level: level, onset: false, onsetStrength: 0, role: 0, pitchMidi: nil, pitchConf: 0)
                    }
                    engine.onCountInBeat = { [weak self] beat, total in
                        guard !cancel.get() else { return }
                        signal.step(index: beat - 1, beatSec: 60.0 / curBpm)
                        Task { @MainActor [weak self] in
                            guard let self = self, self.isCurrentSession(generation), self.phase != .idle else { return }
                            self.phase = .countingIn(beat: beat, total: total)
                            self.currentBeat = beat - 1
                        }
                    }

                    // 60 FPS visual clock locked to the audible CoreAudio output (Mach host time + output delay).
                    engine.onJamClockStarted = { [weak self, weak brain] startHost, outDelay in
                        guard !cancel.get() else { return }
                        let delay = min(0.35, max(0.0, outDelay))
                        signal.goLive(jamStartUptime: startHost, beatSec: 60.0 / curBpm, visualLatencySec: delay)
                        Task { @MainActor [weak self] in
                            guard let self = self, self.isCurrentSession(generation) else { return }
                            self.activeBrainForClock = brain
                            self.startVisualAudioClock(startHostSec: startHost, audibleDelaySec: delay)
                        }
                    }

                    // Guitar tracker -> immediate pick ripples (lock-only) + Rousseau ribbons (main actor).
                    engine.onGuitarVisualEvents = { [weak self] events, jamStartHost in
                        guard !cancel.get() else { return }
                        for ev in events {
                            if case .onsetPulse(let strength) = ev.kind { signal.pluck(strength: strength) }
                        }
                        Task { @MainActor [weak self] in
                            guard let self = self, self.isCurrentSession(generation), self.phase == .jamming else { return }
                            self.rousseauVis.ingest(events: events, jamStartHostSec: jamStartHost)
                        }
                    }

                    // Band note-ons -> player activity lamps (lock-only, never touches the main thread).
                    // The MIDI pump commits each note ~45 ms before it sounds.
                    engine.onTrackActivity = { track in
                        guard !cancel.get() else { return }
                        signal.noteOn(track: track, velocity: 104, soundUptime: ProcessInfo.processInfo.systemUptime + 0.045)
                    }

                    engine.onRouteChanged = { [weak self] in
                        Task { @MainActor [weak self] in
                            guard let self = self, self.isCurrentSession(generation) else { return }
                            self.stopJam(reason: "route_changed")
                            self.refreshOutputDevice()
                            self.say("Audio route changed — stopped cleanly", symbol: "headphones", tone: .info, hold: 6.0)
                        }
                    }

                    engine.onEndingComplete = { [weak self] in
                        Task { @MainActor [weak self] in
                            guard let self = self, self.isCurrentSession(generation) else { return }
                            self.stopJam(reason: "shared_ending_complete")
                        }
                    }

                    // A recording problem never stops the music: say so, and take the red dot down if the take is lost.
                    engine.onWarning = { [weak self, weak engine] message in
                        let stillRecording = engine?.isRecordingActive ?? false
                        Task { @MainActor [weak self] in
                            guard let self = self, self.isCurrentSession(generation) else { return }
                            if !stillRecording { self.isRecordingActiveToDisk = false }
                            self.say(message, symbol: "exclamationmark.triangle.fill", tone: .info, hold: 8.0)
                        }
                    }

                    // Mic tap updates ONLY the mic meter, player role & band arrangement decisions (NEVER the chord/beat clock!)
                    engine.onHudUpdate = { [weak self] ef, dec in
                        guard !cancel.get() else { return }
                        // Continuous data goes straight to the render-side signal...
                        let normMic = min(1.0, max(0.0, (ef.rmsDb + 54.0) / 44.0))
                        let roleCode = ef.role == "lead" ? 2 : (ef.role == "comping" ? 1 : 0)
                        signal.ingestEar(level: normMic, onset: false, onsetStrength: 0.0, role: roleCode, pitchMidi: ef.f0Midi, pitchConf: ef.f0Conf)

                        // ...discrete state hops to the main actor at a calm rate.
                        guard throttle.shouldEmit(minInterval: 0.05) else { return }
                        let role = ef.role.uppercased()
                        let modeStr = (dec?.mode ?? "groove").uppercased()
                        let tier = dec?.tier ?? 1
                        let reason = dec?.reason ?? ""
                        Task { @MainActor [weak self] in
                            guard let self = self, self.isCurrentSession(generation) else { return }
                            self.applyHud(role: role, mode: modeStr, tier: tier, reason: reason)
                        }
                    }
                }

                if cancel.get() { engine.stop(reason: "cancelled_during_setup"); return }

                // Mixer levels & mutes as they were when Start was pressed (re-applied on publish, below).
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

                let engineLabels = [engine.drumSourceLabel, engine.bassSourceLabel, engine.keysSourceLabel, engine.hornsSourceLabel, engine.windsSourceLabel]
                let inputLabel = engine.inputDeviceLabel
                let avoidedBT = engine.avoidedBluetoothMicName

                Task { @MainActor [weak self] in
                    guard let self = self, self.isCurrentSession(generation) else { return }
                    self.activeEngine = engine
                    // A fader or mute moved while the engine was loading had no engine to reach: apply it now.
                    self.pushMixerState(to: engine)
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

                engine.startLiveJam { cancel.get() }

                if cancel.get() {
                    engine.stop(reason: "cancelled_during_countin")
                    Task { @MainActor [weak self] in
                        guard let self = self else { return }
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
                // Setup never reached bar 1: do not leave an empty take folder behind.
                if let dir = sessionDir { discardEmptyTakeDirectory(dir) }
                Task { @MainActor [weak self] in
                    guard let self = self, self.isCurrentSession(generation) else { return }
                    self.activeEngine = nil
                    if self.activeSessionDir == sessionDir { self.activeSessionDir = nil }
                    self.phase = .idle
                    self.signal.setIdle(bpm: self.bpm)
                    self.errorBanner = error.localizedDescription
                }
            }
        }
    }

    /// Faders and mutes as they stand right now, onto a freshly published engine.
    private func pushMixerState(to engine: LiveJamEngine) {
        let volumes = [drumsVolume, bassVolume, keysVolume, hornsVolume, windsVolume]
        for (index, track) in ["drums", "bass", "keys", "horns", "winds"].enumerated() {
            engine.setBusGainScale(track: track, scale: Float(volumes[index]))
            pushEffectiveMute(index)
        }
    }

    /// Discrete HUD state from the ear / brain. Publishes only real changes so SwiftUI stays quiet.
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

    // MARK: - Solo Glow: Acoustic Guitar -> Piano / Fretboard (Mic Only, Zero Backing Band!)

    /// Solo Glow opens in the visualizer you are already looking at (the Piano or Fretboard lens); from the
    /// Stage lens it reopens in the one you last used. `keepingVisualizer` is for a take restart mid-solo.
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
        workQueue.async { [weak self] in
            if cancel.get() {
                if let dir = soloDir { discardEmptyTakeDirectory(dir) }
                return
            }
            let engine = work.launch(selectedChannel: channel)
            engine.suppressConsoleLogs = true
            do {
                // Wire ear, polyTracker, and visual callbacks atomically on sessionQueue BEFORE enabling analysis!
                _ = try engine.startMicOnlyMonitor(recordDir: soloDir, preferredInputDeviceID: reqInputID) { sr in
                    let soloGate = measurement?.monitorGate(for: engine) ?? 0.004
                    engine.ear = LiveMusicalEar(bpm: 120.0, style: .orchestra, sampleRate: sr, silenceThresh: soloGate, latencyOffsetSec: 0.0)
                    engine.polyTracker = PolyphonicGuitarTracker(sampleRate: sr, noiseFloorRMS: soloGate)
                    engine.onHudUpdate = { [weak self] ef, _ in
                        guard !cancel.get() else { return }
                        let normMic = min(1.0, max(0.0, (ef.rmsDb + 54.0) / 44.0))
                        signal.ingestEar(level: normMic, onset: false, onsetStrength: 0.0, role: 0, pitchMidi: nil, pitchConf: 0.0)
                        guard throttle.shouldEmit(minInterval: 0.1) else { return }
                        let role = ef.role.uppercased()
                        Task { @MainActor [weak self] in
                            guard let self = self, self.isCurrentSession(generation), self.phase == .soloMonitor else { return }
                            if self.playerRole != role { self.playerRole = role }
                        }
                    }
                    engine.onGuitarVisualEvents = { [weak self, weak engine] events, streamStartHost in
                        // Logged right here, on the engine's session queue — not after a hop to the main
                        // actor, where Stop used to snapshot the list before the last notes had arrived. The
                        // engine keeps analysing (and recording) until `stop()`, so the log does too.
                        if shouldRecord, let timeline = engine?.takeTimelineMap() {
                            // The WAV is padded with silence over a capture gap; the tracker's clock is not.
                            // The map already holds any gap in front of the buffer these events came from.
                            soloLog.append(contentsOf: events.map { SoloLoggedEvent($0, timeline: timeline) })
                        }
                        guard !cancel.get() else { return }
                        for ev in events {
                            if case .onsetPulse(let strength) = ev.kind { signal.pluck(strength: strength) }
                        }
                        Task { @MainActor [weak self] in
                            guard let self = self, self.isCurrentSession(generation), self.phase == .soloMonitor else { return }
                            self.rousseauVis.ingest(events: events, jamStartHostSec: streamStartHost)
                        }
                    }
                    engine.onRouteChanged = { [weak self] in
                        Task { @MainActor [weak self] in
                            guard let self = self, self.isCurrentSession(generation), self.phase == .soloMonitor else { return }
                            self.stopJam(reason: "route_changed")
                            self.refreshOutputDevice()
                            self.say("Audio route changed — Solo Glow stopped cleanly", symbol: "headphones", tone: .info, hold: 6.0)
                        }
                    }
                    engine.onWarning = { [weak self, weak engine] message in
                        let stillRecording = engine?.isRecordingActive ?? false
                        Task { @MainActor [weak self] in
                            guard let self = self, self.isCurrentSession(generation) else { return }
                            if !stillRecording { self.isRecordingActiveToDisk = false }
                            // Solo Glow has no stage caption: the dismissible banner is visible through every lens.
                            self.errorBanner = [self.errorBanner, message].compactMap { $0 }.joined(separator: "\n")
                        }
                    }
                }
                if cancel.get() { engine.stop(reason: "cancelled_during_setup"); return }
                let inLabel = engine.inputDeviceLabel
                let avoidedBT = engine.avoidedBluetoothMicName
                Task { @MainActor [weak self] in
                    guard let self, self.isCurrentSession(generation), self.phase == .soloMonitor else { return }
                    self.activeEngine = engine
                    self.isRecordingActiveToDisk = engine.isRecordingActive
                    self.resolvedInputName = inLabel
                    self.avoidedBluetoothMicName = avoidedBT
                    self.startSoloDecayTimer()
                }
            } catch {
                engine.stop(reason: "solo_monitor_failed")
                _ = work.take()
                if let dir = soloDir { discardEmptyTakeDirectory(dir) }
                Task { @MainActor [weak self] in
                    guard let self = self, self.isCurrentSession(generation) else { return }
                    self.activeEngine = nil
                    if self.activeSessionDir == soloDir { self.activeSessionDir = nil }
                    self.phase = .idle
                    self.signal.setIdle(bpm: self.bpm)
                    self.errorBanner = error.localizedDescription
                }
            }
        }
    }

    private func startSoloDecayTimer() {
        stopVisualAudioClock()
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.rousseauVis.prune(now: ProcessInfo.processInfo.systemUptime)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        visualClockTimer = timer
    }

    /// Solo Glow → band in one click: the chords the tracker just heard become the chart, Solo Glow
    /// closes (the take is saved as usual) and the Stage waits on bar 1 for Space.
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

    // MARK: - Audio Route popover: input level test (mic only, nothing recorded, no band)

    /// The Input Level bar is live whenever a microphone is open: a jam, Solo Glow, calibration or this test.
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

    /// Design-time / test helper: show the popover as it looks while Test Mic is listening. No engine starts.
    func previewMicTest() { isMicTesting = true }

    func startMicTest() {
        guard !terminating, phase == .idle, !isMicTesting else { return }
        cancelFlag.set(true)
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
        workQueue.async { [weak self] in
            if cancel.get() { return }
            let engine = work.launch(selectedChannel: channel)
            engine.suppressConsoleLogs = true
            do {
                _ = try engine.startMicOnlyMonitor(recordDir: nil, preferredInputDeviceID: reqInputID) { sr in
                    let gate = measurement?.monitorGate(for: engine) ?? 0.004
                    engine.ear = LiveMusicalEar(bpm: 120.0, style: .orchestra, sampleRate: sr, silenceThresh: gate, latencyOffsetSec: 0.0)
                    engine.onHudUpdate = { ef, _ in
                        guard !cancel.get() else { return }
                        let normMic = min(1.0, max(0.0, (ef.rmsDb + 54.0) / 44.0))
                        signal.ingestEar(level: normMic, onset: false, onsetStrength: 0.0, role: 0, pitchMidi: nil, pitchConf: 0.0)
                    }
                    // The microphone under test was unplugged (or the route moved): close the test, re-read the route.
                    engine.onRouteChanged = { [weak self] in
                        Task { @MainActor [weak self] in
                            guard let self = self, self.micTestGeneration == generation else { return }
                            self.deviceRefreshOwed = true
                            self.stopMicTest()
                        }
                    }
                }
                if cancel.get() { engine.stop(reason: "cancelled_during_setup"); return }
                let inLabel = engine.inputDeviceLabel
                Task { @MainActor [weak self] in
                    // Only the test that is still the current one may publish its engine.
                    guard let self = self, self.micTestGeneration == generation, self.isMicTesting, self.phase == .idle else {
                        return
                    }
                    self.micTestEngine = engine
                    self.resolvedInputName = inLabel
                }
            } catch {
                engine.stop(reason: "mic_test_failed")
                _ = work.take()
                Task { @MainActor [weak self] in
                    guard let self = self, self.micTestGeneration == generation else { return }
                    self.isMicTesting = false
                    self.errorBanner = error.localizedDescription
                }
            }
        }
    }

    func stopMicTest() {
        if permissionIntent === micTestCancel { permissionIntent = nil }
        micTestGeneration &+= 1
        micTestCancel.set(true)
        guard isMicTesting || micTestEngine != nil else { return }
        isMicTesting = false
        micTestEngine = nil
        pendingTeardowns += 1
        let work = engineWork
        workQueue.async { [self] in
            work.take()?.stop(reason: "mic_test_stop")
            Task { @MainActor in self.pendingTeardowns -= 1 }
        }
        settleOwedDeviceRefresh()
    }

    /// Quit path. Returns false when nothing is running (the app may terminate at once). Otherwise winds the
    /// session down exactly like Stop and calls `completion` on the main actor once `mic_dry.wav` is closed
    /// and the session's JSON is on disk.
    func stopJamForTermination(completion: @escaping @MainActor @Sendable () -> Void) -> Bool {
        terminating = true
        permissionIntent?.set(true)
        permissionIntent = nil
        guard phase != .idle || activeEngine != nil || micTestEngine != nil || isMicTesting || pendingTeardowns > 0 else { return false }
        stopJam(reason: "app_quit")
        // `workQueue` is serial: this runs after the teardown `stopJam` just queued (and after any start still unwinding).
        workQueue.async {
            Task { @MainActor in completion() }
        }
        return true
    }

    func stopJam(reason: String = "user_quit") {
        stopMicTest()
        permissionIntent = nil
        cancelFlag.set(true)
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
        workQueue.async { [self] in
            defer { Task { @MainActor in self.pendingTeardowns -= 1 } }
            guard let engine = work.take() else {
                // Stopped before an engine existed (or its setup already failed): nothing was recorded.
                if let dir = savedDir { discardEmptyTakeDirectory(dir) }
                return
            }
            // Everything the take leaves on disk besides the WAV. It runs inside `stop()`, as soon as the last
            // audio is analysed and the WAV is closed — before CoreAudio is torn down, which can stall on a
            // device that is going away and must never stand between a finished take and its logs.
            func persist(_ result: RecordingResult) {
                let stats = engine.midiStatsSnapshot()
                if wasSolo {
                    // Drained once the engine's final capture drain has run: every event the tracker produced
                    // up to the last recorded sample is in the log.
                    let savedSoloEvents = soloLog.drain()
                    guard let dir = savedDir else { return }
                    // Stopped before anything was captured: not a take. No file, no folder, no "incomplete" warning.
                    // Preserve the folder and surface the warning if any audio was dropped or failed to write.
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
                // Cancelled during setup, calibration or the count-in: the jam never reached bar 1, so there is
                // no take. Nothing is written, the empty folder goes, and the stage is simply ready again.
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
                        /// Present only when `mic_dry.wav` is missing audio (capture overrun / disk backlog).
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
                    // The debrief only offers a folder that is really on disk.
                    sessionDir: sessionJSONSaved && result.savedAudio ? savedDir : nil
                )
                Task { @MainActor [weak self] in
                    guard let self = self else { return }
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
            // A stop that someone else already performed (a route change racing the Stop button) ran no hook.
            if !persisted { persist(result) }
        }
    }

    /// A file dropped on the stage could not be read as a file URL (a web link, a promise that failed to load).
    func reportDropFailure(reason: String?) {
        errorBanner = "Couldn't open the dropped file" + (reason.map { ": \($0)" } ?? ". Drop an audio file from Finder.")
    }

    private func reportSave(_ result: RecordingResult, dir: URL, generation: UInt64, failedJSON: [String], success: String) {
        guard let message = result.saveMessage(for: dir.lastPathComponent, currentGeneration: isCurrentSession(generation),
                                               failedJSON: failedJSON, success: success) else { return }
        if message.warning {
            // Solo Glow has no stage caption. The dismissible banner is visible through every lens.
            errorBanner = [errorBanner, message.text].compactMap { $0 }.joined(separator: "\n")
        } else {
            say(message.text, symbol: "checkmark.circle.fill", tone: .success, hold: 6)
        }
    }

    // MARK: - Live Band Cues

    private func pulse(_ cue: BandCue) {
        cuePulse[cue, default: 0] += 1
    }

    func cueNodAnswer() {
        guard phase == .jamming, let eng = activeEngine else { return }
        let generation = sessionGeneration
        pulse(.nod)
        signal.fire(.nod)
        eng.sessionQueue.async { [weak self, weak eng] in
            guard let eng, !eng.isStopped else { return }
            let now = eng.currentJamTimeSecLocked()
            guard let msg = eng.brain?.requestNodAnswer(nowJamSec: now) else { return }
            Task { @MainActor [weak self] in
                // A cue answered after Stop belongs to a session that is over: say nothing on the idle stage.
                guard let self, self.isCurrentSession(generation) else { return }
                self.say("Nod — \(msg)", symbol: "hand.wave.fill", tone: .cue)
            }
        }
    }

    func cueBreakdown() {
        guard phase == .jamming, let eng = activeEngine else { return }
        let generation = sessionGeneration
        pulse(.breakdown)
        eng.sessionQueue.async { [weak self, weak eng] in
            guard let eng, !eng.isStopped else { return }
            let now = eng.currentJamTimeSecLocked()
            guard let msg = eng.brain?.requestBreakdown(nowJamSec: now) else { return }
            // The brain's line already opens with "Breakdown locked": no second "Breakdown —" in front of it.
            Task { @MainActor [weak self] in
                // A cue answered after Stop belongs to a session that is over: say nothing on the idle stage.
                guard let self, self.isCurrentSession(generation) else { return }
                self.say(msg.replacingOccurrences(of: " -> ", with: " — "), symbol: "arrow.down.to.line", tone: .cue)
            }
        }
    }

    func cueSharedEnding() {
        guard phase == .jamming, let eng = activeEngine else { return }
        let generation = sessionGeneration
        pulse(.ending)
        eng.sessionQueue.async { [weak self, weak eng] in
            guard let eng, !eng.isStopped else { return }
            let now = eng.currentJamTimeSecLocked()
            guard let msg = eng.brain?.requestEnding(nowJamSec: now) else { return }
            Task { @MainActor [weak self] in
                // A cue answered after Stop belongs to a session that is over: say nothing on the idle stage.
                guard let self, self.isCurrentSession(generation) else { return }
                self.say("Finale — \(msg)", symbol: "flag.checkered", tone: .cue, hold: 6.0)
            }
        }
    }

    func cueResetRiff() {
        guard phase == .jamming, let eng = activeEngine else { return }
        let generation = sessionGeneration
        pulse(.reset)
        eng.sessionQueue.async { [weak self, weak eng] in
            guard let eng, !eng.isStopped else { return }
            eng.brain?.resetRiffMemory()
            Task { @MainActor [weak self] in
                // A cue answered after Stop belongs to a session that is over: say nothing on the idle stage.
                guard let self, self.isCurrentSession(generation) else { return }
                self.say("Riff & lick memory cleared", symbol: "arrow.counterclockwise", tone: .cue)
            }
        }
    }

    // MARK: - 60 FPS Audible Clock (bar · beat · chord flip exactly when the sound reaches your ears)

    private func startVisualAudioClock(startHostSec: Double, audibleDelaySec: Double) {
        stopVisualAudioClock()
        jamClockStartHostSec = startHostSec
        jamAudibleDelaySec = audibleDelaySec
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tickVisualAudioClock()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        visualClockTimer = timer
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
        var newNxtChord = brain.nextBarChordLabel(barIdx: barIdx)
        // First half of a split bar: the next change is the chord on beat 3, not the next bar.
        if !usesBuiltInChanges, !chartBars.isEmpty, newBeat < 2,
           let second = chartBars[barIdx % chartBars.count].second {
            newNxtChord = second
        }

        if currentBar != newBar { currentBar = newBar }
        if currentBeat != newBeat { currentBeat = newBeat }
        if currentChord != newCurChord { currentChord = newCurChord }
        if nextChord != newNxtChord { nextChord = newNxtChord }

        // Prune expired Rousseau ribbons / sparks (the Canvas itself samples state at 120 Hz).
        rousseauVis.prune(now: now)
    }
}
