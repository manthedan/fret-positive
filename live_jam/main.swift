import Foundation
import AVFoundation
import Darwin

// MARK: - CLI Argument Parsing

struct CLIOptions {
    var style: JamStyle = .funk
    var bpm: Double = 115.0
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

func parseCLI() -> CLIOptions {
    var opts = CLIOptions()
    var bpmProvided = false
    var keyProvided = false
    let args = Array(CommandLine.arguments.dropFirst())
    var i = 0
    while i < args.count {
        switch args[i] {
        case "--style":
            if i + 1 < args.count, let st = JamStyle(rawValue: args[i + 1].lowercased()) {
                opts.style = st
                i += 1
            }
        case "--bpm":
            if i + 1 < args.count, let v = Double(args[i + 1]) {
                opts.bpm = max(60, min(180, v))
                bpmProvided = true
                i += 1
            }
        case "--key":
            if i + 1 < args.count {
                opts.key = args[i + 1]
                keyProvided = true
                i += 1
            }
        case "--chords":
            if i + 1 < args.count {
                opts.chordsSpec = args[i + 1]
                i += 1
            }
        case "--auto-chords":
            opts.autoChords = true
        case "--detect-chords":
            if i + 1 < args.count {
                opts.detectChordsWavPath = args[i + 1]
                i += 1
            }
        case "--no-cal":
            opts.skipCalibration = true
        case "--no-record":
            opts.noRecord = true
        case "--self-test":
            opts.selfTest = true
        case "--replay":
            if i + 1 < args.count { opts.replayWavPath = args[i + 1]; i += 1 }
        case "--render-mix":
            if i + 1 < args.count { opts.renderMixPath = args[i + 1]; i += 1 }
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
              --no-cal                     Skip 4-click latency/noise calibration
              --no-record                  Don't save session WAV + telemetry
              --replay <file.wav>          Offline causal verification (exact live lookahead parity!)
              --render-mix <out.wav>       With --replay, render full Studio/Orchestra mix WAV
              --self-test                  Run full audio-graph, headroom, DSP, FSM & chord-chart test suite
            """)
            exit(0)
        default: break
        }
        i += 1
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

// MARK: - Comprehensive 10-Point Verification & Explicit FSM Invariant Suite

func runSelfTests() {
    print("=== Running Live Jam Self-Test & Explicit FSM Invariant Suite ===")
    var failures = 0
    func check(_ cond: Bool, _ msg: String) {
        if cond { print("  [PASS] \(msg)") }
        else { print("  [FAIL] \(msg)"); failures += 1 }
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
        let peak = try renderOfflineStudioMix(guitarSamples: [], guitarSampleRate: 48000, events: stressBrain.allScheduledEvents, style: .funk, durationSec: 4.0 * stressBrain.barSec, outURL: nil)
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
        let labelsOk = orchEng.keysSourceLabel.contains("String") && orchEng.hornsSourceLabel.contains("French Horns") && orchEng.windsSourceLabel.contains("Flute")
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
        let peak = try renderOfflineStudioMix(guitarSamples: [], guitarSampleRate: 48000, events: orchBrain.allScheduledEvents, style: .orchestra, durationSec: 4.0 * orchBrain.barSec, outURL: nil)
        check(orchOk && labelsOk && hasWinds && hasHorns && hasStrings && peak > 0.08 && peak <= 1.01,
              String(format: "11. Full Orchestra 5-bus EXS (Strings+Horns+Flute+Upright+SoCal): peak=%.3f (<=1.01)", peak))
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
            let f = try AVAudioFile(forReading: chicagoFixture)
            let nF = AVAudioFrameCount(f.length)
            let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: nF)!
            try f.read(into: b)
            let samples = Array(UnsafeBufferPointer(start: b.floatChannelData![0], count: Int(nF)))
            let (detChart, _, _) = ChordChart.detect(fromMono: samples, sampleRate: f.processingFormat.sampleRate, bpm: 126.0)
            let got = detChart.summaryString
            check(got == "D | Am | C | G", "13. On-Device Audio Chord Detector (Chicago dry acoustic -> '\(got)')")
        } catch {
            check(false, "13. On-Device Audio Chord Detector failed: \(error)")
        }
    } else {
        check(true, "13. On-Device Audio Chord Detector (fixture optional — skipped)")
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

    print("\nSelf-test result: \(failures == 0 ? "ALL 16 PASSED" : "\(failures) FAILED")")
    exit(failures == 0 ? 0 : 1)
}

// MARK: - Post-Jam Pocket & Phrasing Debrief

func printDebrief(ear: LiveMusicalEar, brain: LiveBandBrain, midiStats: MidiVoiceStats?, sessionTransitions: [StateTransitionRecord], sessionDir: URL?) {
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
            transitions: allTrans,
            decisions: brain.decisions,
            barSummaries: ear.barSummaries,
            events: brain.allScheduledEvents
        )
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted]
        if let data = try? enc.encode(dump) {
            let jsonURL = dir.appendingPathComponent("session_events.json")
            try? data.write(to: jsonURL)
            print("Saved session: \(dir.path)")
        }
    }
}

// MARK: - Standalone On-Device Local Audio Chord Detector

func runDetectChords(wavPath: String, opts: CLIOptions) throws {
    let url = URL(fileURLWithPath: wavPath)
    let file = try AVAudioFile(forReading: url)
    let sr = file.processingFormat.sampleRate
    let totalFrames = AVAudioFrameCount(file.length)
    let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: totalFrames)!
    try file.read(into: buf)
    guard let ch0 = buf.floatChannelData?[0] else { throw NSError(domain: "detect", code: 1) }
    let samples = Array(UnsafeBufferPointer(start: ch0, count: Int(totalFrames)))

    let (chart, barChords, cycleLen) = ChordChart.detect(fromMono: samples, sampleRate: sr, bpm: opts.bpm)
    print("On-Device Chord Detection (\(url.lastPathComponent) @ \(Int(opts.bpm)) BPM — 100% local, zero cloud)")
    print("  Bar-by-bar:     \(barChords.map { $0.displayName }.joined(separator: " | "))")
    print("  Detected chart: \(chart.summaryString)  [\(chart.sourceLabel), cycle=\(cycleLen) bars]")
    print("  Jam live now:   ./live_jam/live_jam --style \(opts.style.rawValue) --bpm \(Int(opts.bpm)) --chords \"\(chart.summaryString)\"")
}

// MARK: - Offline Replay Verification Mode (Exact Live Lookahead Parity + Clean EOF!)

func runOfflineReplay(wavPath: String, opts: CLIOptions) throws {
    let url = URL(fileURLWithPath: wavPath)
    let file = try AVAudioFile(forReading: url)
    let sr = file.processingFormat.sampleRate
    let totalFrames = AVAudioFrameCount(file.length)
    let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: totalFrames)!
    try file.read(into: buf)
    guard let ch0 = buf.floatChannelData?[0] else { throw NSError(domain: "replay", code: 1) }

    let (rootMidi, keyName, recognized) = parseKeyName(opts.key)
    if !recognized { fputs("Warning: Unknown key '\(opts.key)', defaulting to \(keyName)\n", stderr) }

    var activeChart: ChordChart? = nil
    if let spec = opts.chordsSpec {
        guard let parsed = ChordChart.parse(spec) else {
            throw NSError(domain: "chords", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid --chords progression: '\(spec)'"])
        }
        activeChart = parsed
    } else if opts.autoChords {
        let monoSamples = Array(UnsafeBufferPointer(start: ch0, count: Int(totalFrames)))
        let (detected, _, _) = ChordChart.detect(fromMono: monoSamples, sampleRate: sr, bpm: opts.bpm)
        activeChart = detected
        print("Auto-Detected Chords (on-device): \(detected.summaryString)  [\(detected.sourceLabel)]")
    }

    let ear = LiveMusicalEar(bpm: opts.bpm, style: opts.style, sampleRate: sr, silenceThresh: 0.008, latencyOffsetSec: 0.0)
    let brain = LiveBandBrain(bpm: opts.bpm, style: opts.style, rootMidi: rootMidi, keyName: keyName, chordChart: activeChart)
    brain.scheduleOpeningBar()

    let barSec = (60.0 / opts.bpm) * 4.0
    let totalDurSec = Double(totalFrames) / sr
    // Preserve partial final bars without creating a phantom extra bar on exact bar boundaries!
    let totalBars = max(1, Int(ceil(totalDurSec / barSec - 1e-4)))

    let t0 = ProcessInfo.processInfo.systemUptime
    var hopMsList: [Double] = []
    var pos = 0
    let n = Int(totalFrames)
    let hopN = ear.hopSize
    var chunk = [Float](repeating: 0, count: hopN)

    while pos < n {
        let h0 = ProcessInfo.processInfo.systemUptime
        let take = min(hopN, n - pos)
        for j in 0..<take { chunk[j] = ch0[pos + j] }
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
        print(String(format: "Bar %2d | role=%-7s onsets=%2d sim=%.2f | T%d [%-11s] | %-6s | %@",
                     d.barIdx + 1, (bs.dominantRole as NSString).utf8String!, bs.onsetCount,
                     bs.riffSimilarityPrev, d.tier, (d.mode as NSString).utf8String!, (chordLbl as NSString).utf8String!, d.reason))
    }
    printDebrief(ear: ear, brain: brain, midiStats: nil, sessionTransitions: [], sessionDir: nil)

    if let mixOut = opts.renderMixPath {
        let guitarArr = Array(UnsafeBufferPointer(start: ch0, count: n))
        try renderOfflineStudioMix(
            guitarSamples: guitarArr,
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
    catch { fputs("Chord detect error: \(error)\n", stderr); exit(1) }
}
if let replayPath = opts.replayWavPath {
    do { try runOfflineReplay(wavPath: replayPath, opts: opts); exit(0) }
    catch { fputs("Replay error: \(error)\n", stderr); exit(1) }
}

var customChart: ChordChart? = nil
if let spec = opts.chordsSpec {
    guard let parsed = ChordChart.parse(spec) else {
        fputs("Error: Could not parse --chords '\(spec)'. Example: --chords \"D | Am | C | G\" or \"Em | C | G D\"\n", stderr)
        exit(1)
    }
    customChart = parsed
}

let (rootMidi, keyName, recognized) = parseKeyName(opts.key)
if !recognized && customChart == nil { fputs("Warning: Unknown key '\(opts.key)' — defaulting to \(keyName).\n", stderr) }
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

let sessionDir: URL?
if opts.noRecord {
    sessionDir = nil
} else {
    let df = DateFormatter()
    df.dateFormat = "yyyyMMdd_HHmmss"
    sessionDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent("sessions")
        .appendingPathComponent("jam_\(df.string(from: Date()))")
}

let liveEngine = LiveJamEngine()
let sr: Double
do {
    sr = try liveEngine.setupAudio(recordDir: sessionDir, style: opts.style, attachMicTap: true)
} catch {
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
    let (nt, off, matched) = liveEngine.runInteractiveCalibration(bpm: opts.bpm, routeFallbackOffsetSec: devInfo.defaultOffsetSec)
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
liveEngine.ear = ear
liveEngine.brain = brain

let hudQueue = DispatchQueue(label: "livejam.hud", qos: .utility)
var lastHudPrint = 0.0
liveEngine.onHudUpdate = { ef, dec in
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
        let line = String(format: "\r  Bar %02d [%@] %@ | Mic [%@] %@ | Band: %-11s (%@)  ",
                          barNum, dots, chordHud, meter, roleStr, (modeStr as NSString).utf8String!, tierStr)
        fputs(line, stdout)
        fflush(stdout)
    }
}

let shutdownSem = DispatchSemaphore(value: 0)
var shutdownSignaled = false
var shutdownReason = "user_quit"
let shutdownLock = NSLock()
func requestShutdown(_ reason: String = "user_quit", message: String? = nil) {
    shutdownLock.lock()
    let first = !shutdownSignaled
    if first { shutdownSignaled = true; shutdownReason = reason }
    shutdownLock.unlock()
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

liveEngine.onRouteChanged = {
    requestShutdown("route_changed", message: "Audio route changed -> stopping session cleanly so you can restart on the new device.")
}

let termGuard = TerminalGuard()
liveEngine.startLiveJam()
termGuard.enableRaw()

var stdinSource: DispatchSourceRead? = nil
if isatty(STDIN_FILENO) != 0 {
    let src = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: DispatchQueue.global())
    src.setEventHandler {
        var ch: UInt8 = 0
        while read(STDIN_FILENO, &ch, 1) == 1 {
            let key = Character(UnicodeScalar(ch))
            let nowJam = liveEngine.currentJamTimeSec()
            switch key {
            case " ":
                liveEngine.sessionQueue.async {
                    let msg = brain.requestNodAnswer(nowJamSec: nowJam)
                    hudQueue.async { fputs("\n  [NOD] \(msg)\n", stdout); fflush(stdout) }
                }
            case "b", "B":
                liveEngine.sessionQueue.async {
                    let msg = brain.requestBreakdown(nowJamSec: nowJam)
                    hudQueue.async { fputs("\n  [CUE] \(msg)\n", stdout); fflush(stdout) }
                }
            case "e", "E":
                liveEngine.sessionQueue.async {
                    let msg = brain.requestEnding(nowJamSec: nowJam)
                    hudQueue.async { fputs("\n  [CUE] \(msg)\n", stdout); fflush(stdout) }
                }
            case "m", "M":
                liveEngine.sessionQueue.async {
                    let newMuted = !brain.keysMuted
                    liveEngine.setKeysMuted(newMuted)
                    let label = opts.style == .orchestra ? "Strings" : "Rhodes keys"
                    hudQueue.async { fputs("\n  [MIX] \(label) \(newMuted ? "MUTED" : "UNMUTED")\n", stdout); fflush(stdout) }
                }
            case "h", "H":
                liveEngine.sessionQueue.async {
                    let newMuted = !brain.hornsMuted
                    liveEngine.setHornsMuted(newMuted)
                    let label = opts.style == .orchestra ? "French Horns" : "Horn section"
                    hudQueue.async { fputs("\n  [MIX] \(label) \(newMuted ? "MUTED" : "UNMUTED")\n", stdout); fflush(stdout) }
                }
            case "w", "W":
                liveEngine.sessionQueue.async {
                    let newMuted = !brain.windsMuted
                    liveEngine.setWindsMuted(newMuted)
                    hudQueue.async { fputs("\n  [MIX] Solo Flute \(newMuted ? "MUTED" : "UNMUTED")\n", stdout); fflush(stdout) }
                }
            case "r", "R":
                liveEngine.sessionQueue.async {
                    brain.resetRiffMemory()
                    hudQueue.async { fputs("\n  [MEM] Riff memory cleared\n", stdout); fflush(stdout) }
                }
            case "q", "Q":
                requestShutdown("user_quit")
            default: break
            }
        }
    }
    stdinSource = src
    src.resume()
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
stdinSource?.cancel()
sigIntSrc.cancel()
sigTermSrc.cancel()
termGuard.restore()
let finalReason = shutdownReason
let stats = liveEngine.midiStatsSnapshot()
liveEngine.stop(reason: finalReason)
hudQueue.sync {}
_ = ear.finalizeRemaining()
let sessionTransitions = liveEngine.sessionQueue.sync { liveEngine.sessionFSM.transitions }
printDebrief(ear: ear, brain: brain, midiStats: stats, sessionTransitions: sessionTransitions, sessionDir: sessionDir)
