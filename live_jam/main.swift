import Foundation
import AVFoundation
import Darwin
import os
import Synchronization

// MARK: - CLI Argument Parsing

struct CLIOptions {
    var style: JamStyle = .funk
    var bpm = 115.0
    var selectedChannel: Int?
    var key = "Am"
    var chordsSpec: String? = nil
    var autoChords = false
    var detectChordsWavPath: String? = nil
    var skipCalibration = false
    var replayWavPath: String? = nil
    var renderMixPath: String? = nil
    var noRecord = false
    var selfTest = false
}

/// A malformed command line must never fall through into live microphone mode: say what is wrong and exit non-zero.
func usageError(_ message: String) -> Never {
    fputs("Error: \(message)\nRun 'live_jam --help' to see every option.\n", stderr)
    exit(64) // EX_USAGE
}

func parseCLI(_ args: [String] = Array(CommandLine.arguments.dropFirst())) -> CLIOptions {
    var opts = CLIOptions()
    var requestedBPM: Double?
    var requestedKey: String?
    var i = 0
    /// The value that must follow the flag at `args[i]`.
    func value() -> String {
        let flag = args[i]
        guard i + 1 < args.count, !args[i + 1].hasPrefix("--") else { usageError("\(flag) needs a value.") }
        i += 1
        return args[i]
    }
    while i < args.count {
        switch args[i] {
        case "--style":
            let raw = value()
            guard let st = JamStyle(rawValue: raw.lowercased()) else {
                usageError("Unknown style '\(raw)'. Choose funk, blues, neosoul or orchestra.")
            }
            opts.style = st
        case "--bpm":
            let raw = value()
            guard let v = Double(raw), v.isFinite, v >= 60, v <= 180 else {
                usageError("--bpm must be a number from 60 to 180 (got '\(raw)').")
            }
            requestedBPM = v
        case "--key":
            let key = value()
            guard parseKeyName(key).recognized else {
                usageError("Unknown key '\(key)'.")
            }
            requestedKey = key
        case "--input-channel":
            let raw = value()
            guard let channel = Int(raw), (1...8).contains(channel) else { usageError("--input-channel must be from 1 to 8.") }
            opts.selectedChannel = channel - 1
        case "--chords":
            opts.chordsSpec = value()
        case "--auto-chords":
            opts.autoChords = true
        case "--detect-chords":
            opts.detectChordsWavPath = value()
        case "--no-cal":
            opts.skipCalibration = true
        case "--no-record":
            opts.noRecord = true
        case "--self-test":
            opts.selfTest = true
        case "--replay":
            opts.replayWavPath = value()
        case "--render-mix":
            opts.renderMixPath = value()
        case "-h", "--help":
            print("""
            Live Acoustic Jam Studio (Milestone 1.4 — Custom Chord Charts, Full Orchestra & On-Device Chord Detection)
            Usage: live_jam [options]
              --style funk|blues|neosoul|orchestra  Backing style (orchestra = full symphonic backing!)
              --bpm <60..180>              Tempo in BPM (default: 115 funk, 105 blues, 92 neosoul, 126 orchestra)
              --key <Am|Cm|D|Em|E|G|...>   Musical key (default: Am funk, E blues, Em neosoul, D orchestra)
              --chords "<chart>"           Custom chord progression! Supports 1-2 chords/bar, slash chords & '%' repeat:
                                           e.g. --chords "D | Am | C | G"  or  --chords "Fmaj7 | Em7 | Dm7 G7 | Cmaj7"
              --detect-chords <file.wav>   100% on-device chord chart detector for a local audio file you own
              --auto-chords                With --replay, auto-detect chords on-device and arrange live backing!
              --input-channel <1..8>       Pin one microphone input (default: auto-select)
              --no-cal                     Skip 4-click latency/noise calibration
              --no-record                  Don't save session WAV + telemetry
              --replay <file.wav>          Offline causal verification (exact live lookahead parity!)
              --render-mix <out.wav>       With --replay, render full Studio/Orchestra mix WAV
              --self-test                  Run full audio-graph, headroom, DSP, FSM & chord-chart test suite
            """)
            exit(0)
        default:
            usageError("Unknown option '\(args[i])'.")
        }
        i += 1
    }
    if opts.replayWavPath == nil {
        if opts.renderMixPath != nil { usageError("--render-mix only works together with --replay <file.wav>.") }
        if opts.autoChords { usageError("--auto-chords only works together with --replay <file.wav>.") }
    }
    let defaults: (bpm: Double, key: String)
    switch opts.style {
    case .funk: defaults = (115, "Am")
    case .blues: defaults = (105, "E")
    case .neosoul: defaults = (92, "Em")
    case .orchestra: defaults = (126, "D")
    }
    opts.bpm = requestedBPM ?? defaults.bpm
    opts.key = requestedKey ?? defaults.key
    return opts
}

// MARK: - Safe Terminal State Manager

final class TerminalGuard {
    private var origTermios = termios()
    private var origFlags: Int32 = 0
    private var active = false

    func enableRaw() {
        guard isatty(STDIN_FILENO) != 0 else { return }
        guard tcgetattr(STDIN_FILENO, &origTermios) == 0 else { return }
        let flags = fcntl(STDIN_FILENO, F_GETFL, 0)
        guard flags >= 0 else { return }
        origFlags = flags

        var raw = origTermios
        raw.c_lflag &= ~UInt(ECHO | ICANON)
        if tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw) == 0 {
            _ = fcntl(STDIN_FILENO, F_SETFL, flags | O_NONBLOCK)
            active = true
        }
    }

    func restore() {
        guard active else { return }
        _ = tcsetattr(STDIN_FILENO, TCSAFLUSH, &origTermios)
        _ = fcntl(STDIN_FILENO, F_SETFL, origFlags)
        active = false
    }
}

/// Keyboard mutations run entirely on the session queue. Cancellation and the queue barrier
/// finish before the caller restores blocking terminal I/O or inspects the debrief.
final class SessionInputSource {
    private let source: DispatchSourceRead
    private let queue: DispatchQueue
    private let enabled = Atomic<Bool>(true)

    init(fd: Int32, queue: DispatchQueue, onKey: @escaping @Sendable (Character) -> Void) {
        self.queue = queue
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            guard let self, self.enabled.load(ordering: .acquiring) else { return }
            var ch: UInt8 = 0
            let n = read(fd, &ch, 1)
            if n == 1 { onKey(Character(UnicodeScalar(ch))) }
            if n == 0 { self.source.cancel() }
        }
        source.resume()
    }

    func cancelAndDrain() {
        enabled.store(false, ordering: .releasing)
        source.cancel()
        queue.sync {}
    }
}

// MARK: - Post-Jam Pocket & Phrasing Debrief

func printDebrief(ear: LiveMusicalEar, brain: LiveBandBrain, midiStats: MidiVoiceStats?, sessionTransitions: [StateTransitionRecord], sessionDir: URL?, recording: RecordingResult? = nil) {
    print("\n\n=== Post-Jam Pocket & Phrasing Debrief ===")
    let bars = ear.barSummaries
    let onsets = ear.allOnsets
    print(String(format: "Bars played: %d | Picked onsets: %d | Band style: %@ (%@ @ %.0f BPM)",
                 bars.count, onsets.count, brain.style.rawValue, brain.keyName, brain.bpm))

    if !onsets.isEmpty {
        let offsets = onsets.map { $0.offsetMs }.sorted()
        let med = offsets[offsets.count / 2]
        let p25 = offsets[offsets.count / 4]
        let p75 = offsets[(offsets.count * 3) / 4]
        let feel = med > 8 ? "laid-back behind the beat" : (med < -8 ? "pushing ahead of the beat" : "dead-center in the pocket")
        print(String(format: "Timing Pocket: median %+.1f ms (IQR %.1f..%.1f ms) -> %@", med, p25, p75, feel))
    }

    let compBars = bars.filter { $0.dominantRole == "comping" }.count
    let leadBars = bars.filter { $0.dominantRole == "lead" }.count
    let spaceBars = bars.filter { $0.dominantRole == "silent" }.count
    print("Role Balance:  Comping=\(compBars) bars | Lead=\(leadBars) bars | Space/Breathing=\(spaceBars) bars")

    let quotes = brain.decisions.filter { $0.mode == "riff_quote" || $0.mode == "lick_answer" }.count
    let drops = brain.decisions.filter { $0.mode == "breakdown" }.count
    print("Band Moments:  Riff/Lick Answers=\(quotes) | Breakdowns=\(drops) | Shared Ending=\(brain.endingCompleted ? "Yes" : "No")")
    if let ms = midiStats {
        print("MIDI Ledger:   sounded=\(ms.soundedCount) | retriggered=\(ms.retriggeredCount) | canceled=\(ms.canceledCount) | droppedLate=\(ms.droppedLateCount)")
    }

    if let dir = sessionDir {
        struct SessionDump: Codable {
            let bpm: Double
            let key: String
            let style: String
            let latencyOffsetMs: Double
            let midiStats: MidiVoiceStats?
            /// Present only when `mic_dry.wav` is missing audio (capture overrun / disk backlog).
            let audioDropout: AudioDropoutInfo?
            let transitions: [StateTransitionRecord]
            let decisions: [BandDecision]
            let barSummaries: [BarSummary]
            let events: [ScheduledMIDIEvent]
        }
        let allTrans = sessionTransitions + brain.transitions
        let dump = SessionDump(
            bpm: brain.bpm,
            key: brain.keyName,
            style: brain.style.rawValue,
            latencyOffsetMs: ear.latencyOffsetSec * 1000.0,
            midiStats: midiStats,
            audioDropout: recording?.dropoutInfo,
            transitions: allTrans,
            decisions: brain.decisions,
            barSummaries: ear.barSummaries,
            events: brain.allScheduledEvents
        )
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted]
        // Only claim "Saved" once the bytes are really on disk.
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try enc.encode(dump).write(to: dir.appendingPathComponent("session_events.json"), options: .atomic)
            if let recording, recording.savedAudio {
                // A take with a hole in it is kept, and says so: never an unqualified "Saved session".
                print("\(recording.savedStatus("Saved session")): \(dir.path)")
                if let dropout = recording.dropoutInfo {
                    fputs(String(format: "Warning: %.1f ms of microphone audio was lost in %d gap%@ (see audioDropout in session_events.json).\n",
                                 dropout.droppedMs, dropout.gapCount, dropout.gapCount == 1 ? "" : "s"), stderr)
                }
            } else {
                fputs("Session log saved, audio incomplete: \(recording?.failedError ?? "no frames written")\n", stderr)
            }
        } catch {
            fputs("Warning: could not save session_events.json in \(dir.path): \(error.localizedDescription)\n", stderr)
        }
    }
}

// MARK: - Standalone On-Device Local Audio Chord Detector

func runDetectChords(wavPath: String, opts: CLIOptions) throws {
    let url = URL(fileURLWithPath: wavPath)
    let audio = try loadMonoAudioBounded(url: url, maxDurationSec: AudioImportLimits.chordDetectMaxSec)
    if audio.truncated {
        fputs("Note: analysing the first \(Int(AudioImportLimits.chordDetectMaxSec)) seconds of \(url.lastPathComponent).\n", stderr)
    }
    guard let (chart, barChords, cycleLen) = ChordChart.detect(fromMono: audio.samples, sampleRate: audio.sampleRate, bpm: opts.bpm) else {
        throw NSError(domain: "detect", code: 2, userInfo: [NSLocalizedDescriptionKey:
            "No chords found in \(url.lastPathComponent): insufficient tonal evidence at this tempo."])
    }
    print("On-Device Chord Detection (\(url.lastPathComponent) @ \(Int(opts.bpm)) BPM — 100% local, zero cloud)")
    print("  Bar-by-bar:     \(barChords.map { $0.displayName }.joined(separator: " | "))")
    print("  Detected chart: \(chart.summaryString)  [\(chart.sourceLabel), cycle=\(cycleLen) bars]")
    print("  Jam live now:   ./live_jam/live_jam --style \(opts.style.rawValue) --bpm \(Int(opts.bpm)) --chords \"\(chart.summaryString)\"")
}

// MARK: - Offline Replay Verification Mode (Exact Live Lookahead Parity + Clean EOF!)

/// Everything that can be known about a `--render-mix` destination BEFORE the replay runs: the input exists,
/// the output is not the input (or a hard link to it), and the output can actually be written — so a typo in
/// the path fails in a millisecond instead of after minutes of analysis and rendering.
func validateMixDestination(input: URL, output: URL) throws {
    func fail(_ code: Int, _ message: String) -> NSError {
        NSError(domain: "StudioMix", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }
    let fm = FileManager.default
    var source = stat(), destination = stat()
    guard stat(input.path, &source) == 0 else {
        throw errno == ENOENT ? AudioDecodeError.notFound(input.path) as Error
                              : fail(6, "Can't read \(input.path): \(String(cString: strerror(errno))).")
    }
    if stat(output.path, &destination) == 0 {
        if source.st_dev == destination.st_dev && source.st_ino == destination.st_ino {
            throw fail(5, "Replay input and mix output refer to the same file.")
        }
        guard destination.st_mode & S_IFMT != S_IFDIR else {
            throw fail(7, "Can't write the mix to \(output.path): that is a folder, not a file.")
        }
        guard fm.isWritableFile(atPath: output.path) else {
            throw fail(7, "Can't write the mix to \(output.path): the file is not writable.")
        }
    } else if errno != ENOENT {
        throw fail(7, "Can't write the mix to \(output.path): \(String(cString: strerror(errno))).")
    }
    let parent = output.deletingLastPathComponent()
    var isDirectory: ObjCBool = false
    guard fm.fileExists(atPath: parent.path, isDirectory: &isDirectory), isDirectory.boolValue else {
        throw fail(7, "Can't write the mix to \(output.path): the folder \(parent.path) doesn't exist.")
    }
    guard fm.isWritableFile(atPath: parent.path) else {
        throw fail(7, "Can't write the mix to \(output.path): the folder \(parent.path) is not writable.")
    }
}

/// `s` padded with spaces to at least `width` characters (never truncated). `String(format: "%-11s", ...)`
/// needs a C string, which meant force-unwrapping `NSString.utf8String`, and pads by bytes, not characters.
func padRight(_ s: String, _ width: Int) -> String {
    s.count >= width ? s : s + String(repeating: " ", count: width - s.count)
}

func runOfflineReplay(wavPath: String, opts: CLIOptions) throws {
    let url = URL(fileURLWithPath: wavPath)
    if let path = opts.renderMixPath { try validateMixDestination(input: url, output: URL(fileURLWithPath: path)) }
    let audio = try loadMonoAudioBounded(url: url, maxDurationSec: AudioImportLimits.replayMaxSec)
    if audio.truncated {
        fputs("Note: replaying the first \(Int(AudioImportLimits.replayMaxSec / 60.0)) minutes of \(url.lastPathComponent).\n", stderr)
    }
    let sr = audio.sampleRate
    let samples = audio.samples
    let n = samples.count

    let (rootMidi, keyName, _) = parseKeyName(opts.key)

    var activeChart: ChordChart? = nil
    if let spec = opts.chordsSpec {
        guard let parsed = ChordChart.parse(spec) else {
            throw NSError(domain: "chords", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid --chords progression: '\(spec)'"])
        }
        activeChart = parsed
    } else if opts.autoChords {
        if let detected = ChordChart.detect(fromMono: samples, sampleRate: sr, bpm: opts.bpm)?.chart {
            activeChart = detected
            print("Auto-Detected Chords (on-device): \(detected.summaryString)  [\(detected.sourceLabel)]")
        } else {
            fputs("Warning: --auto-chords found no confident chord progression: using the \(opts.style.rawValue) default progression.\n", stderr)
        }
    }

    let ear = LiveMusicalEar(bpm: opts.bpm, style: opts.style, sampleRate: sr, silenceThresh: 0.008, latencyOffsetSec: 0.0)
    let brain = LiveBandBrain(bpm: opts.bpm, style: opts.style, rootMidi: rootMidi, keyName: keyName, chordChart: activeChart)
    brain.scheduleOpeningBar()

    let barSec = (60.0 / opts.bpm) * 4.0
    let totalDurSec = Double(n) / sr
    // Preserve partial final bars without creating a phantom extra bar on exact bar boundaries!
    let totalBars = max(1, Int(ceil(totalDurSec / barSec - 1e-4)))

    let t0 = ProcessInfo.processInfo.systemUptime
    var hopMsList: [Double] = []
    var pos = 0
    let hopN = ear.hopSize
    var chunk = [Float](repeating: 0, count: hopN)

    while pos < n {
        let h0 = ProcessInfo.processInfo.systemUptime
        let take = min(hopN, n - pos)
        for j in 0..<take { chunk[j] = samples[pos + j] }
        if take < hopN { for j in take..<hopN { chunk[j] = 0 } }
        let maxEndSec = Double(totalBars) * barSec - 1e-5
        let endSec = min(Double(pos + take) / sr, maxEndSec)

        chunk.withUnsafeBufferPointer { ptr in
            let (ef, completedBars) = ear.processHop(ptr, rawTimeSec: endSec)
            for bar in completedBars { brain.onBarComplete(bar) }
            // Drive with the EXACT same lookahead scheduler as live (capped at totalBars)!
            brain.ensureBarScheduledAhead(forNowJamSec: endSec, lookaheadSec: 0.16, maxBars: totalBars)
            brain.onFrame(ef, nowJamSec: endSec, isFinalBarHint: ef.barIdx == totalBars - 1)
        }
        hopMsList.append((ProcessInfo.processInfo.systemUptime - h0) * 1000.0)
        pos += hopN
    }
    _ = ear.finalizeRemaining()
    let totalMs = (ProcessInfo.processInfo.systemUptime - t0) * 1000.0
    hopMsList.sort()
    let meanHop = hopMsList.reduce(0, +) / Double(max(1, hopMsList.count))
    let p99Hop = hopMsList[min(hopMsList.count - 1, Int(Double(hopMsList.count) * 0.99))]
    let rtf = totalDurSec / (totalMs / 1000.0)

    print(String(format: "Swift Accelerate Causal Ear Replay (%@ | %.0f BPM %@ %@)",
                 url.lastPathComponent, opts.bpm, keyName, opts.style.rawValue))
    print(String(format: "Perf: mean %.3f ms/hop | p99 %.3f ms/hop (budget %.2f ms) | %.0fx real-time",
                 meanHop, p99Hop, Double(hopN) / sr * 1000.0, rtf))
    print("")
    for (d, bs) in zip(brain.decisions, ear.barSummaries) {
        let chordLbl = brain.chordChart?.bar(at: d.barIdx).displayLabel ?? brain.activeChordLabel(barIdx: d.barIdx)
        print(String(format: "Bar %2d | role=%@ onsets=%2d sim=%.2f | T%d [%@] | %@ | %@",
                     d.barIdx + 1, padRight(bs.dominantRole, 7), bs.onsetCount,
                     bs.riffSimilarityPrev, d.tier, padRight(d.mode, 11), padRight(chordLbl, 6), d.reason))
    }
    printDebrief(ear: ear, brain: brain, midiStats: nil, sessionTransitions: [], sessionDir: nil)

    if let mixOut = opts.renderMixPath {
        try renderOfflineStudioMix(
            guitarSamples: samples,
            guitarSampleRate: sr,
            events: brain.allScheduledEvents,
            style: opts.style,
            durationSec: Double(totalBars) * barSec,
            outURL: URL(fileURLWithPath: mixOut)
        )
    }
}

// MARK: - Main Entry Point

let opts = parseCLI()
if opts.selfTest {
    runSelfTests()
}
if let detPath = opts.detectChordsWavPath {
    do {
        try runDetectChords(wavPath: detPath, opts: opts)
        exit(0)
    } catch {
        fputs("Chord detect error: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}
if let replayPath = opts.replayWavPath {
    do {
        try runOfflineReplay(wavPath: replayPath, opts: opts)
        exit(0)
    } catch {
        fputs("Replay error: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}

var customChart: ChordChart? = nil
if let spec = opts.chordsSpec {
    guard let parsed = ChordChart.parse(spec) else {
        fputs("Error: Could not parse --chords '\(spec)'. Example: --chords \"D | Am | C | G\" or \"Em | C | G D\"\n", stderr)
        exit(1)
    }
    customChart = parsed
}

let (rootMidi, keyName, _) = parseKeyName(opts.key)
let devInfo = inspectDefaultOutputDevice()

print("==========================================================")
print("  LIVE ACOUSTIC JAM STUDIO  (Studio Kit + Explicit FSMs)")
print("==========================================================")
if let chart = customChart {
    print(String(format: "  Style: %@ | Tempo: %.0f BPM | Chart: %@", opts.style.rawValue.uppercased(), opts.bpm, chart.summaryString))
} else {
    print(String(format: "  Style: %@ | Key: %@ | Tempo: %.0f BPM", opts.style.rawValue.uppercased(), keyName, opts.bpm))
}
print("  Output: \(devInfo.outputName)\(devInfo.isBluetooth ? "  [Bluetooth -> calibration recommended]" : "  [Low-latency wired/local]")")
print("  Tip: Put on headphones/earbuds (1 ear open works great for acoustic!)")
print("")

let sessionsParent = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("sessions")
recoverSessionRecordings(in: sessionsParent)
let sessionDir: URL?
do {
    sessionDir = opts.noRecord ? nil : try uniqueSessionDirectoryURL(
        parent: sessionsParent,
        prefix: "jam"
    )
} catch {
    sessionDir = nil
    fputs("Recording unavailable: \(error.localizedDescription)\n", stderr)
}

let hudQueue = DispatchQueue(label: "livejam.hud", qos: .utility)
let shutdownSem = DispatchSemaphore(value: 0)
let shutdown = OSAllocatedUnfairLock<String?>(initialState: nil)
func requestShutdown(_ reason: String = "user_quit", message: String? = nil) {
    let first = shutdown.withLock { saved in
        guard saved == nil else { return false }
        saved = reason
        return true
    }
    if first {
        if let m = message { hudQueue.async { fputs("\n  \(m)\n", stdout); fflush(stdout) } }
        shutdownSem.signal()
    }
}

signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
let sigIntSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: DispatchQueue.global())
sigIntSrc.setEventHandler { requestShutdown("sigint", message: "Interrupted (SIGINT) -> shutting down cleanly...") }
sigIntSrc.resume()
let sigTermSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: DispatchQueue.global())
sigTermSrc.setEventHandler { requestShutdown("sigterm", message: "Terminated (SIGTERM) -> shutting down cleanly...") }
sigTermSrc.resume()

func shutdownRequested() -> Bool {
    shutdown.withLock { $0 != nil }
}

let liveEngine = LiveJamEngine(selectedChannel: opts.selectedChannel)
// Ctrl-C / SIGTERM must end the first-launch microphone prompt too, not only a running jam.
liveEngine.setupCancelCheck = shutdownRequested
let sr: Double
do {
    // Every callback the engine can fire is in place BEFORE the microphone starts: a route change or a
    // recording problem during setup / calibration is reported instead of racing an assignment.
    sr = try liveEngine.setupAudio(recordDir: sessionDir, style: opts.style, attachMicTap: true, configureBeforeStart: { _ in
        liveEngine.onRouteChanged = {
            requestShutdown("route_changed", message: "Audio route changed -> stopping session cleanly so you can restart on the new device.")
        }
        liveEngine.onWarning = { warning in
            hudQueue.async { fputs("\n  [WARN] \(warning)\n", stdout); fflush(stdout) }
        }
    })
} catch {
    // Nothing was recorded: do not leave an empty take folder behind.
    if let dir = sessionDir { discardEmptyTakeDirectory(dir) }
    if (error as NSError).code == LiveJamEngine.setupCancelledErrorCode {
        fputs("\nCancelled before the microphone was available.\n", stderr)
        exit(130)
    }
    fputs("Audio setup failed: \(error.localizedDescription)\n", stderr)
    exit(1)
}
print("  Sound:  Drums=\(liveEngine.drumSourceLabel) | Bass=\(liveEngine.bassSourceLabel)")
print("          Harmony=\(liveEngine.keysSourceLabel) | Brass=\(liveEngine.hornsSourceLabel) | Winds=\(liveEngine.windsSourceLabel)")
let btAvoidNote = liveEngine.avoidedBluetoothMicName.map { " [auto-avoided \($0) mic -> hi-fi stereo kept!]" } ?? ""
print("  Input:  \(liveEngine.inputDeviceLabel)\(btAvoidNote)")

var noiseThresh = 0.008
var latencyOffset = devInfo.defaultOffsetSec

if !opts.skipCalibration {
    let (nt, off, matched) = liveEngine.runInteractiveCalibration(bpm: opts.bpm, routeFallbackOffsetSec: devInfo.defaultOffsetSec, cancelCheck: shutdownRequested)
    noiseThresh = nt
    latencyOffset = off
    if matched >= 2 {
        print(String(format: "  Calibrated (%d/4 clicks)! Room gate=%.4f | Player+route timing offset=%.1f ms\n",
                     matched, noiseThresh, latencyOffset * 1000.0))
    } else {
        print(String(format: "  Calibration matched %d/4 clicks -> kept route fallback (%.1f ms). Room gate=%.4f\n",
                     matched, latencyOffset * 1000.0, noiseThresh))
    }
}

let ear = LiveMusicalEar(bpm: opts.bpm, style: opts.style, sampleRate: sr, silenceThresh: noiseThresh, latencyOffsetSec: latencyOffset)
let brain = LiveBandBrain(bpm: opts.bpm, style: opts.style, rootMidi: rootMidi, keyName: keyName, chordChart: customChart)

var lastHudPrint = 0.0
let hudUpdate: (EarFrame, BandDecision?) -> Void = { ef, dec in
    let now = ProcessInfo.processInfo.systemUptime
    if now - lastHudPrint < 0.06 { return }
    lastHudPrint = now
    let barNum = ef.barIdx + 1
    let beatIdx = min(3, max(0, Int(ef.beatInBar)))
    let rmsDb = ef.rmsDb
    let role = ef.role
    let modeStr = dec?.mode.uppercased() ?? "GROOVE"
    let tierStr = "T\(dec?.tier ?? 1)"
    let curChord = brain.activeChordLabel(barIdx: ef.barIdx, beatInBar: ef.beatInBar)
    let nxtChord = brain.nextBarChordLabel(barIdx: ef.barIdx)
    hudQueue.async {
        let dots = (0..<4).map { $0 == beatIdx ? "●" : "○" }.joined(separator: " ")
        let barsMeter = Int(min(10, max(0, (rmsDb + 52.0) / 4.2)))
        let meter = String(repeating: "█", count: barsMeter) + String(repeating: "░", count: 10 - barsMeter)
        let roleStr = role.uppercased().padding(toLength: 7, withPad: " ", startingAt: 0)
        let chordHud = "\(curChord)->\(nxtChord)".padding(toLength: 10, withPad: " ", startingAt: 0)
        let line = String(format: "\r  Bar %02d [%@] %@ | Mic [%@] %@ | Band: %@ (%@)  ",
                          barNum, dots, chordHud, meter, roleStr, padRight(modeStr, 11), tierStr)
        fputs(line, stdout)
        fflush(stdout)
    }
}
// The mic is already running (calibration): publish the modules under the engine's queues, never bare.
liveEngine.wire {
    liveEngine.ear = ear
    liveEngine.brain = brain
    liveEngine.onHudUpdate = hudUpdate
}

let termGuard = TerminalGuard()
if !shutdownRequested() { liveEngine.startLiveJam(cancelCheck: shutdownRequested) }
termGuard.enableRaw()

let stdinSource: SessionInputSource? = isatty(STDIN_FILENO) == 0 ? nil :
    SessionInputSource(fd: STDIN_FILENO, queue: liveEngine.sessionQueue) { key in
    guard !shutdownRequested(), let brain = liveEngine.brain else { return }
    let nowJam = liveEngine.currentJamTimeSecLocked()
    let message: String
    switch key.lowercased() {
    case " ":
        message = "[NOD] " + brain.requestNodAnswer(nowJamSec: nowJam)
    case "b":
        message = "[CUE] " + brain.requestBreakdown(nowJamSec: nowJam)
    case "e":
        message = "[CUE] " + brain.requestEnding(nowJamSec: nowJam)
    case "m", "h", "w":
        let bus: (track: String, label: String, muted: Bool)
        switch key.lowercased() {
        case "m": bus = ("keys", opts.style == .orchestra ? "Strings" : "Rhodes keys", !brain.keysMuted)
        case "h": bus = ("horns", opts.style == .orchestra ? "French Horns" : "Horn section", !brain.hornsMuted)
        default: bus = ("winds", "Solo Flute", !brain.windsMuted)
        }
        liveEngine.setTrackMuted(bus.track, bus.muted)
        message = "[MIX] \(bus.label) \(bus.muted ? "MUTED" : "UNMUTED")"
    case "r":
        brain.resetRiffMemory()
        message = "[MEM] Riff memory cleared"
    case "q":
        requestShutdown("user_quit")
        return
    default: return
    }
    hudQueue.async {
        fputs("\n  \(message)\n", stdout)
        fflush(stdout)
    }
}

let endWatcher = DispatchSource.makeTimerSource(queue: liveEngine.sessionQueue)
endWatcher.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(50))
endWatcher.setEventHandler {
    if let stopT = brain.endingStopTimeSec, liveEngine.currentJamTimeSecLocked() >= stopT {
        requestShutdown("shared_ending_complete")
    }
}
endWatcher.resume()

shutdownSem.wait()

endWatcher.cancel()
stdinSource?.cancelAndDrain()
sigIntSrc.cancel()
sigTermSrc.cancel()
termGuard.restore()
let finalReason = shutdown.withLock { $0 ?? "user_quit" }

// Everything the take leaves behind besides the WAV: the debrief and `session_events.json`.
var takePersisted = false
var stoppedBeforeBarOne = false
let persistTake: (RecordingResult) -> Void = { recording in
    takePersisted = true
    let stats = liveEngine.midiStatsSnapshot()
    hudQueue.sync {}
    _ = ear.finalizeRemaining()
    let sessionTransitions = liveEngine.sessionQueue.sync { liveEngine.sessionFSM.transitions }
    // Quit during calibration or the count-in: there is no take. Nothing is written and the folder is removed.
    if sessionEndedBeforeBarOne(framesWritten: recording.framesWritten, barsCompleted: ear.barSummaries.count,
                                eventsLogged: brain.allScheduledEvents.count) {
        if let dir = sessionDir { discardEmptyTakeDirectory(dir) }
        print("\nStopped before bar 1 — nothing was recorded.")
        stoppedBeforeBarOne = true
        return
    }
    printDebrief(ear: ear, brain: brain, midiStats: stats, sessionTransitions: sessionTransitions, sessionDir: sessionDir, recording: recording)
    fflush(stdout)
}

/// CoreAudio teardown is synchronous and can hang on a device that is going away. By the time it starts the
/// take is already on disk, so it is never allowed to hold the terminal hostage.
var teardownWatchdog: DeadlineOneShot?
let recording = liveEngine.stop(reason: finalReason) { recording in
    // Still deaf to Ctrl-C here: a second one must not cut the session log off mid-write.
    persistTake(recording)
    // Only the audio teardown is left. Ctrl-C / SIGTERM end the process the default way again, and a
    // teardown that never returns is abandoned after a few seconds.
    signal(SIGINT, SIG_DFL)
    signal(SIGTERM, SIG_DFL)
    teardownWatchdog = DeadlineOneShot(timeoutSec: 8, queue: .global(qos: .userInitiated), onTimeout: {
        fputs("\n  [Audio] The audio device did not shut down within 8 s. The take is already saved — exiting.\n", stderr)
        _exit(0)
    }, action: {})
}
teardownWatchdog?.cancel()
// A stop that something else already performed ran no hook.
if !takePersisted { persistTake(recording) }
if stoppedBeforeBarOne { exit(0) }
