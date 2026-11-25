import Foundation

// MARK: - MIDI Constants & Musical Scales

enum GMDrum {
    static let kick: UInt8 = 36
    static let rim: UInt8 = 37
    static let snare: UInt8 = 38
    static let lowTom: UInt8 = 43
    static let closedHat: UInt8 = 42
    static let pedalHat: UInt8 = 44
    static let openHat: UInt8 = 46
    static let midTom: UInt8 = 47
    static let crash: UInt8 = 49
    static let hiTom: UInt8 = 50
    static let ride: UInt8 = 51
}

enum JamStyle: String, Codable {
    case funk      // i7 -> IV7 Dorian funk vamp
    case blues     // 12-bar dominant blues shuffle (I7-IV7-V7)
    case neosoul   // Laid-back i9 -> IV9 groove
    case orchestra // Full symphonic orchestra: I -> v -> bVII -> IV (Sufjan Stevens 'Chicago' D-Am-C-G!)
}

struct ScheduledMIDIEvent: Codable {
    let track: String     // "drums" | "bass" | "keys"
    let barIdx: Int       // Logical bar owner (for clean slot replacement regardless of micro-timing nudge!)
    let logicalSlot: Int  // Logical 16-slot index 0..15 (or 99 for ending)
    let timeSec: Double
    let note: UInt8
    let vel: UInt8
    let durSec: Double
}

// Keep the numeric pickup on the scheduler. Format its human-readable reason only
// when a HUD or session export reads it, preserving the original string in JSON.
@propertyWrapper
enum DecisionReason: Codable {
    case text(String)
    case pickup(beat: Double)
    case riffQuote(slots: [Int])

    init(wrappedValue: String) { self = .text(wrappedValue) }
    var wrappedValue: String {
        get {
            switch self {
            case .text(let value): return value
            case .pickup(let beat): return String(format: "Pickup at beat %.2f -> slammed back in!", beat)
            case .riffQuote(let slots): return "Drummer quoted riff accents on slots \(slots) (toms)!"
            }
        }
        set { self = .text(newValue) }
    }
    init(from decoder: Decoder) throws {
        self = .text(try decoder.singleValueContainer().decode(String.self))
    }
    func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        try value.encode(wrappedValue)
    }
}

struct BandDecision: Codable {
    let barIdx: Int
    var tier: Int
    var mode: String
    @DecisionReason var reason: String
    mutating func recordPickup(at beat: Double) { _reason = .pickup(beat: beat) }
    mutating func recordRiffQuote(slots: [Int]) { _reason = .riffQuote(slots: slots) }
    let phaseNudgeMs: Double
    var quotedSlots: [Int]
    var quotedLick: [Int]
}

/// Reads a key name ("D", "F#m", "Bb", "f♯m", "bb"): any natural / sharp / flat root, optional trailing `m`.
/// Unicode accidentals and lowercase roots are accepted; the returned name is canonical ("F#m", "Bb").
func parseKeyName(_ key: String) -> (rootMidi: Int, keyName: String, recognized: Bool) {
    let norm = ChordSymbol.normalizeAccidentals(key.trimmingCharacters(in: .whitespacesAndNewlines))
    guard let (pc, used) = ChordSymbol.parseNotePC(norm) else { return (45, "Am", false) }
    let suffix = norm.dropFirst(used)
    guard suffix.isEmpty || suffix == "m" else { return (45, "Am", false) }
    return (36 + pc, norm.prefix(1).uppercased() + norm.dropFirst().prefix(used - 1) + suffix, true)
}

/// Pitch-class sets as 12-bit masks (bit `pc` set = pitch class present), so the answer paths can test
/// scale / chord membership without building arrays.
typealias PitchClassMask = UInt16

func pitchClassMask<S: Sequence>(_ notes: S) -> PitchClassMask where S.Element == Int {
    var mask: PitchClassMask = 0
    for n in notes { mask |= 1 << PitchClassMask((n % 12 + 12) % 12) }
    return mask
}

func scalePitchClassMask(rootMidi: Int, style: JamStyle, chordDegreeSemitones: Int = 0) -> PitchClassMask {
    // Interval sets relative to the scale root, rotated up to it.
    let intervals: PitchClassMask
    let root: Int
    switch style {
    case .blues:
        intervals = 0b0110_1011_1101 // 0 2 3 4 5 7 9 10
        root = rootMidi + chordDegreeSemitones
    case .orchestra:
        // Mixolydian (1, 2, 3, 4, 5, 6, b7) -> exact scale of D - Am - C - G (Sufjan's Chicago!)
        intervals = 0b0110_1011_0101 // 0 2 4 5 7 9 10
        root = rootMidi
    case .funk, .neosoul:
        intervals = 0b0110_1010_1101 // 0 2 3 5 7 9 10
        root = rootMidi
    }
    let r = PitchClassMask((root % 12 + 12) % 12)
    return ((intervals << r) | (intervals >> (12 - r))) & 0x0FFF
}

func quantizeToChordAwareScale(_ note: Int, scaleMask: PitchClassMask, chordMask: PitchClassMask, preferChordTone: Bool) -> Int {
    func contains(_ mask: PitchClassMask, _ midi: Int) -> Bool { mask & (1 << PitchClassMask((midi % 12 + 12) % 12)) != 0 }
    let pool = preferChordTone ? chordMask : scaleMask
    var best = note
    var bestDist = 99
    for d in -3...3 {
        let cand = note + d
        if contains(pool, cand) && abs(d) < bestDist {
            best = cand
            bestDist = abs(d)
        }
    }
    if bestDist < 99 { return best }
    for d in -2...2 {
        let cand = note + d
        if contains(scaleMask, cand) && abs(d) < bestDist {
            best = cand
            bestDist = abs(d)
        }
    }
    return best
}

// MARK: - Live Reactive Band Brain (Explicit ArrangementFSM + BarPhaseFSM)

final class LiveBandBrain {
    let grid: GrooveGrid
    var bpm: Double { grid.bpm }
    var style: JamStyle { grid.style }
    let rootMidi: Int
    let keyName: String
    let keysRoot: Int
    let chordChart: ChordChart?
    var keysMuted: Bool = false
    var hornsMuted: Bool = false
    var windsMuted: Bool = false

    var beatSec: Double { grid.beatSec }
    var barSec: Double { grid.barSec }
    var slot16Sec: Double { grid.slot16Sec }

    // Explicit FSM 3: Arrangement State
    private(set) var mode: BandMode = .opening
    private(set) var prevTier: Int = 1
    private var consecutiveHighBars: Int = 0
    private(set) var phaseNudgeMs: Double = 0.0

    // Explicit FSM 4: Per-Bar Scheduling Phase
    private(set) var barPhase: BarSchedulePhase = .unscheduled
    private(set) var highestScheduledBar: Int = -1
    private var lastFrameBarIdx: Int = -1
    private var barStartedSilentFrames: Int = 0
    private var barActiveFrames: Int = 0
    private var barEarlyOnsets: Int = 0

    // Cue targeting with explicit bar ownership & evidence tracking (fixes Codex stale breakdown/slam_in!)
    private var pendingNodTargetBar: Int? = nil
    private var pendingBreakdownTargetBar: Int? = nil
    private var activeManualBreakdownBar: Int? = nil
    private var breakdownEnteredAtBar: Int? = nil
    private var latestCompletedSummary: (barIdx: Int, onsetCount: Int, meanEnergy: Double, dominantRole: String)? = nil

    // Player memory
    private var riffAccents = [Double](repeating: 0, count: 16)
    private var hasRiff = false
    var rememberedRiff: [Double]? { hasRiff ? riffAccents : nil }
    private(set) var riffConfirmed: Bool = false
    private var riffBarsAgo: Int = 99
    private(set) var lastLeadLick: [LickNote] = []
    private var lickBarsAgo: Int = 99

    // Ending state
    var endingCompleted: Bool {
        if case .ending = mode { return true }
        return false
    }
    var endingStopTimeSec: Double? {
        if case .ending(_, let stopSec) = mode { return stopSec }
        return nil
    }

    // Full AX/DX observability history
    private(set) var decisions: [BandDecision] = []
    private(set) var allScheduledEvents: [ScheduledMIDIEvent] = []
    private(set) var transitions: [StateTransitionRecord] = []

    private typealias ChordContext = (bassRoot: Int, degreeSemis: Int, chordA: [Int], chordB: [Int], isMajor3rd: Bool)
    private var harmonies: [(first: ChordContext, second: ChordContext)] = []
    private var batch: [ScheduledMIDIEvent] = []
    /// Scales of each chart bar's Beat-1 and Beat-3 chords, resolved once per chart bar (empty without a chart).
    private var chartScaleMasks: [(first: PitchClassMask, second: PitchClassMask)] = []
    private struct GroovePattern {
        // One entry per 16th slot; velocity 0 = rest.
        let kicks: [Int]
        let snares: [(note: UInt8, vel: Int)]
        let hats: [(note: UInt8, vel: Int)]
        let bass: [(slot: Int, interval: Int, velocity: Int, duration: Double)]
        let keys: [(slot: Int, alternate: Bool, velocity: Int, duration: Double)]
    }
    private var patterns: [GroovePattern] = []

    /// Callbacks wired by AudioEngine
    var onEmitEvents: (([ScheduledMIDIEvent]) -> Void)?
    /// Logical bar+slot replacement (removes all scheduled noteOns for `barIdx` with `logicalSlot >= fromSlot`
    /// REGARDLESS of ±10ms micro-timing nudge!)
    var onCancelBarSlice: ((Int, Int) -> Void)?
    var onCancelEventsAfterTime: ((Double) -> Void)?

    init(bpm: Double, style: JamStyle, rootMidi: Int, keyName: String, chordChart: ChordChart? = nil) {
        self.grid = GrooveGrid(style: style, bpm: bpm)
        self.chordChart = chordChart
        if let firstChord = chordChart?.bar(at: 0).first {
            // The key is the first chord's ROOT. A chart that opens on a slash chord (D/F#) is still in D:
            // taking the slash bass here transposed every scale degree and the shared ending to F#.
            self.rootMidi = 36 + firstChord.rootPC
            self.keyName = ChordSymbol.splitSlashBass(firstChord.displayName).main
        } else {
            self.rootMidi = rootMidi
            self.keyName = keyName
        }
        var kr = 60 + (self.rootMidi % 12)
        if kr > 66 { kr -= 12 }
        self.keysRoot = kr
        // The chart repeats. Resolve both voicings once per chart bar (guard empty hand-built charts).
        let cycle = max(1, chordChart?.bars.count ?? (style == .blues ? 12 : style == .orchestra ? 4 : 2))
        for i in 0..<cycle {
            let first = resolveHarmony(i)
            let second = chordChart?.bar(at: i).second == nil ? first : resolveHarmony(i, slot: 8)
            harmonies.append((first, second))
            if let chart = chordChart {
                chartScaleMasks.append((pitchClassMask(chart.chord(at: i, slot: 0).scalePCs), pitchClassMask(chart.chord(at: i, slot: 8).scalePCs)))
            }
        }
        if style != .orchestra {
            for tier in 1...3 {
                for major in [false, true] {
                    for phrase in 0..<4 { patterns.append(makePattern(tier: tier, major: major, phraseBar: phrase)) }
                }
            }
        }
        batch.reserveCapacity(96)
        decisions.reserveCapacity(64)
        transitions.reserveCapacity(128)
        allScheduledEvents.reserveCapacity(2048)
        lastLeadLick.reserveCapacity(32)
    }

    func activeChordLabel(barIdx: Int, beatInBar: Double = 0.0) -> String {
        if let chart = chordChart {
            let slot = beatInBar >= 2.0 ? 8 : 0
            return chart.chord(at: barIdx, slot: slot).displayName
        }
        let (_, deg, _, _, isMaj) = chordContextForBar(barIdx)
        let pc = ((rootMidi + deg) % 12 + 12) % 12
        let rootName = ChordSymbol.noteNames[pc]
        switch style {
        case .orchestra: return isMaj ? rootName : "\(rootName)m"
        case .blues:     return "\(rootName)7"
        case .neosoul:   return isMaj ? "\(rootName)9" : "\(rootName)m9"
        case .funk:      return isMaj ? "\(rootName)7" : "\(rootName)m7"
        }
    }

    func nextBarChordLabel(barIdx: Int) -> String {
        return activeChordLabel(barIdx: barIdx + 1, beatInBar: 0.0)
    }

    private func recordTransition(machine: String, from: String, to: String, event: String, atSec: Double, barIdx: Int?, detail: String = "") {
        transitions.append(StateTransitionRecord(
            machine: machine, from: from, to: to, event: event, atSec: atSec, barIdx: barIdx, detail: detail
        ))
    }

    private func setMode(_ newMode: BandMode, event: String, atSec: Double, barIdx: Int, detail: String = "") {
        let old = mode
        mode = newMode
        recordTransition(machine: "ArrangementFSM", from: "\(old.modeName)(T\(old.tier))", to: "\(newMode.modeName)(T\(newMode.tier))", event: event, atSec: atSec, barIdx: barIdx, detail: detail)
    }

    // MARK: - Explicit Cue Commands (Exact Target Bar Reporting!)

    func requestNodAnswer(nowJamSec: Double) -> String {
        guard !endingCompleted else { return "Ending already scheduled" }
        let curBar = max(0, Int(floor(nowJamSec / barSec)))
        let beat2Time = grid.slotTime(barIdx: curBar, slot: 4)
        // If we are early in the current bar with >=120ms headroom before Beat 2, commit the answer IMMEDIATELY!
        if curBar > 0 && (beat2Time - nowJamSec) >= 0.12 && barPhase == .baselineScheduled(barIdx: curBar),
           let decIdx = decisions.lastIndex(where: { $0.barIdx == curBar }) {
            batch.removeAll(keepingCapacity: true)
            let (modeUsed, slots, notes, reason) = appendNodAnswerSlice(barIdx: curBar, into: &batch)
            replaceBarSlice(barIdx: curBar, fromSlot: 4, with: batch)
            setMode(modeUsed, event: "cue_nod_immediate", atSec: nowJamSec, barIdx: curBar, detail: reason)
            barPhase = .overlayCommitted(barIdx: curBar, kind: modeUsed.modeName)
            decisions[decIdx].mode = modeUsed.modeName
            decisions[decIdx].tier = modeUsed.tier
            decisions[decIdx].quotedSlots = slots
            decisions[decIdx].quotedLick = notes
            decisions[decIdx].reason = reason
            return "Nod! Band answering right now on Bar \(curBar + 1) Beat 2!"
        }
        // Otherwise lock it for the exact next unscheduled bar (100% immune to mic tap latency!)
        let targetBar = max(1, highestScheduledBar + 1)
        pendingNodTargetBar = targetBar
        recordTransition(machine: "ArrangementFSM", from: mode.modeName, to: mode.modeName, event: "cue_nod", atSec: nowJamSec, barIdx: targetBar, detail: "target Bar \(targetBar + 1)")
        return "Nod locked -> band stepping forward with answer on Bar \(targetBar + 1)!"
    }

    func requestBreakdown(nowJamSec: Double) -> String {
        // The ending owns the rest of the jam: a late 'B' must not arm a breakdown behind the final chord.
        guard !endingCompleted else { return "Ending already scheduled" }
        // Target the exact next bar that has NOT yet had its baseline scheduled!
        let targetBar = max(1, highestScheduledBar + 1)
        pendingBreakdownTargetBar = targetBar
        recordTransition(machine: "ArrangementFSM", from: mode.modeName, to: mode.modeName, event: "cue_breakdown", atSec: nowJamSec, barIdx: targetBar, detail: "target Bar \(targetBar + 1)")
        return "Breakdown locked -> Bar \(targetBar + 1) will thin to hi-hat"
    }

    func requestEnding(nowJamSec: Double) -> String {
        guard !endingCompleted else { return "Ending already scheduled" }
        triggerSharedEndingAtNextSafeGrid(nowJamSec: nowJamSec, reason: "Manual 'E' cue -> shared \(keyName)9 band ending!")
        return "Shared \(keyName)9 ending locked on next beat!"
    }

    func resetRiffMemory() {
        hasRiff = false
        riffConfirmed = false
        riffBarsAgo = 99
        lastLeadLick.removeAll(keepingCapacity: true)
        lickBarsAgo = 99
    }

    // MARK: - Event Emission & Logical Slot Replacement

    private func emit(_ batch: [ScheduledMIDIEvent]) {
        guard !batch.isEmpty else { return }
        allScheduledEvents.append(contentsOf: batch)
        onEmitEvents?(batch)
    }

    /// Replace beats 2..4 (`logicalSlot >= fromSlot`) of `barIdx` cleanly regardless of ±10ms micro-timing nudge!
    private func replaceBarSlice(barIdx: Int, fromSlot: Int, with batch: [ScheduledMIDIEvent]) {
        allScheduledEvents.removeAll { $0.barIdx == barIdx && $0.logicalSlot >= fromSlot }
        onCancelBarSlice?(barIdx, fromSlot)
        emit(batch)
    }

    private func makeEvent(
        _ track: String,
        barIdx: Int,
        slot: Int,
        timeSec: Double,
        note: UInt8,
        vel: Int,
        durSec: Double,
        nudgeMs: Double = 0.0
    ) -> ScheduledMIDIEvent {
        let t = max(0.0, timeSec + nudgeMs / 1000.0)
        let v = UInt8(min(127, max(15, vel)))
        return ScheduledMIDIEvent(track: track, barIdx: barIdx, logicalSlot: slot, timeSec: t, note: note, vel: v, durSec: max(0.04, durSec))
    }

    // MARK: - Unified Lookahead Baseline Scheduler (Used Identically by Live AND Replay!)

    func scheduleOpeningBar() {
        highestScheduledBar = 0
        setMode(.opening, event: "start_jam", atSec: 0.0, barIdx: 0)
        barPhase = .baselineScheduled(barIdx: 0)
        emitFullBarBaseline(barIdx: 0, mode: .opening, reason: "Opening pocket (Band owns clock)")
    }

    /// Ensures bars up to `nowJamSec + lookaheadSec` have baseline grooves scheduled ahead of time.
    /// `maxBars` prevents replay from opening a phantom extra bar at exact EOF!
    func ensureBarScheduledAhead(forNowJamSec nowJamSec: Double, lookaheadSec: Double = 0.16, maxBars: Int? = nil) {
        guard !endingCompleted else { return }
        var targetBar = Int(floor((nowJamSec + lookaheadSec) / barSec))
        if let limit = maxBars {
            targetBar = min(targetBar, limit - 1)
        }
        while highestScheduledBar < targetBar {
            let nextBar = highestScheduledBar + 1
            scheduleNextBarFromLatestState(nextBarIdx: nextBar, atSec: nowJamSec)
        }
    }

    func onBarComplete(_ summary: BarSummary) {
        guard !endingCompleted else { return }
        latestCompletedSummary = (summary.barIdx, summary.onsetCount, summary.meanEnergy, summary.dominantRole)

        if summary.onsetCount >= 3 && summary.dominantRole != "silent" {
            let target = min(10.0, max(-10.0, summary.meanOffsetMs * 0.25))
            phaseNudgeMs = 0.5 * phaseNudgeMs + 0.5 * target
        } else {
            phaseNudgeMs *= 0.6
        }

        riffBarsAgo += 1
        lickBarsAgo += 1
        let strongSlots = summary.accents.reduce(0) { $0 + ($1 >= 0.30 ? 1 : 0) }
        if summary.dominantRole != "silent" && strongSlots >= 3 && strongSlots <= 13 {
            if summary.riffSimilarityPrev >= 0.62 {
                for i in riffAccents.indices { riffAccents[i] = summary.accents[i] }
                hasRiff = true
                riffConfirmed = true
                riffBarsAgo = 0
            } else if rememberedRiff == nil || riffBarsAgo >= 3 {
                for i in riffAccents.indices { riffAccents[i] = summary.accents[i] }
                hasRiff = true
                riffConfirmed = false
                riffBarsAgo = 0
            }
        }
        if summary.dominantRole == "lead" && summary.lickNotes.count >= 2 {
            lastLeadLick.removeAll(keepingCapacity: true)
            lastLeadLick.append(contentsOf: summary.lickNotes)
            lickBarsAgo = 0
        }
    }

    private func scheduleNextBarFromLatestState(nextBarIdx: Int, atSec: Double) {
        highestScheduledBar = nextBarIdx
        prevTier = mode.tier

        let nextMode: BandMode
        let reason: String

        if let bTarget = pendingBreakdownTargetBar, nextBarIdx >= bTarget {
            pendingBreakdownTargetBar = nil
            activeManualBreakdownBar = nextBarIdx
            breakdownEnteredAtBar = nextBarIdx
            consecutiveHighBars = 0
            nextMode = .breakdown(manual: true, targetBar: nextBarIdx)
            reason = style == .orchestra ? "Manual breakdown -> Bar \(nextBarIdx + 1) string whisper" : "Manual breakdown cue -> Bar \(nextBarIdx + 1) hi-hat only"
        } else if let nodTarget = pendingNodTargetBar, nextBarIdx >= nodTarget {
            // Guaranteed lookahead Nod answer: schedule Beat-1 anchor + unmistakable featured band answer on Beats 2-4!
            pendingNodTargetBar = nil
            batch.removeAll(keepingCapacity: true)
            appendGrooveSlice(barIdx: nextBarIdx, tier: max(2, mode.tier), startSlot: 0, endSlot: 4, boostBeat1: true, into: &batch)
            let (modeUsed, slots, notes, nodReason) = appendNodAnswerSlice(barIdx: nextBarIdx, into: &batch)
            setMode(modeUsed, event: "cue_nod_bar", atSec: atSec, barIdx: nextBarIdx, detail: nodReason)
            barPhase = .overlayCommitted(barIdx: nextBarIdx, kind: modeUsed.modeName)
            emit(batch)
            decisions.append(BandDecision(
                barIdx: nextBarIdx,
                tier: modeUsed.tier,
                mode: modeUsed.modeName,
                reason: nodReason,
                phaseNudgeMs: (phaseNudgeMs * 100).rounded() / 100,
                quotedSlots: slots,
                quotedLick: notes
            ))
            return
        } else if let summary = latestCompletedSummary {
            // Check whether we are currently in a breakdown and whether summary is FRESH post-breakdown evidence!
            let isCurrentlyBreakdown: Bool
            if case .breakdown = mode { isCurrentlyBreakdown = true } else { isCurrentlyBreakdown = false }
            let hasFreshPostBreakdownEvidence = breakdownEnteredAtBar.map { summary.barIdx >= $0 } ?? true

            if isCurrentlyBreakdown && !hasFreshPostBreakdownEvidence {
                // Stay cleanly in breakdown rather than inventing a bogus slam_in from pre-breakdown audio!
                nextMode = .breakdown(manual: false, targetBar: nextBarIdx)
                reason = "Holding breakdown awaiting post-breakdown evidence"
            } else if case .slamIn(let slamTier) = mode, summary.barIdx < nextBarIdx - 1 {
                // Bar (nextBarIdx - 1) already slammed back in mid-bar; don't relapse to breakdown from older silent summary!
                nextMode = .groove(tier: slamTier)
                switch slamTier {
                case 3: reason = "Carrying post-slam momentum into Tier 3 groove"
                case 2: reason = "Carrying post-slam momentum into Tier 2 groove"
                default: reason = "Carrying post-slam momentum into Tier \(slamTier) groove"
                }
            } else if summary.dominantRole == "silent" {
                breakdownEnteredAtBar = breakdownEnteredAtBar ?? nextBarIdx
                consecutiveHighBars = 0
                nextMode = .breakdown(manual: false, targetBar: nextBarIdx)
                reason = style == .orchestra ? "Guitar dropped out -> subito piano orchestral string whisper" : "Guitar dropped out -> hi-hat breakdown"
            } else if isCurrentlyBreakdown {
                breakdownEnteredAtBar = nil
                let slamTier = summary.meanEnergy > 0.085 ? 3 : 2
                nextMode = .slamIn(tier: slamTier)
                reason = "Guitar re-entered after breakdown -> Beat-1 slam back in!"
            } else if summary.dominantRole == "lead" || summary.meanEnergy > 0.095 {
                consecutiveHighBars += 1
                if consecutiveHighBars >= 4 {
                    consecutiveHighBars = 0
                    nextMode = .groove(tier: 2)
                    reason = "Anti-ratchet arc: pulling back to Tier 2 for breathing room"
                } else {
                    nextMode = .groove(tier: 3)
                    reason = "Lead solo / high energy -> Tier 3 driving support"
                }
            } else if summary.meanEnergy > 0.045 || summary.onsetCount >= 5 {
                consecutiveHighBars = 0
                nextMode = .groove(tier: 2)
                reason = "Active comping -> Tier 2 full pocket"
            } else {
                consecutiveHighBars = 0
                nextMode = .groove(tier: 1)
                reason = "Gentle comping -> Tier 1 sparse pocket"
            }
        } else {
            nextMode = .groove(tier: 1)
            reason = "Steady opening pocket"
        }

        setMode(nextMode, event: "schedule_bar_baseline", atSec: atSec, barIdx: nextBarIdx, detail: reason)
        barPhase = .baselineScheduled(barIdx: nextBarIdx)
        emitFullBarBaseline(barIdx: nextBarIdx, mode: nextMode, reason: reason)
    }

    // MARK: - Intra-Bar Reactive Overlay (Explicit BarPhaseFSM + Logical Slot Replacement)

    func onFrame(_ ef: EarFrame, nowJamSec: Double, isFinalBarHint: Bool = false) {
        guard !endingCompleted else { return }
        let barIdx = ef.barIdx

        // Reset per-bar accumulators strictly ONCE when entering a new bar ID!
        if barIdx != lastFrameBarIdx {
            lastFrameBarIdx = barIdx
            barStartedSilentFrames = 0
            barActiveFrames = 0
            barEarlyOnsets = 0
        }

        if ef.isSilent { barStartedSilentFrames += 1 } else { barActiveFrames += 1 }
        if ef.onset && ef.beatInBar < 0.75 { barEarlyOnsets += 1 }

        // A) Final bar natural held-chord ending
        if isFinalBarHint && ef.beatInBar >= 1.35 && ef.beatInBar <= 2.25 && ef.isHeldSustain {
            let endReason = style == .orchestra
                ? "Held final chord sustain -> shared \(keyName)add9 full-orchestra finale!"
                : "Held final chord sustain -> shared \(keyName)9 band ending!"
            triggerSharedEndingAtNextSafeGrid(nowJamSec: nowJamSec, reason: endReason)
            return
        }

        guard barIdx > 0 else { return }
        guard barPhase == .baselineScheduled(barIdx: barIdx) else { return }
        guard let decIdx = decisions.lastIndex(where: { $0.barIdx == barIdx }) else { return }

        let beat2Time = grid.slotTime(barIdx: barIdx, slot: 4)
        // Strict headroom guard (>= 65ms) > MIDI leadWindow (45ms) + maxNudge (12ms) -> ZERO ghost hits!
        let hasBeat2Headroom = (beat2Time - nowJamSec) >= 0.065
        let isStickyManualBreakdown = (activeManualBreakdownBar == barIdx)

        // B) Early Re-entry Slam from non-manual Breakdown
        if !isStickyManualBreakdown, case .breakdown = mode,
           ef.onset, ef.beatInBar < 0.45, hasBeat2Headroom {
            breakdownEnteredAtBar = nil
            let slamMode = BandMode.slamIn(tier: 3)
            setMode(slamMode, event: "early_pickup_slam", atSec: nowJamSec, barIdx: barIdx)
            barPhase = .overlayCommitted(barIdx: barIdx, kind: "slam_in")

            batch.removeAll(keepingCapacity: true)
            batch.append(makeEvent("drums", barIdx: barIdx, slot: 4, timeSec: beat2Time, note: GMDrum.crash, vel: 110, durSec: 0.9))
            appendGrooveSlice(barIdx: barIdx, tier: 3, startSlot: 4, endSlot: 16, boostBeat1: false, into: &batch)
            replaceBarSlice(barIdx: barIdx, fromSlot: 4, with: batch)

            decisions[decIdx].mode = slamMode.modeName
            decisions[decIdx].tier = slamMode.tier
            decisions[decIdx].recordPickup(at: ef.beatInBar)
            return
        }

        // C) One-shot Mid-Bar Space / Nod Overlay (crosses beat >= 0.65 once; logical slot >= 4 replacement!)
        if ef.beatInBar >= 0.65 {
            guard hasBeat2Headroom && !isStickyManualBreakdown else {
                barPhase = .overlayCommitted(barIdx: barIdx, kind: "keep_baseline")
                return
            }

            let playerLeftSpace = (barStartedSilentFrames >= 12 && barEarlyOnsets == 0)
            let forcedNod = (pendingNodTargetBar != nil && barIdx >= pendingNodTargetBar!)
            if forcedNod { pendingNodTargetBar = nil }

            if (playerLeftSpace || forcedNod) && lickBarsAgo <= 1 && lastLeadLick.count >= 2 {
                batch.removeAll(keepingCapacity: true)
                let (slots, notes) = appendLickAndRiffAnswer(barIdx: barIdx, into: &batch)
                replaceBarSlice(barIdx: barIdx, fromSlot: 4, with: batch)
                lickBarsAgo = 99
                riffBarsAgo = 99
                setMode(.lickAnswer, event: forcedNod ? "nod_lick_answer" : "space_lick_answer", atSec: nowJamSec, barIdx: barIdx)
                barPhase = .overlayCommitted(barIdx: barIdx, kind: "lick_answer")
                decisions[decIdx].mode = BandMode.lickAnswer.modeName
                decisions[decIdx].tier = BandMode.lickAnswer.tier
                decisions[decIdx].quotedSlots = slots
                decisions[decIdx].quotedLick = notes
                decisions[decIdx].reason = style == .orchestra
                    ? "Solo Flute + French Horn answered \(notes.count) notes!"
                    : "Rhodes quoted \(notes.count) notes + drummer answered!"
            } else if (playerLeftSpace || forcedNod) && ((rememberedRiff != nil && riffBarsAgo <= 1) || forcedNod) {
                batch.removeAll(keepingCapacity: true)
                let slots = appendDrummerRiffQuote(barIdx: barIdx, riffAccents: rememberedRiff ?? Self.spaceFallbackRiff, into: &batch)
                replaceBarSlice(barIdx: barIdx, fromSlot: 4, with: batch)
                riffBarsAgo = 99
                setMode(.riffQuote, event: forcedNod ? "nod_riff_quote" : "space_riff_quote", atSec: nowJamSec, barIdx: barIdx)
                barPhase = .overlayCommitted(barIdx: barIdx, kind: "riff_quote")
                decisions[decIdx].mode = BandMode.riffQuote.modeName
                decisions[decIdx].tier = BandMode.riffQuote.tier
                decisions[decIdx].quotedSlots = slots
                decisions[decIdx].recordRiffQuote(slots: slots)
            } else if playerLeftSpace {
                batch.removeAll(keepingCapacity: true)
                appendBreakdownSlice(barIdx: barIdx, startSlot: 4, endSlot: 16, into: &batch)
                replaceBarSlice(barIdx: barIdx, fromSlot: 4, with: batch)
                breakdownEnteredAtBar = barIdx
                let bdMode = BandMode.breakdown(manual: false, targetBar: barIdx)
                setMode(bdMode, event: "space_breakdown", atSec: nowJamSec, barIdx: barIdx)
                barPhase = .overlayCommitted(barIdx: barIdx, kind: "breakdown")
                decisions[decIdx].mode = bdMode.modeName
                decisions[decIdx].tier = bdMode.tier
                decisions[decIdx].reason = style == .orchestra
                    ? "Open space -> subito piano orchestral string whisper"
                    : "Open space -> dropped to hi-hat breakdown"
            } else {
                barPhase = .overlayCommitted(barIdx: barIdx, kind: "keep_baseline")
            }
        }
    }

    private func triggerSharedEndingAtNextSafeGrid(nowJamSec: Double, reason: String) {
        let minTime = nowJamSec + 0.12
        var candBar = max(0, Int(floor(minTime / barSec)))
        var endT = grid.slotTime(barIdx: candBar, slot: 10) // Beat 3.5 syncopated button
        if endT < minTime {
            candBar += 1
            endT = grid.slotTime(barIdx: candBar, slot: 0) // Next Beat 1
        }
        let thisBarHit = grid.slotTime(barIdx: max(0, Int(floor(nowJamSec / barSec))), slot: 10)
        if thisBarHit >= minTime && thisBarHit < endT {
            endT = thisBarHit
        }

        let stopT = endT + 2.75 // Lets the full 2.6s SoCal studio crash ring out naturally!
        let cutoff = max(nowJamSec + 0.01, endT - beatSec * 0.15)
        let endBar = Int(floor(endT / barSec))

        var batch: [ScheduledMIDIEvent] = []
        batch.append(makeEvent("drums", barIdx: endBar, slot: 99, timeSec: endT, note: GMDrum.kick, vel: 114, durSec: 0.30))
        batch.append(makeEvent("drums", barIdx: endBar, slot: 99, timeSec: endT, note: GMDrum.snare, vel: 112, durSec: 0.25))
        batch.append(makeEvent("drums", barIdx: endBar, slot: 99, timeSec: endT, note: GMDrum.crash, vel: 112, durSec: 2.50))
        batch.append(makeEvent("bass", barIdx: endBar, slot: 99, timeSec: endT, note: UInt8(rootMidi), vel: 108, durSec: 1.50))
        batch.append(makeEvent("bass", barIdx: endBar, slot: 99, timeSec: endT, note: UInt8(rootMidi + 12), vel: 86, durSec: 1.50))
        let endingChordNotes: [Int]
        if let tonic = chordChart?.bar(at: 0).first {
            let (cA, cB) = tonic.voiced(around: 65)
            endingChordNotes = Array(Set(cA + cB)).sorted()
        } else {
            let intervals: [Int]
            if style == .orchestra {
                intervals = [0, 4, 7, 12, 14] // Lush symphonic Major add9 resolution (e.g. Dadd9!)
            } else if style == .blues {
                intervals = [0, 4, 7, 10, 14]
            } else {
                intervals = [0, 3, 7, 10, 14]
            }
            endingChordNotes = intervals.map { min(84, keysRoot + $0) }
        }
        for n in endingChordNotes {
            batch.append(makeEvent("keys", barIdx: endBar, slot: 99, timeSec: endT, note: UInt8(min(86, max(48, n))), vel: style == .orchestra ? 96 : 82, durSec: style == .orchestra ? 2.40 : 1.75))
        }
        if style == .orchestra {
            // Noble French Horn fifth + high Flute triumph over resolving Strings!
            let hBase = max(48, min(62, rootMidi + 12))
            for iv in [0, 7, 12] {
                batch.append(makeEvent("horns", barIdx: endBar, slot: 99, timeSec: endT, note: UInt8(min(74, max(48, hBase + iv))), vel: 102, durSec: 2.20))
            }
            // The flute crowns the final chord on its tonic root or fifth. (A major third stacked on the
            // voicing's top note — the 9th — used to land a tritone over the root: G# on D, D# on Am.)
            let tonicPC = ((rootMidi % 12) + 12) % 12
            let tonicQuality = chordChart?.bar(at: 0).first.quality
            let hasPerfectFifth = tonicQuality != .dim && tonicQuality != .halfDim && tonicQuality != .aug
            let fifthPC = hasPerfectFifth ? (tonicPC + 7) % 12 : tonicPC
            let fluteTop = (72...86).last(where: { $0 % 12 == tonicPC || $0 % 12 == fifthPC }) ?? 86
            batch.append(makeEvent("winds", barIdx: endBar, slot: 99, timeSec: endT, note: UInt8(fluteTop), vel: 96, durSec: 2.00))
        } else if style != .neosoul {
            for iv in [0, 7, 10, 12] {
                let hn = UInt8(min(79, max(52, keysRoot + iv)))
                batch.append(makeEvent("horns", barIdx: endBar, slot: 99, timeSec: endT, note: hn, vel: 108, durSec: 0.45))
            }
        }

        allScheduledEvents.removeAll { $0.timeSec >= cutoff }
        onCancelEventsAfterTime?(cutoff)
        emit(batch)

        setMode(.ending(hitSec: endT, stopSec: stopT), event: "trigger_ending", atSec: nowJamSec, barIdx: endBar, detail: reason)
        barPhase = .ended(barIdx: endBar)

        if !decisions.isEmpty {
            decisions[decisions.count - 1].mode = "ending"
            decisions[decisions.count - 1].reason = reason
        }
    }

    // MARK: - Exhaustive BandMode Event Emission (Compile-Time Guarantee Against Fallthrough!)

    private func emitFullBarBaseline(barIdx: Int, mode: BandMode, reason: String) {
        let barT0 = Double(barIdx) * barSec
        batch.removeAll(keepingCapacity: true)

        switch mode {
        case .breakdown:
            appendBreakdownSlice(barIdx: barIdx, startSlot: 0, endSlot: 16, into: &batch)
        case .slamIn(let tier):
            // Emit crash + punchy horn stab (or warm French Horn swell for orchestra), and boost Beat 1 kick (ZERO duplicate kick!)
            batch.append(makeEvent("drums", barIdx: barIdx, slot: 0, timeSec: barT0, note: GMDrum.crash, vel: 112, durSec: 1.4))
            if style == .orchestra {
                let (br, _, _, _, _) = chordContextForBar(barIdx)
                let bRoot = br > 48 ? br - 12 : br
                let hRoot = min(69, max(48, bRoot + 12))
                batch.append(makeEvent("horns", barIdx: barIdx, slot: 0, timeSec: barT0, note: UInt8(hRoot), vel: 106, durSec: beatSec * 1.9))
                batch.append(makeEvent("horns", barIdx: barIdx, slot: 0, timeSec: barT0, note: UInt8(min(74, hRoot + 7)), vel: 98, durSec: beatSec * 1.9))
            } else if style != .neosoul {
                let (_, _, chordA, _, _) = chordContextForBar(barIdx)
                for n in chordA.prefix(3) {
                    batch.append(makeEvent("horns", barIdx: barIdx, slot: 0, timeSec: barT0, note: UInt8(min(79, max(52, n))), vel: 104, durSec: 0.22))
                }
            }
            appendGrooveSlice(barIdx: barIdx, tier: tier, startSlot: 0, endSlot: 16, boostBeat1: true, suppressBeat1Horn: true, into: &batch)
        case .opening:
            appendGrooveSlice(barIdx: barIdx, tier: 1, startSlot: 0, endSlot: 16, boostBeat1: false, into: &batch)
        case .groove(let tier):
            if tier >= 2 && prevTier < tier {
                batch.append(makeEvent("drums", barIdx: barIdx, slot: 0, timeSec: barT0, note: GMDrum.crash, vel: 96, durSec: 1.0))
            }
            appendGrooveSlice(barIdx: barIdx, tier: tier, startSlot: 0, endSlot: 16, boostBeat1: false, into: &batch)
        case .riffQuote, .lickAnswer:
            appendGrooveSlice(barIdx: barIdx, tier: mode.tier, startSlot: 0, endSlot: 16, boostBeat1: false, into: &batch)
        case .ending:
            break
        }

        emit(batch)
        decisions.append(BandDecision(
            barIdx: barIdx,
            tier: mode.tier,
            mode: mode.modeName,
            reason: reason,
            phaseNudgeMs: (phaseNudgeMs * 100).rounded() / 100,
            quotedSlots: [],
            quotedLick: []
        ))
    }

    private func appendBreakdownSlice(barIdx: Int, startSlot: Int, endSlot: Int, into out: inout [ScheduledMIDIEvent]) {
        if style == .orchestra {
            // Subito piano orchestral whisper: sustained pianissimo String Ensemble pad + gentle rim pulse!
            // A split bar changes chord on Beat 3: the pad holds the first chord for two beats, then the second.
            let (_, _, chordA, _, _) = chordContextForBar(barIdx)
            let hasSplitBar = (chordChart?.bar(at: barIdx).second != nil)
            if startSlot == 0 {
                for n in chordA.prefix(3) {
                    out.append(makeEvent("keys", barIdx: barIdx, slot: 0, timeSec: grid.slotTime(barIdx: barIdx, slot: 0), note: UInt8(min(84, max(48, n))), vel: 48, durSec: hasSplitBar ? beatSec * 1.92 : barSec * 0.96))
                }
            }
            if hasSplitBar && startSlot <= 8 && endSlot > 8 {
                let (_, _, chordA2, _, _) = chordContextForBar(barIdx, slot: 8)
                for n in chordA2.prefix(3) {
                    out.append(makeEvent("keys", barIdx: barIdx, slot: 8, timeSec: grid.slotTime(barIdx: barIdx, slot: 8), note: UInt8(min(84, max(48, n))), vel: 48, durSec: beatSec * 1.92))
                }
            }
            for s in startSlot..<endSlot where s % 4 == 0 {
                out.append(makeEvent("drums", barIdx: barIdx, slot: s, timeSec: grid.slotTime(barIdx: barIdx, slot: s), note: GMDrum.rim, vel: 44, durSec: 0.08, nudgeMs: phaseNudgeMs))
            }
            return
        }
        for s in startSlot..<endSlot {
            let t = grid.slotTime(barIdx: barIdx, slot: s)
            if s % 4 == 0 {
                out.append(makeEvent("drums", barIdx: barIdx, slot: s, timeSec: t, note: GMDrum.closedHat, vel: 68, durSec: 0.08, nudgeMs: phaseNudgeMs))
            } else if s % 4 == 2 {
                out.append(makeEvent("drums", barIdx: barIdx, slot: s, timeSec: t, note: GMDrum.pedalHat, vel: 54, durSec: 0.08, nudgeMs: phaseNudgeMs))
            }
        }
        return
    }

    /// Floor modulo: stays in `0..<n` for bars before the downbeat (negative `barIdx`).
    @inline(__always)
    private static func wrap(_ value: Int, _ n: Int) -> Int { ((value % n) + n) % n }

    private func chordContextForBar(_ barIdx: Int, slot: Int = 0) -> ChordContext {
        let bar = harmonies[Self.wrap(barIdx, harmonies.count)]
        return slot < 8 ? bar.first : bar.second
    }

    private func resolveHarmony(_ barIdx: Int, slot: Int = 0) -> ChordContext {
        if let chart = chordChart {
            let sym = chart.chord(at: barIdx, slot: slot)
            let center = (style == .orchestra) ? 65 : 64
            let (cA, cB) = sym.voiced(around: center)
            let deg = ((sym.rootPC - (rootMidi % 12)) + 12) % 12
            return (sym.bassRootMidi, deg, cA, cB, sym.quality.isMajor3rd)
        }
        let r = rootMidi
        let kr = keysRoot
        switch style {
        case .orchestra:
            // Sufjan Stevens "Chicago" iconic 4-bar cycle: I -> v -> bVII -> IV (in D: D -> Am -> C -> G!)
            // Smooth voice-leading in String Ensemble register (D4..A5):
            let step = Self.wrap(barIdx, 4)
            switch step {
            case 0: // I (D major: D, F#, A, D5)
                let cA = [kr, kr + 4, kr + 7, kr + 12]
                let cB = [kr + 2, kr + 4, kr + 7, kr + 12] // Dadd9 shimmer
                return (r, 0, cA, cB, true)
            case 1: // v (A minor: A, C, E, A -> voiced smoothly around D4: C, E, A, C5)
                let cA = [kr - 2, kr + 2, kr + 7, kr + 10] // C4, E4, A4, C5 (actually A-C-E voiced smoothly!)
                let cB = [kr - 2, kr + 2, kr + 7, kr + 12]
                return (r + 7, 7, cA, cB, false)
            case 2: // bVII (C major: C, E, G, C5)
                let cA = [kr - 2, kr + 2, kr + 5, kr + 10]
                let cB = [kr - 2, kr + 2, kr + 5, kr + 12] // Cadd9
                return (r + 10, 10, cA, cB, true)
            default: // IV (G major: B, D, G, B -> voiced smoothly: B3, D4, G4, B4)
                let cA = [kr - 3, kr, kr + 5, kr + 9]
                let cB = [kr - 3, kr + 2, kr + 5, kr + 9] // G6/add9
                return (r + 5, 5, cA, cB, true)
            }
        case .blues:
            let pos = Self.wrap(barIdx, 12)
            let deg = (pos == 4 || pos == 5 || pos == 9) ? 5 : ((pos == 8 || pos == 11) ? 7 : 0)
            let br = r + deg
            let cA = [kr + deg, kr + deg + 4, kr + deg + 7, kr + deg + 10].map { $0 > 78 ? $0 - 12 : $0 }
            let cB = [kr + deg, kr + deg + 4, kr + deg + 9, kr + deg + 10].map { $0 > 78 ? $0 - 12 : $0 }
            return (br, deg, cA, cB, true)
        case .neosoul:
            let isIV = (Self.wrap(barIdx, 2) == 1)
            let br = isIV ? r + 5 : r
            let cA = isIV ? [kr + 3, kr + 5, kr + 9, kr + 12, kr + 14] : [kr, kr + 3, kr + 7, kr + 10, kr + 14]
            let cB = isIV ? [kr + 3, kr + 7, kr + 9, kr + 12] : [kr + 2, kr + 3, kr + 7, kr + 10]
            return (br, isIV ? 5 : 0, cA, cB, isIV)
        case .funk:
            let isIV = (Self.wrap(barIdx, 2) == 1)
            let br = isIV ? r + 5 : r
            let cA = isIV ? [kr, kr + 3, kr + 5, kr + 9] : [kr, kr + 3, kr + 7, kr + 10]
            let cB = isIV ? [kr + 2, kr + 5, kr + 9, kr + 12] : [kr, kr + 3, kr + 7, kr + 12]
            return (br, isIV ? 5 : 0, cA, cB, isIV)
        }
    }

    private static let straightFills: [[(UInt8, Int)]] = [
        [(GMDrum.snare, 110), (GMDrum.hiTom, 96), (GMDrum.midTom, 102), (GMDrum.lowTom, 110)],
        [(GMDrum.snare, 112), (GMDrum.kick, 96), (GMDrum.openHat, 90), (GMDrum.snare, 114)],
        [(GMDrum.hiTom, 98), (GMDrum.hiTom, 84), (GMDrum.lowTom, 106), (GMDrum.snare, 112)],
    ]

    private static let bluesFills: [[(UInt8, Int)]] = [
        [(GMDrum.snare, 108), (GMDrum.hiTom, 96), (GMDrum.lowTom, 108)],
        [(GMDrum.snare, 96), (GMDrum.snare, 108), (GMDrum.midTom, 110)],
        [(GMDrum.hiTom, 100), (GMDrum.midTom, 104), (GMDrum.lowTom, 112)],
    ]

    private func appendGrooveSlice(barIdx: Int, tier: Int, startSlot: Int, endSlot: Int, boostBeat1: Bool, suppressBeat1Horn: Bool = false, into out: inout [ScheduledMIDIEvent]) {
        if tier <= 0 {
            appendBreakdownSlice(barIdx: barIdx, startSlot: startSlot, endSlot: endSlot, into: &out)
            return
        }

        let nudge = phaseNudgeMs
        let (br, _, chordA, chordB, isMaj) = chordContextForBar(barIdx)
        let s16 = slot16Sec
        let snareLaybackMs: Double = style == .neosoul ? 7.0 : (style == .blues ? 5.0 : 3.5)

        if style == .orchestra {
            // Full Symphonic Indie-Orchestral Arrangement (supports BOTH built-in Chicago D-Am-C-G AND any --chords chart, including 2-chord split bars!)
            let hasSplitBar = (chordChart?.bar(at: barIdx).second != nil)
            let (br2, _, chordA2, chordB2, _) = hasSplitBar ? chordContextForBar(barIdx, slot: 8) : (br, 0, chordA, chordB, isMaj)
            let bRoot1 = br > 48 ? br - 12 : br
            let bRoot2 = br2 > 48 ? br2 - 12 : br2
            let phraseBar = ((barIdx % 4) + 4) % 4

            if tier == 1 {
                // Chamber opening: warm strings + contrabass + gentle pianissimo French Horns & floating Flute shimmer!
                if startSlot == 0 {
                    let holdDur = hasSplitBar ? beatSec * 1.96 : barSec * 0.98
                    for n in chordA {
                        out.append(makeEvent("keys", barIdx: barIdx, slot: 0, timeSec: grid.slotTime(barIdx: barIdx, slot: 0), note: UInt8(min(84, max(45, n))), vel: 68, durSec: holdDur))
                    }
                    out.append(makeEvent("bass", barIdx: barIdx, slot: 0, timeSec: grid.slotTime(barIdx: barIdx, slot: 0), note: UInt8(min(55, max(31, bRoot1))), vel: 80, durSec: hasSplitBar ? beatSec * 1.9 : beatSec * 3.8))
                    // Subtle warm French Horn fifth so all 5 orchestra sections breathe from Bar 1!
                    if !suppressBeat1Horn {
                        let hRoot = min(69, max(48, bRoot1 + 12))
                        out.append(makeEvent("horns", barIdx: barIdx, slot: 0, timeSec: grid.slotTime(barIdx: barIdx, slot: 0), note: UInt8(hRoot), vel: 62, durSec: beatSec * 1.9))
                        out.append(makeEvent("horns", barIdx: barIdx, slot: 0, timeSec: grid.slotTime(barIdx: barIdx, slot: 0), note: UInt8(min(74, hRoot + 7)), vel: 54, durSec: beatSec * 1.9))
                    }
                    // Gentle floating Solo Flute chord-top shimmer on Beat 1
                    if let top1 = chordA.last {
                        var fn1 = top1 + 12
                        while fn1 > 86 { fn1 -= 12 }
                        while fn1 < 67 { fn1 += 12 }
                        out.append(makeEvent("winds", barIdx: barIdx, slot: 0, timeSec: grid.slotTime(barIdx: barIdx, slot: 0), note: UInt8(fn1), vel: 56, durSec: beatSec * 1.6))
                    }
                }
                if startSlot <= 8 && endSlot > 8 {
                    if hasSplitBar {
                        for n in chordA2 {
                            out.append(makeEvent("keys", barIdx: barIdx, slot: 8, timeSec: grid.slotTime(barIdx: barIdx, slot: 8), note: UInt8(min(84, max(45, n))), vel: 68, durSec: beatSec * 1.96))
                        }
                        out.append(makeEvent("bass", barIdx: barIdx, slot: 8, timeSec: grid.slotTime(barIdx: barIdx, slot: 8), note: UInt8(min(55, max(31, bRoot2))), vel: 78, durSec: beatSec * 1.9))
                    }
                    // Soft Flute answer shimmer on Beat 3
                    let cBeat3 = hasSplitBar ? chordA2 : chordB2
                    if cBeat3.count >= 2 {
                        var fn3 = cBeat3[min(2, cBeat3.count - 1)] + 12
                        while fn3 > 86 { fn3 -= 12 }
                        while fn3 < 67 { fn3 += 12 }
                        out.append(makeEvent("winds", barIdx: barIdx, slot: 8, timeSec: grid.slotTime(barIdx: barIdx, slot: 8), note: UInt8(fn3), vel: 52, durSec: beatSec * 1.4))
                    }
                }
                for s in startSlot..<endSlot where s == 0 || s == 8 {
                    let t = grid.slotTime(barIdx: barIdx, slot: s)
                    out.append(makeEvent("drums", barIdx: barIdx, slot: s, timeSec: t, note: GMDrum.lowTom, vel: s == 0 ? 74 : 62, durSec: 0.25))
                }
            } else {
                let isClimax = (tier >= 3)
                // Driving Sufjan Stevens "Chicago" marching indie-orchestral pulse!
                for s in startSlot..<endSlot {
                    let t = grid.slotTime(barIdx: barIdx, slot: s)
                    let activeBRoot = (s >= 8) ? bRoot2 : bRoot1
                    if s == 0 {
                        out.append(makeEvent("drums", barIdx: barIdx, slot: s, timeSec: t, note: GMDrum.kick, vel: isClimax ? 114 : 102, durSec: 0.18))
                        if isClimax && phraseBar == 0 {
                            out.append(makeEvent("drums", barIdx: barIdx, slot: s, timeSec: t, note: GMDrum.crash, vel: 96, durSec: 1.8))
                        }
                    } else if s == 8 {
                        out.append(makeEvent("drums", barIdx: barIdx, slot: s, timeSec: t, note: GMDrum.kick, vel: isClimax ? 104 : 92, durSec: 0.18))
                    }
                    // Iconic steady 8th-note driving floor-tom / snare march!
                    if s % 2 == 0 {
                        if s == 4 || s == 12 {
                            out.append(makeEvent("drums", barIdx: barIdx, slot: s, timeSec: t, note: GMDrum.snare, vel: isClimax ? 108 : 94, durSec: 0.14, nudgeMs: nudge))
                        } else {
                            let tomNote = (s % 4 == 0) ? GMDrum.lowTom : GMDrum.midTom
                            out.append(makeEvent("drums", barIdx: barIdx, slot: s, timeSec: t, note: tomNote, vel: isClimax ? 82 : 68, durSec: 0.14, nudgeMs: nudge))
                        }
                        if isClimax {
                            out.append(makeEvent("drums", barIdx: barIdx, slot: s, timeSec: t, note: GMDrum.ride, vel: s % 4 == 0 ? 76 : 56, durSec: 0.22, nudgeMs: nudge))
                        } else {
                            out.append(makeEvent("drums", barIdx: barIdx, slot: s, timeSec: t, note: GMDrum.closedHat, vel: s % 4 == 0 ? 64 : 44, durSec: 0.08, nudgeMs: nudge))
                        }
                    }
                    // Driving 8th-note Contrabass pulse (roots + 5ths!)
                    if s % 4 == 0 || (isClimax && s % 2 == 0) {
                        let useFifth = (!hasSplitBar && (s == 8 || s == 14)) || (hasSplitBar && (s == 6 || s == 14))
                        let bn = useFifth ? activeBRoot + 7 : activeBRoot
                        out.append(makeEvent("bass", barIdx: barIdx, slot: s, timeSec: t, note: UInt8(min(60, max(31, bn))), vel: (s == 0 || (hasSplitBar && s == 8)) ? 100 : 84, durSec: beatSec * (isClimax ? 0.45 : 0.88)))
                    }
                }

                // Lush Symphonic Strings (whole-bar swell or clean Beat-3 split-bar harmonic change!)
                if startSlot == 0 {
                    let sDur = hasSplitBar ? beatSec * 1.95 : barSec * 0.98
                    for n in chordA {
                        out.append(makeEvent("keys", barIdx: barIdx, slot: 0, timeSec: grid.slotTime(barIdx: barIdx, slot: 0), note: UInt8(min(84, max(45, n))), vel: isClimax ? 104 : 84, durSec: sDur))
                    }
                    if isClimax, let top = chordA.last {
                        out.append(makeEvent("keys", barIdx: barIdx, slot: 0, timeSec: grid.slotTime(barIdx: barIdx, slot: 0), note: UInt8(min(88, top + 12)), vel: 94, durSec: sDur))
                    }
                }
                if startSlot <= 8 && endSlot > 8 {
                    let notesB = hasSplitBar ? chordA2[...] : chordB2.suffix(2)
                    for n in notesB {
                        out.append(makeEvent("keys", barIdx: barIdx, slot: 8, timeSec: grid.slotTime(barIdx: barIdx, slot: 8), note: UInt8(min(84, max(45, n))), vel: isClimax ? 100 : 80, durSec: beatSec * 1.95))
                    }
                    if hasSplitBar && isClimax, let top2 = chordA2.last {
                        out.append(makeEvent("keys", barIdx: barIdx, slot: 8, timeSec: grid.slotTime(barIdx: barIdx, slot: 8), note: UInt8(min(88, top2 + 12)), vel: 94, durSec: beatSec * 1.95))
                    }
                }

                // Noble French Horns Legato counter-harmony (soaring half-notes on Beats 1 & 3!)
                if startSlot == 0 && !suppressBeat1Horn {
                    let hRoot = min(69, max(48, bRoot1 + 12))
                    out.append(makeEvent("horns", barIdx: barIdx, slot: 0, timeSec: grid.slotTime(barIdx: barIdx, slot: 0), note: UInt8(hRoot), vel: isClimax ? 102 : 82, durSec: beatSec * 1.9))
                    out.append(makeEvent("horns", barIdx: barIdx, slot: 0, timeSec: grid.slotTime(barIdx: barIdx, slot: 0), note: UInt8(min(74, hRoot + 7)), vel: isClimax ? 94 : 74, durSec: beatSec * 1.9))
                }
                if startSlot <= 8 && endSlot > 8 {
                    let hMid = hasSplitBar ? min(69, max(48, bRoot2 + 12)) : min(72, max(50, (chordA.first ?? keysRoot)))
                    out.append(makeEvent("horns", barIdx: barIdx, slot: 8, timeSec: grid.slotTime(barIdx: barIdx, slot: 8), note: UInt8(hMid), vel: isClimax ? 98 : 78, durSec: beatSec * 1.9))
                }

                // Sparkling Flute Solo arpeggiated ostinato (follows split-bar chords seamlessly!)
                // Arpeggio step `k` (0..<4): chord tones 2-3-4-3 of a 4+ note voicing, else the voicing cycled.
                func arpNote(_ ch: [Int], _ k: Int) -> UInt8 {
                    var x = (ch.count >= 4 ? ch[k == 3 ? 2 : k + 1] : ch[k % ch.count]) + 12
                    while x > 86 { x -= 12 }
                    while x < 67 { x += 12 }
                    return UInt8(x)
                }
                let fluteStep = isClimax ? 2 : 4
                for s in stride(from: 0, to: 16, by: fluteStep) where s >= startSlot && s < endSlot {
                    let arpChord = (hasSplitBar && s >= 8) ? chordA2 : chordA
                    if arpChord.isEmpty { continue }
                    let fn = arpNote(arpChord, (s / fluteStep) % 4)
                    out.append(makeEvent("winds", barIdx: barIdx, slot: s, timeSec: grid.slotTime(barIdx: barIdx, slot: s), note: fn, vel: isClimax ? 84 : 68, durSec: beatSec * (isClimax ? 0.45 : 0.85)))
                }
            }
            return
        }

        let phraseBar = ((barIdx % 4) + 4) % 4
        let pattern = patterns[((min(3, tier) - 1) * 2 + (isMaj ? 1 : 0)) * 4 + phraseBar]

        // Deterministic per-hit human micro-timing pocket (subtle ±2..4ms organic feel, never robotic!)
        func humanMicroMs(slot: Int, track: String) -> Double {
            let h = Self.wrap(barIdx * 31 + slot * 17, 7) - 3 // -3..+3
            switch track {
            case "hat":   return Double(h) * 1.1 + (slot % 2 == 1 ? 2.0 : 0.0)
            case "ghost": return Double(h) * 1.2 + 5.5
            case "bass":  return slot == 0 ? 0.0 : Double(h) * 0.8 + 1.5
            default:      return Double(h) * 0.7
            }
        }

        let doFill = (tier >= 2) && ((phraseBar == 3) || (tier == 3 && Self.wrap(barIdx, 2) == 1))
        let fillVariant = ((barIdx / 2) % 3 + 3) % 3 // Rotate across 3 distinct human drummer fill vocabularies!

        for s in startSlot..<endSlot {
            let t = grid.slotTime(barIdx: barIdx, slot: s)
            if doFill && s >= 12 {
                let fill = (style == .blues ? Self.bluesFills : Self.straightFills)[fillVariant]
                if s - 12 < fill.count {
                    let (note, vel) = fill[s - 12]
                    out.append(makeEvent("drums", barIdx: barIdx, slot: s, timeSec: t, note: note, vel: vel, durSec: min(0.15, s16 * 0.9), nudgeMs: nudge + humanMicroMs(slot: s, track: "snare")))
                    if fillVariant == 0 && s == 14 {
                        out.append(makeEvent("drums", barIdx: barIdx, slot: s, timeSec: t, note: GMDrum.openHat, vel: 78, durSec: 0.22, nudgeMs: nudge))
                    }
                }
                continue
            }
            let baseVelocity = pattern.kicks[s]
            if baseVelocity > 0 {
                let kv = boostBeat1 && s == 0 ? min(124, baseVelocity + 10) : baseVelocity
                out.append(makeEvent("drums", barIdx: barIdx, slot: s, timeSec: t, note: GMDrum.kick, vel: kv, durSec: 0.16, nudgeMs: 0.0))
            }
            let (sn, sv) = pattern.snares[s]
            if sv > 0 {
                let isBackbeat = (s == 4 || s == 12)
                let extra = isBackbeat ? snareLaybackMs : humanMicroMs(slot: s, track: "ghost")
                out.append(makeEvent("drums", barIdx: barIdx, slot: s, timeSec: t, note: sn, vel: sv, durSec: 0.12, nudgeMs: nudge + extra))
            }
            let (hn, hv) = pattern.hats[s]
            if hv > 0 {
                out.append(makeEvent("drums", barIdx: barIdx, slot: s, timeSec: t, note: hn, vel: hv, durSec: hn == GMDrum.closedHat ? 0.08 : 0.22, nudgeMs: nudge + humanMicroMs(slot: s, track: "hat")))
            }
        }
        // Leave beat 4 clean during drum fills so bass/keys don't clutter the fill
        let maxAccompSlot = doFill ? min(endSlot, 12) : endSlot
        let hasSplitBar = (chordChart?.bar(at: barIdx).second != nil)
        let (br2, _, chordA2, _, isMaj2) = hasSplitBar ? chordContextForBar(barIdx, slot: 8) : (br, 0, chordA, chordB, isMaj)
        // After a Beat-3 chord change the bass line takes its third / fifth from the SECOND chord's quality.
        let pattern2 = isMaj2 == isMaj ? pattern : patterns[((min(3, tier) - 1) * 2 + (isMaj2 ? 1 : 0)) * 4 + phraseBar]
        for half in 0..<2 {
            let late = half == 1
            for (s, stockInterval, vel, dur) in (late ? pattern2 : pattern).bass where s >= startSlot && s < maxAccompSlot && (s >= 8) == late {
                let activeSym = chordChart?.chord(at: barIdx, slot: s)
                let interval = activeSym.map { Self.fitBassInterval(stockInterval, to: $0.quality) } ?? stockInterval
                // On slash chords (e.g. D/F#), play the slash bass on root/pedal notes (interval == 0)
                // while upper walking intervals remain rooted in the chord's true root (D, not F#).
                let anchorMidi: Int
                if let sym = activeSym, sym.bassPC != sym.rootPC, interval != 0 {
                    let chordRootBase = 36 + sym.rootPC
                    anchorMidi = chordRootBase >= 45 ? chordRootBase - 12 : chordRootBase
                } else {
                    anchorMidi = (hasSplitBar && late ? br2 : br)
                }
                let adjNote = anchorMidi + interval
                out.append(makeEvent("bass", barIdx: barIdx, slot: s, timeSec: grid.slotTime(barIdx: barIdx, slot: s), note: UInt8(min(72, max(28, adjNote))), vel: vel, durSec: dur, nudgeMs: humanMicroMs(slot: s, track: "bass")))
            }
        }
        for (s, alternate, vel, dur) in pattern.keys where s >= startSlot && s < maxAccompSlot {
            let activeChord = (hasSplitBar && s >= 8) ? chordA2 : (alternate ? chordB : chordA)
            for n in activeChord {
                out.append(makeEvent("keys", barIdx: barIdx, slot: s, timeSec: grid.slotTime(barIdx: barIdx, slot: s), note: UInt8(min(84, max(48, n))), vel: vel, durSec: dur, nudgeMs: nudge * 0.5 + 2.0))
            }
        }

        // Funk & Blues Horn Section Stabs (active from Tier 2 turnarounds + full Tier 3 punches!)
        if style != .neosoul && tier >= 2 {
            func hornStab(slot s: Int, chord: [Int], velocity vel: Int, duration dur: Double) {
                guard s >= startSlot, s < maxAccompSlot, !(suppressBeat1Horn && s == 0) else { return }
                let activeChord = (hasSplitBar && s >= 8) ? chordA2 : chord
                for n in activeChord.prefix(3) {
                    out.append(makeEvent("horns", barIdx: barIdx, slot: s, timeSec: grid.slotTime(barIdx: barIdx, slot: s), note: UInt8(min(79, max(52, n))), vel: vel, durSec: dur, nudgeMs: nudge * 0.5))
                }
            }
            let downbeatBar = phraseBar == 0 || phraseBar == 2
            if tier >= 3 && downbeatBar {
                hornStab(slot: 0, chord: chordA, velocity: 92, duration: min(0.20, s16 * 1.4))
                hornStab(slot: 6, chord: chordB, velocity: 86, duration: min(0.18, s16 * 1.2))
            } else if !downbeatBar {
                hornStab(slot: 10, chord: tier >= 3 ? chordA : chordB, velocity: tier >= 3 ? 90 : 82, duration: min(0.20, s16 * 1.4))
            }
        }
        return
    }

    /// The stock bass lines are written for the built-in vamps (dominant / Dorian colours). Over a chart chord
    /// the third, fifth and seventh follow the chord actually written: no C# under Am, no Bb under Cmaj7.
    static func fitBassInterval(_ interval: Int, to quality: ChordQuality) -> Int {
        let octave = interval >= 12 ? 12 : 0
        switch interval - octave {
        case 3, 4:
            switch quality {
            case .sus2: return octave + 2
            case .sus4: return octave + 5
            case .power: return octave + 7
            default: return octave + (quality.isMajor3rd ? 4 : 3)
            }
        case 7:
            switch quality {
            case .dim, .halfDim: return octave + 6
            case .aug: return octave + 8
            default: return interval
            }
        case 10, 11:
            switch quality {
            case .major7, .minorMajor7: return octave + 11
            case .major6: return octave + 9
            case .dim: return octave + 9
            default: return octave + 10
            }
        default:
            return interval
        }
    }

    // Relative pitches and the A/B voicing selection stay valid across chord changes.
    private func makePattern(tier: Int, major: Bool, phraseBar: Int) -> GroovePattern {
        let third = major ? 4 : 3, fifth = major ? 7 : 5
        let s16 = slot16Sec
        var kicks: [Int: Int] = [:]
        var snares: [Int: (UInt8, Int)] = [:]
        var hats: [Int: (UInt8, Int)] = [:]
        var bassPat: [(Int, Int, Int, Double)] = []
        var keysPat: [(Int, Bool, Int, Double)] = []

        if style == .blues {
            if tier == 1 {
                kicks = [0: 92, 8: 88]
                snares = [4: (GMDrum.rim, 84), 12: (GMDrum.rim, 88)]
                for s in [0, 2, 4, 6, 8, 10, 12, 14] { hats[s] = (GMDrum.closedHat, s % 4 == 0 ? 72 : 48) }
                bassPat = [(0, 0, 94, beatSec * 0.85), (4, 4, 88, beatSec * 0.85), (8, 7, 90, beatSec * 0.85), (12, 9, 86, beatSec * 0.85)]
                keysPat = [(0, false, 60, beatSec * 1.4), (10, true, 52, beatSec * 0.5)]
            } else if tier == 2 {
                kicks = [0: 104, 6: 76, 8: 98, 14: 80]
                snares = [4: (GMDrum.snare, 100), 10: (GMDrum.snare, 38), 12: (GMDrum.snare, 104)]
                for s in [0, 2, 4, 6, 8, 10, 12, 14] {
                    hats[s] = (s == 14 ? GMDrum.openHat : GMDrum.closedHat, s % 4 == 0 ? 78 : 54)
                }
                bassPat = [
                    (0, 0, 102, beatSec * 0.55), (2, 4, 86, beatSec * 0.28),
                    (4, 7, 96, beatSec * 0.55), (6, 9, 88, beatSec * 0.28),
                    (8, 10, 98, beatSec * 0.55), (10, 9, 86, beatSec * 0.28),
                    (12, 7, 96, beatSec * 0.55), (14, 4, 88, beatSec * 0.28),
                ]
                keysPat = [(0, false, 66, beatSec * 0.9), (6, true, 58, beatSec * 0.45), (10, false, 62, beatSec * 0.55)]
            } else {
                kicks = [0: 112, 6: 84, 8: 106, 14: 88]
                snares = [4: (GMDrum.snare, 110), 10: (GMDrum.snare, 44), 12: (GMDrum.snare, 114), 14: (GMDrum.snare, 52)]
                for s in [0, 2, 4, 6, 8, 10, 12, 14] { hats[s] = (GMDrum.ride, s % 4 == 0 ? 88 : 64) }
                bassPat = [
                    (0, 0, 108, beatSec * 0.55), (2, 4, 92, beatSec * 0.28),
                    (4, 7, 100, beatSec * 0.55), (6, 9, 94, beatSec * 0.28),
                    (8, 10, 104, beatSec * 0.55), (10, 9, 92, beatSec * 0.28),
                    (12, 7, 102, beatSec * 0.55), (14, 5, 96, beatSec * 0.28),
                ]
                keysPat = [(0, false, 72, beatSec * 1.1), (6, true, 66, beatSec * 0.45), (10, false, 70, beatSec * 0.75)]
            }
        } else if style == .neosoul {
            if tier == 1 {
                kicks = [0: 88, 9: 78]
                snares = [4: (GMDrum.rim, 84), 12: (GMDrum.rim, 86)]
                for s in stride(from: 0, to: 16, by: 2) { hats[s] = (GMDrum.closedHat, s % 4 == 0 ? 58 : 38) }
                bassPat = [(0, 0, 88, s16 * 3.5), (9, 7, 80, s16 * 2.5)]
                keysPat = [(0, false, 62, s16 * 5.8)]
            } else if tier == 2 {
                kicks = [0: 100, 7: 82, 9: 92]
                snares = [4: (GMDrum.snare, 96), 11: (GMDrum.snare, 38), 12: (GMDrum.snare, 100)]
                for s in stride(from: 0, to: 16, by: 2) { hats[s] = (s == 14 ? GMDrum.openHat : GMDrum.closedHat, s % 4 == 0 ? 68 : 44) }
                bassPat = [(0, 0, 96, s16 * 3.2), (6, third, 88, s16 * 1.8), (9, fifth, 92, s16 * 2.5), (14, 10, 84, s16 * 1.4)]
                keysPat = [(0, false, 70, s16 * 4.8), (8, true, 64, s16 * 4.2)]
            } else {
                kicks = [0: 106, 3: 80, 7: 86, 9: 100]
                snares = [4: (GMDrum.snare, 104), 11: (GMDrum.snare, 46), 12: (GMDrum.snare, 108), 15: (GMDrum.snare, 50)]
                for s in 0..<16 { hats[s] = (s % 4 == 0 ? GMDrum.ride : GMDrum.closedHat, s % 4 == 0 ? 76 : 44) }
                bassPat = [(0, 0, 102, s16 * 2.5), (3, 12, 84, s16 * 1.5), (6, third, 94, s16 * 1.8), (9, fifth, 96, s16 * 2.4), (12, 7, 94, s16 * 1.8), (14, 10, 88, s16 * 1.4)]
                keysPat = [(0, false, 74, s16 * 4.2), (6, true, 68, s16 * 3.2), (11, false, 70, s16 * 3.5)]
            }
        } else if tier == 1 {
            kicks = [0: 94, 10: 82]
            snares = [4: (GMDrum.rim, 86), 12: (GMDrum.rim, 88)]
            for s in stride(from: 0, to: 16, by: 2) { hats[s] = (GMDrum.closedHat, s % 4 == 0 ? 64 : 42) }
            bassPat = [(0, 12, 84, s16 * 2.4), (0, 0, 90, s16 * 2.4), (10, 10, 82, s16 * 1.6), (12, 12, 86, s16 * 2.2)]
            keysPat = [(0, false, 58, s16 * 3.0)]
        } else if tier == 2 {
            kicks = [0: 106, 7: 84, 10: 100]
            snares = [4: (GMDrum.snare, 104), 9: (GMDrum.snare, 38), 12: (GMDrum.snare, 108), 15: (GMDrum.snare, 42)]
            for s in 0..<16 {
                hats[s] = (s == 14 ? GMDrum.openHat : GMDrum.closedHat, s % 4 == 0 ? 78 : ((s % 2 == 0) ? 54 : 34))
            }
            bassPat = [
                (0, 0, 104, s16 * 1.8), (0, 12, 72, s16 * 1.4), (3, 12, 80, s16 * 0.9),
                (6, third, 90, s16 * 1.4), (8, fifth, 94, s16 * 1.6),
                (10, 12, 94, s16 * 1.4), (12, 7, 96, s16 * 1.6), (14, 10, 88, s16 * 1.2),
            ]
            keysPat = [(0, false, 66, s16 * 1.8), (6, true, 60, s16 * 1.5), (10, false, 64, s16 * 1.8)]
        } else {
            kicks = [0: 112, 3: 86, 7: 90, 10: 108, 14: 88]
            snares = [4: (GMDrum.snare, 112), 9: (GMDrum.snare, 44), 12: (GMDrum.snare, 116), 15: (GMDrum.snare, 52)]
            for s in 0..<16 { hats[s] = (s % 2 == 0 ? GMDrum.ride : GMDrum.closedHat, s % 4 == 0 ? 86 : 56) }
            bassPat = [
                (0, 0, 108, s16 * 1.6), (2, 12, 90, s16 * 0.8), (3, 12, 86, s16 * 0.9),
                (6, third, 98, s16 * 1.5), (8, fifth, 102, s16 * 1.5), (10, 7, 102, s16 * 1.4),
                (12, 10, 104, s16 * 1.4), (14, 9, 94, s16 * 0.85), (15, 7, 90, s16 * 0.85),
            ]
            keysPat = [(0, false, 72, s16 * 2.8), (6, true, 66, s16 * 1.6), (11, false, 70, s16 * 2.2)]
        }

        // 4-Bar Human Phrase Evolution (stops the band from sounding like a 1-bar loop!)
        if tier >= 2 {
            switch phraseBar {
            case 1:
                // Bar B: add subtle syncopated kick pickup + ghost snare anticipation
                if style == .funk {
                    kicks[14] = kicks[14] ?? 78
                    snares[15] = snares[15] ?? (GMDrum.snare, 44)
                } else if style == .neosoul {
                    kicks[14] = kicks[14] ?? 76
                    snares[15] = snares[15] ?? (GMDrum.snare, 36)
                }
            case 2:
                // Bar C: lift hi-hat on Beat 2.5 ("and" of 2) for forward motion
                if style != .blues {
                    hats[6] = (GMDrum.openHat, 72)
                } else {
                    kicks[10] = kicks[10] ?? 82
                }
            default:
                break
            }
        }

        return GroovePattern(
            kicks: (0..<16).map { kicks[$0] ?? 0 },
            snares: (0..<16).map { snares[$0].map { (note: $0.0, vel: $0.1) } ?? (note: 0, vel: 0) },
            hats: (0..<16).map { hats[$0].map { (note: $0.0, vel: $0.1) } ?? (note: 0, vel: 0) },
            bass: bassPat, keys: keysPat)
    }

    // Accent grids the drummer quotes when the player has not left a riff to remember.
    private static func accentGrid(_ slots: [Int], strength: Double) -> [Double] {
        var grid = [Double](repeating: 0.0, count: 16)
        for s in slots { grid[s] = strength }
        return grid
    }
    private static let spaceFallbackRiff = accentGrid([4, 7, 10, 12, 14], strength: 0.7)
    private static let lickFallbackRiff = accentGrid([4, 7, 10, 14], strength: 0.5)
    private static let nodFallbackRiff = accentGrid([4, 6, 8, 10, 12, 14], strength: 0.75)
    private static let tomCycle: [UInt8] = [GMDrum.hiTom, GMDrum.midTom, GMDrum.snare, GMDrum.lowTom]
    private static let defaultQuoteSlots = [4, 7, 10, 12, 14]
    private static let nodHitSlots = [4, 7, 10, 12]

    /// Appends the drummer's tom quote of `riffAccents` (plus anchor kick/bass) for Beats 2-4.
    /// The returned slot list is the decision record; it is the only array this builds.
    private func appendDrummerRiffQuote(barIdx: Int, riffAccents: [Double], into out: inout [ScheduledMIDIEvent]) -> [Int] {
        let nudge = phaseNudgeMs
        // Anchors on Beat 2 belong to the bar's first chord; Beats 3.5 and 4 to its second (a split bar's Beat-3 chord).
        let (br, _, _, _, _) = chordContextForBar(barIdx, slot: 4)
        let (brLate, _, _, _, isMaj) = chordContextForBar(barIdx, slot: 10)
        let quality = chordChart?.chord(at: barIdx, slot: 10).quality
        let third = quality.map { Self.fitBassInterval(4, to: $0) } ?? (isMaj ? 4 : 3)
        let fifth = quality.map { Self.fitBassInterval(7, to: $0) } ?? (isMaj ? 7 : 5)

        // Cap anchor bass durations relative to next slot time so zero overlap even at 180 BPM!
        let t4 = grid.slotTime(barIdx: barIdx, slot: 4)
        let t8 = grid.slotTime(barIdx: barIdx, slot: 8)
        let t10 = grid.slotTime(barIdx: barIdx, slot: 10)
        let t12 = grid.slotTime(barIdx: barIdx, slot: 12)
        out.append(makeEvent("drums", barIdx: barIdx, slot: 8, timeSec: t8, note: GMDrum.kick, vel: 94, durSec: 0.16))
        out.append(makeEvent("bass", barIdx: barIdx, slot: 4, timeSec: t4, note: UInt8(br + 12), vel: 90, durSec: min(0.28, (t10 - t4) - 0.02)))
        out.append(makeEvent("bass", barIdx: barIdx, slot: 10, timeSec: t10, note: UInt8(brLate + third), vel: 88, durSec: max(0.06, min(0.20, (t12 - t10) - 0.015))))
        out.append(makeEvent("bass", barIdx: barIdx, slot: 12, timeSec: t12, note: UInt8(brLate + fifth), vel: 92, durSec: min(0.28, beatSec * 0.8)))

        var targetSlots: [Int] = []
        targetSlots.reserveCapacity(12)
        for s in 4..<16 where riffAccents[s] >= 0.28 { targetSlots.append(s) }
        if targetSlots.count < 2 {
            // Too little after Beat 2: quote the front of the riff, shifted a beat later.
            targetSlots.removeAll(keepingCapacity: true)
            for s in 0..<12 where riffAccents[s] >= 0.28 { targetSlots.append(s + 4) }
        }
        if targetSlots.isEmpty { targetSlots.append(contentsOf: Self.defaultQuoteSlots) }

        for (idx, s) in targetSlots.enumerated() {
            let str = riffAccents[s] >= 0.25 ? riffAccents[s] : riffAccents[max(0, s - 4)]
            let vel = Int(min(118, max(84, 84 + str * 34)))
            let drumNote = Self.tomCycle[idx % Self.tomCycle.count]
            out.append(makeEvent("drums", barIdx: barIdx, slot: s, timeSec: grid.slotTime(barIdx: barIdx, slot: s), note: drumNote, vel: vel, durSec: 0.14, nudgeMs: nudge))
        }
        for s in stride(from: 4, through: 12, by: 4) {
            out.append(makeEvent("drums", barIdx: barIdx, slot: s, timeSec: grid.slotTime(barIdx: barIdx, slot: s), note: GMDrum.pedalHat, vel: 62, durSec: 0.08, nudgeMs: nudge))
        }
        return targetSlots
    }

    /// Appends the drummer quote plus the melodic answer to the player's last lead lick.
    /// Returns the two decision-record lists (quoted slots, quoted notes).
    private func appendLickAndRiffAnswer(barIdx: Int, into out: inout [ScheduledMIDIEvent]) -> ([Int], [Int]) {
        // Answer notes on Beat 2 are quantized to the bar's first chord, Beats 3-4 to its second.
        let (_, deg, chordA, _, _) = chordContextForBar(barIdx, slot: 8)
        let (_, degEarly, chordAEarly, _, _) = chordContextForBar(barIdx, slot: 4)
        let chartMasks = chartScaleMasks.isEmpty ? nil : chartScaleMasks[Self.wrap(barIdx, chartScaleMasks.count)]
        let lateScaleMask = chartMasks?.second ?? scalePitchClassMask(rootMidi: rootMidi, style: style, chordDegreeSemitones: deg)
        let earlyScaleMask = chartMasks?.first ?? scalePitchClassMask(rootMidi: rootMidi, style: style, chordDegreeSemitones: degEarly)
        let lateChordMask = pitchClassMask(chordA)
        let earlyChordMask = pitchClassMask(chordAEarly)
        let quotedSlots = appendDrummerRiffQuote(barIdx: barIdx, riffAccents: rememberedRiff ?? Self.lickFallbackRiff, into: &out)
        var quotedNotes: [Int] = []
        quotedNotes.reserveCapacity(8)
        var seenSlots: UInt16 = 0

        for (i, ln) in lastLeadLick.prefix(8).enumerated() {
            let respSlot = ln.slot16 >= 4 ? ln.slot16 : ln.slot16 + 4
            if respSlot < 0 || respSlot >= 16 || seenSlots & (1 << UInt16(respSlot)) != 0 { continue }
            seenSlots |= 1 << UInt16(respSlot)
            var note = ln.midi + 3
            while note < 60 { note += 12 }
            while note > 81 { note -= 12 }
            // Prefer active bar chord tones on strong accented beats (Beat 2/3/4 or first/last answer note)!
            let preferChord = (respSlot % 4 == 0) || (i == 0)
            let scaleMask = respSlot < 8 ? earlyScaleMask : lateScaleMask
            let chordMask = respSlot < 8 ? earlyChordMask : lateChordMask
            note = quantizeToChordAwareScale(note, scaleMask: scaleMask, chordMask: chordMask, preferChordTone: preferChord)
            let vel = Int(min(108, max(76, 76 + ln.strength * 28)))
            let t = grid.slotTime(barIdx: barIdx, slot: respSlot)
            if style == .orchestra {
                // In Full Orchestra mode, Solo Flute quotes back the guitarist's melody + French Horn harmonizes!
                let fluteNote = UInt8(min(86, max(67, note + 12 > 86 ? note : note + 12)))
                out.append(makeEvent("winds", barIdx: barIdx, slot: respSlot, timeSec: t, note: fluteNote, vel: vel, durSec: min(0.32, beatSec * 0.7)))
                let hornNote = UInt8(min(72, max(50, note - 12)))
                out.append(makeEvent("horns", barIdx: barIdx, slot: respSlot, timeSec: t, note: hornNote, vel: Int(Double(vel) * 0.78), durSec: min(0.35, beatSec * 0.8)))
            } else {
                out.append(makeEvent("keys", barIdx: barIdx, slot: respSlot, timeSec: t, note: UInt8(note), vel: vel, durSec: min(0.22, slot16Sec * 1.5)))
                let harm = quantizeToChordAwareScale(note - 9, scaleMask: scaleMask, chordMask: chordMask, preferChordTone: false)
                out.append(makeEvent("keys", barIdx: barIdx, slot: respSlot, timeSec: t, note: UInt8(harm), vel: Int(Double(vel) * 0.70), durSec: min(0.22, slot16Sec * 1.5)))
            }
            quotedNotes.append(note)
        }
        return (quotedSlots, quotedNotes)
    }

    /// Appends an unmistakable, joyful featured band answer for the "Nod / Answer" (`Space`) cue —
    /// quotes the player's lead lick if available, OR unleashes a soaring Flute+Horn / Brass+Rhodes melodic flourish!
    private func appendNodAnswerSlice(barIdx: Int, into out: inout [ScheduledMIDIEvent]) -> (mode: BandMode, slots: [Int], notes: [Int], reason: String) {
        if lickBarsAgo <= 2 && lastLeadLick.count >= 2 {
            let (slots, notes) = appendLickAndRiffAnswer(barIdx: barIdx, into: &out)
            lickBarsAgo = 99
            riffBarsAgo = 99
            let r = style == .orchestra
                ? "Nod -> Solo Flute + French Horn answered your \(notes.count)-note melody!"
                : "Nod -> Band quoted your \(notes.count)-note lick + drum fill!"
            return (.lickAnswer, slots, notes, r)
        }
        // Featured instrumental flourish over the bar's harmony (works even when strumming chords!). A split
        // bar changes chord on Beat 3, so every hit takes the chord sounding at ITS slot: Beat 2 stays on the
        // bar's first chord instead of anticipating the second by two beats.
        let early = chordContextForBar(barIdx, slot: 4)
        let late = chordContextForBar(barIdx, slot: 8)
        let hasSplitBar = (chordChart?.bar(at: barIdx).second != nil)
        let slots = appendDrummerRiffQuote(barIdx: barIdx, riffAccents: rememberedRiff ?? Self.nodFallbackRiff, into: &out)
        var featuredNotes: [Int] = []
        featuredNotes.reserveCapacity(6)

        if style == .orchestra {
            // Soaring Solo Flute ascending flourish + noble French Horn swell + lush String pad!
            // The flourish climbs each chord's two voicings merged in pitch order (sorted on the stack):
            // the first chord's pool fills `0..<earlyCount`, the second chord's the rest.
            let earlyCount = early.chordA.count + early.chordB.count
            let lateCount = late.chordA.count + late.chordB.count
            withUnsafeTemporaryAllocation(of: Int.self, capacity: max(1, earlyCount + lateCount)) { pool in
                var filled = 0
                func insertSorted(_ chord: [Int], from base: Int) {
                    for n in chord {
                        var at = filled
                        pool.initializeElement(at: at, to: n)
                        while at > base && pool[at - 1] > n {
                            pool.swapAt(at, at - 1)
                            at -= 1
                        }
                        filled += 1
                    }
                }
                insertSorted(early.chordA, from: 0)
                insertSorted(early.chordB, from: 0)
                insertSorted(late.chordA, from: earlyCount)
                insertSorted(late.chordB, from: earlyCount)
                for idx in 0..<6 {
                    let s = 4 + 2 * idx
                    let (base, count) = s < 8 ? (0, earlyCount) : (earlyCount, lateCount)
                    guard count > 0 else { continue }
                    var fn = pool[base + idx % count] + 12
                    while fn > 86 { fn -= 12 }
                    while fn < 69 { fn += 12 }
                    let t = grid.slotTime(barIdx: barIdx, slot: s)
                    out.append(makeEvent("winds", barIdx: barIdx, slot: s, timeSec: t, note: UInt8(fn), vel: 98 + (idx == 4 ? 12 : 0), durSec: beatSec * 0.65))
                    featuredNotes.append(fn)
                }
            }
            let hRoot = min(69, max(48, (early.bassRoot > 48 ? early.bassRoot - 12 : early.bassRoot) + 12))
            let hRootLate = min(69, max(48, (late.bassRoot > 48 ? late.bassRoot - 12 : late.bassRoot) + 12))
            let t4 = grid.slotTime(barIdx: barIdx, slot: 4)
            let t10 = grid.slotTime(barIdx: barIdx, slot: 10)
            // In a split bar the Beat-2 horns and strings release at the Beat-3 chord change.
            let earlyHold = hasSplitBar ? beatSec * 0.95 : beatSec * 1.4
            out.append(makeEvent("horns", barIdx: barIdx, slot: 4, timeSec: t4, note: UInt8(hRoot), vel: 104, durSec: earlyHold))
            out.append(makeEvent("horns", barIdx: barIdx, slot: 4, timeSec: t4, note: UInt8(min(74, hRoot + 7)), vel: 96, durSec: earlyHold))
            out.append(makeEvent("horns", barIdx: barIdx, slot: 10, timeSec: t10, note: UInt8(min(74, hRootLate + 12)), vel: 108, durSec: beatSec * 1.4))
            for n in early.chordA.prefix(3) {
                out.append(makeEvent("keys", barIdx: barIdx, slot: 4, timeSec: t4, note: UInt8(min(84, max(48, n))), vel: 90, durSec: hasSplitBar ? beatSec * 0.95 : beatSec * 2.9))
            }
            if hasSplitBar {
                for n in late.chordA.prefix(3) {
                    out.append(makeEvent("keys", barIdx: barIdx, slot: 8, timeSec: grid.slotTime(barIdx: barIdx, slot: 8), note: UInt8(min(84, max(48, n))), vel: 90, durSec: beatSec * 1.9))
                }
            }
            return (.lickAnswer, slots, featuredNotes, "Nod -> Solo Flute flourish + French Horn swell + tom fill!")
        } else {
            // Punchy Horn Section + Rhodes call-and-response answer + tom cascade!
            for (idx, s) in Self.nodHitSlots.enumerated() {
                let ctx = s < 8 ? early : late
                let chord = (idx % 2 == 0) ? ctx.chordA : ctx.chordB
                let t = grid.slotTime(barIdx: barIdx, slot: s)
                for n in chord.prefix(3) {
                    out.append(makeEvent("keys", barIdx: barIdx, slot: s, timeSec: t, note: UInt8(min(81, max(52, n))), vel: 92, durSec: beatSec * 0.45))
                    if style != .neosoul {
                        out.append(makeEvent("horns", barIdx: barIdx, slot: s, timeSec: t, note: UInt8(min(79, max(52, n))), vel: 104, durSec: beatSec * 0.38))
                    }
                }
                if let top = chord.last { featuredNotes.append(top) }
            }
            let r = style == .neosoul
                ? "Nod -> Rhodes chord answer + drummer fill!"
                : "Nod -> Horn section + Rhodes punch + drummer fill!"
            return (.riffQuote, slots, featuredNotes, r)
        }
    }
}
