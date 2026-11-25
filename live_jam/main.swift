import Foundation
import AVFoundation
import Darwin
import os
import Synchronization
import RealtimeAudio

// MARK: - CLI Argument Parsing

struct CLIOptions {
    var style: JamStyle = .funk
    var bpm: Double = 115.0
    var selectedChannel: Int?
    var key: String = "Am"
    var chordsSpec: String? = nil
    var autoChords: Bool = false
    var detectChordsWavPath: String? = nil
    var skipCalibration: Bool = false
    var replayWavPath: String? = nil
    var renderMixPath: String? = nil
    var noRecord: Bool = false
    var selfTest: Bool = false
}

/// A malformed command line must never fall through into live microphone mode: say what is wrong and exit non-zero.
func usageError(_ message: String) -> Never {
    fputs("Error: \(message)\nRun 'live_jam --help' to see every option.\n", stderr)
    exit(64) // EX_USAGE
}

func parseCLI(_ args: [String] = Array(CommandLine.arguments.dropFirst())) -> CLIOptions {
    var opts = CLIOptions()
    var bpmProvided = false
    var keyProvided = false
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
            opts.bpm = v
            bpmProvided = true
        case "--key":
            opts.key = value()
            guard parseKeyName(opts.key).recognized else { usageError("Unknown key '\(opts.key)'.") }
            keyProvided = true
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
    if !bpmProvided {
        switch opts.style {
        case .funk: opts.bpm = 115.0
        case .blues: opts.bpm = 105.0
        case .neosoul: opts.bpm = 92.0
        case .orchestra: opts.bpm = 126.0
        }
    }
    if !keyProvided {
        switch opts.style {
        case .funk: opts.key = "Am"
        case .blues: opts.key = "E"
        case .neosoul: opts.key = "Em"
        case .orchestra: opts.key = "D"
        }
    }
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

// MARK: - Comprehensive 10-Point Verification & Explicit FSM Invariant Suite

func runSelfTests() {
    print("=== Running Live Jam Self-Test & Explicit FSM Invariant Suite ===")
    var passed = 0
    var failures = 0
    var skipped = 0
    func check(_ cond: Bool, _ msg: String) {
        if cond { print("  [PASS] \(msg)"); passed += 1 }
        else { print("  [FAIL] \(msg)"); failures += 1 }
    }
    /// An optional fixture that is not on this machine: reported as skipped, never counted as a pass.
    func skip(_ msg: String) {
        print("  [SKIP] \(msg)")
        skipped += 1
    }

    // 1) Audio graph routing (drums/bass/keys -> bandMixer -> reverb -> peakLimiter -> mainMixer)
    let eng = LiveJamEngine()
    do {
        _ = try eng.setupAudio(recordDir: nil, style: .funk, attachMicTap: false)
        let (ok, details) = eng.verifyAudioGraphRouting()
        check(ok, "1. Audio graph routing: \(details)")
        eng.stop(reason: "self_test")
    } catch {
        check(false, "1. Audio graph setup failed: \(error)")
    }

    // 2) Live headroom & zero-clipping stress test at 180 BPM with stacked crashes + EXS bass + Rhodes!
    do {
        let stressBrain = LiveBandBrain(bpm: 180.0, style: .funk, rootMidi: 36, keyName: "Cm")
        stressBrain.scheduleOpeningBar()
        for b in 1..<4 { stressBrain.ensureBarScheduledAhead(forNowJamSec: Double(b) * stressBrain.barSec - 0.1, lookaheadSec: 0.16, maxBars: 4) }
        _ = stressBrain.requestEnding(nowJamSec: 3.0 * stressBrain.barSec)
        let peak = try renderOfflineStudioMix(guitarSamples: [], guitarSampleRate: 48000, events: stressBrain.allScheduledEvents, style: .funk, durationSec: 4.0 * stressBrain.barSec, outURL: nil).bandPeak
        check(peak > 0.10 && peak <= 1.01, String(format: "2. Live headroom stress (180 BPM Funk + Crash + EXS Bass): peak=%.3f (<=1.01)", peak))
    } catch {
        check(false, "2. Live headroom stress render failed: \(error)")
    }

    // 3) YIN at 96 kHz detects low E2 (82.41 Hz = MIDI 40) cleanly!
    let sr96 = 96000.0
    let ear96 = LiveMusicalEar(bpm: 120.0, style: .funk, sampleRate: sr96)
    var lastMidi: Int? = nil
    var lastConf = 0.0
    var buf96 = [Float](repeating: 0, count: ear96.hopSize)
    for hopIdx in 0..<12 {
        for j in 0..<ear96.hopSize {
            let t = Double(hopIdx * ear96.hopSize + j) / sr96
            buf96[j] = Float(0.45 * sin(2.0 * Double.pi * 82.41 * t))
        }
        buf96.withUnsafeBufferPointer { ptr in
            let (ef, _) = ear96.processHop(ptr, rawTimeSec: Double((hopIdx + 1) * ear96.hopSize) / sr96)
            lastMidi = ef.f0Midi
            lastConf = ef.f0Conf
        }
    }
    check(lastMidi == 40 && lastConf > 0.90, "3. YIN at 96 kHz low E2 (82.41 Hz): midi=\(String(describing: lastMidi)) conf=\(String(format: "%.3f", lastConf))")

    // 4) SessionLifecycleFSM invariants (blocks illegal transitions & recording during calibration)
    var sfsm = SessionLifecycleFSM()
    let ill1 = sfsm.send(.scheduleEnding(stopAtJamSec: 5.0)) // illegal from idle
    let ok1 = sfsm.send(.beginNoiseCalibration)
    let recDuringCal = sfsm.isRecordingAllowed
    let ok2 = sfsm.send(.freezeNoiseBeginCountIn)
    let ok3 = sfsm.send(.beginTapCapture)
    let ok4 = sfsm.send(.finishCalibration)
    let ok5 = sfsm.send(.startJam(startHostSec: 100.0))
    let recDuringJam = sfsm.isRecordingAllowed
    let ok6 = sfsm.send(.stop(reason: "done"))
    let afterStop = sfsm.send(.startJam(startHostSec: 200.0)) // terminal!
    check(!ill1 && ok1 && !recDuringCal && ok2 && ok3 && ok4 && ok5 && recDuringJam && ok6 && !afterStop,
          "4. SessionLifecycleFSM invariants (rejected illegal & terminal transitions, gated recording)")

    // 5) PlayerActivityFSM silence hysteresis + stale role reset after >=450ms silence
    var afsm = PlayerActivityFSM()
    _ = afsm.step(timeSec: 0.10, fastEnergy: 0.12, silenceThresh: 0.01, newOnset: true)
    let sAttack = afsm.state
    let sSust = afsm.step(timeSec: 0.60, fastEnergy: 0.08, silenceThresh: 0.01, newOnset: false).state
    var clearedRole = false
    for k in 0..<70 {
        let step = afsm.step(timeSec: 0.65 + Double(k) * 0.012, fastEnergy: 0.001, silenceThresh: 0.01, newOnset: false)
        if step.shouldClearStaleRoleHistory { clearedRole = true }
    }
    check(sAttack.label == "attacking" && sSust.isHeldSustain && afsm.state.isSilent && clearedRole,
          "5. PlayerActivityFSM transitions (attacking -> sustaining -> silent + cleared stale role history)")

    // 6) ArrangementFSM & BarPhaseFSM: sticky manual breakdown (no bogus slam_in!), Tier-0 drums-only, AND full accompaniment on frame jump!
    let brain = LiveBandBrain(bpm: 120.0, style: .funk, rootMidi: 36, keyName: "Cm")
    brain.scheduleOpeningBar()
    let preSummary = BarSummary(barIdx: 0, onsetCount: 10, activeRatio: 0.9, heldRatio: 0.0, meanEnergy: 0.08, dominantRole: "comping", accents: [Double](repeating: 0.5, count: 16), meanOffsetMs: -9.5, lickNotes: [], riffSimilarityPrev: 0.8)
    brain.onBarComplete(preSummary)
    let bMsg = brain.requestBreakdown(nowJamSec: 0.5) // targets Bar 2 (idx 1)
    brain.ensureBarScheduledAhead(forNowJamSec: 1.9, lookaheadSec: 0.16, maxBars: 4) // schedules Bar 1 as breakdown
    let bar1Events = brain.allScheduledEvents.filter { $0.barIdx == 1 }
    let tier0OnlyDrums = !bar1Events.isEmpty && !bar1Events.contains { $0.track != "drums" }
    // Now advance lookahead to Bar 2 WITHOUT a Bar-1 summary -> MUST NOT invent a bogus slam_in!
    brain.ensureBarScheduledAhead(forNowJamSec: 3.9, lookaheadSec: 0.16, maxBars: 4)
    let bar2NoBogusSlam = (brain.decisions.last?.mode == "breakdown")
    check(tier0OnlyDrums && bar2NoBogusSlam && bMsg.contains("Bar 2"),
          "6. ArrangementFSM sticky manual breakdown (Tier-0 drums-only + no bogus pre-evidence slam_in)")

    // 7) Logical-slot Beat-2 replacement removes early-nudged (-10ms) baseline hats cleanly (ZERO duplicates!)
    let b2 = LiveBandBrain(bpm: 120.0, style: .funk, rootMidi: 36, keyName: "Cm")
    b2.scheduleOpeningBar()
    // Feed negative meanOffsetMs (-40ms -> -10ms phase nudge!) so baseline Beat-2 hat sits at t = 2.490s
    let earlySum = BarSummary(barIdx: 0, onsetCount: 10, activeRatio: 0.9, heldRatio: 0.0, meanEnergy: 0.07, dominantRole: "comping", accents: [0.8,0,0,0, 0.8,0,0,0, 0.8,0,0.8,0, 0.8,0,0.8,0], meanOffsetMs: -40.0, lickNotes: [], riffSimilarityPrev: 0.9)
    b2.onBarComplete(earlySum)
    b2.ensureBarScheduledAhead(forNowJamSec: 1.90, lookaheadSec: 0.16, maxBars: 4)
    // Trigger silent space on Bar 1 -> riff quote replaces logicalSlot >= 4 cleanly!
    for k in 0..<20 {
        let bt = 0.05 + Double(k) * 0.035
        let ef = EarFrame(timeSec: 2.0 + bt * 0.5, barIdx: 1, beatInBar: bt, slot16: Int(bt * 4), rmsDb: -60, fastEnergy: 0.001, slowEnergy: 0.002, activityState: .silent(sinceSec: 2.0), onset: false, onsetStrength: 0, brightness: 0, f0Hz: 0, f0Midi: nil, f0Conf: 0, role: "silent")
        b2.onFrame(ef, nowJamSec: 2.0 + bt * 0.5)
    }
    let bar1Slot4CHH = b2.allScheduledEvents.filter { $0.barIdx == 1 && $0.logicalSlot == 4 && $0.note == GMDrum.closedHat }
    let bar1Slot4Toms = b2.allScheduledEvents.filter { $0.barIdx == 1 && $0.logicalSlot == 4 && $0.note == GMDrum.hiTom }
    check(bar1Slot4CHH.isEmpty && bar1Slot4Toms.count == 1,
          "7. Logical-slot Beat-2 replacement stripped early-nudged CHH (chh=\(bar1Slot4CHH.count), tom=\(bar1Slot4Toms.count))")

    // 8) Frame jump preserves FULL accompaniment (drums + bass + keys, not hats alone!)
    let b3 = LiveBandBrain(bpm: 120.0, style: .funk, rootMidi: 36, keyName: "Cm")
    b3.scheduleOpeningBar()
    b3.onBarComplete(preSummary)
    b3.ensureBarScheduledAhead(forNowJamSec: 1.90, lookaheadSec: 0.16, maxBars: 4)
    let efJump = EarFrame(timeSec: 2.45, barIdx: 1, beatInBar: 0.90, slot16: 3, rmsDb: -18, fastEnergy: 0.08, slowEnergy: 0.06, activityState: .attacking(lastOnsetSec: 2.4), onset: false, onsetStrength: 0, brightness: 0.5, f0Hz: 0, f0Midi: nil, f0Conf: 0, role: "comping")
    b3.onFrame(efJump, nowJamSec: 2.45)
    let b3Beats24 = b3.allScheduledEvents.filter { $0.barIdx == 1 && $0.logicalSlot >= 4 }
    let hasAll3 = b3Beats24.contains { $0.track == "drums" } && b3Beats24.contains { $0.track == "bass" } && b3Beats24.contains { $0.track == "keys" }
    check(hasAll3, "8. Frame-jump baseline preserves FULL accompaniment (drums+bass+keys in beats 2-4)")

    // 9) Unified Blues triplet shuffle grid: offbeat at 66.7% has ~0ms offset (not -67ms!)
    let bluesGrid = GrooveGrid(style: .blues, bpm: 80.0)
    let offbeatPos = (2.0 / 3.0) * bluesGrid.beatSec
    let (bslot, boff) = bluesGrid.nearestSlot(barPosSec: offbeatPos)
    check(bslot == 2 && abs(boff) < 1.0, String(format: "9. Unified Blues shuffle grid: slot=%d offset=%.2f ms (0ms bias)", bslot, boff))

    // 10) MidiVoiceLedger + StudioDrumRack pending cancellation + Late 'E' cue full 2.75s crash tail
    var ledger = MidiVoiceLedger()
    _ = ledger.beginSounding(track: "bass", pitch: 36, noteId: 1)
    let retrigger = ledger.beginSounding(track: "bass", pitch: 36, noteId: 2)
    let staleRelease = ledger.releaseIfOwner(track: "bass", pitch: 36, noteId: 1)
    let validRelease = ledger.releaseIfOwner(track: "bass", pitch: 36, noteId: 2)
    // Verify StudioDrumRack cancels an already-handed-off hit inside the 45ms window!
    var rackCancelOK = true
    if let kitURL = LiveJamEngine.resolveStudioKitURL() {
        let testRack = StudioDrumRack(sampleRate: 48000)
        if testRack.loadKit(directory: kitURL) {
            testRack.scheduleTrigger(note: GMDrum.closedHat, velocity: 100, atHostSec: 10.005, barIdx: 1, logicalSlot: 4)
            testRack.cancelBarSlice(barIdx: 1, fromSlot: 4)
            var outL = [Float](repeating: 0, count: 512)
            var outR = [Float](repeating: 0, count: 512)
            testRack.renderInto(left: &outL, right: &outR, frames: 512, quantumStartHostSec: 10.000)
            let maxPk = outL.map { abs($0) }.max() ?? 0
            rackCancelOK = (maxPk == 0.0)
        }
    }
    _ = b3.requestEnding(nowJamSec: 3.85)
    let endHit = b3.allScheduledEvents.last?.timeSec ?? 0
    let stopT = b3.endingStopTimeSec ?? 0
    check(retrigger && !staleRelease && validRelease && rackCancelOK && endHit >= 3.97 && (stopT - endHit) >= 2.70,
          String(format: "10. MidiVoiceLedger + RackCancel + late 'E' cue (rackCancel=%@, tail=%.2fs)", rackCancelOK ? "OK" : "FAIL", stopT - endHit))

    // 11) Full Orchestra ("Chicago" D -> Am -> C -> G) 5-bus EXS graph + headroom verification!
    do {
        let orchEng = LiveJamEngine()
        _ = try orchEng.setupAudio(recordDir: nil, style: .orchestra, attachMicTap: false)
        let (orchOk, _) = orchEng.verifyAudioGraphRouting()
        // Logic's EXS orchestra when it is installed, Apple's GM bank otherwise: both are a complete 5-bus orchestra.
        let hornsLabel = orchEng.hornsSourceLabel
        let labelsOk = orchEng.keysSourceLabel.contains("String")
            && (hornsLabel.contains("French Horns") || hornsLabel.contains("GM Brass"))
            && orchEng.windsSourceLabel.contains("Flute")
        let orchLabels = "\(orchEng.keysSourceLabel) + \(hornsLabel) + \(orchEng.windsSourceLabel)"
        orchEng.stop(reason: "self_test_orchestra")

        let orchBrain = LiveBandBrain(bpm: 126.0, style: .orchestra, rootMidi: 38, keyName: "D")
        orchBrain.scheduleOpeningBar()
        let climaxSum = BarSummary(barIdx: 0, onsetCount: 12, activeRatio: 0.92, heldRatio: 0.0, meanEnergy: 0.09, dominantRole: "lead", accents: [0.8,0,0.6,0, 0.8,0,0.6,0, 0.8,0,0.6,0, 0.8,0,0.6,0], meanOffsetMs: 0.0, lickNotes: [], riffSimilarityPrev: 0.8)
        orchBrain.onBarComplete(climaxSum)
        for b in 1..<4 {
            orchBrain.ensureBarScheduledAhead(forNowJamSec: Double(b) * orchBrain.barSec - 0.1, lookaheadSec: 0.16, maxBars: 4)
        }
        let hasWinds = orchBrain.allScheduledEvents.contains { $0.track == "winds" }
        let hasHorns = orchBrain.allScheduledEvents.contains { $0.track == "horns" }
        let hasStrings = orchBrain.allScheduledEvents.contains { $0.track == "keys" }
        let peak = try renderOfflineStudioMix(guitarSamples: [], guitarSampleRate: 48000, events: orchBrain.allScheduledEvents, style: .orchestra, durationSec: 4.0 * orchBrain.barSec, outURL: nil).bandPeak
        check(orchOk && labelsOk && hasWinds && hasHorns && hasStrings && peak > 0.08 && peak <= 1.01,
              String(format: "11. Full Orchestra 5-bus (%@): peak=%.3f (<=1.01)", orchLabels, peak))
    } catch {
        check(false, "11. Full Orchestra verification failed: \(error)")
    }

    // 12) Custom ChordChart engine: slash chords (D/F#), split bars (Dm7 G7), '%' repeats & Beat-3 bass/harmony switch!
    let parsedChart = ChordChart.parse("D/F# | % | Dm7 G7 | Cmaj7")
    let chartBarsOK = (parsedChart?.bars.count == 4 &&
                       parsedChart?.bar(at: 0).first.bassPC == 6 &&
                       parsedChart?.bar(at: 1).first.displayName == "D/F#" &&
                       parsedChart?.bar(at: 2).second?.displayName == "G7")
    var splitChangeOK = false
    if let chart = parsedChart {
        let cb = LiveBandBrain(bpm: 120.0, style: .orchestra, rootMidi: 38, keyName: "D", chordChart: chart)
        cb.scheduleOpeningBar()
        let actSum = BarSummary(barIdx: 0, onsetCount: 10, activeRatio: 0.9, heldRatio: 0.0, meanEnergy: 0.07, dominantRole: "comping", accents: [Double](repeating: 0.5, count: 16), meanOffsetMs: 0.0, lickNotes: [], riffSimilarityPrev: 0.8)
        cb.onBarComplete(actSum)
        for b in 1..<4 { cb.ensureBarScheduledAhead(forNowJamSec: Double(b) * cb.barSec - 0.1, lookaheadSec: 0.16, maxBars: 4) }
        // Bar index 2 is "Dm7 G7": slot 0 bass should be D (PC 2), slot 8 bass should switch to G (PC 7)!
        let b2Slot0Bass = cb.allScheduledEvents.first { $0.barIdx == 2 && $0.logicalSlot == 0 && $0.track == "bass" }
        let b2Slot8Bass = cb.allScheduledEvents.first { $0.barIdx == 2 && $0.logicalSlot == 8 && $0.track == "bass" }
        splitChangeOK = (b2Slot0Bass.map { Int($0.note) % 12 == 2 } ?? false) &&
                        (b2Slot8Bass.map { Int($0.note) % 12 == 7 } ?? false)
    }
    check(chartBarsOK && splitChangeOK, "12. Custom ChordChart engine (slash D/F#, '%' repeat, split-bar Dm7->G7 Beat-3 switch)")

    // 13) 100% On-Device Audio Chord Detector recovers D | Am | C | G from Chicago dry acoustic guitar fixture!
    let chicagoFixture = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("fixtures/chicago_acoustic_d_126bpm.wav")
    if FileManager.default.fileExists(atPath: chicagoFixture.path) {
        do {
            let audio = try loadMonoAudioBounded(url: chicagoFixture, maxDurationSec: AudioImportLimits.chordDetectMaxSec)
            let got = ChordChart.detect(fromMono: audio.samples, sampleRate: audio.sampleRate, bpm: 126.0)?.chart.summaryString ?? "(nothing detected)"
            check(got == "D | Am | C | G", "13. On-Device Audio Chord Detector (Chicago dry acoustic -> '\(got)')")
        } catch {
            check(false, "13. On-Device Audio Chord Detector failed: \(error.localizedDescription)")
        }
    } else {
        skip("13. On-Device Audio Chord Detector (fixtures/chicago_acoustic_d_126bpm.wav not found; run from the repo root)")
    }

    // 14) Smart Bluetooth-mic avoidance (AirPods default input -> Mac Built-In Mic / USB interface!)
    let fakeDevices = [
        AudioInputDeviceInfo(id: 10, name: "AirPods Pro", isBluetooth: true, isBuiltIn: false, isVirtual: false, isHardwareInterface: false, isSystemDefault: true),
        AudioInputDeviceInfo(id: 20, name: "MacBook Pro Microphone", isBluetooth: false, isBuiltIn: true, isVirtual: false, isHardwareInterface: false, isSystemDefault: false),
    ]
    let (autoPicked, avoided) = resolvePreferredInputDevice(devices: fakeDevices, requestedID: nil)
    let (manualPicked, avoidedManual) = resolvePreferredInputDevice(devices: fakeDevices, requestedID: 10)
    let realInputs = listAudioInputDevices()
    check(autoPicked?.id == 20 && avoided == "AirPods Pro" && manualPicked?.id == 10 && avoidedManual == nil && !realInputs.isEmpty,
          "14. Smart BT-mic avoidance (AirPods -> \(autoPicked?.name ?? "nil") | real inputs found=\(realInputs.count))")

    // 15) Guaranteed Nod/Answer cue + Orchestra Bar-1 5-bus presence (Horns + Flute audible from Bar 1!)
    let nodBrain = LiveBandBrain(bpm: 126.0, style: .orchestra, rootMidi: 38, keyName: "D")
    nodBrain.scheduleOpeningBar()
    let bar0HasHorns = nodBrain.allScheduledEvents.contains { $0.barIdx == 0 && $0.track == "horns" }
    let bar0HasWinds = nodBrain.allScheduledEvents.contains { $0.barIdx == 0 && $0.track == "winds" }
    _ = nodBrain.requestNodAnswer(nowJamSec: 0.8) // Locks featured answer for Bar 2 (idx 1)
    nodBrain.ensureBarScheduledAhead(forNowJamSec: nodBrain.barSec - 0.1, lookaheadSec: 0.16, maxBars: 4)
    let bar1NodFlute = nodBrain.allScheduledEvents.filter { $0.barIdx == 1 && $0.track == "winds" && $0.logicalSlot >= 4 }.count
    let bar1NodMode = nodBrain.decisions.last?.mode ?? ""
    check(bar0HasHorns && bar0HasWinds && bar1NodFlute >= 4 && bar1NodMode == "lick_answer",
          "15. Guaranteed Nod cue & Bar-1 5-bus Orchestra (bar1Horns=\(bar0HasHorns), bar1Flute=\(bar0HasWinds), nodFluteNotes=\(bar1NodFlute))")

    // 16) Council v2 PolyphonicGuitarTracker: SuperFlux + Staged Differential Power locks 134ms pluck over ringing bass!
    let polyTest = PolyphonicGuitarTracker(sampleRate: 48000.0, noiseFloorRMS: 0.008)
    let srPoly = 48000.0
    let totalPolyN = Int(0.80 * srPoly)
    var polyWave = [Float](repeating: 0, count: totalPolyN)
    for i in 0..<totalPolyN {
        let t = Double(i) / srPoly
        var v = 0.0
        // Ringing bass D3 (146.83 Hz = MIDI 50) plucked at t=0.10s
        if t >= 0.10 {
            let dt = t - 0.10
            let env = min(1.0, dt / 0.004) * exp(-dt * 2.2)
            v += env * (0.28 * sin(2 * .pi * 146.83 * dt) + 0.22 * sin(2 * .pi * 293.66 * dt) + 0.14 * sin(2 * .pi * 440.49 * dt) + 0.08 * sin(2 * .pi * 587.33 * dt))
        }
        // High F#4 (369.99 Hz = MIDI 66) plucked at t=0.25s over ringing D3, then RE-PLUCKED 134ms later at t=0.384s!
        // Include realistic 6-harmonic acoustic string overtones (damping the prior vibration on re-pluck!)
        let activeF4Onset: Double? = (t >= 0.384) ? 0.384 : ((t >= 0.25) ? 0.25 : nil)
        if let onsetT = activeF4Onset {
            let dt = t - onsetT
            let env = min(1.0, dt / 0.0025) * exp(-dt * 6.5)
            for h in 1...6 {
                let amp = 0.30 / Double(h)
                v += env * amp * sin(2 * .pi * 369.99 * Double(h) * dt)
            }
        }
        polyWave[i] = Float(v)
    }
    var polyMidis: [Int] = []
    polyWave.withUnsafeBufferPointer { ptr in
        for ev in polyTest.processSamples(ptr) {
            if case .noteOn(_, let m, _, _, _) = ev.kind { polyMidis.append(m) }
        }
    }
    let foundD3 = polyMidis.contains(50)
    let foundTwoFS4 = polyMidis.filter { $0 == 66 }.count >= 2
    check(foundD3 && foundTwoFS4, "16. Council v2 PolyphonicGuitarTracker (D3 + 134ms F#4 repeat over drone: midis=\(polyMidis))")

    // 17) RealtimeMicRingBuffer: wrap-around, multi-channel / interleaved / integer mixdown, overrun drop,
    //     and the hop clock's timestamp-discontinuity resync + non-finite sample sanitizing.
    do {
        let ring = RealtimeMicRingBuffer(capacity: 1024)
        let rampA = (0..<700).map { Float($0) }
        let rampB = (700..<1400).map { Float($0) }
        pushTestAudio(ring, channels: [rampA], interleaved: false, format: .float32, endHostSec: 10.0)
        let d1 = drainAll(ring)
        pushTestAudio(ring, channels: [rampB], interleaved: false, format: .float32, endHostSec: 10.0 + 700.0 / 48000.0) // 700 + 700 > 1024: wraps
        let d2 = drainAll(ring)
        let wrapOK = d1.samples == rampA && d2.samples == rampB && abs(d2.start - 10.0) < 1e-9

        func mixed<T>(_ channels: [[T]], interleaved: Bool, _ format: MicSampleFormat) -> [Float] {
            pushTestAudio(ring, channels: channels, interleaved: interleaved, format: format, endHostSec: 20.0)
            return drainAll(ring).samples
        }
        func allNear(_ xs: [Float], _ target: Float, count: Int) -> Bool {
            xs.count == count && xs.allSatisfy { abs($0 - target) < 1e-6 }
        }
        let n = 64
        // A guitar on Input 2 of a stereo interface (Input 1 silent) must be heard, not dropped.
        let i16Inter = mixed([[Int16](repeating: 0, count: n), [Int16](repeating: 16384, count: n)], interleaved: true, .int16)
        let f32Planar = mixed([[Float](repeating: 0.2, count: n), [Float](repeating: 0.6, count: n)], interleaved: false, .float32)
        let f32Inter = mixed([[Float](repeating: 0.0, count: n), [Float](repeating: 0.5, count: n)], interleaved: true, .float32)
        let i32Planar = mixed([[Int32](repeating: 0, count: n), [Int32](repeating: 1 << 30, count: n)], interleaved: false, .int32)
        let i16Mono = mixed([[Int16](repeating: 8192, count: n)], interleaved: true, .int16)
        let mixOK = allNear(i16Inter, 0.5, count: n) && allNear(f32Planar, 0.6, count: n) && allNear(f32Inter, 0.5, count: n)
            && allNear(i32Planar, 0.5, count: n) && allNear(i16Mono, 0.25, count: n)

        let small = RealtimeMicRingBuffer(capacity: 1024)
        let block600 = [Float](repeating: 0.1, count: 600)
        let block100 = [Float](repeating: 0.3, count: 100)
        pushTestAudio(small, channels: [block600], interleaved: false, format: .float32, endHostSec: 1.0)
        pushTestAudio(small, channels: [block600], interleaved: false, format: .float32, endHostSec: 1.1) // does not fit: dropped whole
        pushTestAudio(small, channels: [block100], interleaved: false, format: .float32, endHostSec: 1.2) // still dropping until drained empty
        let afterOverrun = drainAll(small)
        pushTestAudio(small, channels: [block100], interleaved: false, format: .float32, endHostSec: 1.3)
        let recovered = drainAll(small)
        let overrunOK = afterOverrun.samples == block600 && small.droppedFrames.load(ordering: .relaxed) == 700 && recovered.samples == block100

        let sr = 48000.0
        var clock = HopTimeline()
        let anchor = clock.align(bufStartSec: 5.0, pendingSamples: 0, sampleRate: sr)
        _ = clock.advance(hopSamples: 512, sampleRate: sr)
        let expectedNext = 5.0 + 768.0 / sr
        let jitter = clock.align(bufStartSec: expectedNext + 0.003, pendingSamples: 256, sampleRate: sr) // 3ms callback jitter
        let jump = clock.align(bufStartSec: 6.5, pendingSamples: 256, sampleRate: sr, discontinuity: true)                    // ~1.48s of dropped audio
        let hopEnd = clock.advance(hopSamples: 512, sampleRate: sr)
        let resyncOK = anchor == nil && jitter == nil && abs((jump ?? 0) - (6.5 - expectedNext)) < 1e-9
            && clock.resyncCount == 1 && abs(hopEnd - (6.5 + 512.0 / sr)) < 1e-9

        var dirty: [Float] = [1.0, .nan, .infinity, -.infinity, 0.5]
        let replaced = dirty.withUnsafeMutableBufferPointer { sanitizeNonFiniteSamples($0) }
        let sanitizeOK = replaced == 3 && dirty == [1.0, 0.0, 0.0, 0.0, 0.5]

        check(wrapOK && mixOK && overrunOK && resyncOK && sanitizeOK,
              "17. Mic ring buffer + hop clock (wrap=\(wrapOK), channelMix=\(mixOK), overrunDrop=\(overrunOK), timestampResync=\(resyncOK), NaN-sanitize=\(sanitizeOK))")
    }

    // 18) Strict chord grammar: 6/9 is not a slash chord, capital M is major, unicode accidentals, garbage and
    //     malformed bars are rejected, a lone split bar round-trips, and silence never becomes a chart.
    do {
        let c69 = ChordSymbol.parse("C6/9")
        let c69e = ChordSymbol.parse("C6/9/E")
        let slashOK = c69?.rootPC == 0 && c69?.bassPC == 0 && c69?.quality == .major6
            && c69e?.rootPC == 0 && c69e?.bassPC == 4
        let qualityOK = ChordSymbol.parse("CM7")?.quality == .major7 && ChordSymbol.parse("Cm7")?.quality == .minor7
            && ChordSymbol.parse("CM")?.quality == .major && ChordSymbol.parse("AmMaj7")?.quality == .minorMajor7
            && ChordSymbol.parse("AmMaj7")?.rootPC == 9 && ChordSymbol.parse("Cadd11")?.quality == .major
        let b7b5 = ChordSymbol.parse("Bm7♭5")
        let unicodeOK = b7b5?.rootPC == 11 && b7b5?.quality == .halfDim && ChordSymbol.parse("F♯m")?.rootPC == 6
            && ChordSymbol.parse("F♯m")?.quality == .minor
        let garbageOK = ChordSymbol.parse("Ambanana") == nil && ChordSymbol.parse("Cfoo7bar") == nil
            && ChordSymbol.parse("H7") == nil && ChordSymbol.parse("") == nil
        let barsOK = ChordChart.parse("D | | G") == nil && ChordChart.parse("C D E | F") == nil
            && ChordChart.parse("C | % | G")?.bars.count == 3 && ChordChart.parse("| C | G |")?.bars.count == 2
        let split = ChordChart.parse("Dm7 G7 |")
        let roundTrip = split.flatMap { ChordChart.parse($0.summaryString) }
        let roundTripOK = split?.bars.count == 1 && split?.bars.first?.second?.rootPC == 7 && roundTrip?.bars == split?.bars
        let silenceOK = ChordChart.detect(fromMono: [Float](repeating: 0, count: 48000 * 8), sampleRate: 48000, bpm: 120) == nil
            && ChordChart.detect(fromMono: [Float](repeating: 0.2, count: 100), sampleRate: 48000, bpm: 120) == nil
            && ChordChart.detect(fromMono: [0.1, 0.2], sampleRate: 48000, bpm: 0) == nil
            && ChordChart.detect(fromMono: [], sampleRate: 48000, bpm: 120) == nil
        check(slashOK && qualityOK && unicodeOK && garbageOK && barsOK && roundTripOK && silenceOK,
              "18. Strict chord grammar (6/9-slash=\(slashOK), qualities=\(qualityOK), unicode=\(unicodeOK), garbage=\(garbageOK), bars=\(barsOK), splitRoundTrip=\(roundTripOK), silence=\(silenceOK))")
    }

    // 19) JITMPECore hardening: corrupt / truncated weights and impossible sample rates fail the init instead of
    //     trapping or running on NaN; out-of-range delay indices read as "nothing there".
    if let weightsURL = JITMPECore.resolveWeightsURL(), let weightData = try? Data(contentsOf: weightsURL), weightData.count > 8192 {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("livejam_selftest_\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let ratesOK = [44100.0, 48000.0, 88200.0, 96000.0].allSatisfy { JITMPECore(sampleRate: $0, weightsURL: weightsURL) != nil }
        let badRatesOK = [0.0, -48000.0, 100.0, 1e9, Double.nan, Double.infinity].allSatisfy { JITMPECore(sampleRate: $0, weightsURL: weightsURL) == nil }

        let truncatedURL = tmpDir.appendingPathComponent("truncated.bin")
        let nanURL = tmpDir.appendingPathComponent("nan.bin")
        var nanData = weightData
        withUnsafeBytes(of: Float.nan.bitPattern) { nanData.replaceSubrange((12 + 4 * 1000)..<(12 + 4 * 1001), with: $0) }
        let wroteFixtures = (try? weightData.prefix(weightData.count / 2).write(to: truncatedURL)) != nil
            && (try? nanData.write(to: nanURL)) != nil
        let truncatedOK = wroteFixtures && JITMPECore(sampleRate: 48000.0, weightsURL: truncatedURL) == nil
        let nanOK = wroteFixtures && JITMPECore(sampleRate: 48000.0, weightsURL: nanURL) == nil
        let missingOK = JITMPECore(sampleRate: 48000.0, weightsURL: tmpDir.appendingPathComponent("absent.bin")) == nil

        var delayOK = false
        if let core = JITMPECore(sampleRate: 48000.0, weightsURL: weightsURL) {
            delayOK = core.calibratedPresence(midi: 60, delayIdx: JITMPECore.numDelays) == -10.0
                && core.calibratedPresence(midi: 60, delayIdx: -1) == -10.0
                && core.onsetProbability(midi: 60, delayIdx: JITMPECore.numOnsetDelays) == 0.0
                && core.onsetProbability(midi: 60, delayIdx: -7) == 0.0
                && core.calibratedPresence(midi: 60, delayIdx: 0).isFinite
        }
        check(ratesOK && badRatesOK && truncatedOK && nanOK && missingOK && delayOK,
              "19. JITMPECore hardening (44.1/48/88.2/96k=\(ratesOK), badRates=\(badRatesOK), truncated=\(truncatedOK), NaN-weight=\(nanOK), missing=\(missingOK), delayIdx=\(delayOK))")
    } else {
        skip("19. JITMPECore hardening (neural weights file not found)")
    }

    // 20) Brain harmony: a Nod answer in a split bar plays each half over ITS chord, the Orchestra ending flute
    //     is consonant with the tonic, and a cue after the ending cannot arm anything.
    do {
        var splitNodOK = true
        var splitDetail = ""
        for st in [JamStyle.funk, .orchestra] {
            guard let chart = ChordChart.parse("C | C F# | G") else { splitNodOK = false; break }
            let nb = LiveBandBrain(bpm: 120.0, style: st, rootMidi: 36, keyName: "C", chordChart: chart)
            nb.scheduleOpeningBar()
            _ = nb.requestNodAnswer(nowJamSec: 0.8)
            nb.ensureBarScheduledAhead(forNowJamSec: nb.barSec - 0.1, lookaheadSec: 0.16, maxBars: 4)
            let bar1 = nb.allScheduledEvents.filter { $0.barIdx == 1 && $0.track != "drums" }
            let beat2 = bar1.filter { $0.logicalSlot >= 4 && $0.logicalSlot < 8 }
            let secondHalf = bar1.filter { $0.logicalSlot >= 8 && $0.logicalSlot < 16 }
            // F# major = {F#, A#, C#}: none of it may sound on beat 2, which still belongs to C.
            let beat2Clean = !beat2.isEmpty && !beat2.contains { [6, 10, 1].contains(Int($0.note) % 12) }
            let lateFollows = secondHalf.contains { Int($0.note) % 12 == 6 }
            if !(beat2Clean && lateFollows) {
                splitNodOK = false
                splitDetail = " \(st.rawValue): beat2=\(beat2.map { Int($0.note) % 12 }) late=\(secondHalf.map { Int($0.note) % 12 })"
            }
        }

        var fluteOK = true
        let endingCases: [(root: Int, key: String, chart: String?)] = [(38, "D", nil), (45, "Am", nil), (38, "D", "D | Am | C | G"), (45, "Am", "Am | F | C | G")]
        for c in endingCases {
            let eb = LiveBandBrain(bpm: 126.0, style: .orchestra, rootMidi: c.root, keyName: c.key, chordChart: c.chart.flatMap { ChordChart.parse($0) })
            eb.scheduleOpeningBar()
            _ = eb.requestEnding(nowJamSec: 0.5)
            let flute = eb.allScheduledEvents.filter { $0.track == "winds" && $0.logicalSlot == 99 }
            let consonant = flute.allSatisfy { [0, 7].contains(((Int($0.note) - c.root) % 12 + 12) % 12) }
            if flute.isEmpty || !consonant { fluteOK = false }
        }

        let gb = LiveBandBrain(bpm: 120.0, style: .funk, rootMidi: 36, keyName: "Cm")
        gb.scheduleOpeningBar()
        _ = gb.requestEnding(nowJamSec: 0.5)
        let eventsAfterEnding = gb.allScheduledEvents.count
        let transitionsAfterEnding = gb.transitions.count
        let lateBreakdown = gb.requestBreakdown(nowJamSec: 0.6)
        let lateNod = gb.requestNodAnswer(nowJamSec: 0.6)
        let guardOK = lateBreakdown == "Ending already scheduled" && lateNod == "Ending already scheduled"
            && gb.allScheduledEvents.count == eventsAfterEnding && gb.transitions.count == transitionsAfterEnding && gb.endingCompleted
        check(splitNodOK && fluteOK && guardOK,
              "20. Brain harmony (splitBarNod=\(splitNodOK)\(splitDetail), endingFluteConsonant=\(fluteOK), postEndingCueGuard=\(guardOK))")
    }

    // 21) Mute invariants: muting a track leaves no ledger entry behind; StudioDrumRack fades (never hard-cuts)
    //     on reset and can always be told to cancel, even with its trigger queue full.
    do {
        var ml = MidiVoiceLedger()
        _ = ml.beginSounding(track: "keys", pitch: 60, noteId: 1)
        _ = ml.beginSounding(track: "keys", pitch: 64, noteId: 2)
        _ = ml.beginSounding(track: "bass", pitch: 36, noteId: 3)
        let soundedBefore = ml.stats.soundedCount
        ml.recordSounded() // a studio drum one-shot: counted, never a held voice
        let drained = ml.drainAllActive(forTrack: "keys").map { $0.pitch }.sorted()
        let ledgerOK = drained == [60, 64] && ml.activePitches(forTrack: "keys").isEmpty
            && ml.activePitches(forTrack: "bass") == [36] && ml.activePitches(forTrack: "drums").isEmpty
            && !ml.releaseIfOwner(track: "keys", pitch: 60, noteId: 1) && ml.releaseIfOwner(track: "bass", pitch: 36, noteId: 3)
            && ml.stats.soundedCount == soundedBefore + 1

        let rack = StudioDrumRack(sampleRate: 48000)
        if let kitURL = LiveJamEngine.resolveStudioKitURL(), rack.loadKit(directory: kitURL) {
            let frames = 512
            var l = [Float](repeating: 0, count: frames)
            var r = [Float](repeating: 0, count: frames)
            func renderPeak(from: Int = 0, to: Int = frames, host: Double? = nil) -> Float {
                rack.renderInto(left: &l, right: &r, frames: frames, quantumStartHostSec: host)
                return (from..<to).map { max(abs(l[$0]), abs(r[$0])) }.max() ?? 0
            }
            rack.trigger(note: GMDrum.crash, velocity: 120)
            let ringing = renderPeak()
            rack.resetAllVoices()
            let fadeHead = renderPeak(from: 0, to: 48)      // first 1ms after the reset: still sounding (a fade, not a cut)
            _ = renderPeak()
            let fadedOut = renderPeak()                      // 21-32ms later: gone
            let chokeOK = ringing > 0.01 && fadeHead > 0.0 && fadedOut < 1e-4

            // Fill the trigger queue past its cap with far-future hits, then cancel them: the cancel must get through.
            for _ in 0..<200 {
                rack.scheduleTrigger(note: GMDrum.snare, velocity: 110, atHostSec: 500.004, barIdx: 7, logicalSlot: 4)
            }
            rack.cancelBarSlice(barIdx: 7, fromSlot: 0)
            let canceledPeak = renderPeak(host: 500.000)
            let cancelOK = canceledPeak == 0.0
            check(ledgerOK && chokeOK && cancelOK,
                  String(format: "21. Mute/choke invariants (ledgerDrain=%@, rackFade=%@ [ring %.3f -> head %.4f -> tail %.6f], cancelAtQueueCap=%@)",
                         "\(ledgerOK)", "\(chokeOK)", ringing, fadeHead, fadedOut, "\(cancelOK)"))
        } else {
            check(ledgerOK, "21. Mute invariants (ledgerDrain=\(ledgerOK); StudioDrumRack half not run: SoCal kit not found)")
        }
    }

    // 22) loadMonoAudioBounded: the one safe decoder. Valid stereo file -> mono mixdown, duration cap honoured,
    //     empty / zero-frame / missing / non-audio files throw instead of trapping.
    do {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("livejam_selftest_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44100.0, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        ]
        let stereoURL = tmpDir.appendingPathComponent("stereo.wav")
        let zeroFrameURL = tmpDir.appendingPathComponent("zero_frames.wav")
        let frames = 44100
        do {
            let f = try AVAudioFile(forWriting: stereoURL, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            guard let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(frames)), let ch = b.floatChannelData else {
                throw NSError(domain: "selftest", code: 22)
            }
            b.frameLength = AVAudioFrameCount(frames)
            for i in 0..<frames { ch[0][i] = 0.0; ch[1][i] = 0.5 } // "guitar on the right channel only"
            try f.write(from: b)
            _ = try AVAudioFile(forWriting: zeroFrameURL, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        }
        let emptyURL = tmpDir.appendingPathComponent("empty.wav")
        let textURL = tmpDir.appendingPathComponent("notes.wav")
        try Data().write(to: emptyURL)
        try Data("this is not audio".utf8).write(to: textURL)

        let full = try loadMonoAudioBounded(url: stereoURL)
        let fullOK = full.samples.count == frames && full.sampleRate == 44100.0 && !full.truncated
            && full.samples.allSatisfy { abs($0 - 0.25) < 1e-3 }
        let capped = try loadMonoAudioBounded(url: stereoURL, maxDurationSec: 0.25)
        let capOK = capped.samples.count == 11025 && capped.truncated
        func throwsCleanly(_ url: URL) -> Bool {
            do { _ = try loadMonoAudioBounded(url: url); return false } catch { return true }
        }
        let rejectOK = throwsCleanly(emptyURL) && throwsCleanly(zeroFrameURL) && throwsCleanly(textURL)
            && throwsCleanly(tmpDir.appendingPathComponent("does_not_exist.wav"))
        let resampleOK = try resampleMonoTo48k([], fromRate: 44100).isEmpty && (try? resampleMonoTo48k([0.1, 0.2], fromRate: 0)) == nil
            && abs(resampleMonoTo48k(full.samples, fromRate: 44100).count - 48000) <= 64
        check(fullOK && capOK && rejectOK && resampleOK,
              "22. loadMonoAudioBounded (stereoMixdown=\(fullOK), durationCap=\(capOK), bad files rejected=\(rejectOK), safeResample=\(resampleOK))")
    } catch {
        check(false, "22. loadMonoAudioBounded setup failed: \(error)")
    }

    // 23) parseKeyName: unicode accidentals, lowercase, and the sharp / flat minor keys the old table missed.
    do {
        func key(_ s: String) -> (Int, String, Bool) { let k = parseKeyName(s); return (k.rootMidi % 12, k.keyName, k.recognized) }
        let cases: [(String, Int, String)] = [
            ("F♯m", 6, "F#m"), ("D#m", 3, "D#m"), ("G#m", 8, "G#m"), ("A#m", 10, "A#m"), ("Gbm", 6, "Gbm"),
            ("bb", 10, "Bb"), ("B♭", 10, "Bb"), ("am", 9, "Am"), ("D", 2, "D"), (" e ", 4, "E"),
        ]
        let good = cases.allSatisfy { key($0.0) == ($0.1, $0.2, true) }
        let bad = ["", "H", "Xm", "Am7", "C major"].allSatisfy { !parseKeyName($0).recognized && parseKeyName($0).keyName == "Am" }
        // A slash chord's key is its ROOT, not its bass note.
        let slashKeyOK = ChordChart.parse("D/F# | G").map { LiveBandBrain(bpm: 120, style: .funk, rootMidi: 45, keyName: "Am", chordChart: $0) }
            .map { $0.rootMidi % 12 == 2 && $0.keyName == "D" } ?? false
        check(good && bad && slashKeyOK, "23. parseKeyName (enharmonic+unicode=\(good), rejects garbage=\(bad), slash-chord key from root=\(slashKeyOK))")
    }

    // 24) Clock & ownership invariants shared with the GUI: extreme tempos clamp to a playable grid
    //     (GrooveGrid / StageSignal beat clock), one string has one owner (GuitarFingeringMapper), and one
    //     calibration strum can only answer one click.
    do {
        let grids = [0.0, -90.0, 1e9, Double.nan, Double.infinity].map { GrooveGrid(style: .funk, bpm: $0) }
        let gridOK = grids.allSatisfy { $0.bpm >= 30 && $0.bpm <= 300 && $0.barSec.isFinite && $0.barSec > 0 }
            && GrooveGrid(style: .blues, bpm: 0).bpm == 30 && GrooveGrid(style: .blues, bpm: 1e9).bpm == 300
            && GrooveGrid(style: .funk, bpm: 117.5).bpm == 117.5
        let brainOK = LiveBandBrain(bpm: 0, style: .funk, rootMidi: 36, keyName: "C").barSec.isFinite
        let beatOK = sanitizedBeatSec(0) == 0.2 && sanitizedBeatSec(.nan) == 0.5 && sanitizedBeatSec(-1) == 0.2
            && sanitizedBeatSec(99) == 2.0 && sanitizedBeatSec(0.5) == 0.5
        // E2 + F2 only exist on the low E string: both land there, exactly one may own it.
        let impossible = singleOwnerPerString(strings: [0, 0], preferred: 1)
        let preferredFirst = singleOwnerPerString(strings: [0, 0, 3], preferred: 0)
        let ownerOK = impossible == [false, true] && preferredFirst == [true, false, true]
            && singleOwnerPerString(strings: [2, 4, 5]) == [true, true, true] && singleOwnerPerString(strings: [1, 1, 1]) == [false, false, true]
            && singleOwnerPerString(strings: []).isEmpty
        let calOK = LiveJamEngine.matchCalibrationOffsets(clicks: [1.0, 1.3], onsets: [1.05]).count == 1
            && LiveJamEngine.matchCalibrationOffsets(clicks: [1.0, 1.3, 1.6], onsets: [1.05, 1.36, 1.64]).count == 3
        check(gridOK && brainOK && beatOK && ownerOK && calOK,
              "24. Clock & ownership invariants (tempoClamp=\(gridOK && brainOK), beatClock=\(beatOK), stringOwner=\(ownerOK), calibrationMatch=\(calOK))")
    }

    for interleaved in [false, true] {
        let ring = RealtimeMicRingBuffer(capacity: 256)
        let guitar = (0..<256).map { Float(sin(Double($0) * 0.1)) * 0.7 }
        let silence = [Float](repeating: 0, count: 256)
        var ok = true
        for channel in [0, 1, 4, 7] {
            var inputs = Array(repeating: silence, count: 8)
            inputs[channel] = guitar
            pushTestAudio(ring, channels: inputs, interleaved: interleaved, format: .float32, endHostSec: 1)
            if drainAll(ring).samples != guitar { ok = false }
        }
        check(ok, "\(interleaved ? 26 : 25). Eight-channel \(interleaved ? "interleaved" : "planar") capture, inputs 1/2/5/8 at unity")
    }
    do {
        func sample(_ ring: RealtimeMicRingBuffer, _ a: Float, _ b: Float) -> Float? {
            pushTestAudio(ring, channels: [[a], [b]], interleaved: true, format: .float32, endHostSec: 1)
            return drainAll(ring).samples.first
        }
        let ring = RealtimeMicRingBuffer()
        let override = RealtimeMicRingBuffer(selectedChannel: 1)
        check(sample(ring, 0.5, 0.7) == 0.5 && sample(ring, 0.5, 0.8) == 0.8
              && sample(ring, 0.0019, 0.0001) == 0.0001 && sample(override, 1, 0.1) == 0.1,
              "27. Active channel hysteresis, quiet floor and explicit override")
    }
    do {
        let ring = RealtimeMicRingBuffer(capacity: 256)
        let quantum = 256.0 / 48000
        let block = [Float](repeating: 0.1, count: 256)
        func push(_ n: Int) {
            pushTestAudio(ring, channels: [block], interleaved: false, format: .float32, endHostSec: 1 + Double(n) * quantum)
        }
        push(1)
        push(2) // Exactly one dropped callback. The first drain still precedes the gap.
        let first = drainAll(ring)
        push(3)
        let next = drainAll(ring)
        var clock = HopTimeline()
        _ = clock.align(bufStartSec: first.start, pendingSamples: 0, sampleRate: 48000)
        let jump = clock.align(bufStartSec: next.start, pendingSamples: first.samples.count, sampleRate: 48000, discontinuity: next.discontinuity)
        push(4)
        let contiguous = drainAll(ring)
        check(!first.discontinuity && next.discontinuity && !contiguous.discontinuity && abs((jump ?? 0) - quantum) < 1e-12
              && clock.nextHopStartSec == next.start && abs(next.start - (1 + 2 * quantum)) < 1e-12,
              "28. One dropped 5.333 ms callback re-anchors on the first post-gap sample")
    }
    let twoLines = ChordChart.parse("D | Am | C | G\nEm | C | G | D")
    check(twoLines?.bars.map(\.displayLabel) == ["D", "Am", "C", "G", "Em", "C", "G", "D"]
          && ChordChart.parse(Array(repeating: "C", count: 256).joined(separator: "|"))?.bars.count == 256
          && ChordChart.parse(Array(repeating: "C", count: 257).joined(separator: "|")) == nil,
          "29. Multiline charts and the 256-bar boundary")
    check(ChordSymbol.parse("CMadd9")?.quality == .major && ChordSymbol.parse("CMsus4")?.quality == .sus4
          && ChordSymbol.parse("C∆7")?.quality == .major7 && ChordSymbol.parse("Cº")?.quality == .dim
          && ChordSymbol.parse("C–7-5")?.quality == .halfDim && ChordSymbol.parse("C)7(") == nil,
          "30. Major prefixes, Unicode chord spelling and balanced parentheses")
    let minorMajor = ChordSymbol.parse("AmMaj7")?.voiced().chordA
    let sixNine = ChordSymbol.parse("C6/9")?.voiced().chordA
    let alteredOK = ["C7b9", "C7#9"].allSatisfy { chord in
        guard let symbol = ChordSymbol.parse(chord) else { return false }
        let pitches = symbol.voiced().chordB.map { $0 % 12 }
        return !pitches.contains(2) && pitches.contains(chord == "C7b9" ? 1 : 3)
    }
    check(minorMajor?.contains { $0 % 12 == 8 } == true && sixNine?.contains { $0 % 12 == 9 } == true && alteredOK,
          "31. Voicings include G♯ in AmMaj7, A in C6/9 and only the written altered ninth")
    do {
        var seed: UInt32 = 7
        let noise: [Float] = (0..<64000).map { _ in
            seed = 1664525 &* seed &+ 1013904223
            return Float(seed >> 8) / Float(1 << 24) - 0.5
        }
        var polls = 0
        let cancelled = ChordChart.detect(fromMono: noise, sampleRate: 16000, bpm: 120) { polls += 1; return polls >= 6 }
        check(ChordChart.detect(fromMono: noise, sampleRate: 16000, bpm: 120) == nil && cancelled == nil && polls == 6,
              "32. White noise is inconclusive and analysis observes cancellation within a bar")
    }
    do {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: parent) }
        let date = Date(timeIntervalSince1970: 0)
        let a = try uniqueSessionDirectoryURL(parent: parent, prefix: "take", date: date)
        let b = try uniqueSessionDirectoryURL(parent: parent, prefix: "take", date: date)
        check(a != b && (try? a.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
              && (try? b.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
              "33. Both same-second take directories exist exclusively on disk")
        let input = a.appendingPathComponent("take.wav"), alias = b.appendingPathComponent("alias.wav")
        try Data([1, 2, 3]).write(to: input)
        try FileManager.default.linkItem(at: input, to: alias)
        check((try? validateMixDestination(input: input, output: input)) == nil
              && (try? validateMixDestination(input: input, output: alias)) == nil
              && (try? validateMixDestination(input: input, output: b.appendingPathComponent("new.wav"))) != nil,
              "34. CLI rejects identical files and hard-link aliases, permits a fresh destination")
    } catch {
        check(false, "Session directory or file identity setup failed: \(error)")
    }
    do {
        let engine = LiveJamEngine()
        _ = try engine.setupAudio(recordDir: nil, style: .funk, attachMicTap: false)
        let rack = StudioBandLevels(style: .funk).makeDrumRack(sampleRate: 48000)
        check(engine.studioDrums?.volume == rack.volume && rack.volume == 0.88
              && StudioBandLevels(style: .orchestra).makeDrumRack(sampleRate: 48000).volume == 0.62,
              "35. Live and offline studio drum gains match for Funk and Orchestra")
        engine.stop(reason: "self_test")
    } catch { check(false, "35. Studio level setup failed: \(error)") }
    let highRate = PolyphonicGuitarTracker(sampleRate: 192000, enableNeuralHybrid: false)
    check(highRate.hopSize == 1024, "36. Tracker maintains a 5.333 ms hop at 192 kHz")

    do {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: parent) }
        let writer = MonoRecordingWriter()
        try writer.open(in: parent, sampleRate: 48000)
        let block = [Float](repeating: 0.25, count: 256)
        func write(at frame: Int, afterDrop: Bool = false) throws {
            try block.withUnsafeBufferPointer {
                try writer.writeTimestampedMono($0, startSec: Double(frame) / 48000, discontinuity: afterDrop)
            }
        }
        try write(at: -128)                        // straddles bar 1: the 128 count-in frames are trimmed
        try write(at: 128)                         // on time
        try write(at: 384 + 256, afterDrop: true)  // the capture path REPORTS one lost 256-frame callback: pad it
        try write(at: 896 + 192)                   // timestamp 4 ms late, nothing reported lost: no padding
        try write(at: 1152 + 1200)                 // 25 ms late (the old splice threshold), still contiguous: no padding
        try write(at: 1408 - 64)                   // timestamp overlaps what is on disk: no sample is cut
        let result = writer.close()
        let wav = parent.appendingPathComponent("mic_dry.wav")
        let audio = try loadMonoAudioBounded(url: wav)
        let data = audio.samples
        let contiguousOK = result.savedAudio && result.framesWritten == 1664 && data.count == 1664
            && data[0..<384].allSatisfy { $0 == 0.25 } && data[640...].allSatisfy { $0 == 0.25 }
        let trueGapOK = data.count == 1664 && data[384..<640].allSatisfy { $0 == 0 }
            && result.droppedFrames == 256 && result.gapCount == 1 && result.dropoutMs == 5
            && result.savedStatus("Saved session") == "Saved session (5 ms audio dropout)"
        check(contiguousOK && trueGapOK,
              "37. Recording timeline: trim at bar 1; late / overlapping timestamps without a reported loss never pad or cut "
              + "(contiguous=\(contiguousOK)); a reported lost callback pads exactly 256 frames and is counted "
              + "(dropped=\(result.droppedFrames), gaps=\(result.gapCount))")
        let badLimits: [Double] = [0, -1, .infinity, .nan]
        check(badLimits.allSatisfy { (try? loadMonoAudioBounded(url: wav, maxDurationSec: $0)) == nil }
              && (try? loadMonoAudioBounded(url: wav, cancelCheck: { true })) == nil,
              "38. Decoder rejects invalid duration limits and observes cancellation")
        var failuresReported = true
        for (i, time) in [Double.nan, Double.infinity, 30.1].enumerated() {
            let bad = MonoRecordingWriter()
            try bad.open(in: parent.appendingPathComponent("bad-\(i)"), sampleRate: 48000)
            try block.withUnsafeBufferPointer { try bad.writeTimestampedMono($0, startSec: 0, discontinuity: false) }
            do {
                try block.withUnsafeBufferPointer { try bad.writeTimestampedMono($0, startSec: time, discontinuity: true) }
                failuresReported = false
            } catch {
                let partial = bad.close()
                failuresReported = failuresReported && !partial.savedAudio && partial.failedError != nil && partial.framesWritten == 256
            }
        }
        let badDir = MonoRecordingWriter()
        let openFailed = (try? badDir.open(in: wav, sampleRate: 48000)) == nil
        check(failuresReported && openFailed && badDir.close().failedError != nil,
              "39. Nonfinite timestamps, excessive gaps and file creation errors produce a failed final result")
    } catch { check(false, "Recording integrity fixture failed: \(error)") }
    do {
        let engine = LiveJamEngine()
        var aborted = false
        do {
            _ = try engine.setupAudio(recordDir: nil, attachMicTap: false) { _ in
                NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine.engine)
            }
        } catch { aborted = (error as NSError).code == 17 }
        let result = engine.stop(reason: "repeat_stop")
        check(aborted && !engine.engine.isRunning && !result.savedAudio, "40. A setup route change aborts startup and repeated stop returns the final result")
    }
    do {
        let engine = LiveJamEngine()
        let brain = LiveBandBrain(bpm: 120, style: .funk, rootMidi: 36, keyName: "C")
        engine.wire { engine.brain = brain }
        let twice = engine.sessionQueue.sync {
            engine.setKeysMuted(!brain.keysMuted)
            engine.setHornsMuted(!brain.hornsMuted)
            engine.setWindsMuted(!brain.windsMuted)
            let first = brain.keysMuted && brain.hornsMuted && brain.windsMuted
            engine.setKeysMuted(!brain.keysMuted)
            engine.setHornsMuted(!brain.hornsMuted)
            engine.setWindsMuted(!brain.windsMuted)
            return first && !brain.keysMuted && !brain.hornsMuted && !brain.windsMuted
        }
        check(twice, "41. Consecutive CLI mute toggles observe each preceding session-queue mutation")
    }
    do {
        let chart = ChordChart.parse("C | C Bm7-5")
        let brain = LiveBandBrain(bpm: 120, style: .funk, rootMidi: 36, keyName: "C", chordChart: chart)
        brain.scheduleOpeningBar()
        _ = brain.requestNodAnswer(nowJamSec: 0.8)
        brain.ensureBarScheduledAhead(forNowJamSec: brain.barSec - 0.1, lookaheadSec: 0.16, maxBars: 4)
        let quote = brain.allScheduledEvents.filter { $0.barIdx == 1 && $0.track == "bass" && $0.logicalSlot == 12 }
        check(quote.contains { Int($0.note) % 12 == 5 }, "42. Drummer riff quote plays the diminished fifth over Bm7-5")
    }

    do {
        guard let kit = LiveJamEngine.resolveStudioKitURL() else { throw CocoaError(.fileNoSuchFile) }
        // Compare the stolen crash against its measured waveform, with the rest of the mix held constant.
        let rack = StudioDrumRack(), single = StudioDrumRack(), snare = StudioDrumRack()
        guard rack.loadKit(directory: kit), single.loadKit(directory: kit), snare.loadKit(directory: kit) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        func render(_ rack: StudioDrumRack, frames: Int = 256, host: Double = 0) -> [Float] {
            var l = [Float](repeating: 0, count: frames), r = l
            rack.renderInto(left: &l, right: &r, frames: frames, quantumStartHostSec: host)
            return l
        }
        for r in [rack, single] { r.trigger(note: GMDrum.crash, velocity: 120); _ = render(r) }
        // Fill the remaining voices with very quiet hits. Render an identical set in the reference.
        for r in [rack, single] {
            for _ in 0..<31 { r.trigger(note: GMDrum.kick, velocity: 1) }
            _ = render(r)
        }
        let original = render(single)
        let loneCrash = StudioDrumRack()
        guard loneCrash.loadKit(directory: kit) else { throw CocoaError(.fileReadCorruptFile) }
        loneCrash.trigger(note: GMDrum.crash, velocity: 120)
        _ = render(loneCrash, frames: 512)
        let crash = render(loneCrash)
        let delay = 64
        for r in [rack, snare] {
            r.scheduleTrigger(note: GMDrum.snare, velocity: 115, atHostSec: Double(delay) / 48000, barIdx: 0, logicalSlot: 0)
        }
        let actual = render(rack), added = render(snare)
        let decay = powf(0.002, 1 / 192.0)
        var maxError: Float = 0
        for i in actual.indices {
            let release = i <= delay ? 1 : powf(decay, Float(i - delay))
            maxError = max(maxError, abs(actual[i] - (original[i] + added[i] - crash[i] * (1 - release))))
        }
        check(maxError < 1e-4 && crash.contains { abs($0) > 0.01 }, "43. Voice steal fades the outgoing waveform at the scheduled sample (max error \(maxError))")

        rack.resetAllVoices()
        _ = render(rack)
        rack.scheduleTrigger(note: GMDrum.snare, velocity: 120, atHostSec: 1, barIdx: 10, logicalSlot: 0)
        for bar in 0..<2000 { rack.cancelBarSlice(barIdx: bar, fromSlot: 0) }
        let canceled = render(rack, host: 1)
        rack.trigger(note: GMDrum.snare, velocity: 120)
        check(canceled.allSatisfy { $0 == 0 } && render(rack).contains { abs($0) > 0.01 },
              "44. A burst of 2,000 cancels retracts pending audio and the next hit still sounds")
    } catch { check(false, "Drum steal/cancel fixture failed: \(error)") }

    do {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: parent) }
        let writer = MonoRecordingWriter()
        try writer.open(in: parent, sampleRate: 48000)
        try [Float](repeating: 0.25, count: 512 * 1024).withUnsafeBufferPointer {
            try writer.writeTimestampedMono($0, startSec: 0, discontinuity: false)
        }
        _ = writer.close()
        let file = parent.appendingPathComponent("mic_dry.wav")
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        var polls = 0, damaged = false
        let decoded = try? loadMonoAudioBounded(url: file) {
            polls += 1
            if polls == 2 {
                damaged = (try? handle.truncate(atOffset: 192 * 1024)) != nil
            }
            return false
        }
        check(damaged && decoded == nil, "45. A damaged tail after a successful read reports a decode failure")
    } catch { check(false, "45. Damaged-tail fixture failed: \(error)") }

    do {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let writer = MonoRecordingWriter()
        try writer.open(in: dir, sampleRate: 48000)
        try [Float](repeating: 0.1, count: 256).withUnsafeBufferPointer {
            try writer.writeTimestampedMono($0, startSec: 0, discontinuity: false)
        }
        try FileManager.default.removeItem(at: dir.appendingPathComponent("mic_dry.wav"))
        let result = writer.close()
        check(result.framesWritten == 256 && result.failedError != nil && !result.savedAudio,
              "46. Final recording status detects a WAV removed before close")
    } catch { check(false, "46. Final status fixture failed: \(error)") }


    // ===== Audit Round 3 =====

    // 47) P1-D: a 30-minute take from an interface whose clock runs 40 ppm fast / slow against the host clock.
    //     The two timelines slide 72 ms apart — nearly three times the old 25 ms "gap" threshold — and the
    //     recording must still be every captured sample, back to back: nothing spliced in, nothing cut out.
    do {
        func driftTake(sampleRate: Double, ppm: Double, minutes: Double) throws
            -> (result: RecordingResult, expected: Int64, read: Int64, mismatches: Int, zeros: Int) {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: dir) }
            let writer = MonoRecordingWriter()
            try writer.open(in: dir, sampleRate: sampleRate)
            let blockFrames = 512
            let blocks = Int(minutes * 60 * sampleRate) / blockFrames
            var block = [Float](repeating: 0, count: blockFrames)
            let hostSecPerDeviceSec = 1 + ppm * 1e-6
            var index = 0
            for n in 0..<blocks {
                // A ramp of 1000 distinct non-zero 16-bit-exact values: a hole reads back as zeros, and a cut
                // or a splice breaks the sequence.
                for i in 0..<blockFrames { block[i] = Float((index + i) % 1000 + 1) / 2048 }
                // The buffer's HOST time: the drifting device clock plus up to ±0.4 ms of callback jitter.
                let jitter = n == 0 ? 0 : Double((n * 7919) % 41 - 20) * 0.00002
                let startSec = Double(index) / sampleRate * hostSecPerDeviceSec + jitter
                try block.withUnsafeBufferPointer { try writer.writeTimestampedMono($0, startSec: startSec, discontinuity: false) }
                index += blockFrames
            }
            let result = writer.close()
            let file = try AVAudioFile(forReading: dir.appendingPathComponent("mic_dry.wav"))
            guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 65_536) else {
                throw NSError(domain: "selftest", code: 47)
            }
            var k = 0, mismatches = 0, zeros = 0
            while file.framePosition < file.length {
                try file.read(into: buf)
                guard let ch = buf.floatChannelData?[0], buf.frameLength > 0 else { break }
                for i in 0..<Int(buf.frameLength) {
                    if ch[i] == 0 { zeros += 1 }
                    if ch[i] != Float(k % 1000 + 1) / 2048 { mismatches += 1 }
                    k += 1
                }
            }
            return (result, Int64(index), Int64(k), mismatches, zeros)
        }
        var driftOK = true
        var detail: [String] = []
        for (rate, ppm) in [(48000.0, 40.0), (44100.0, -40.0)] {
            let take = try driftTake(sampleRate: rate, ppm: ppm, minutes: 30)
            let ok = take.result.savedAudio && take.result.framesWritten == take.expected && take.read == take.expected
                && take.mismatches == 0 && take.zeros == 0 && take.result.droppedFrames == 0 && take.result.gapCount == 0
                && take.result.savedStatus("Saved session") == "Saved session"
            driftOK = driftOK && ok
            detail.append(String(format: "%+.0f ppm @ %.1f kHz: %lld/%lld frames, %d holes, %d wrong, %lld dropped (drift %.0f ms)",
                                 ppm, rate / 1000, take.read, take.expected, take.zeros, take.mismatches,
                                 take.result.droppedFrames, abs(ppm) * 1e-6 * 1800 * 1000))
        }
        check(driftOK, "47. 30-minute takes at ±40 ppm clock drift are sample-exact with no splice [\(detail.joined(separator: "; "))]")
    } catch { check(false, "47. Clock-drift recording fixture failed: \(error)") }

    // 48) P1-D: a REAL discontinuity after the clocks have drifted is padded by the size of the hole — not by
    //     the hole plus the accumulated drift — and it is counted.
    do {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let writer = MonoRecordingWriter()
        try writer.open(in: dir, sampleRate: 48000)
        let block = [Float](repeating: 0.25, count: 480)
        let hostSecPerDeviceSec = 1 + 40e-6
        func write(deviceFrame: Int, afterDrop: Bool) throws {
            try block.withUnsafeBufferPointer {
                try writer.writeTimestampedMono($0, startSec: Double(deviceFrame) / 48000 * hostSecPerDeviceSec, discontinuity: afterDrop)
            }
        }
        let blocks = 5 * 60 * 100                 // five minutes: the host timeline is now 576 frames (12 ms) ahead
        for n in 0..<blocks { try write(deviceFrame: n * 480, afterDrop: false) }
        let lost = 4800                           // then the capture path reports a 100 ms hole
        try write(deviceFrame: blocks * 480 + lost, afterDrop: true)
        let result = writer.close()
        let data = try loadMonoAudioBounded(url: dir.appendingPathComponent("mic_dry.wav")).samples
        let audioFrames = Int64((blocks + 1) * 480)
        let holeStart = blocks * 480
        let padded = Int(result.droppedFrames)
        let placedOK = data.count == Int(audioFrames) + padded && padded > 0 && holeStart + padded + 480 == data.count
            && data[..<holeStart].allSatisfy { $0 == 0.25 } && data[holeStart..<(holeStart + padded)].allSatisfy { $0 == 0 }
            && data[(holeStart + padded)...].allSatisfy { $0 == 0.25 }
        check(result.savedAudio && abs(padded - lost) <= 2 && result.gapCount == 1 && result.framesWritten == audioFrames + result.droppedFrames
              && placedOK && result.dropoutMs == 100,
              "48. A true discontinuity after 12 ms of drift inserts bounded silence (\(padded) frames for a \(lost)-frame hole) and reports droppedFrames / gapCount")
    } catch { check(false, "48. Discontinuity fixture failed: \(error)") }

    // 49) P1-B: capture overruns — one mid-take, one still in progress at Stop — through the real ring and the
    //     real writer. The WAV is kept and verified; the loss is carried in the result and in the saved status.
    do {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let ring = RealtimeMicRingBuffer(capacity: 1024)
        let writer = MonoRecordingWriter()
        try writer.open(in: dir, sampleRate: 48000)
        let block = [Float](repeating: 0.25, count: 256)
        var callbacks = 0
        func capture(_ count: Int) {              // `count` hardware callbacks arrive
            for _ in 0..<count {
                callbacks += 1
                pushTestAudio(ring, channels: [block], interleaved: false, format: .float32, endHostSec: Double(callbacks * 256) / 48000)
            }
        }
        func drainToDisk() throws {               // one session-queue drain, handed to the writer as the engine does
            let drained = drainAll(ring)
            try drained.samples.withUnsafeBufferPointer {
                try writer.writeTimestampedMono($0, startSec: drained.start, discontinuity: drained.discontinuity)
            }
        }
        capture(4); try drainToDisk()             // healthy
        capture(6); try drainToDisk()             // the consumer stalls: 4 callbacks fit, 2 (512 frames) are lost
        capture(1); try drainToDisk()             // first audio after the hole: padded and counted
        capture(7); try drainToDisk()             // stalls again right before Stop: 3 callbacks (768 frames) lost
        let trailing = ring.unreportedDroppedFrames   // what `stop()` asks the ring after its final drain
        writer.noteTrailingDropout(frames: trailing)
        let result = writer.close()
        let wavURL = dir.appendingPathComponent("mic_dry.wav")
        let data = try loadMonoAudioBounded(url: wavURL).samples
        let reopened = try AVAudioFile(forReading: wavURL).length
        let preservedOK = result.savedAudio && result.failedError == nil && result.framesWritten == 3840 && reopened == 3840
            && data.count == 3840 && data[..<2048].allSatisfy { $0 == 0.25 } && data[2048..<2560].allSatisfy { $0 == 0 }
            && data[2560...].allSatisfy { $0 == 0.25 }
        let countedOK = ring.droppedFrames.load(ordering: .relaxed) == 1280 && trailing == 768
            && result.droppedFrames == 1280 && result.gapCount == 2 && result.dropoutMs == 27
        let statusOK = result.savedStatus("Saved session") == "Saved session (27 ms audio dropout)"
            && result.savedStatus("Saved solo") == "Saved solo (27 ms audio dropout)"
        let json = (try? JSONEncoder().encode(result.dropoutInfo)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let metadataOK = result.dropoutInfo == AudioDropoutInfo(droppedFrames: 1280, gapCount: 2, droppedMs: 1280.0 / 48.0)
            && json.contains("\"droppedFrames\":1280") && json.contains("\"gapCount\":2")
            && RecordingResult(framesWritten: 100, failedError: nil, sampleRate: 48000).dropoutInfo == nil
        check(preservedOK && countedOK && statusOK && metadataOK,
              "49. Capture overrun: WAV preserved and re-verified (\(preservedOK)), droppedFrames=\(result.droppedFrames) in \(result.gapCount) gaps "
              + "incl. \(trailing) at Stop (\(countedOK)), qualified saved status (\(statusOK)), session metadata (\(metadataOK))")
    } catch { check(false, "49. Overrun fixture failed: \(error)") }

    // 50) P1-A: setting up the capture engine posts AVAudioEngineConfigurationChange for its own mutations.
    //     Those must not abort startup; a real change during setup still must.
    do {
        var own = SetupRouteGate()
        // Device bind, 256-frame buffer request, sink wiring: three capture-engine notifications, all ours.
        var ownOK = (0..<3).allSatisfy { _ in own.note(fromInputEngine: true) == .expectedInputSetupMutation } && own.phase == .starting
        own.endInputSetupMutations()
        own.beginInputSetupMutations()            // the sink node would not start: re-wiring a tap is ours again
        ownOK = ownOK && own.note(fromInputEngine: true) == .expectedInputSetupMutation
        own.endInputSetupMutations()
        ownOK = ownOK && own.finish(enginesRunning: true, inputDeviceStillBound: true) && own.phase == .running
            && own.note(fromInputEngine: true) == .liveRouteChange && own.note(fromInputEngine: false) == .liveRouteChange

        var output = SetupRouteGate()             // the OUTPUT route moves while the capture engine is being set up
        let outputAborts = output.note(fromInputEngine: false) == .abortsSetup
            && !output.finish(enginesRunning: true, inputDeviceStillBound: true) && output.phase == .routeChangedDuringSetup
            && output.note(fromInputEngine: true) == .abortsSetup

        // After the wiring is final, a capture-side change is judged by what it did to the engine.
        func afterWiring(running: Bool, bound: Bool, format: Bool) -> Bool {
            var gate = SetupRouteGate()
            gate.endInputSetupMutations()
            guard gate.note(fromInputEngine: true) == .verifiedAtFinish, gate.captureChangesAfterWiring == 1 else { return false }
            return gate.finish(enginesRunning: running, inputDeviceStillBound: bound, inputFormatUnchanged: format)
        }
        let postWireOK = afterWiring(running: true, bound: true, format: true)       // late echo of our own bind
            && !afterWiring(running: false, bound: true, format: true)                 // AVAudioEngine stopped the engine
            && !afterWiring(running: true, bound: false, format: true)                 // the device moved
            && !afterWiring(running: true, bound: true, format: false)                 // the device changed format
        var missed = SetupRouteGate()             // no notification at all: the state check alone refuses
        missed.endInputSetupMutations()
        let missedOK = !missed.finish(enginesRunning: true, inputDeviceStillBound: false)

        // The real engine: capture-engine notifications while setup is still mutating it do not abort startup.
        let engine = LiveJamEngine()
        var started = false
        do {
            _ = try engine.setupAudio(recordDir: nil, attachMicTap: false) { _ in
                for _ in 0..<3 { NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine.inputEngine) }
            }
            started = engine.engine.isRunning
        } catch { started = false }
        engine.stop(reason: "self_test")
        check(ownOK && outputAborts && postWireOK && missedOK && started,
              "50. Setup route gate: own capture-setup mutations pass (gate=\(ownOK), engine=\(started)); an output change (\(outputAborts)), "
              + "a post-wire capture change that stopped / moved / reformatted the input (\(postWireOK)) or an unnoticed device move (\(missedOK)) abort")
    }

    // 51) P1-C: the chord detector's window scales with the sample rate, so the same recording gives the same
    //     chords at 48, 96 and 192 kHz (a fixed 4096-sample window is 21 ms at 192 kHz: wrong chords).
    do {
        let windows: [(Double, Int)] = [(8000, 1024), (22050, 2048), (44100, 4096), (48000, 4096), (88200, 8192),
                                        (96000, 8192), (176400, 16384), (192000, 16384)]
        let windowsOK = windows.allSatisfy { ChordChart.analysisWindowSamples(sampleRate: $0.0) == $0.1 }
            && windows.allSatisfy { (0.08...0.13).contains(Double($0.1) / $0.0) }
        if FileManager.default.fileExists(atPath: chicagoFixture.path) {
            let audio = try loadMonoAudioBounded(url: chicagoFixture, maxDurationSec: AudioImportLimits.chordDetectMaxSec)
            func resampled(to rate: Double) -> [Float]? {
                if rate == audio.sampleRate { return audio.samples }
                guard let srcFmt = AVAudioFormat(standardFormatWithSampleRate: audio.sampleRate, channels: 1),
                      let dstFmt = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
                      let src = AVAudioPCMBuffer(pcmFormat: srcFmt, frameCapacity: AVAudioFrameCount(audio.samples.count)),
                      let ch = src.floatChannelData?[0] else { return nil }
                audio.samples.withUnsafeBufferPointer { ch.update(from: $0.baseAddress!, count: $0.count) }
                src.frameLength = AVAudioFrameCount(audio.samples.count)
                var out: [Float] = []
                let ok = convertWholeBuffer(src, to: dstFmt) { chunk in
                    guard let data = chunk.floatChannelData?[0] else { return }
                    out.append(contentsOf: UnsafeBufferPointer(start: data, count: Int(chunk.frameLength)))
                }
                return ok ? out : nil
            }
            var got: [String] = []
            for rate in [48000.0, 96000.0, 192000.0] {
                let chart = resampled(to: rate).flatMap { ChordChart.detect(fromMono: $0, sampleRate: rate, bpm: 126.0)?.chart.summaryString }
                got.append("\(Int(rate / 1000)) kHz: \(chart ?? "(nothing detected)")")
            }
            check(windowsOK && got.allSatisfy { $0.hasSuffix(": D | Am | C | G") },
                  "51. Chord detection is sample-rate independent (windows 85-128 ms=\(windowsOK)) [\(got.joined(separator: "; "))]")
        } else {
            check(windowsOK, "51a. Chord analysis window scales with the sample rate (4096 @ 48k, 8192 @ 96k, 16384 @ 192k)")
            skip("51b. Chord detection at 48 / 96 / 192 kHz (fixtures/chicago_acoustic_d_126bpm.wav not found; run from the repo root)")
        }
    } catch { check(false, "51. Sample-rate chord fixture failed: \(error)") }

    // 52) Drum rack: a scheduled closed hat chokes the ringing open hat from the SAMPLE it lands on (frame 384
    //     of a 512-frame quantum), not from the top of the buffer; and pending hits never fire without a clock.
    do {
        guard let kit = LiveJamEngine.resolveStudioKitURL() else { throw CocoaError(.fileNoSuchFile) }
        func makeRack() throws -> StudioDrumRack {
            let rack = StudioDrumRack(sampleRate: 48000)
            guard rack.loadKit(directory: kit) else { throw CocoaError(.fileReadCorruptFile) }
            return rack
        }
        let frames = 512
        let quantum = Double(frames) / 48000
        func render(_ rack: StudioDrumRack, host: Double?) -> [Float] {
            var l = [Float](repeating: 0, count: frames), r = l
            rack.renderInto(left: &l, right: &r, frames: frames, quantumStartHostSec: host)
            return l
        }
        func at(_ quantumIdx: Int, frame: Int) -> Double { Double(quantumIdx) * quantum + Double(frame) / 48000 }
        let decay = 1 - 1 / Float(48000 * 0.014)  // the 14 ms hi-hat choke

        // (a) Open hat ringing since the previous quantum; closed hat scheduled at frame 384 of this one.
        let choked = try makeRack(), openOnly = try makeRack(), closedOnly = try makeRack()
        for rack in [choked, openOnly] { rack.trigger(note: GMDrum.openHat, velocity: 110); _ = render(rack, host: at(10, frame: 0)) }
        _ = render(closedOnly, host: at(10, frame: 0))
        for rack in [choked, closedOnly] {
            rack.scheduleTrigger(note: GMDrum.closedHat, velocity: 100, atHostSec: at(11, frame: 384), barIdx: 0, logicalSlot: 0)
        }
        var chokeError: Float = 0, untouchedError: Float = 0, oldBehaviourError: Float = 0
        var ringing: Float = 0
        var closedSilentBefore = true, closedSounds = false
        for q in 0..<2 {                          // the landing quantum, and the one after (the fade carries over)
            let mix = render(choked, host: at(11 + q, frame: 0)), open = render(openOnly, host: at(11 + q, frame: 0))
            let closed = render(closedOnly, host: at(11 + q, frame: 0))
            for i in 0..<frames {
                let sinceChoke = q * frames + i - 384
                let gain = sinceChoke <= 0 ? 1 : powf(decay, Float(sinceChoke))
                let error = abs(mix[i] - (open[i] * gain + closed[i]))
                chokeError = max(chokeError, error)
                if q == 0 && i < 384 {
                    untouchedError = max(untouchedError, abs(mix[i] - open[i]))
                    ringing = max(ringing, abs(open[i]))
                    if closed[i] != 0 { closedSilentBefore = false }
                    // What fading from the top of the buffer (the bug) would have produced at this sample.
                    oldBehaviourError = max(oldBehaviourError, abs(mix[i] - open[i] * powf(decay, Float(i))))
                } else if q == 0 && abs(closed[i]) > 0.001 { closedSounds = true }
            }
        }
        let landingOK = chokeError < 1e-5 && untouchedError < 1e-6 && ringing > 0.01 && closedSilentBefore && closedSounds
            && oldBehaviourError > 0.003

        // (b) Both hats inside one quantum: open at 100 then closed at 300 chokes from 300; an open hat that
        //     starts AFTER the closing hit (300 vs 100, whatever order they were queued in) rings on untouched.
        func scheduled(_ hits: [(note: UInt8, frame: Int)]) throws -> [Float] {
            let rack = try makeRack()
            for hit in hits { rack.scheduleTrigger(note: hit.note, velocity: 100, atHostSec: at(20, frame: hit.frame), barIdx: 0, logicalSlot: 0) }
            return render(rack, host: at(20, frame: 0))
        }
        let open100 = try scheduled([(GMDrum.openHat, 100)]), closed300 = try scheduled([(GMDrum.closedHat, 300)])
        let openThenClosed = try scheduled([(GMDrum.openHat, 100), (GMDrum.closedHat, 300)])
        let open300 = try scheduled([(GMDrum.openHat, 300)]), closed100 = try scheduled([(GMDrum.closedHat, 100)])
        let closedThenOpen = try scheduled([(GMDrum.closedHat, 100), (GMDrum.openHat, 300)])
        let queuedBackwards = try scheduled([(GMDrum.openHat, 300), (GMDrum.closedHat, 100)])
        var sameQuantumError: Float = 0, laterOpenError: Float = 0
        for i in 0..<frames {
            let gain = i <= 300 ? 1 : powf(decay, Float(i - 300))
            sameQuantumError = max(sameQuantumError, abs(openThenClosed[i] - (open100[i] * gain + closed300[i])))
            laterOpenError = max(laterOpenError, abs(closedThenOpen[i] - (closed100[i] + open300[i])),
                                 abs(queuedBackwards[i] - (closed100[i] + open300[i])))
        }
        let sameQuantumOK = sameQuantumError < 1e-5 && laterOpenError < 1e-6 && open100[..<100].allSatisfy { $0 == 0 }
            && open100[100...].contains { abs($0) > 0.01 }

        // (c) No usable host time: a hit scheduled for the future WAITS (it is not dumped at frame 0), fires
        //     sample-accurately once the clock arrives, and a later clock-less quantum continues that clock.
        let clockless = try makeRack(), reference = try makeRack()
        for rack in [clockless, reference] {
            rack.scheduleTrigger(note: GMDrum.snare, velocity: 110, atHostSec: at(30, frame: 128), barIdx: 0, logicalSlot: 0)
        }
        let beforeClock = render(clockless, host: nil)
        let onClock = render(clockless, host: at(30, frame: 0)), expected = render(reference, host: at(30, frame: 0))
        clockless.scheduleTrigger(note: GMDrum.rim, velocity: 110, atHostSec: at(31, frame: 200), barIdx: 0, logicalSlot: 4)
        reference.scheduleTrigger(note: GMDrum.rim, velocity: 110, atHostSec: at(31, frame: 200), barIdx: 0, logicalSlot: 4)
        let continued = render(clockless, host: nil), continuedExpected = render(reference, host: at(31, frame: 0))
        let clockOK = beforeClock.allSatisfy { $0 == 0 } && onClock == expected && onClock[..<128].allSatisfy { $0 == 0 }
            && onClock[128...].contains { abs($0) > 0.01 } && continued == continuedExpected
            && continued != render(reference, host: at(32, frame: 0))
        let flagsOK = AudioHostClock.hostSeconds(flags: .hostTimeValid, hostTime: 0, secondsPerTick: 1e-9) == nil
            && AudioHostClock.hostSeconds(flags: .sampleTimeValid, hostTime: 5_000_000_000, secondsPerTick: 1e-9) == nil
            && AudioHostClock.hostSeconds(flags: [.sampleTimeValid, .hostTimeValid], hostTime: 5_000_000_000, secondsPerTick: 1e-9) == 5.0
        check(landingOK && sameQuantumOK && clockOK && flagsOK,
              String(format: "52. Hi-hat choke lands on frame 384 of 512 (max error %.2e, pre-choke %.2e, vs. fade-from-frame-0 %.3f), "
                     + "same-quantum hats (%@), clock-less quanta hold pending hits (%@), zero / invalid host time rejected (%@)",
                     chokeError, untouchedError, oldBehaviourError, "\(sameQuantumOK)", "\(clockOK)", "\(flagsOK)"))
    } catch { check(false, "52. Drum choke fixture failed: \(error)") }

    // 53) Auto channel selection dwells: two live inputs that trade the louder peak every buffer do not flap.
    do {
        let ring = RealtimeMicRingBuffer(capacity: 256)   // default hold: 1.5 s at 48 kHz
        var selected: [Int] = []
        var mixedBuffer = false
        for n in 0..<562 {                        // 3.0 s of 256-frame callbacks
            let levels: [Float] = n % 2 == 0 ? [0.5, 0.9] : [0.9, 0.5]
            pushTestAudio(ring, channels: levels.map { [Float](repeating: $0, count: 256) }, interleaved: n % 3 == 0,
                          format: .float32, endHostSec: Double(n + 1) * 256 / 48000)
            let out = drainAll(ring).samples
            guard let first = out.first, out.count == 256, out.allSatisfy({ $0 == first }) else { mixedBuffer = true; break }
            selected.append(first == levels[0] ? 0 : 1)
        }
        let switches = selected.indices.dropFirst().filter { selected[$0] != selected[$0 - 1] }
        let holdBuffers = Int((RealtimeMicRingBuffer.channelHoldSec * 48000 / 256).rounded(.up))
        let dwellOK = !mixedBuffer && selected.first == 1 && switches.count == 1 && (switches.first ?? 0) >= holdBuffers

        func pick(_ ring: RealtimeMicRingBuffer, _ a: Float, _ b: Float) -> Float? {
            pushTestAudio(ring, channels: [[a], [b]], interleaved: true, format: .float32, endHostSec: 1)
            return drainAll(ring).samples.first
        }
        let quick = RealtimeMicRingBuffer()
        let firstPick = pick(quick, 0.1, 0.5) == 0.5          // initial activation: at once
        let silentSwitch = pick(quick, 0.5, 0.0) == 0.5       // the held channel went silent: at once, mid-hold
        let held = pick(quick, 0.5, 0.9) == 0.5               // both live again: the hold applies
        let scaled = RealtimeMicRingBuffer(capacity: 256, channelHoldFrames: 512)
        let shortHold = pick(scaled, 0.1, 0.5) == 0.5 && pick(scaled, 0.9, 0.5) == 0.5   // 1 frame into a 512-frame hold
        check(dwellOK && firstPick && silentSwitch && held && shortHold,
              "53. Channel selector holds ~1.5 s: two live channels switch \(switches.count)x in 3 s, not \(selected.count - 1)x "
              + "(first pick instant=\(firstPick), silent channel abandoned at once=\(silentSwitch), hold respected=\(held && shortHold))")
    }

    // 54) Chord grammar & voicings: exact pitch classes for the spellings the parser used to get wrong.
    do {
        func pcs(_ name: String) -> Set<Int>? { ChordSymbol.parse(name).map { Set($0.chordPCs) } }
        func voicing(_ name: String) -> (a: Set<Int>, b: Set<Int>)? {
            ChordSymbol.parse(name).map { symbol in
                let voiced = symbol.voiced()
                return (Set(voiced.chordA.map { $0 % 12 }), Set(voiced.chordB.map { $0 % 12 }))
            }
        }
        let minorMajorOK = pcs("AmM7") == [9, 0, 4, 8] && ChordSymbol.parse("AmM7")?.quality == .minorMajor7
            && pcs("C-M7") == [0, 3, 7, 11] && ChordSymbol.parse("C-M7")?.quality == .minorMajor7
            && pcs("AmMaj7") == [9, 0, 4, 8] && voicing("AmM7")?.a == [9, 0, 4, 8]
            && ChordSymbol.parse("Am7")?.quality == .minor7 && ChordSymbol.parse("CM7")?.quality == .major7
        let flatNineOK = pcs("C7-9") == [0, 4, 7, 10] && voicing("C7-9")?.b == [4, 7, 10, 1]
            && voicing("C7b9")?.b == [4, 7, 10, 1] && ChordSymbol.parse("C7-9")?.quality == .dominant7
        let sharpNineOK = pcs("C7+9") == [0, 4, 7, 10] && voicing("C7+9")?.b == [4, 7, 10, 3] && voicing("C7#9")?.b == [4, 7, 10, 3]
        let flatFiveOK = pcs("C7b5") == [0, 4, 6, 10] && voicing("C7b5")?.a == [0, 4, 6, 10]
            && voicing("C7b5")?.b.contains(7) == false && voicing("C7b5")?.b.contains(6) == true
            && pcs("C7-5") == [0, 4, 6, 10] && pcs("C7#5") == [0, 4, 8, 10] && pcs("C7") == [0, 4, 7, 10]
        let minorSixOK = pcs("Am6") == [9, 0, 4, 6] && voicing("Am6")?.a == [9, 0, 4, 6] && pcs("Am") == [9, 0, 4]
        let susOK = pcs("C7sus2") == [0, 2, 7, 10] && voicing("C7sus2")?.a == [0, 2, 7, 10]
            && pcs("C7sus4") == [0, 5, 7, 10] && pcs("Csus2") == [0, 2, 7]
            && ChordSymbol.parse("C7sus2").map { Set($0.scalePCs).contains(10) && !Set($0.scalePCs).contains(11) } == true
        check(minorMajorOK && flatNineOK && sharpNineOK && flatFiveOK && minorSixOK && susOK,
              "54. Chord pitch classes: AmM7/C-M7=\(minorMajorOK), C7-9=\(flatNineOK), C7+9=\(sharpNineOK), C7b5=\(flatFiveOK), Am6=\(minorSixOK), C7sus2=\(susOK)")
    }

    // 55) Decoder messages and early --render-mix checks: words a player can act on, never a raw OSStatus;
    //     a compressed file's estimated length is not mistaken for a damaged one.
    do {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("livejam_selftest_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            _ = chmod(dir.appendingPathComponent("locked").path, 0o700)
            try? FileManager.default.removeItem(at: dir)
        }
        func message(_ body: () throws -> Void) -> String? {
            do { try body(); return nil } catch { return error.localizedDescription }
        }
        func readable(_ text: String?) -> Bool {
            guard let text, !text.isEmpty else { return false }
            return !text.contains("2003334207") && !text.contains("error 2") && !text.contains("couldn’t be completed")
        }
        let missing = dir.appendingPathComponent("no_such_take.wav")
        let missingMsg = message { _ = try loadMonoAudioBounded(url: missing) }
        let textURL = dir.appendingPathComponent("notes.wav")
        try Data("this is not audio".utf8).write(to: textURL)
        let textMsg = message { _ = try loadMonoAudioBounded(url: textURL) }
        let folderMsg = message { _ = try loadMonoAudioBounded(url: dir) }
        let messagesOK = missingMsg == "There's no audio file at \(missing.path)." && readable(textMsg)
            && textMsg?.contains("couldn't be read as audio") == true && readable(folderMsg) && folderMsg?.contains("folder") == true

        // One second of 440 Hz as AAC: its declared length is an estimate, and the decode must not call that EOF damage.
        let aacURL = dir.appendingPathComponent("tone.m4a")
        do {
            let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100.0, AVNumberOfChannelsKey: 1]
            let file = try AVAudioFile(forWriting: aacURL, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 44100), let ch = buf.floatChannelData?[0] else {
                throw NSError(domain: "selftest", code: 55)
            }
            buf.frameLength = 44100
            for i in 0..<44100 { ch[i] = 0.4 * sinf(2 * .pi * 440 * Float(i) / 44100) }
            try file.write(from: buf)
        }
        let aac = try? loadMonoAudioBounded(url: aacURL)
        let compressedOK = aac.map { abs($0.samples.count - 44100) <= 4096 && $0.sampleRate == 44100 && $0.samples.contains { abs($0) > 0.1 } } ?? false

        let input = dir.appendingPathComponent("take.wav")
        try Data([1, 2, 3]).write(to: input)
        let locked = dir.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        _ = chmod(locked.path, 0o500)
        let noFolder = message { try validateMixDestination(input: input, output: dir.appendingPathComponent("nope/mix.wav")) }
        let readOnly = message { try validateMixDestination(input: input, output: locked.appendingPathComponent("mix.wav")) }
        let isFolder = message { try validateMixDestination(input: input, output: locked) }
        let noInput = message { try validateMixDestination(input: missing, output: dir.appendingPathComponent("mix.wav")) }
        let fresh = message { try validateMixDestination(input: input, output: dir.appendingPathComponent("mix.wav")) }
        let mixOK = noFolder?.contains("doesn't exist") == true && readOnly?.contains("not writable") == true
            && isFolder?.contains("folder") == true && noInput == "There's no audio file at \(missing.path)." && fresh == nil
        check(messagesOK && compressedOK && mixOK,
              "55. Decoder errors are readable (\(messagesOK): \"\(textMsg ?? "-")\"), AAC decodes without a false EOF (\(compressedOK), "
              + "\(aac?.samples.count ?? 0) frames), --render-mix destination is checked before the replay (\(mixOK))")
    } catch { check(false, "55. Decoder message fixture failed: \(error)") }

    // 56) stop(): the fade runs on the FINAL output (after the reverb), the band bus is left alone, the fader
    //     is restored — and a stop() issued from the session queue while another stop is in flight returns
    //     instead of deadlocking.
    do {
        let gains = LiveJamEngine.finalOutputFadeGains(from: 0.8)
        let rampOK = gains.count == 6 && gains.last == 0 && (gains.first ?? 1) < 0.8
            && zip(gains, gains.dropFirst()).allSatisfy { $0 > $1 }
            && LiveJamEngine.finalOutputFadeGains(from: -1).allSatisfy { $0 == 0 }
            && LiveJamEngine.finalOutputFadeGains(from: 1, steps: 0) == [0]

        let engine = LiveJamEngine()
        _ = try engine.setupAudio(recordDir: nil, style: .funk, attachMicTap: false)
        let bandBefore = engine.bandMixer.outputVolume
        let unityBefore = engine.engine.mainMixerNode.outputVolume == 1.0
        let watching = Atomic<Bool>(true)
        let lowestMain = OSAllocatedUnfairLock(initialState: Float(1))
        let bandMoved = Atomic<Bool>(false)
        let watcherDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInteractive).async {
            while watching.load(ordering: .acquiring) {
                let main = engine.engine.mainMixerNode.outputVolume
                lowestMain.withLock { $0 = min($0, main) }
                if engine.bandMixer.outputVolume != bandBefore { bandMoved.store(true, ordering: .releasing) }
                usleep(300)
            }
            watcherDone.signal()
        }
        usleep(20_000)
        engine.stop(reason: "self_test")
        watching.store(false, ordering: .releasing)
        watcherDone.wait()
        let fadeOK = unityBefore && lowestMain.withLock { $0 } < 0.5 && !bandMoved.load(ordering: .acquiring)
            && engine.bandMixer.outputVolume == bandBefore && engine.engine.mainMixerNode.outputVolume == 1.0 && !engine.engine.isRunning

        let reentrant = LiveJamEngine()
        _ = try reentrant.setupAudio(recordDir: nil, style: .funk, attachMicTap: false)
        let onQueue = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let innerDone = DispatchSemaphore(value: 0), outerDone = DispatchSemaphore(value: 0)
        let innerFrames = Atomic<Int>(-1)
        reentrant.sessionQueue.async {
            onQueue.signal()
            release.wait()                        // a session-queue callback, holding the queue...
            innerFrames.store(Int(reentrant.stop(reason: "from_session_queue").framesWritten), ordering: .releasing)
            innerDone.signal()                    // ...that stops the engine while another stop is waiting for the queue
        }
        onQueue.wait()
        DispatchQueue.global().async {
            reentrant.stop(reason: "first_stop")
            outerDone.signal()
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while !reentrant.isStopped && ProcessInfo.processInfo.systemUptime < deadline { usleep(500) }
        release.signal()
        let noDeadlock = innerDone.wait(timeout: .now() + 10) == .success && outerDone.wait(timeout: .now() + 10) == .success
        // A lone stop() from the session queue itself also completes.
        let lone = LiveJamEngine()
        _ = try lone.setupAudio(recordDir: nil, style: .funk, attachMicTap: false)
        let loneDone = DispatchSemaphore(value: 0)
        lone.sessionQueue.async { lone.stop(reason: "lone_session_queue_stop"); loneDone.signal() }
        let loneOK = loneDone.wait(timeout: .now() + 10) == .success && !lone.engine.isRunning
        check(rampOK && fadeOK && noDeadlock && innerFrames.load(ordering: .acquiring) == 0 && loneOK,
              String(format: "56. stop() fades the final output (ramp=%@, main mixer down to %.2f, band bus untouched and fader restored=%@), "
                     + "re-entrant stop on the session queue returns (%@, lone=%@)",
                     "\(rampOK)", lowestMain.withLock { $0 }, "\(fadeOK)", "\(noDeadlock)", "\(loneOK)"))
    } catch { check(false, "56. Stop fade / re-entrancy fixture failed: \(error)") }

    // 57) Bounded waits: the quit reply fires exactly once (completion or 8 s watchdog, whichever is first),
    //     and the microphone-permission wait can be interrupted.
    do {
        let queue = DispatchQueue(label: "livejam.selftest.oneshot")
        let timedOutFires = Atomic<Int>(0), fulfilledFires = Atomic<Int>(0), cancelledFires = Atomic<Int>(0)
        // Nothing to wait for after all (the app quits at once): neither the completion nor the deadline replies.
        let deadlineLogs = Atomic<Int>(0)
        let logTimeout: @Sendable () -> Void = { deadlineLogs.wrappingAdd(1, ordering: .relaxed) }
        let withdrawn = DeadlineOneShot(timeoutSec: 0.05, queue: queue, onTimeout: logTimeout) { cancelledFires.wrappingAdd(1, ordering: .relaxed) }
        withdrawn.cancel()
        withdrawn.fulfill()
        let timedOut = DeadlineOneShot(timeoutSec: 0.05, queue: queue, onTimeout: logTimeout) { timedOutFires.wrappingAdd(1, ordering: .relaxed) }
        let started = ProcessInfo.processInfo.systemUptime
        let fulfilled = DeadlineOneShot(timeoutSec: 0.25, queue: queue, onTimeout: logTimeout) { fulfilledFires.wrappingAdd(1, ordering: .relaxed) }
        fulfilled.fulfill()
        fulfilled.fulfill()                       // the completion arriving twice
        queue.sync {}
        let promptOK = fulfilledFires.load(ordering: .relaxed) == 1 && fulfilled.hasFired && ProcessInfo.processInfo.systemUptime - started < 0.2
        usleep(400_000)                           // past both deadlines
        timedOut.fulfill()                        // the stuck work finally returns: too late to reply twice
        queue.sync {}
        let onceOK = deadlineLogs.load(ordering: .relaxed) == 1 && timedOutFires.load(ordering: .relaxed) == 1 && fulfilledFires.load(ordering: .relaxed) == 1 && timedOut.hasFired
        let cancelOK = cancelledFires.load(ordering: .relaxed) == 0 && withdrawn.hasFired

        let granted = awaitPermissionDecision(pollSec: 0.005, cancelCheck: { false }) { answer in
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.03) { answer(true) }
        }
        let denied = awaitPermissionDecision(pollSec: 0.005, cancelCheck: nil) { answer in answer(false) }
        let late = OSAllocatedUnfairLock<(@Sendable (Bool) -> Void)?>(initialState: nil)
        var polls = 0
        let waitStart = ProcessInfo.processInfo.systemUptime
        let cancelled = awaitPermissionDecision(pollSec: 0.005, cancelCheck: { polls += 1; return polls >= 3 }) { answer in
            late.withLock { $0 = answer }         // the prompt is still up: nobody answers
        }
        let waited = ProcessInfo.processInfo.systemUptime - waitStart
        late.withLock { $0 }?(true)               // the player clicks after the CLI gave up: harmless
        let permissionOK = granted == true && denied == false && cancelled == nil && polls == 3 && waited < 1.0
        check(promptOK && onceOK && cancelOK && permissionOK,
              "57. One-shot deadline replies exactly once (on completion=\(promptOK), on timeout then late completion=\(onceOK), "
              + "never once cancelled=\(cancelOK)); "
              + "permission wait is interruptible (\(permissionOK), cancelled after \(Int(waited * 1000)) ms)")
    }

    // 58) Cancelling before bar 1 leaves nothing behind: no take, no empty folder — and a folder holding
    //     anything real is never removed.
    do {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: parent) }
        let fm = FileManager.default
        let predicateOK = sessionEndedBeforeBarOne(framesWritten: 0, barsCompleted: 0, eventsLogged: 0)
            && !sessionEndedBeforeBarOne(framesWritten: 256, barsCompleted: 0, eventsLogged: 0)
            && !sessionEndedBeforeBarOne(framesWritten: 0, barsCompleted: 1, eventsLogged: 0)
            && !sessionEndedBeforeBarOne(framesWritten: 0, barsCompleted: 0, eventsLogged: 3)

        // The engine opened the recording during setup; the player cancelled in the count-in.
        let cancelled = try uniqueSessionDirectoryURL(parent: parent, prefix: "jam")
        let countIn = MonoRecordingWriter()
        try countIn.open(in: cancelled, sampleRate: 48000)
        try [Float](repeating: 0.2, count: 256).withUnsafeBufferPointer {
            try countIn.writeTimestampedMono($0, startSec: -0.5, discontinuity: false)   // count-in audio: before the take
        }
        let nothing = countIn.close()
        let headerOnly = fm.fileExists(atPath: cancelled.appendingPathComponent("mic_dry.wav").path)
        let cancelOK = nothing.framesWritten == 0 && !nothing.savedAudio && headerOnly
            && sessionEndedBeforeBarOne(framesWritten: nothing.framesWritten, barsCompleted: 0, eventsLogged: 0)
            && discardEmptyTakeDirectory(cancelled) && !fm.fileExists(atPath: cancelled.path)

        let neverOpened = try uniqueSessionDirectoryURL(parent: parent, prefix: "jam")
        let emptyOK = discardEmptyTakeDirectory(neverOpened) && !fm.fileExists(atPath: neverOpened.path)
            && !discardEmptyTakeDirectory(parent.appendingPathComponent("never_existed"))

        let real = try uniqueSessionDirectoryURL(parent: parent, prefix: "jam")
        let take = MonoRecordingWriter()
        try take.open(in: real, sampleRate: 48000)
        try [Float](repeating: 0.2, count: 256).withUnsafeBufferPointer { try take.writeTimestampedMono($0, startSec: 0, discontinuity: false) }
        _ = take.close()
        let logged = try uniqueSessionDirectoryURL(parent: parent, prefix: "jam")
        try Data("{}".utf8).write(to: logged.appendingPathComponent("session_events.json"))
        let keptOK = !discardEmptyTakeDirectory(real) && fm.fileExists(atPath: real.appendingPathComponent("mic_dry.wav").path)
            && !discardEmptyTakeDirectory(logged) && fm.fileExists(atPath: logged.appendingPathComponent("session_events.json").path)
        check(predicateOK && cancelOK && emptyOK && keptOK,
              "58. Pre-bar-1 cancel: not a take (\(predicateOK)), header-only / empty folders removed (\(cancelOK && emptyOK)), real audio and event logs kept (\(keptOK))")
    } catch { check(false, "58. Pre-bar-1 cancel fixture failed: \(error)") }

    // 59) Take bookkeeping shared with the GUI: the event log loses nothing across threads, logged times stay
    //     on the WAV's timeline across a capture gap, and a HAL listener that cannot be removed leaves no
    //     callback (or bookkeeping) behind.
    do {
        let log = TakeEventLog<Int>()
        DispatchQueue.concurrentPerform(iterations: 8) { thread in
            for i in 0..<500 { log.append(contentsOf: [thread * 1000 + i]) }
        }
        log.append(contentsOf: [])
        let counted = log.count
        let drained = log.drain()
        let logOK = counted == 4000 && Set(drained).count == 4000 && log.count == 0 && log.drain().isEmpty

        let takeStart = 500.0
        // The tracker's stream began 30 ms after the take did (the first analysed buffer).
        let firstNote = takeRelativeSeconds(1.0, streamStartHostSec: takeStart + 0.03, takeStartHostSec: takeStart)
        // 2.0 s in, 0.5 s of capture is lost: the engine re-bases the stream anchor to (buffer start - tracker time).
        let rebased = (takeStart + 0.03 + 2.0 + 0.5) - 2.0
        let afterGap = takeRelativeSeconds(2.1, streamStartHostSec: rebased, takeStartHostSec: takeStart)
        let timeOK = abs(firstNote - 1.03) < 1e-9 && abs(afterGap - 2.63) < 1e-9
            && takeRelativeSeconds(0.7, streamStartHostSec: takeStart, takeStartHostSec: takeStart) == 0.7

        final class Captured: Sendable {}
        let registry = ListenerCookieRegistry<String>(maxRemovalAttempts: 4)
        var captured: Captured? = Captured()
        weak var weakCaptured = captured
        let fired = Atomic<Int>(0)
        let stuck = registry.register { [captured] in _ = captured; fired.wrappingAdd(1, ordering: .relaxed) }
        let healthy = registry.register { fired.wrappingAdd(10, ordering: .relaxed) }
        captured = nil
        registry.callback(for: stuck)?()
        let liveOK = fired.load(ordering: .relaxed) == 1 && weakCaptured != nil && registry.liveCount == 2
        var attempts: [String] = []
        // The HAL refuses to remove the "devices" listener twice, then lets go.
        var refusals = 2
        let remover: (Int, String) -> Bool = { cookie, key in
            attempts.append("\(cookie == stuck ? "stuck" : "other"):\(key)")
            if key == "devices" && refusals > 0 { refusals -= 1; return false }
            return true
        }
        registry.retire(cookie: stuck, keys: ["devices", "defaultOutput"], removeListener: remover)
        // The callback and everything it captured are gone at once, although one removal failed.
        let retiredOK = registry.callback(for: stuck) == nil && weakCaptured == nil && registry.liveCount == 1 && registry.orphanCount == 1
        registry.sweepOrphans(removeListener: remover)
        let stillOrphan = registry.orphanCount == 1
        registry.sweepOrphans(removeListener: remover)
        let clearedOK = stillOrphan && registry.orphanCount == 0
            && attempts == ["stuck:devices", "stuck:defaultOutput", "stuck:devices", "stuck:devices"]
        // A listener that can never be removed is retried a bounded number of times, then forgotten (it is inert).
        var hopeless = 0
        registry.retire(cookie: healthy, keys: ["gone"]) { _, _ in hopeless += 1; return false }
        for _ in 0..<10 { registry.sweepOrphans { _, _ in hopeless += 1; return false } }
        let boundedOK = hopeless == 4 && registry.orphanCount == 0 && registry.liveCount == 0 && registry.callback(for: healthy) == nil
        check(logOK && timeOK && liveOK && retiredOK && clearedOK && boundedOK,
              "59. Take event log is thread-safe (\(logOK)), solo timestamps follow the WAV across a gap (\(timeOK)), "
              + "failed listener removals are retired, retried and bounded (\(liveOK && retiredOK && clearedOK && boundedOK))")
    }

    // 60) Console columns are padded in Swift (no force-unwrapped C strings) and never truncate.
    do {
        let padOK = padRight("GROOVE", 11) == "GROOVE     " && padRight("LICK_ANSWER_LONG", 11) == "LICK_ANSWER_LONG"
            && padRight("", 3) == "   " && padRight("B♭m", 6).count == 6 && padRight("abc", 0) == "abc" && padRight("abc", -4) == "abc"
            && String(format: "[%@] | %@ |", padRight("riff_quote", 11), padRight("F♯m7", 6)) == "[riff_quote ] | F♯m7   |"
        check(padOK, "60. Column padding handles short, long, empty and non-ASCII labels")
    }

    testFinalHardening(check)
    testAuditRound5(check)
    testBuiltInDrumKit(check)
    let ran = passed + failures
    let skipNote = skipped > 0 ? " (\(skipped) skipped: optional fixture not present)" : ""
    print("\nSelf-test result: \(failures == 0 ? "ALL \(ran) PASSED" : "\(failures) of \(ran) FAILED")\(skipNote)")
    exit(failures == 0 ? 0 : 1)
}

/// The built-in acoustic kit and the drum-source priority chain. A redistributable build ships no sample files,
/// so these run the band with no external kit at all.
func testBuiltInDrumKit(_ check: (Bool, String) -> Void) {
    let frames = 512
    var l = [Float](repeating: 0, count: frames)
    var r = [Float](repeating: 0, count: frames)

    // 81) The built-in kit loads all 11 GM articulations; every round-robin take renders finite, audible,
    //     true-stereo audio that never exceeds full scale. Any output sample rate gets a kit.
    do {
        let rack = StudioDrumRack(sampleRate: 48000)
        let loaded = rack.loadBuiltInAcousticKit()
        let oneShot = !rack.loadBuiltInAcousticKit() && !rack.loadKit(directory: URL(fileURLWithPath: "live_jam/kit_socal"))
        rack.volume = 1
        var silent: [UInt8] = [], notFinite: [UInt8] = [], mono: [UInt8] = [], clipped: [UInt8] = []
        var takes = 0
        for note in StudioDrumRack.requiredNotes {
            for _ in 0..<3 {   // three hits walk every round-robin take of the articulation
                rack.resetAllVoices()
                for _ in 0..<4 { rack.renderInto(left: &l, right: &r, frames: frames) }   // the previous take fades out
                rack.trigger(note: note, velocity: 127)
                var peakL: Float = 0, peakR: Float = 0, width: Float = 0, finite = true
                for _ in 0..<12 {
                    rack.renderInto(left: &l, right: &r, frames: frames)
                    for i in 0..<frames {
                        finite = finite && l[i].isFinite && r[i].isFinite
                        peakL = max(peakL, abs(l[i]))
                        peakR = max(peakR, abs(r[i]))
                        width = max(width, abs(l[i] - r[i]))
                    }
                }
                takes += 1
                if !finite { notFinite.append(note) }
                if peakL < 0.05 || peakR < 0.05 { silent.append(note) }
                if width < 1e-3 { mono.append(note) }
                if max(peakL, peakR) > 1.0 { clipped.append(note) }
            }
        }
        let cd = StudioDrumRack(sampleRate: 44100)
        var cdPeak: Float = 0
        if cd.loadBuiltInAcousticKit() {
            cd.trigger(note: GMDrum.snare, velocity: 110)
            cd.renderInto(left: &l, right: &r, frames: frames)
            cdPeak = l.map { abs($0) }.max() ?? 0
        }
        let named = rack.loadedKitName == StudioDrumRack.builtInAcousticKitName
        check(loaded && oneShot && named && rack.isLoaded && takes == 33 && silent.isEmpty && notFinite.isEmpty && mono.isEmpty
                && clipped.isEmpty && cdPeak > 0.05,
              "81. Built-in acoustic kit: 11/11 GM articulations loaded (\(loaded)), one-shot load (\(oneShot)), \(takes) takes "
              + "finite (\(notFinite.isEmpty)), audible in both channels (\(silent.isEmpty)), stereo (\(mono.isEmpty)), "
              + "within full scale (\(clipped.isEmpty)); 44.1 kHz kit renders (\(cdPeak > 0.05))")
    }

    // 82) Built-in kit hi-hat choke: an open hat rings on by itself, and is silenced by a closed or a pedal hat.
    do {
        /// Peak of the rack 0.43-0.47 s after an open hat, with `closer` (if any) landing 21 ms after it.
        /// By then the closing hat's own one-shot (0.32 s at most) has finished.
        func openHatTail(closer: UInt8?) -> Float {
            let rack = StudioDrumRack(sampleRate: 48000)
            guard rack.loadBuiltInAcousticKit() else { return -1 }
            rack.volume = 1
            rack.trigger(note: GMDrum.openHat, velocity: 120)
            for _ in 0..<2 { rack.renderInto(left: &l, right: &r, frames: frames) }
            if let closer { rack.trigger(note: closer, velocity: 90) }
            for _ in 0..<38 { rack.renderInto(left: &l, right: &r, frames: frames) }
            var peak: Float = 0
            for _ in 0..<4 {
                rack.renderInto(left: &l, right: &r, frames: frames)
                for i in 0..<frames { peak = max(peak, abs(l[i]), abs(r[i])) }
            }
            return peak
        }
        let ringing = openHatTail(closer: nil)
        let closed = openHatTail(closer: GMDrum.closedHat), pedal = openHatTail(closer: GMDrum.pedalHat)
        check(ringing > 0.02 && closed >= 0 && closed < 1e-4 && pedal >= 0 && pedal < 1e-4,
              String(format: "82. Built-in kit hi-hat choke: open hat rings on (%.3f), closed hat chokes it (%.6f), pedal hat chokes it (%.6f)",
                     ringing, closed, pedal))
    }

    // 83) Drum-source priority: an external WAV kit wins when it is there and valid; no kit, a missing folder
    //     or an incomplete kit all land on the built-in acoustic kit; each label names what actually loaded.
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    do {
        /// Writes a kit folder of 20 ms stereo one-shots for `notes`, with its manifest.
        func writeKit(_ directory: URL, notes: [UInt8]) throws {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            guard let fmt = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2),
                  let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 960), let ch = buf.floatChannelData else {
                throw CocoaError(.fileWriteUnknown)
            }
            buf.frameLength = 960
            for i in 0..<960 {
                ch[0][i] = 0.5
                ch[1][i] = 0.5
            }
            let wavSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000.0, AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            ]
            var manifest: [String: [String]] = [:]
            for note in notes {
                let name = "hit_\(note).wav"
                let file = try AVAudioFile(forWriting: directory.appendingPathComponent(name), settings: wavSettings,
                                           commonFormat: .pcmFormatFloat32, interleaved: false)
                try file.write(from: buf)
                file.close()
                manifest[String(note)] = [name]
            }
            try JSONSerialization.data(withJSONObject: manifest).write(to: directory.appendingPathComponent("kit_manifest.json"))
        }
        let fullKit = root.appendingPathComponent("full/kit_socal"), partialKit = root.appendingPathComponent("partial/kit_socal")
        try writeKit(fullKit, notes: StudioDrumRack.requiredNotes)
        try writeKit(partialKit, notes: Array(StudioDrumRack.requiredNotes.dropLast()))   // no ride

        let external = StudioDrumRack(), none = StudioDrumRack(), missing = StudioDrumRack(), partial = StudioDrumRack()
        let externalOK = external.loadBestKit(externalKit: fullKit) == "Studio Kit (SoCal)" && external.loadedKitName == "kit_socal"
        let builtIn = DrumSourceLabel.builtInAcoustic
        let noneOK = none.loadBestKit(externalKit: nil) == builtIn && none.loadedKitName == StudioDrumRack.builtInAcousticKitName
        let missingOK = missing.loadBestKit(externalKit: root.appendingPathComponent("absent/kit_socal")) == builtIn
        let partialOK = partial.loadBestKit(externalKit: partialKit) == builtIn && partial.loadedKitName == StudioDrumRack.builtInAcousticKitName
        // The external kit really is the one playing: its one-shots are a constant 0.5.
        external.volume = 1
        external.renderInto(left: &l, right: &r, frames: frames)   // one quantum for the volume ramp to settle
        external.trigger(note: GMDrum.kick, velocity: 127)
        external.renderInto(left: &l, right: &r, frames: frames)
        let playsExternal = abs(l[100] - 0.5) < 1e-3 && abs(r[100] - 0.5) < 1e-3
        let labelsOK = builtIn == "Studio Kit (Built-in Acoustic)" && DrumSourceLabel.appleGM == "Apple GM Percussion"
            && DrumSourceLabel.externalKit(URL(fileURLWithPath: "/tmp/kit_brushes")) == "Studio Kit (brushes)"
        let userKitOK = LiveJamEngine.userStudioKitURL?.path.hasSuffix("/Library/Application Support/FretPositive/kit_socal") == true
        check(externalOK && playsExternal && noneOK && missingOK && partialOK && labelsOK && userKitOK,
              "83. Drum-source priority: external kit first (\(externalOK && playsExternal)); built-in acoustic with no kit (\(noneOK)), "
              + "a missing folder (\(missingOK)) or an incomplete kit (\(partialOK)); honest labels (\(labelsOK)); "
              + "user kit folder in Application Support (\(userKitOK))")
    } catch { check(false, "83. Drum-source priority fixture: \(error)") }

    // 84) No external kit (a redistributable build): the live band graph and the offline renderer both run on
    //     the built-in acoustic kit, say so, and a full band with stacked crashes stays inside the headroom.
    do {
        let engine = LiveJamEngine()
        engine.externalStudioKitURL = nil
        _ = try engine.setupAudio(recordDir: nil, style: .funk, attachMicTap: false)
        let (routed, _) = engine.verifyAudioGraphRouting()
        let liveLabel = engine.drumSourceLabel
        let liveOK = routed && liveLabel == DrumSourceLabel.builtInAcoustic && engine.studioDrumNode != nil
            && engine.studioDrums?.loadedKitName == StudioDrumRack.builtInAcousticKitName
        engine.stop(reason: "self_test")

        let hits: [UInt8] = [GMDrum.kick, GMDrum.closedHat, GMDrum.snare, GMDrum.openHat, GMDrum.crash, GMDrum.ride]
        let drumsOnly = hits.enumerated().map { i, note in
            ScheduledMIDIEvent(track: "drums", barIdx: 0, logicalSlot: i, timeSec: 0.05 + 0.2 * Double(i), note: note, vel: 110, durSec: 0.1)
        }
        let drums = try renderOfflineStudioMix(guitarSamples: [], guitarSampleRate: 48000, events: drumsOnly, style: .funk,
                                               durationSec: 1.5, outURL: nil, externalKitURL: nil)
        let stress = LiveBandBrain(bpm: 180.0, style: .funk, rootMidi: 36, keyName: "Cm")
        stress.scheduleOpeningBar()
        for b in 1..<4 { stress.ensureBarScheduledAhead(forNowJamSec: Double(b) * stress.barSec - 0.1, lookaheadSec: 0.16, maxBars: 4) }
        _ = stress.requestEnding(nowJamSec: 3.0 * stress.barSec)
        let band = try renderOfflineStudioMix(guitarSamples: [], guitarSampleRate: 48000, events: stress.allScheduledEvents, style: .funk,
                                              durationSec: 4.0 * stress.barSec, outURL: nil, externalKitURL: nil)
        let offlineOK = drums.drumSource == DrumSourceLabel.builtInAcoustic && band.drumSource == DrumSourceLabel.builtInAcoustic
            && drums.bandPeak.isFinite && drums.bandPeak > 0.05 && band.bandPeak > 0.10 && band.bandPeak <= 1.01
        check(liveOK && offlineOK,
              String(format: "84. No external kit: live graph on \"%@\" (%@), offline mix on \"%@\" (drums-only peak %.3f, "
                     + "180 BPM full-band peak %.3f <= 1.01)", liveLabel, "\(liveOK)", drums.drumSource, drums.bandPeak, band.bandPeak))
    } catch { check(false, "84. Built-in kit band graph failed: \(error)") }
}

/// Regression tests for the callback, clock, file and queue boundaries, without opening a microphone.
func testFinalHardening(_ check: (Bool, String) -> Void) {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    let rate = 48_000.0
    let block = [Float](repeating: 0.25, count: 256)

    do {
        let dir = root.appendingPathComponent("solo_device")
        let wav = dir.appendingPathComponent("mic_dry.wav")
        final class TeardownProbe: AVAudioEngine {
            var didStop: (() -> Void)?
            var mixerReads = 0
            override var mainMixerNode: AVAudioMixerNode { mixerReads += 1; return super.mainMixerNode }
            override func stop() { didStop?(); super.stop() }
        }
        let output = TeardownProbe()
        let engine = LiveJamEngine(outputEngine: output)
        guard engine.openRecordingFile(in: dir) == nil else { throw CocoaError(.fileWriteUnknown) }
        let tracker = PolyphonicGuitarTracker(sampleRate: rate, enableNeuralHybrid: false)
        engine.ear = LiveMusicalEar(bpm: 120, style: .funk, sampleRate: rate, silenceThresh: 0.008, latencyOffsetSec: 0)
        engine.polyTracker = tracker
        engine.onGuitarVisualEvents = { _, _ in }
        engine.beginSoloTimeline(at: 10)
        let sink = MicSinkState(ring: engine.micRing, rate: rate, interleaved: false, channels: 1)
        func push(_ index: Int, at deviceTime: Double) {
            // Exercise the native sink entry. Host time is continuous even across the device-side hole.
            var ts = AudioTimeStamp()
            ts.mFlags = [.hostTimeValid, .sampleTimeValid]
            ts.mHostTime = AVAudioTime.hostTime(forSeconds: 10 + Double((index - 1) * block.count) / rate)
            ts.mSampleTime = deviceTime
            block.withUnsafeBytes { bytes in
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1,
                    mDataByteSize: UInt32(bytes.count), mData: UnsafeMutableRawPointer(mutating: bytes.baseAddress)))
                withExtendedLifetime(sink) {
                    _ = captureMic(Unmanaged.passUnretained(sink).toOpaque(), &ts, UInt32(block.count), &list)
                }
            }
        }
        push(1, at: 0)
        _ = engine.sessionQueue.sync { engine.drainMicRing(sampleRate: rate) }
        push(2, at: 512)
        var publishedBeforeStop: Int64?
        output.didStop = { publishedBeforeStop = try? AVAudioFile(forReading: wav).length }
        let result = engine.stop()
        push(3, at: 768)
        let audio = try loadMonoAudioBounded(url: wav)
        check(audio.samples == block + [Float](repeating: 0, count: 256) + block && result.framesWritten == 768
              && result.droppedFrames == 256 && result.gapCount == 1 && result.savedStatus("Saved session").contains("dropout"),
              "61. Device sampleTime 0 → 512 produces 768 WAV frames, 256 missing, one gap and a dropout status")
        check(publishedBeforeStop == 768 && output.mixerReads == 0 && tracker.inputDurationSec == 512 / rate
              && drainAll(engine.micRing).samples.isEmpty,
              "62. Stop freezes capture, tracks the Solo tail and closes WAV before output teardown; mic-only never requests the mixer")
    } catch { check(false, "61–62. Device dropout and final-drain fixture: \(error)") }

    do {
        let dir = root.appendingPathComponent("jam_crash")
        let wav = dir.appendingPathComponent("mic_dry.wav")
        var writer: MonoRecordingWriter? = MonoRecordingWriter()
        try writer!.open(in: dir, sampleRate: rate)
        let second = [Float](repeating: 0.5, count: 48_000)
        try second.withUnsafeBufferPointer { try writer!.writeTimestampedMono($0, startSec: 0, discontinuity: false) }
        try block.withUnsafeBufferPointer { try writer!.writeTimestampedMono($0, startSec: 1, discontinuity: false) }
        let checkpoint = try Data(contentsOf: wav)
        let publishedBytes = checkpoint.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 40, as: UInt32.self)) }
        let publishedFrames = try AVAudioFile(forReading: wav).length
        let skippedLive = try !repairOrphanedWavHeaderIfNeeded(at: wav)
        writer = nil // drops the descriptor without running close() or another header checkpoint
        recoverSessionRecordings(in: root)
        let recovered = try loadMonoAudioBounded(url: wav).samples
        let stable = try !repairOrphanedWavHeaderIfNeeded(at: wav)
        let handle = try FileHandle(forWritingTo: wav)
        for offset: UInt64 in [4, 40] {
            try handle.seek(toOffset: offset)
            try handle.write(contentsOf: Data(repeating: 0, count: 4))
        }
        try handle.close()
        let repairedZero = try repairOrphanedWavHeaderIfNeeded(at: wav)
        let reopened = try AVAudioFile(forReading: wav).length
        check(publishedBytes == 96_000 && publishedFrames >= 48_000 && skippedLive && stable && repairedZero
              && recovered == second + block && reopened == 48_256,
              "63. Unclosed PCM checkpoint is readable, active take is protected and startup repairs stale and zero WAV lengths")
    } catch { check(false, "63. Crash-recovery fixture: \(error)") }

    do {
        let writer = MonoRecordingWriter()
        try writer.open(in: root.appendingPathComponent("solo_bounded"), sampleRate: 1000)
        try block.withUnsafeBufferPointer {
            try writer.writeTimestampedMono($0, startSec: 0, discontinuity: false)
            try writer.writeTimestampedMono($0, startSec: 45, discontinuity: true, missingFrames: 45_000)
        }
        let bounded = writer.close()
        check(bounded.savedAudio && bounded.framesWritten == 30_512 && bounded.droppedFrames == 45_000 && bounded.gapCount == 1,
              "63b. A measured 45-second device loss is reported in full and silence is bounded to 30 seconds")
    } catch { check(false, "63b. Bounded device gap fixture: \(error)") }

    do {
        // The older AVAudioFile writer placed JUNK/FLLR ahead of PCM. Reuse its real fixture header.
        let fixture = URL(fileURLWithPath: "fixtures/real_guitar/solo_mic_dry.wav")
        let handle = try FileHandle(forReadingFrom: fixture)
        defer { try? handle.close() }
        var header = try handle.read(upToCount: 4096) ?? Data()
        guard header.count == 4096, header[4088..<4092].elementsEqual("data".utf8) else { throw CocoaError(.fileReadCorruptFile) }
        for i in [4, 4092] { header.replaceSubrange(i..<i+4, with: [UInt8](repeating: 0, count: 4)) }
        let wav = root.appendingPathComponent("legacy.wav")
        try (header + Data(repeating: 1, count: 1024)).write(to: wav)
        let fixed = try repairOrphanedWavHeaderIfNeeded(at: wav)
        let length = try AVAudioFile(forReading: wav).length
        var annotated = try Data(contentsOf: wav)
        annotated.append(contentsOf: [76, 73, 83, 84, 4, 0, 0, 0, 73, 78, 70, 79]) // LIST/INFO
        withUnsafeBytes(of: UInt32(annotated.count - 8).littleEndian) { annotated.replaceSubrange(4..<8, with: $0) }
        try annotated.write(to: wav)
        let kept = try !repairOrphanedWavHeaderIfNeeded(at: wav)
        let after = try Data(contentsOf: wav)
        check(fixed && length == 512 && kept && after == annotated,
              "63c. Legacy 4096-byte AVAudioFile header recovers all PCM; valid trailing RIFF metadata is preserved")
    } catch { check(false, "63c. Legacy WAV recovery fixture: \(error)") }

    var timeline = HopTimeline()
    let anchor = 9_000_000.0
    var largestError = 0.0
    for frame in stride(from: 0, to: 86_400_000, by: 256) {
        _ = timeline.align(bufStartSec: anchor + Double(frame) / rate * 1.00004, pendingSamples: 0, sampleRate: rate)
        let end = timeline.advance(hopSamples: 256, sampleRate: rate)
        let wavSec = Double(frame + 256) / rate
        let event = takeRelativeSeconds(wavSec, streamStartHostSec: timeline.streamStartSec!, takeStartHostSec: anchor)
        largestError = max(largestError, abs(event - wavSec), abs((end - anchor) - wavSec))
    }
    check(largestError < 0.000001 && timeline.resyncCount == 0,
          String(format: "64. 30 min at +40 ppm: zero re-anchors, maximum event-to-WAV error %.6f ms", largestError * 1000))

    do {
        let good = RecordingResult(framesWritten: 256, failedError: nil)
        let lost = RecordingResult(framesWritten: 768, failedError: nil, droppedFrames: 256, gapCount: 1, sampleRate: rate)
        let bad = RecordingResult(framesWritten: 1, failedError: "WAV close failed")
        func message(_ result: RecordingResult, _ files: [String] = []) -> String? {
            result.saveMessage(for: "previous take", currentGeneration: false, failedJSON: files, success: "Saved session")?.text
        }
        let failed = message(bad, ["solo_events.json", "audio_dropout.json"]) ?? ""
        check(message(good) == nil && message(lost)?.contains("dropout") == true && failed.contains("WAV close failed")
              && failed.contains("audio_dropout.json") && failed.contains("solo_events.json")
              && message(good, ["session_events.json"])?.contains("session_events.json") == true,
              "65. Superseded jam and Solo save warnings survive restart, including simultaneous WAV and JSON errors")

        var invoked = false
        do {
            _ = try resampleMonoTo48k(block, fromRate: 44100) { _, _, _ in invoked = true; return false }
            check(false, "66. Converter failure was accepted")
        } catch {
            check(invoked && error.localizedDescription.contains("48000"), "66. Offline 44.1 kHz converter failure throws a rate-specific export error")
        }
    }

    do {
        let input = Pipe()
        let queue = DispatchQueue(label: "selftest.stdin.session")
        let seen = Atomic<Int>(0)
        let first = DispatchSemaphore(value: 0)
        let source = SessionInputSource(fd: input.fileHandleForReading.fileDescriptor, queue: queue) { key in
            dispatchPrecondition(condition: .onQueue(queue))
            if key == "E" { seen.wrappingAdd(1, ordering: .relaxed); first.signal() }
        }
        try input.fileHandleForWriting.write(contentsOf: Data("E".utf8))
        let received = first.wait(timeout: .now() + 2) == .success
        try input.fileHandleForWriting.write(contentsOf: Data(repeating: 69, count: 256))
        source.cancelAndDrain()
        let final = seen.load(ordering: .relaxed)
        try input.fileHandleForWriting.write(contentsOf: Data("E".utf8))
        queue.sync {}
        check(received && final >= 1 && seen.load(ordering: .relaxed) == final,
              "67. Buffered E keys run on sessionQueue; cancelling and draining fences every mutation before debrief")
    } catch { check(false, "67. Keyboard shutdown fixture: \(error)") }

    do {
        let rack = StudioDrumRack()
        guard let kit = LiveJamEngine.resolveStudioKitURL(), rack.loadKit(directory: kit) else { throw CocoaError(.fileReadUnknown) }
        var left = [Float](repeating: 0, count: 256), right = left
        func render() -> Float {
            rack.renderInto(left: &left, right: &right, frames: 256, quantumStartHostSec: 1)
            return left.map(abs).max() ?? 0
        }
        // Write across the ring boundary repeatedly; put a reset behind a full batch of cancels.
        for _ in 0..<30 {
            for _ in 0..<128 { rack.scheduleTrigger(note: GMDrum.snare, velocity: 100, atHostSec: 1, barIdx: 1, logicalSlot: 1) }
            for bar in 0..<65 { rack.cancelBarSlice(barIdx: bar + 2, fromSlot: 0) }
            rack.resetAllVoices()
            if render() != 0 { throw NSError(domain: "Drum SPSC reset", code: 68) }
        }
        rack.trigger(note: GMDrum.kick, velocity: 110)
        weak var heldRack: StudioDrumRack?
        var node: AVAudioSourceNode? = autoreleasepool {
            let scratch = StudioDrumRack()
            heldRack = scratch
            return scratch.makeSourceNode(format: AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!)
        }
        let held = node != nil && heldRack != nil
        node = nil
        check(held && heldRack == nil && render() > 0.01,
              "68. Drum SPSC wraps, honors reset at capacity and resumes; source node owns its callback state exactly for its lifetime")
    } catch { check(false, "68. SPSC fixture: \(error)") }

    do {
        let ear = LiveMusicalEar(bpm: 120, style: .funk, sampleRate: rate, silenceThresh: 0.008, latencyOffsetSec: 0)
        let sane = block.withUnsafeBufferPointer { pcm in
            [Double.infinity, .nan, .greatestFiniteMagnitude, 1e10].allSatisfy { stamp in
                let (frame, bars) = ear.processHop(pcm, rawTimeSec: stamp)
                return bars.isEmpty && frame.barIdx == 0
            }
        }
        let engine = LiveJamEngine()
        engine.ear = ear
        engine.brain = LiveBandBrain(bpm: 120, style: .funk, rootMidi: 45, keyName: "Am")
        var level = 0.0, hudFrames = 0
        engine.onInputLevel = { level = $0 }
        engine.onHudUpdate = { _, _ in hudFrames += 1 }
        engine.startLiveJam(cancelCheck: { true }) // entered count-in, before the first click
        pushTestAudio(engine.micRing, channels: [block], interleaved: false, format: .float32, endHostSec: 1)
        _ = engine.sessionQueue.sync { engine.drainMicRing(sampleRate: rate) }
        let result = engine.stop()
        check(sane && level > 0 && hudFrames == 0 && result.framesWritten == 0,
              "69. Corrupt hop times cannot advance bars; count-in drives the input meter with analysis and recording gated")
    }

    do {
        let altered = [("C7#11", 6), ("C7b13", 8)].allSatisfy { name, pc in
            ChordSymbol.parse(name)?.voiced().chordB.contains { $0 % 12 == pc } == true
        }
        let augmented = ["Caug7", "C7+", "C+7"].allSatisfy { name in
            guard let chord = ChordSymbol.parse(name) else { return false }
            return [chord.voiced().chordA, chord.voiced().chordB].allSatisfy { Set($0.map { $0 % 12 }).isSuperset(of: [8, 10]) }
        }
        check(altered && augmented && ["C7-9", "C7+9"].allSatisfy { ChordSymbol.parse($0)?.spellsNaturalNinth == false }
              && ChordSymbol.parse("C9")?.spellsNaturalNinth == true,
              "70. Written sharp 11, flat 13 and augmented sevenths sound; altered ninths exclude the natural-ninth grip")
    }

    do {
        let valid = parseCLI(["--input-channel", "1"]).selectedChannel == 0 && parseCLI(["--input-channel", "8"]).selectedChannel == 7
            && parseCLI([]).selectedChannel == nil
        func status(_ args: [String]) throws -> Int32 {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            proc.arguments = args + ["--help"] // never opens a device if a validation regresses
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus
        }
        let invalid = try [["--input-channel", "0"], ["--input-channel", "9"], ["--input-channel", "x"], ["--key", "H#"]]
            .allSatisfy { try status($0) == 64 }
        check(valid && invalid && [44100, 48000, 88200, 96000, 176400, 192000].map(LiveJamEngine.inputBufferFrames)
              == [256, 256, 512, 512, 1024, 1024]
              && LiveJamEngine.originalBufferToRestore(current: 512, requested: 256, original: 1024) == nil
              && LiveJamEngine.originalBufferToRestore(current: 256, requested: 256, original: 1024) == 1024, "71. Channel pinning maps 1–8 to 0–7, invalid keys/channels exit 64, HAL requests scale with rate")
    } catch { check(false, "71. CLI validation fixture: \(error)") }
}

/// Audit round 5: the exception barrier, post-gap clocks, capture-loss accounting, the take timeline, the
/// writer's opening gap, Stop's final analysis, the atomic setup gate and written chord extensions.
func testAuditRound5(_ check: (Bool, String) -> Void) {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    let rate = 48_000.0
    let block = [Float](repeating: 0.25, count: 256)
    let silence = [Float](repeating: 0, count: 256)

    /// One native sink callback of `block`. `sampleTime == nil` leaves only the host clock valid;
    /// `readable == false` advertises 256 frames over a zero-byte buffer.
    func capture(_ sink: MicSinkState, hostSec: Double, sampleTime: Double?, readable: Bool = true) {
        var ts = AudioTimeStamp()
        ts.mFlags = sampleTime == nil ? [.hostTimeValid] : [.hostTimeValid, .sampleTimeValid]
        ts.mHostTime = AVAudioTime.hostTime(forSeconds: hostSec)
        ts.mSampleTime = sampleTime ?? 0
        block.withUnsafeBytes { bytes in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1,
                mDataByteSize: readable ? UInt32(bytes.count) : 0,
                mData: readable ? UnsafeMutableRawPointer(mutating: bytes.baseAddress) : nil))
            withExtendedLifetime(sink) {
                _ = captureMic(Unmanaged.passUnretained(sink).toOpaque(), &ts, UInt32(block.count), &list)
            }
        }
    }

    /// A recorded Solo take fed through the native sink entry; everything still queued is saved by `stop()`.
    func soloTake(_ name: String, _ feed: (MicSinkState) -> Void) throws -> (result: RecordingResult, samples: [Float]) {
        let dir = root.appendingPathComponent(name)
        let engine = LiveJamEngine()
        guard engine.openRecordingFile(in: dir) == nil else { throw CocoaError(.fileWriteUnknown) }
        engine.beginSoloTimeline(at: 10)
        feed(MicSinkState(ring: engine.micRing, rate: rate, interleaved: false, channels: 1))
        let result = engine.stop()
        return (result, try loadMonoAudioBounded(url: dir.appendingPathComponent("mic_dry.wav")).samples)
    }

    // 72) An NSException raised by AVAudioEngine during setup becomes a Swift error instead of a crash.
    do {
        var caught: NSError?
        let survived = !LJTryObjC({
            NSException(name: .invalidArgumentException, reason: "boom", userInfo: nil).raise()
        }, &caught)
        let described = caught?.domain == LJObjCExceptionDomain && caught?.localizedDescription == "boom"
            && caught?.userInfo[LJObjCExceptionNameKey] as? String == NSExceptionName.invalidArgumentException.rawValue
        var untouched: NSError?
        let clean = LJTryObjC({}, &untouched) && untouched == nil && !LJTryObjC({ NSException(name: .genericException, reason: nil, userInfo: nil).raise() }, nil)
        // The real thing: AVAudioEngine refuses to connect nodes it does not hold by raising.
        let graph = AVAudioEngine()
        var graphError: NSError?
        do {
            try withObjCExceptionBarrier(while: "connecting a test node") {
                graph.connect(AVAudioMixerNode(), to: AVAudioMixerNode(), format: nil)
            }
        } catch { graphError = error as NSError }
        var ran = false
        let passes = (try? withObjCExceptionBarrier(while: "doing nothing") { ran = true }) != nil && ran
        check(survived && described && clean && passes && graphError?.domain == "LiveJam" && graphError?.code == audioGraphExceptionErrorCode
              && graphError?.localizedDescription.contains("connecting a test node") == true
              && (graphError?.userInfo[NSUnderlyingErrorKey] as? NSError)?.domain == LJObjCExceptionDomain,
              "72. LJTryObjC catches a raised NSException as an NSError (\(survived && described && clean)); "
              + "a refused AVAudioEngine connect surfaces as a Swift error (\(graphError != nil && passes))")
    }

    // 73) A long (but finite) capture gap at a fast tempo moves the ear's bar clock on; it never wedges.
    do {
        let barSec = 4 * 60.0 / 180.0
        func bars(_ stamps: [Double]) -> (indices: [Int], completed: Int) {
            let ear = LiveMusicalEar(bpm: 180, style: .funk, sampleRate: rate, silenceThresh: 0.008, latencyOffsetSec: 0)
            var indices: [Int] = [], completed = 0
            block.withUnsafeBufferPointer { pcm in
                for stamp in stamps {
                    let (frame, done) = ear.processHop(pcm, rawTimeSec: stamp)
                    indices.append(frame.barIdx)
                    completed += done.count
                }
            }
            return (indices, completed)
        }
        let stamps = [0.01, 25.0, 26.0, 40.0, 60.0]
        let afterGap = bars(stamps)
        let expected = stamps.map { Int(floor($0 / barSec)) }
        // 25 s is past the old 17-bar ceiling (22.7 s at 180 BPM), which froze the clock on bar 0 for good.
        let advances = afterGap.indices == expected && expected == [0, 18, 19, 30, 45] && afterGap.completed == 45
        // A jump longer than one hop may take is followed over the next hops, not refused.
        let far = bars([0.01, 100, 100, 100, 100, 100.2])
        let converges = zip(far.indices, far.indices.dropFirst()).allSatisfy { $0 <= $1 } && far.indices[1] > 0
            && far.indices.last == Int(floor(100.2 / barSec)) && far.indices[1] <= Int(ceil(LiveMusicalEar.maxHopJumpSec / barSec))
        check(advances && converges,
              "73. 180 BPM hops at 0.01/25/26/40/60 s land on bars \(afterGap.indices) (never wedged at bar 0); a 100 s jump converges \(far.indices)")
    }

    // 74) Capture-loss accounting: sub-block sample-time gaps, unreadable callbacks, host-clock-only holes.
    do {
        let oneFrame = try soloTake("gap_one_frame") { sink in
            capture(sink, hostSec: 10, sampleTime: 0)
            capture(sink, hostSec: 10 + 256 / rate, sampleTime: 257)
        }
        let oneFrameOK = oneFrame.samples == block + [0] + block && oneFrame.result.framesWritten == 513
            && oneFrame.result.droppedFrames == 1 && oneFrame.result.gapCount == 1
        let zeroByte = try soloTake("gap_zero_byte") { sink in
            capture(sink, hostSec: 10, sampleTime: 0)
            capture(sink, hostSec: 10 + 256 / rate, sampleTime: 256, readable: false)
            capture(sink, hostSec: 10 + 512 / rate, sampleTime: 512)
        }
        let zeroByteOK = zeroByte.samples == block + silence + block && zeroByte.result.droppedFrames >= 256
            && zeroByte.result.droppedFrames == 256 && zeroByte.result.gapCount == 1
        let hostOnly = try soloTake("gap_host_only") { sink in
            capture(sink, hostSec: 10, sampleTime: nil)
            capture(sink, hostSec: 10 + 256 / rate, sampleTime: nil)                 // contiguous
            capture(sink, hostSec: 10 + 512 / rate + 0.1, sampleTime: nil)           // a 100 ms hole
        }
        // Ordinary scheduling jitter on the host clock (20 ms here) is not a hole.
        let jitterRing = RealtimeMicRingBuffer(capacity: 4096, selectedChannel: nil)
        for (index, lateSec) in [0.0, 0.02, 0.0, 0.015].enumerated() {
            pushTestAudio(jitterRing, channels: [block], interleaved: false, format: .float32,
                          endHostSec: 10 + Double((index + 1) * 256) / rate + lateSec, sampleRate: rate)
        }
        let jitter = drainAll(jitterRing)
        let hostOnlyOK = hostOnly.result.droppedFrames > 0 && hostOnly.result.droppedFrames == 4800 && hostOnly.result.gapCount == 1
            && hostOnly.samples == block + block + [Float](repeating: 0, count: 4800) + block
            && jitter.samples.count == 1024 && jitter.dropped == 0 && jitterRing.unreportedDroppedFrames == 0
        // Contiguous device sample times are never second-guessed by the host clock.
        let steadyRing = RealtimeMicRingBuffer(capacity: 4096, selectedChannel: nil)
        for (index, endHostSec) in [10.0, 10.5].enumerated() {
            pushTestAudio(steadyRing, channels: [block], interleaved: false, format: .float32,
                          endHostSec: endHostSec, sampleTime: Double(index * 256), sampleRate: rate)
        }
        let steady = drainAll(steadyRing)
        check(oneFrameOK && zeroByteOK && hostOnlyOK && steady.dropped == 0 && steady.samples == block + block
              && steadyRing.unreportedDroppedFrames == 0,
              "74. Device frames 0 → 257 save 513 frames with 1 dropped (\(oneFrameOK)); a zero-byte 256-frame callback counts "
              + "\(zeroByte.result.droppedFrames) dropped (\(zeroByteOK)); a host-clock-only 100 ms hole counts \(hostOnly.result.droppedFrames) (\(hostOnlyOK))")
    } catch { check(false, "74. Capture-loss fixture: \(error)") }

    // 75) A note struck before a capture gap, but confirmed after it, keeps its place in front of the silence.
    do {
        var clock = HopTimeline()
        _ = clock.align(bufStartSec: 100, pendingSamples: 0, sampleRate: rate)
        clock.deliver(frames: 89_088)                                    // 1.856 s reached the tracker
        _ = clock.align(bufStartSec: 102.856, pendingSamples: 0, sampleRate: rate, discontinuity: true, droppedFrames: 48_000)
        clock.deliver(frames: 256)
        guard let map = clock.takeTimeline(takeStartHostSec: 100) else { throw CocoaError(.featureUnsupported) }
        // The batch is emitted after the gap; each event's own time decides whether it moves.
        let beforeGap = map.takeSeconds(1.790667), afterGap = map.takeSeconds(2.2), atGap = map.takeSeconds(1.856)
        let unitOK = map.gaps == [GapShift(trackerTimeSec: 1.856, cumulativeSilenceSec: 1.0)]
            && beforeGap == 1.790667 && abs(afterGap - 3.2) < 1e-9 && abs(atGap - 2.856) < 1e-9
        // Gaps accumulate, old ones retire without losing their silence, and a late first buffer is an offset.
        var busy = HopTimeline()
        _ = busy.align(bufStartSec: 50.25, pendingSamples: 0, sampleRate: rate)
        for _ in 0..<(HopTimeline.maxGapShifts + 6) {
            busy.deliver(frames: 4800)
            _ = busy.align(bufStartSec: 0, pendingSamples: 0, sampleRate: rate, discontinuity: true, droppedFrames: 480)
        }
        let many = busy.takeTimeline(takeStartHostSec: 50)
        let manyOK = many?.gaps.count == HopTimeline.maxGapShifts && many?.streamOffsetSec == 0.25
            && abs((many?.takeSeconds(0.05) ?? 0) - (0.05 + 0.25 + 0.06)) < 1e-9
            && abs((many?.takeSeconds(1000) ?? 0) - (1000 + 0.25 + 0.01 * Double(HopTimeline.maxGapShifts + 6))) < 1e-9

        // End to end: the engine's own map after 1.856 s of capture and a 1.0 s device-side hole.
        let dir = root.appendingPathComponent("solo_gap_map")
        let engine = LiveJamEngine()
        guard engine.openRecordingFile(in: dir) == nil else { throw CocoaError(.fileWriteUnknown) }
        engine.ear = LiveMusicalEar(bpm: 120, style: .funk, sampleRate: rate, silenceThresh: 0.008, latencyOffsetSec: 0)
        engine.beginSoloTimeline(at: 10)
        let sink = MicSinkState(ring: engine.micRing, rate: rate, interleaved: false, channels: 1)
        for index in 0..<348 {
            capture(sink, hostSec: 10 + Double(index * 256) / rate, sampleTime: Double(index * 256))
            if index % 64 == 63 { _ = engine.sessionQueue.sync { engine.drainMicRing(sampleRate: rate) } }
        }
        capture(sink, hostSec: 10 + Double(348 * 256) / rate + 1, sampleTime: Double(348 * 256 + 48_000))
        while engine.sessionQueue.sync(execute: { engine.drainMicRing(sampleRate: rate) }) {}
        let live = engine.takeTimelineMap()
        let result = engine.stop()
        let liveOK = live?.gaps == [GapShift(trackerTimeSec: 1.856, cumulativeSilenceSec: 1.0)]
            && abs(live?.streamOffsetSec ?? 1) < 1e-6
            && abs((live?.takeSeconds(1.790667) ?? 0) - 1.790667) < 1e-6      // NOT 2.790667
            && abs((live?.takeSeconds(1.9) ?? 0) - 2.9) < 1e-6
            && result.framesWritten == 89_088 + 48_000 + 256 && result.droppedFrames == 48_000
        check(unitOK && manyOK && liveOK,
              String(format: "75. Onset 1.790667 s before a 1.0 s gap at 1.856 s stays at %.6f s; a note at 2.2 s moves to %.6f s; "
                     + "the live engine map agrees (%@)", beforeGap, afterGap, String(liveOK && manyOK)))
    } catch { check(false, "75. Take timeline fixture: \(error)") }

    // 76) The take's first buffer: only time since bar 1 is padded, and a long opening gap is bounded, not fatal.
    do {
        func take(_ name: String, sampleRate: Double, _ write: (MonoRecordingWriter) throws -> Void) throws -> (result: RecordingResult, samples: [Float]) {
            let dir = root.appendingPathComponent(name)
            let writer = MonoRecordingWriter()
            try writer.open(in: dir, sampleRate: sampleRate)
            try write(writer)
            let result = writer.close()
            return (result, try loadMonoAudioBounded(url: dir.appendingPathComponent("mic_dry.wav")).samples)
        }
        // 0.5 s into the take, after a 1.5 s hole: one second of that hole was count-in, before bar 1.
        let straddle = try take("bar1_late", sampleRate: rate) { writer in
            try block.withUnsafeBufferPointer { try writer.writeTimestampedMono($0, startSec: 0.5, discontinuity: true, missingFrames: 72_000) }
        }
        let straddleOK = straddle.result.framesWritten == 24_256 && straddle.result.droppedFrames == 24_000 && straddle.result.gapCount == 1
            && straddle.samples.prefix(24_000).allSatisfy { $0 == 0 } && Array(straddle.samples.suffix(256)) == block
        // The buffer itself straddles bar 1: the whole hole fell in the count-in, so nothing is padded or counted.
        let across = try take("bar1_straddle", sampleRate: rate) { writer in
            try block.withUnsafeBufferPointer { try writer.writeTimestampedMono($0, startSec: -96 / rate, discontinuity: true, missingFrames: 72_000) }
        }
        let acrossOK = across.result.framesWritten == 160 && across.result.droppedFrames == 0 && across.result.gapCount == 0 && across.result.savedAudio
        // A 45 s opening gap (1 kHz keeps the fixture small): 30 s of silence, then every frame that follows.
        var openings: [(result: RecordingResult, samples: [Float])] = []
        for (name, reported) in [("opening_measured", true), ("opening_silent", false)] {
            openings.append(try take(name, sampleRate: 1000) { writer in
                try block.withUnsafeBufferPointer {
                    try writer.writeTimestampedMono($0, startSec: 45, discontinuity: reported, missingFrames: reported ? 45_000 : nil)
                    try writer.writeTimestampedMono($0, startSec: 45.256, discontinuity: false)
                    try writer.writeTimestampedMono($0, startSec: 45.512, discontinuity: false)
                }
            })
        }
        let openingOK = openings.allSatisfy {
            $0.result.savedAudio && $0.result.framesWritten == 30_768 && $0.result.droppedFrames == 45_000 && $0.result.gapCount == 1
                && Array($0.samples.suffix(768)) == block + block + block && $0.samples.prefix(30_000).allSatisfy { $0 == 0 }
        }
        // A time that is not a time still fails the take, as before.
        var rejected = false
        do {
            _ = try take("opening_nan", sampleRate: 1000) { writer in
                try block.withUnsafeBufferPointer { try writer.writeTimestampedMono($0, startSec: .infinity, discontinuity: false) }
            }
        } catch { rejected = true }
        check(straddleOK && acrossOK && openingOK && rejected,
              "76. 256 frames 0.5 s into a take with 72,000 missing save \(straddle.result.framesWritten) frames, not 72,256 (\(straddleOK && acrossOK)); "
              + "a 45 s opening gap is bounded to 30 s and keeps every later frame (\(openingOK))")
    } catch { check(false, "76. Opening-gap fixture: \(error)") }

    // 77) Audio still queued when a jam is stopped is analysed by the ear — and never answered by the band.
    do {
        let ear = LiveMusicalEar(bpm: 120, style: .funk, sampleRate: rate, silenceThresh: 0.008, latencyOffsetSec: 0)
        let brain = LiveBandBrain(bpm: 120, style: .funk, rootMidi: 45, keyName: "Am")
        let engine = LiveJamEngine()
        engine.ear = ear
        engine.brain = brain
        var hudFrames = 0, visualBatches = 0
        engine.onHudUpdate = { _, _ in hudFrames += 1 }
        engine.polyTracker = PolyphonicGuitarTracker(sampleRate: rate, enableNeuralHybrid: false)
        engine.onGuitarVisualEvents = { _, _ in visualBatches += 1 }
        engine.startLiveJam(cancelCheck: { true })   // count-in entered, cancelled before the first click
        engine.beginJamTimeline(at: 10)              // bar 1
        let scheduledBefore = brain.allScheduledEvents.count, decisionsBefore = brain.decisions.count
        // Half a second: a quarter of silence, then a clear plucked G3.
        var tail = [Float](repeating: 0, count: 24_000)
        for i in 12_000..<24_000 {
            let t = Double(i - 12_000) / rate
            let tone = sin(2 * .pi * 196 * t) + 0.5 * sin(2 * .pi * 392 * t) + 0.25 * sin(2 * .pi * 588 * t)
            tail[i] = Float(0.45 * exp(-5 * t) * tone)
        }
        for chunk in 0..<24 {
            pushTestAudio(engine.micRing, channels: [Array(tail[(chunk * 1000)..<((chunk + 1) * 1000)])], interleaved: false, format: .float32,
                          endHostSec: 10 + Double((chunk + 1) * 1000) / rate, sampleTime: Double(chunk * 1000), sampleRate: rate)
        }
        let heardBeforeStop = ear.allOnsets.count
        _ = engine.stop()
        let summary = ear.finalizeRemaining()
        let onset = ear.allOnsets.first
        let heard = heardBeforeStop == 0 && ear.allOnsets.count >= 1 && onset.map { $0.barIdx == 0 && abs($0.timeSec - 0.25) < 0.06 } == true
            && summary != nil && ear.barSummaries.count == 1
        let silent = brain.allScheduledEvents.count == scheduledBefore && brain.decisions.count == decisionsBefore
            && hudFrames == 0 && visualBatches == 0
        check(heard && silent,
              String(format: "77. Stop analyses the 24,000 queued frames: onset at %.3f s and the bar summary are logged (%@); "
                     + "no accompaniment, HUD or visual callback follows (%@)", onset?.timeSec ?? -1, String(heard), String(silent)))
    }

    // 78) Setup ends atomically: a notification that lands mid-inspection forces a re-inspection or an abort,
    //     and the take's logs are written before CoreAudio teardown.
    do {
        var gate = SetupRouteGate()
        gate.endInputSetupMutations()
        let seen = gate.changeGeneration
        let midCheck = gate.note(fromInputEngine: true)              // arrives while the engines are inspected
        let stale = gate.finish(observedGeneration: seen, enginesRunning: true, inputDeviceStillBound: true)
        let undecided = stale == .recheck && gate.phase == .starting && midCheck == .verifiedAtFinish
        let fresh = gate.finish(observedGeneration: gate.changeGeneration, enginesRunning: true, inputDeviceStillBound: true)
        let live = fresh == .running && gate.note(fromInputEngine: true) == .liveRouteChange
            && gate.finish(observedGeneration: gate.changeGeneration, enginesRunning: true, inputDeviceStillBound: true) == .refused
        var output = SetupRouteGate()
        let before = output.changeGeneration
        _ = output.note(fromInputEngine: false)                      // an output change is never ours
        let aborted = output.finish(observedGeneration: before, enginesRunning: true, inputDeviceStillBound: true) == .refused
            && output.phase == .routeChangedDuringSetup
        var broken = SetupRouteGate()
        let refused = broken.finish(observedGeneration: broken.changeGeneration, enginesRunning: false, inputDeviceStillBound: true) == .refused
            && broken.phase == .routeChangedDuringSetup

        let standing = LiveJamEngine.SetupProbe(enginesRunning: true, inputDeviceStillBound: true, inputFormatUnchanged: true)
        let engine = LiveJamEngine()
        var probes = 0
        let settled = engine.settleSetup {
            probes += 1
            if probes == 1 { engine.noteConfigurationChange(fromInputEngine: true) }   // the interleaving window
            return standing
        }
        let rechecked = settled && probes == 2 && engine.setupRoutePhase == .running
        engine.stop()
        let restless = LiveJamEngine()
        var rounds = 0
        let never = restless.settleSetup {
            rounds += 1
            restless.noteConfigurationChange(fromInputEngine: true)
            return standing
        }
        let gaveUp = !never && rounds == LiveJamEngine.setupSettleAttempts && restless.setupRoutePhase == .routeChangedDuringSetup
        restless.stop()
        let pulled = LiveJamEngine()
        var looks = 0
        let outputChanged = pulled.settleSetup {
            looks += 1
            pulled.noteConfigurationChange(fromInputEngine: false)
            return standing
        }
        let abortedLive = !outputChanged && looks == 1 && pulled.setupRoutePhase == .routeChangedDuringSetup
        pulled.stop()

        final class TeardownProbe: AVAudioEngine {
            var didStop: (() -> Void)?
            override func stop() { didStop?(); super.stop() }
        }
        let dir = root.appendingPathComponent("stop_hook")
        let wav = dir.appendingPathComponent("mic_dry.wav")
        let device = TeardownProbe()
        let recorder = LiveJamEngine(outputEngine: device)
        guard recorder.openRecordingFile(in: dir) == nil else { throw CocoaError(.fileWriteUnknown) }
        recorder.beginSoloTimeline(at: 10)
        capture(MicSinkState(ring: recorder.micRing, rate: rate, interleaved: false, channels: 1), hostSec: 10, sampleTime: 0)
        var order: [String] = []
        var framesAtHook: Int64?, wavAtHook: Int64?, activeAtHook: Bool?
        device.didStop = { order.append("engine.stop") }
        let result = recorder.stop(reason: "user_quit") { finalized in
            order.append("recording finalized")
            framesAtHook = finalized.framesWritten
            wavAtHook = try? AVAudioFile(forReading: wav).length
            activeAtHook = recorder.isRecordingActive
        }
        var repeatHookRan = false
        let again = recorder.stop { _ in repeatHookRan = true }
        let hookOK = order == ["recording finalized", "engine.stop"] && framesAtHook == 256 && wavAtHook == 256 && activeAtHook == false
            && result.framesWritten == 256 && again.framesWritten == 256 && !repeatHookRan
        check(undecided && live && aborted && refused && rechecked && gaveUp && abortedLive && hookOK,
              "78. A notification mid-check forces a recheck (\(undecided && live && rechecked)) or an abort (\(aborted && refused && gaveUp && abortedLive)); "
              + "the recording-finalized hook runs with the WAV closed, before engine teardown (\(hookOK): \(order.joined(separator: " → ")))")
    } catch { check(false, "78. Setup gate / stop hook fixture: \(error)") }

    // 79) Written extensions sound: the 13th, the ♯11 of a major seventh, an augmented major seventh, an added 11th.
    do {
        func tones(_ name: String) -> (written: [Int], a: Set<Int>, b: Set<Int>)? {
            guard let chord = ChordSymbol.parse(name) else { return nil }
            let voiced = chord.voiced()
            return (chord.chordPCs, Set(voiced.chordA.map { $0 % 12 }), Set(voiced.chordB.map { $0 % 12 }))
        }
        // Pitch classes with C = 0: D 2, E 4, F 5, F♯ 6, G 7, A♭ 8, A 9, B♭ 10, B 11.
        let thirteenth = tones("C13").map { $0.written == [0, 4, 7, 10] && $0.a == [0, 4, 7, 10] && $0.b == [4, 10, 2, 9] } == true
            && tones("C13#11")?.b == [4, 10, 6, 9] && tones("C13b9")?.b == [4, 10, 1, 9] && tones("C7b13")?.b == [4, 7, 10, 8]
            && tones("C9")?.b == [4, 7, 10, 2] && tones("Cm13")?.b == [3, 10, 2, 9]
        let lydian = tones("Cmaj7#11").map { $0.written == [0, 4, 7, 11] && $0.b == [4, 11, 2, 6] } == true
            && tones("CM7#11")?.b == [4, 11, 2, 6] && tones("Cmaj13")?.b == [4, 11, 2, 9] && tones("Cmaj13#11")?.b == [4, 11, 6, 9]
            && tones("Cmaj7")?.b == [4, 7, 11, 2]
        let augMajor = ["Caugmaj7", "C+maj7"].allSatisfy { name in
            tones(name).map { $0.written == [0, 4, 8, 11] && $0.a == [0, 4, 8, 11] && $0.b == [4, 8, 11, 0] } == true
                && ChordSymbol.parse(name)?.quality == .aug && ChordSymbol.parse(name)?.scalePCs.contains(11) == true
                && ChordSymbol.parse(name)?.scalePCs.contains(10) == false
        } && tones("Caug")?.a == [0, 4, 8] && tones("Caug7")?.a == [0, 4, 8, 10]
        let addEleven = ["Cadd11", "Cadd4"].allSatisfy { name in
            tones(name).map { $0.written == [0, 4, 7, 5] && $0.a == [0, 4, 7, 5] && $0.b == [4, 7, 0, 5] } == true
        } && tones("Cmadd11")?.a == [0, 3, 7, 5] && tones("C")?.a == [0, 4, 7] && tones("Cadd9")?.written == [0, 4, 7]
        let transposed = tones("F#13")?.b.contains(3) == true && tones("Bbmaj7#11")?.b.contains(4) == true
            && tones("Ebaugmaj7")?.a.contains(2) == true && tones("Gadd11")?.a.contains(0) == true
        check(thirteenth && lydian && augMajor && addEleven && transposed,
              "79. C13 voices A (\(thirteenth)), Cmaj7#11 voices F♯ (\(lydian)), Caugmaj7 voices B (\(augMajor)), Cadd11 voices F (\(addEleven))")
    }

    // 80) Route, format and file-limit honesty.
    do {
        let ch1 = CalibrationRoute(outputUID: "out", inputUID: "in", inputChannel: 0)
        let ch2 = CalibrationRoute(outputUID: "out", inputUID: "in", inputChannel: 1)
        let auto = CalibrationRoute(outputUID: "out", inputUID: "in", inputChannel: nil)
        let routeOK = ch1 != nil && ch1 != ch2 && ch1 != auto && ch1 == CalibrationRoute(outputUID: "out", inputUID: "in", inputChannel: 0)
            && ch1?.isInput(uid: "in", channel: 0) == true && ch1?.isInput(uid: "in", channel: 1) == false
            && ch1?.isInput(uid: "other", channel: 0) == false && auto?.isInput(uid: "in", channel: nil) == true
            && CalibrationRoute(outputUID: nil, inputUID: "in", inputChannel: 0) == nil
        let slow = LiveJamEngine.inputFormatProblem(channels: 1, sampleRate: 7999, device: "Test Mic")
        let formatOK = slow?.contains("Test Mic") == true && slow?.contains("7999 Hz") == true && slow?.contains("8000 Hz") == true
            && [8000.0, 16_000, 44_100, 48_000, 192_000].allSatisfy { LiveJamEngine.inputFormatProblem(channels: 1, sampleRate: $0, device: "m") == nil }
            && LiveJamEngine.inputFormatProblem(channels: 0, sampleRate: 48_000, device: "m")?.contains("No active audio input") == true
            && LiveJamEngine.inputFormatProblem(channels: 2, sampleRate: 0, device: "m") != nil
            && LiveJamEngine.inputFormatProblem(channels: 2, sampleRate: .nan, device: "m") != nil
        // The driver clamped 256 → 512: that is the size to recognise (and undo) at Stop.
        let bufferOK = LiveJamEngine.appliedBufferToRemember(requested: 256, readBack: 512, original: 1024) == 512
            && LiveJamEngine.appliedBufferToRemember(requested: 256, readBack: 256, original: 1024) == 256
            && LiveJamEngine.appliedBufferToRemember(requested: 256, readBack: nil, original: 1024) == 256
            && LiveJamEngine.appliedBufferToRemember(requested: 256, readBack: 1024, original: 1024) == nil
            && LiveJamEngine.originalBufferToRestore(current: 512, requested: 512, original: 1024) == 1024
        let limit = MonoRecordingWriter.sizeLimitError
        let limitOK = limit.domain == "LiveJam" && limit.code == MonoRecordingWriter.sizeLimitErrorCode
            && limit.localizedDescription.contains("4 GB") && !limit.localizedDescription.lowercased().contains("space")
            && limit.code != CocoaError.Code.fileWriteOutOfSpace.rawValue && limit.code != LiveJamEngine.setupCancelledErrorCode
            && limit.code != LiveJamEngine.routeChangedDuringSetupErrorCode
        // A ring that has never been written to starts with defined block descriptors and nothing to report.
        let ring = RealtimeMicRingBuffer(capacity: 1024, selectedChannel: nil)
        let empty = drainAll(ring)
        let ringOK = empty.samples.isEmpty && empty.dropped == 0 && ring.unreportedDroppedFrames == 0
        check(routeOK && formatOK && bufferOK && limitOK && ringOK,
              "80. Calibration is per input channel (\(routeOK)); inputs under 8 kHz are refused by name (\(formatOK)); the applied "
              + "buffer size is remembered (\(bufferOK)); the WAV 4 GB limit is not reported as a full disk (\(limitOK)); a fresh ring is defined (\(ringOK))")
    }
}

// MARK: - Self-Test Helpers

/// Hands `channels` (one array per channel) to the ring exactly the way CoreAudio would: one interleaved
/// buffer, or one mono buffer per channel.
func pushTestAudio<T>(_ ring: RealtimeMicRingBuffer, channels: [[T]], interleaved: Bool, format: MicSampleFormat, endHostSec: Double, sampleTime: Double? = nil, sampleRate: Double = 0) {
    guard let frames = channels.first?.count, frames > 0 else { return }
    let chCount = channels.count
    if interleaved {
        var inter: [T] = []
        inter.reserveCapacity(frames * chCount)
        for i in 0..<frames { for c in 0..<chCount { inter.append(channels[c][i]) } }
        inter.withUnsafeMutableBytes { raw in
            var abl = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: UInt32(chCount), mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            )
            ring.push(audioBufferList: &abl, frameCount: frames, endHostSec: endHostSec, isInterleaved: true, channelCount: chCount, format: format,
                      sampleTime: sampleTime ?? 0, sampleTimeValid: sampleTime != nil, sampleRate: sampleRate)
        }
    } else {
        let abl = AudioBufferList.allocate(maximumBuffers: chCount)
        let planes = channels.map { ch -> UnsafeMutablePointer<T> in
            let p = UnsafeMutablePointer<T>.allocate(capacity: frames)
            p.initialize(from: ch, count: frames)
            return p
        }
        defer {
            planes.forEach { $0.deallocate() }
            free(abl.unsafeMutablePointer)
        }
        for c in 0..<chCount {
            abl[c] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * MemoryLayout<T>.stride), mData: UnsafeMutableRawPointer(planes[c]))
        }
        ring.push(audioBufferList: abl.unsafePointer, frameCount: frames, endHostSec: endHostSec, isInterleaved: false, channelCount: chCount, format: format,
                      sampleTime: sampleTime ?? 0, sampleTimeValid: sampleTime != nil, sampleRate: sampleRate)
    }
}

func drainAll(_ ring: RealtimeMicRingBuffer, sampleRate: Double = 48000.0) -> (start: Double, samples: [Float], discontinuity: Bool, dropped: Int) {
    var out = [Float](repeating: 0, count: ring.capacity)
    let drained = out.withUnsafeMutableBufferPointer { ring.drain(into: $0, sampleRate: sampleRate) }
    return (drained.startHostSec, Array(out.prefix(drained.count)), drained.dropped > 0, drained.dropped)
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
if opts.selfTest { runSelfTests() }
if let detPath = opts.detectChordsWavPath {
    do { try runDetectChords(wavPath: detPath, opts: opts); exit(0) }
    catch { fputs("Chord detect error: \(error.localizedDescription)\n", stderr); exit(1) }
}
if let replayPath = opts.replayWavPath {
    do { try runOfflineReplay(wavPath: replayPath, opts: opts); exit(0) }
    catch { fputs("Replay error: \(error.localizedDescription)\n", stderr); exit(1) }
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
    switch key {
    case " ":
        let msg = brain.requestNodAnswer(nowJamSec: nowJam)
        hudQueue.async { fputs("\n  [NOD] \(msg)\n", stdout); fflush(stdout) }
    case "b", "B":
        let msg = brain.requestBreakdown(nowJamSec: nowJam)
        hudQueue.async { fputs("\n  [CUE] \(msg)\n", stdout); fflush(stdout) }
    case "e", "E":
        let msg = brain.requestEnding(nowJamSec: nowJam)
        hudQueue.async { fputs("\n  [CUE] \(msg)\n", stdout); fflush(stdout) }
    case "m", "M":
        let newMuted = !brain.keysMuted
        liveEngine.setKeysMuted(newMuted)
        let label = opts.style == .orchestra ? "Strings" : "Rhodes keys"
        hudQueue.async { fputs("\n  [MIX] \(label) \(newMuted ? "MUTED" : "UNMUTED")\n", stdout); fflush(stdout) }
    case "h", "H":
        let newMuted = !brain.hornsMuted
        liveEngine.setHornsMuted(newMuted)
        let label = opts.style == .orchestra ? "French Horns" : "Horn section"
        hudQueue.async { fputs("\n  [MIX] \(label) \(newMuted ? "MUTED" : "UNMUTED")\n", stdout); fflush(stdout) }
    case "w", "W":
        let newMuted = !brain.windsMuted
        liveEngine.setWindsMuted(newMuted)
        hudQueue.async { fputs("\n  [MIX] Solo Flute \(newMuted ? "MUTED" : "UNMUTED")\n", stdout); fflush(stdout) }
    case "r", "R":
        brain.resetRiffMemory()
        hudQueue.async { fputs("\n  [MEM] Riff memory cleared\n", stdout); fflush(stdout) }
    case "q", "Q":
        requestShutdown("user_quit")
    default: break
    }
}

let endWatcher = DispatchSource.makeTimerSource(queue: liveEngine.sessionQueue)
endWatcher.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(50))
endWatcher.setEventHandler {
    // Use Locked variant since endWatcher ALREADY executes on sessionQueue (no self-dispatch crash!)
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
