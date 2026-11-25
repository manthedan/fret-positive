import Foundation

// MARK: - Universal Transition Telemetry (AX / DX Observability)

struct StateTransitionRecord: Codable {
    let machine: String
    let from: String
    let to: String
    let event: String
    let atSec: Double
    let barIdx: Int?
    let detail: String
}

// MARK: - Shared Groove Grid (Unifies Ear & Brain across Funk / Blues Shuffle / Neo-Soul)

/// A beat length handed to any clock (the band grid, the stage's visual metronome): finite and inside the
/// playable 30...300 BPM range, so nothing downstream can divide by zero or spin on a NaN phase.
func sanitizedBeatSec(_ beatSec: Double) -> Double {
    guard beatSec.isFinite else { return 0.5 }
    return min(2.0, max(0.2, beatSec))
}

/// A guitar string sounds ONE pitch at a time. Given the string each note of a simultaneous cluster was placed
/// on, returns which notes own their string: when several share one (an unplayable cluster — two pitches that
/// only exist on the low E), the `preferred` note wins if it is among them, otherwise the last one listed.
func singleOwnerPerString(strings: [Int], preferred: Int? = nil) -> [Bool] {
    var ownerOfString: [Int: Int] = [:]
    for (i, s) in strings.enumerated() { ownerOfString[s] = i }
    if let p = preferred, strings.indices.contains(p) { ownerOfString[strings[p]] = p }
    return strings.indices.map { ownerOfString[strings[$0]] == $0 }
}

struct GrooveGrid {
    let style: JamStyle
    let bpm: Double

    /// Every slot time divides by the tempo: a zero, negative, absurd or non-finite BPM is clamped to a
    /// playable 30...300 here, once, instead of becoming NaN / infinite bar lengths downstream.
    init(style: JamStyle, bpm: Double) {
        self.style = style
        self.bpm = bpm.isFinite ? min(300.0, max(30.0, bpm)) : 120.0
    }

    var beatSec: Double { 60.0 / bpm }
    var barSec: Double { beatSec * 4.0 }
    var slot16Sec: Double { beatSec / 4.0 }

    /// Exact time (in seconds from bar start) of logical 16-slot index `s` (0..15).
    func slotOffsetInBar(_ s: Int) -> Double {
        let clamped = ((s % 16) + 16) % 16
        if style == .blues {
            // Classic triplet blues shuffle: offbeat 8th lands at 2/3 of beat (66.7%), 4th slot evenly spaced at 5/6
            let beat = clamped / 4
            let sub = clamped % 4
            let frac: Double
            switch sub {
            case 0: frac = 0.0
            case 1: frac = 1.0 / 3.0
            case 2: frac = 2.0 / 3.0
            default: frac = 5.0 / 6.0
            }
            return (Double(beat) + frac) * beatSec
        }
        let pair = clamped / 2
        let odd = clamped % 2
        let swing = (odd == 1) ? (style == .neosoul ? slot16Sec * 0.14 : (style == .orchestra ? 0.0 : slot16Sec * 0.04)) : 0.0
        return Double(pair * 2 + odd) * slot16Sec + swing
    }

    func slotTime(barIdx: Int, slot: Int) -> Double {
        return Double(barIdx) * barSec + slotOffsetInBar(slot)
    }

    /// Map a continuous position within a bar (`barPosSec`) to the nearest style-aware slot (0..15)
    /// and signed micro-timing offset in milliseconds (+ = late, - = early).
    func nearestSlot(barPosSec: Double) -> (slot16: Int, offsetMs: Double) {
        var bestSlot = 0
        var bestDiff = Double.infinity
        for s in 0..<16 {
            let target = slotOffsetInBar(s)
            let diff = barPosSec - target
            if abs(diff) < abs(bestDiff) {
                bestDiff = diff
                bestSlot = s
            }
        }
        // Also check wrap to next bar's Beat 1 (slot 0 at barSec)
        let wrapDiff = barPosSec - barSec
        if abs(wrapDiff) < abs(bestDiff) {
            bestDiff = wrapDiff
            bestSlot = 0
        }
        return (bestSlot, bestDiff * 1000.0)
    }
}

// MARK: - FSM 1: Session Lifecycle FSM

enum SessionState: Equatable {
    case idle
    case calibratingNoise
    case calibratingCountIn
    case calibratingTaps
    case countingIn
    case jamming(startHostSec: Double)
    case ending(startHostSec: Double, stopAtJamSec: Double)
    case stopped(reason: String)

    var label: String {
        switch self {
        case .idle: return "idle"
        case .calibratingNoise: return "calibrating_noise"
        case .calibratingCountIn: return "calibrating_count_in"
        case .calibratingTaps: return "calibrating_taps"
        case .countingIn: return "counting_in"
        case .jamming: return "jamming"
        case .ending: return "ending"
        case .stopped: return "stopped"
        }
    }
}

enum SessionEvent {
    case beginNoiseCalibration
    case freezeNoiseBeginCountIn
    case beginTapCapture
    case finishCalibration
    case beginJamCountIn
    case startJam(startHostSec: Double)
    case scheduleEnding(stopAtJamSec: Double)
    case stop(reason: String)

    var label: String {
        switch self {
        case .beginNoiseCalibration: return "begin_noise_calibration"
        case .freezeNoiseBeginCountIn: return "freeze_noise_begin_count_in"
        case .beginTapCapture: return "begin_tap_capture"
        case .finishCalibration: return "finish_calibration"
        case .beginJamCountIn: return "begin_jam_count_in"
        case .startJam: return "start_jam"
        case .scheduleEnding: return "schedule_ending"
        case .stop(let r): return "stop(\(r))"
        }
    }
}

struct SessionLifecycleFSM {
    private(set) var state: SessionState = .idle
    private(set) var transitions: [StateTransitionRecord] = []

    var isCalibratingNoise: Bool { state == .calibratingNoise }
    var isCalibratingTaps: Bool { state == .calibratingTaps }
    var isRecordingAllowed: Bool {
        switch state {
        case .jamming, .ending: return true
        default: return false
        }
    }
    var isAnalysisAllowed: Bool { isRecordingAllowed }
    var isMidiDispatchAllowed: Bool {
        switch state {
        case .calibratingCountIn, .calibratingTaps, .countingIn, .jamming, .ending: return true
        default: return false
        }
    }
    var jamStartHostSec: Double? {
        switch state {
        case .jamming(let s), .ending(let s, _): return s
        default: return nil
        }
    }
    var endingStopAtJamSec: Double? {
        if case .ending(_, let stopAt) = state { return stopAt }
        return nil
    }

    @discardableResult
    mutating func send(_ event: SessionEvent, atSec: Double = 0.0) -> Bool {
        let old = state
        let next: SessionState?
        switch (state, event) {
        case (.idle, .beginNoiseCalibration):
            next = .calibratingNoise
        case (.calibratingNoise, .freezeNoiseBeginCountIn):
            next = .calibratingCountIn
        case (.calibratingCountIn, .beginTapCapture):
            next = .calibratingTaps
        case (.calibratingTaps, .finishCalibration):
            next = .idle
        case (.idle, .beginJamCountIn):
            next = .countingIn
        case (.countingIn, .startJam(let s)), (.idle, .startJam(let s)):
            next = .jamming(startHostSec: s)
        case (.jamming(let s), .scheduleEnding(let stopAt)):
            next = .ending(startHostSec: s, stopAtJamSec: stopAt)
        case (.stopped, _):
            next = nil // Terminal state: reject all further transitions!
        case (_, .stop(let reason)):
            next = .stopped(reason: reason)
        default:
            next = nil // Illegal transition rejected explicitly
        }
        guard let target = next else { return false }
        state = target
        transitions.append(StateTransitionRecord(
            machine: "SessionLifecycleFSM",
            from: old.label,
            to: target.label,
            event: event.label,
            atSec: atSec,
            barIdx: nil,
            detail: ""
        ))
        return true
    }
}

// MARK: - FSM 2: Player Acoustic Activity FSM

enum PlayerActivityState: Equatable {
    case silent(sinceSec: Double)
    case attacking(lastOnsetSec: Double)
    case sustaining(sinceSec: Double, lastOnsetSec: Double)

    var isSilent: Bool {
        if case .silent = self { return true }
        return false
    }
    var isHeldSustain: Bool {
        if case .sustaining = self { return true }
        return false
    }
    var label: String {
        switch self {
        case .silent: return "silent"
        case .attacking: return "attacking"
        case .sustaining: return "sustaining"
        }
    }
}

struct PlayerActivityStep {
    let state: PlayerActivityState
    let shouldClearStaleRoleHistory: Bool
}

struct PlayerActivityFSM {
    private(set) var state: PlayerActivityState = .silent(sinceSec: 0.0)
    private var quietFrames: Int
    private var clearedRoleDuringThisSilence: Bool = true
    private let silenceEnterFrames: Int             // ~150 ms quiet -> silent (14 hops at 512 / 48 kHz)
    private let sustainHoldSec: Double = 0.42       // >420 ms active without new pick -> held sustain
    private let staleHistoryResetSec: Double = 0.45 // >450 ms silence clears old role votes!

    /// The silence hysteresis is a duration, not a hop count: derive it from the caller's real hop length so
    /// 44.1 / 88.2 / 192 kHz devices gate after the same ~150 ms as 48 kHz.
    init(hopSec: Double = 512.0 / 48000.0) {
        let frames = max(1, Int((0.150 / max(1e-4, hopSec)).rounded()))
        silenceEnterFrames = frames
        quietFrames = frames
    }

    mutating func step(timeSec: Double, fastEnergy: Double, silenceThresh: Double, newOnset: Bool) -> PlayerActivityStep {
        if fastEnergy < silenceThresh {
            quietFrames += 1
        } else {
            quietFrames = 0
        }

        var clearRole = false

        if quietFrames >= silenceEnterFrames {
            switch state {
            case .silent(let since):
                if !clearedRoleDuringThisSilence && (timeSec - since) >= staleHistoryResetSec {
                    clearedRoleDuringThisSilence = true
                    clearRole = true
                }
            default:
                state = .silent(sinceSec: timeSec)
                clearedRoleDuringThisSilence = false
            }
        } else if newOnset {
            state = .attacking(lastOnsetSec: timeSec)
            clearedRoleDuringThisSilence = false
        } else {
            switch state {
            case .silent:
                // Signal rose above gate without a sharp pick transient (e.g. swell / fade-in)
                state = .attacking(lastOnsetSec: timeSec)
                clearedRoleDuringThisSilence = false
            case .attacking(let lastOnset):
                if (timeSec - lastOnset) > sustainHoldSec {
                    state = .sustaining(sinceSec: timeSec, lastOnsetSec: lastOnset)
                }
            case .sustaining:
                break
            }
        }
        return PlayerActivityStep(state: state, shouldClearStaleRoleHistory: clearRole)
    }
}

// MARK: - FSM 3 & 4: Band Arrangement FSM + Per-Bar Scheduling Phase FSM

enum BandMode: Equatable {
    case opening
    case groove(tier: Int)
    case riffQuote
    case lickAnswer
    case breakdown(manual: Bool, targetBar: Int)
    case slamIn(tier: Int)
    case ending(hitSec: Double, stopSec: Double)

    var tier: Int {
        switch self {
        case .opening: return 1
        case .groove(let t): return t
        case .riffQuote: return 2
        case .lickAnswer: return 3
        case .breakdown: return 0
        case .slamIn(let t): return t
        case .ending: return 3
        }
    }

    var modeName: String {
        switch self {
        case .opening: return "groove"
        case .groove: return "groove"
        case .riffQuote: return "riff_quote"
        case .lickAnswer: return "lick_answer"
        case .breakdown: return "breakdown"
        case .slamIn: return "slam_in"
        case .ending: return "ending"
        }
    }
}

enum BarSchedulePhase: Equatable {
    case unscheduled
    case baselineScheduled(barIdx: Int)
    case overlayCommitted(barIdx: Int, kind: String)
    case ended(barIdx: Int)
}

// MARK: - FSM 5: MIDI Voice Lifecycle Ledger

enum MidiNoteLifecycle: Equatable {
    case scheduled
    case sounding(noteId: UInt64)
    case released
    case canceled
    case droppedLate
}

struct MidiVoiceStats: Codable {
    var scheduledCount: Int = 0
    var soundedCount: Int = 0
    var releasedCount: Int = 0
    var retriggeredCount: Int = 0
    var canceledCount: Int = 0
    var droppedLateCount: Int = 0
}

struct MidiVoiceLedger {
    private var active: [String: [UInt8: UInt64]] = ["drums": [:], "bass": [:], "keys": [:], "horns": [:], "winds": [:]]
    private(set) var stats = MidiVoiceStats()

    mutating func recordScheduled() { stats.scheduledCount += 1 }
    mutating func recordCanceled(count: Int) { stats.canceledCount += count }
    mutating func recordDroppedLate() { stats.droppedLateCount += 1 }
    /// A one-shot that sounded without becoming a held voice (studio drum hits own their decay).
    mutating func recordSounded() { stats.soundedCount += 1 }

    /// Returns true if an active note on the same track+pitch must be stopped before triggering `noteId`.
    mutating func beginSounding(track: String, pitch: UInt8, noteId: UInt64) -> Bool {
        let needsRetriggerStop = active[track]?[pitch] != nil
        if needsRetriggerStop { stats.retriggeredCount += 1 }
        active[track, default: [:]][pitch] = noteId
        stats.soundedCount += 1
        return needsRetriggerStop
    }

    /// Returns true ONLY if `noteId` is still the active owner of `(track, pitch)`.
    /// Suppresses orphan `noteOff`s for canceled, dropped, or already-retriggered notes!
    mutating func releaseIfOwner(track: String, pitch: UInt8, noteId: UInt64) -> Bool {
        guard active[track]?[pitch] == noteId else { return false }
        active[track]?.removeValue(forKey: pitch)
        stats.releasedCount += 1
        return true
    }

    /// Pitches currently sounding on `track` (read-only: ownership is unchanged).
    func activePitches(forTrack track: String) -> [UInt8] {
        active[track].map { Array($0.keys) } ?? []
    }

    mutating func drainAllActive(forTrack track: String? = nil) -> [(track: String, pitch: UInt8)] {
        var out: [(String, UInt8)] = []
        if let t = track {
            for (p, _) in active[t] ?? [:] { out.append((t, p)) }
            active[t]?.removeAll()
        } else {
            for (t, pitches) in active {
                for (p, _) in pitches { out.append((t, p)) }
                active[t]?.removeAll()
            }
        }
        return out
    }
}
