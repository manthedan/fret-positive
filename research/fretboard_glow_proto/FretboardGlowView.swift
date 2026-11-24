import SwiftUI

// MARK: - FretboardGlowView — the guitar-native sibling of RousseauStageView
//
// Drop-in alongside RousseauStageView.swift:
//
//     FretboardGlowView(vm: vm, vis: vm.rousseauVis)
//
// It consumes the SAME `RousseauVisualizerState` (ribbons, lastHorizonPulseHost, detectedReadout …)
// that `PolyphonicGuitarTracker` events already feed, so nothing changes in JITMPECore,
// PolyphonicGuitarTracker, RousseauVisualizerState or JamStudioViewModel.
//
// Everything visual is a pure function of (ribbons, host time): vibrating strings, gems, sparks and
// ribbons are evaluated analytically each 120 Hz frame, so there is no per-frame state to integrate.
// The only state kept here is the fingering mapper's voiceID -> (string, fret) memory.

// MARK: - Ergonomic polyphonic fingering mapper

struct FretPosition: Equatable {
    /// 0 = low E2 … 5 = high E4
    let string: Int
    /// 0 = open string
    let fret: Int
}

@MainActor
final class GuitarFingeringMapper: ObservableObject {
    nonisolated static let openStringMidi: [Int] = [40, 45, 50, 55, 59, 64]
    nonisolated static let stringCount = 6
    nonisolated static let maxFret = 17
    nonisolated static let handSpan = 4   // frets covered by one hand position (index … pinky)

    struct Voice {
        let voiceID: UInt64
        let midi: Int
        var string: Int
        var fret: Int
        let onset: Double
        var release: Double?
        /// false once a newer note took over this string (one string can only sound one pitch).
        var ownsString: Bool
        var cluster: Int
        /// true when the pitch lies above fret 17 on the high E and is shown an octave lower.
        let octaveFolded: Bool
    }

    struct Hand {
        /// Index-finger fret: the hand covers lo ... lo + 3.
        var lo: Int = 1
        var previousLo: Int = 1
        var movedAt: Double = -100
        var lastFrettedAt: Double = -100
    }

    // Tunables (cost units are roughly "frets of hand travel").
    var strumRevoiceWindowSec: Double = 0.09   // notes this close together are voiced as ONE chord shape
    var strumClusterMaxSec: Double = 0.16
    var handMemorySec: Double = 6.0

    private(set) var voices: [UInt64: Voice] = [:]
    private(set) var hand = Hand()

    private var clusterID = 0
    private var clusterStart: Double = -100
    private var clusterBaseHand = Hand()
    private var pitchMemory: [Int: (pos: FretPosition, at: Double)] = [:]

    func reset() {
        voices.removeAll()
        pitchMemory.removeAll()
        hand = Hand()
        clusterBaseHand = Hand()
        clusterStart = -100
    }

    func position(for voiceID: UInt64) -> FretPosition? {
        guard let v = voices[voiceID] else { return nil }
        return FretPosition(string: v.string, fret: v.fret)
    }

    /// Every (string, fret) that can produce `midi` within frets 0...maxFret.
    static func candidates(forMidi midi: Int) -> [FretPosition] {
        var out: [FretPosition] = []
        for s in 0..<stringCount {
            let f = midi - openStringMidi[s]
            if f >= 0 && f <= maxFret { out.append(FretPosition(string: s, fret: f)) }
        }
        return out
    }

    /// Call once per rendered frame (cheap: only does work when a voice appears, releases or is pruned).
    func sync(ribbons: [RisingGuitarRibbon], now: Double) {
        if ribbons.isEmpty {
            if !voices.isEmpty { voices.removeAll() }
            return
        }
        var live = Set<UInt64>()
        live.reserveCapacity(ribbons.count)
        var fresh: [RisingGuitarRibbon] = []
        for r in ribbons {
            live.insert(r.voiceID)
            if var v = voices[r.voiceID], v.onset == r.onsetHostSec, v.midi == r.midi || v.octaveFolded {
                if v.release != r.releaseHostSec {
                    v.release = r.releaseHostSec
                    voices[r.voiceID] = v
                }
            } else {
                fresh.append(r)
            }
        }
        if voices.count + fresh.count > live.count {
            for id in voices.keys where !live.contains(id) { voices.removeValue(forKey: id) }
        }
        if fresh.isEmpty { return }
        // Replay in acoustic order so a batch of backdated notes maps exactly as it would have live.
        fresh.sort { $0.onsetHostSec < $1.onsetHostSec }
        for r in fresh { place(r) }
        if pitchMemory.count > 48 {
            pitchMemory = pitchMemory.filter { now - $0.value.at < 12 }
        }
    }

    // MARK: Placement

    private func confidence(at t: Double, hand h: Hand) -> Double {
        max(0.25, exp(-max(0, t - h.lastFrettedAt) / handMemorySec))
    }

    private func isRinging(_ v: Voice, at t: Double) -> Bool {
        guard v.ownsString, v.onset <= t else { return false }
        if let rel = v.release { return rel > t + 0.004 }
        return true
    }

    private func place(_ r: RisingGuitarRibbon) {
        let t = r.onsetHostSec
        var midi = r.midi
        var folded = false
        let top = Self.openStringMidi[Self.stringCount - 1] + Self.maxFret
        while midi > top { midi -= 12; folded = true }
        while midi < Self.openStringMidi[0] { midi += 12; folded = true }

        let ringing = voices.values.filter { isRinging($0, at: t) }
        var provisional = ringing.filter {
            $0.cluster == clusterID && (t - $0.onset) <= strumRevoiceWindowSec && (t - clusterStart) <= strumClusterMaxSec
        }
        if provisional.count > 5 { provisional.removeAll() }
        if provisional.isEmpty {
            clusterID += 1
            clusterStart = t
            clusterBaseHand = hand
        }
        let provisionalIDs = Set(provisional.map { $0.voiceID })
        let locked = ringing.filter { !provisionalIDs.contains($0.voiceID) }

        // The chord being voiced right now: provisional strum-mates + the new note, low pitch first.
        var notes: [(id: UInt64, midi: Int, current: FretPosition?)] = provisional.map {
            (id: $0.voiceID, midi: $0.midi, current: FretPosition(string: $0.string, fret: $0.fret))
        }
        notes.append((id: r.voiceID, midi: midi, current: nil))
        notes.sort { $0.midi < $1.midi }

        let base = clusterBaseHand
        let conf = confidence(at: t, hand: base)
        let solution = solve(notes: notes, locked: locked, hand: base, conf: conf, at: t)

        var stolen = Set<Int>()
        for (i, n) in notes.enumerated() {
            let p = solution[i]
            if var v = voices[n.id] {
                v.string = p.string
                v.fret = p.fret
                voices[n.id] = v
            } else {
                voices[n.id] = Voice(
                    voiceID: n.id, midi: n.midi, string: p.string, fret: p.fret, onset: t,
                    release: r.releaseHostSec, ownsString: true, cluster: clusterID, octaveFolded: folded
                )
            }
            pitchMemory[n.midi] = (pos: p, at: t)
            stolen.insert(p.string)
        }
        // A string can only sound one pitch: older voices on a re-used string hand it over.
        for l in locked where stolen.contains(l.string) {
            voices[l.voiceID]?.ownsString = false
        }

        updateHand(from: base, cluster: solution, held: locked.filter { !stolen.contains($0.string) }, at: t)
    }

    private func updateHand(from base: Hand, cluster: [FretPosition], held: [Voice], at t: Double) {
        let clusterFrets = cluster.map { $0.fret }.filter { $0 > 0 }
        guard !clusterFrets.isEmpty else { return }
        let allFrets = clusterFrets + held.map { $0.fret }.filter { $0 > 0 }
        let lo = allFrets.min() ?? 1
        let hi = allFrets.max() ?? 1
        var newLo = base.lo
        let fits = lo >= newLo && hi <= newLo + Self.handSpan - 1
        if !fits {
            if clusterFrets.count >= 3 || hi - lo >= Self.handSpan - 1 {
                newLo = lo                       // a chord shape: the index finger sits on its lowest fret
            } else {
                if lo < newLo { newLo = lo }     // otherwise slide the hand only as far as needed
                if hi > newLo + Self.handSpan - 1 { newLo = min(lo, hi - (Self.handSpan - 1)) }
            }
        }
        newLo = max(1, min(Self.maxFret - (Self.handSpan - 1), newLo))
        var h = hand
        if newLo != h.lo {
            h.previousLo = h.lo
            h.lo = newLo
            h.movedAt = t
        }
        h.lastFrettedAt = t
        hand = h
    }

    // MARK: Cost model

    private func singleCost(_ p: FretPosition, midi: Int, hand h: Hand, conf: Double, at t: Double) -> Double {
        var c = 0.10 * Double(p.fret)                       // low-position acoustic bias
        if p.fret == 0 {
            // Open strings are free — unless the hand is confidently up the neck (bass drones stay cheap).
            let up = max(0.0, min(1.0, Double(h.lo - 2) / 3.0))
            c += -0.55 + conf * up * (p.string <= 2 ? 0.8 : 1.7)
        }
        // A re-plucked pitch stays where it was (memory from earlier plucks only, never from this strum).
        if let mem = pitchMemory[midi], mem.pos == p, mem.at < clusterStart {
            c -= 0.8 * exp(-max(0, t - mem.at) / 6.0)
        }
        return c
    }

    /// Exhaustive branch-and-bound over the (tiny) chord: ≤ 6 notes × ≤ 5 positions each.
    private func solve(
        notes: [(id: UInt64, midi: Int, current: FretPosition?)],
        locked: [Voice], hand h: Hand, conf: Double, at t: Double
    ) -> [FretPosition] {
        let n = notes.count
        var options: [[(pos: FretPosition, cost: Double)]] = []
        for note in notes {
            var opts = Self.candidates(forMidi: note.midi).map { p -> (pos: FretPosition, cost: Double) in
                var c = singleCost(p, midi: note.midi, hand: h, conf: conf, at: t)
                if let cur = note.current, cur != p { c += 0.25 }   // don't re-voice a provisional note for nothing
                return (pos: p, cost: c)
            }
            opts.sort { $0.cost < $1.cost }
            options.append(opts)
        }
        var lockedByString: [Int: Voice] = [:]
        for l in locked { lockedByString[l.string] = l }

        var best: [FretPosition] = options.map { $0.first?.pos ?? FretPosition(string: 5, fret: 0) }
        var bestCost = Double.infinity
        var chosen: [FretPosition] = []
        chosen.reserveCapacity(n)

        func shapeCost(_ picks: [FretPosition]) -> Double {
            var c = 0.0
            var used = Set<Int>()
            for p in picks { used.insert(p.string) }
            var frets: [Int] = picks.map { $0.fret }.filter { $0 > 0 }
            var pairs: [(midi: Int, string: Int)] = []
            for (i, p) in picks.enumerated() { pairs.append((midi: notes[i].midi, string: p.string)) }
            for l in locked where !used.contains(l.string) {
                if l.fret > 0 { frets.append(l.fret) }       // still held down by a finger
                pairs.append((midi: l.midi, string: l.string))
            }
            if let lo = frets.min(), let hi = frets.max() {
                let span = hi - lo
                // The hand moves as ONE unit: travel is paid once per shape, not once per note.
                let winLo = h.lo, winHi = h.lo + GuitarFingeringMapper.handSpan - 1
                let travel = Double(max(0, max(winLo - lo, hi - winHi)))
                c += conf * (0.9 * travel + (travel > 0 ? 0.35 : 0.0))
                if span > 3 { c += 1.4 * Double(span - 3) }
                if span > 5 { c += 6.0 }
                let aboveBarre = frets.filter { $0 > lo }.count
                if aboveBarre > 3 { c += 1.5 * Double(aboveBarre - 3) }   // only three fingers left over a barre
            }
            for i in 0..<pairs.count {
                for j in (i + 1)..<max(i + 1, pairs.count) {
                    let a = pairs[i], b = pairs[j]
                    if (a.midi < b.midi && a.string > b.string) || (a.midi > b.midi && a.string < b.string) {
                        c += 0.8                                  // lower pitch on a higher string is unusual
                    }
                }
            }
            return c
        }

        // Lower bound on what the remaining notes can still cost (open strings / pitch memory can be negative).
        var suffixMin = [Double](repeating: 0, count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            suffixMin[i] = suffixMin[i + 1] + (options[i].first?.cost ?? 0)
        }

        func dfs(_ i: Int, _ acc: Double, _ usedMask: Int) {
            if acc + suffixMin[i] >= bestCost { return }
            if i == n {
                let total = acc + shapeCost(chosen)
                if total < bestCost { bestCost = total; best = chosen }
                return
            }
            for opt in options[i] {
                let bit = 1 << opt.pos.string
                if usedMask & bit != 0 { continue }               // strict one note per string
                var c = opt.cost
                if let owner = lockedByString[opt.pos.string] {
                    // Taking over a ringing string is a last resort — except for stepwise motion, where two
                    // notes a second apart are a legato hand-off on one string, not a chord.
                    let interval = abs(owner.midi - notes[i].midi)
                    c += interval <= 2 ? 0.3 : (interval <= 4 ? 1.0 : 2.4)
                }
                chosen.append(opt.pos)
                dfs(i + 1, acc + c, usedMask | bit)
                chosen.removeLast()
            }
        }
        dfs(0, 0, 0)

        if bestCost == .infinity {
            // > 6 simultaneous voices or no legal shape: greedy, each note takes its cheapest position.
            for i in 0..<n { if let f = options[i].first { best[i] = f.pos } }
        }
        return best
    }
}

// MARK: - Geometry

struct FretboardGeometry {
    static let fretCount = GuitarFingeringMapper.maxFret
    static let inlayFrets: [Int] = [3, 5, 7, 9, 12, 15]

    let size: CGSize
    let u: CGFloat            // design unit (1.0 at 1200 × 600)
    let railY: CGFloat        // glowing horizon: ribbons are born here
    let nutX: CGFloat
    let boardEndX: CGFloat
    let saddleX: CGFloat
    let openX: CGFloat        // open-string gem / label column (headstock side of the nut)
    let centerY: CGFloat
    let spacingNut: CGFloat
    let spacingSaddle: CGFloat
    let numbersY: CGFloat
    private let boardLen: CGFloat
    private let fretNorm: CGFloat

    init(size: CGSize) {
        self.size = size
        let uu = min(size.width / 1200.0, size.height / 600.0)
        u = max(0.42, min(1.7, uu))
        railY = (size.height * 0.535).rounded()
        nutX = 86 * u
        saddleX = size.width - 62 * u
        boardEndX = nutX + (saddleX - nutX) * 0.835
        openX = nutX - 30 * u
        let boardTop = railY + 15 * u
        let boardBottom = size.height - 44 * u
        centerY = (boardTop + boardBottom) * 0.5
        let boardHalfAtEnd = (boardBottom - boardTop) * 0.5
        spacingSaddle = boardHalfAtEnd / 2.95
        spacingNut = spacingSaddle * 0.86
        numbersY = boardBottom + 21 * u
        boardLen = boardEndX - nutX
        fretNorm = 1.0 - CGFloat(pow(2.0, -(Double(Self.fretCount) + 0.6) / 12.0))
    }

    /// X of fret wire `n` (0 = nut). Equal-tempered taper, exactly like a real neck.
    func fretX(_ n: Int) -> CGFloat {
        if n <= 0 { return nutX }
        let frac = 1.0 - CGFloat(pow(2.0, -Double(n) / 12.0))
        return nutX + boardLen * frac / fretNorm
    }

    func slotWidth(_ fret: Int) -> CGFloat {
        fret <= 0 ? 32 * u : fretX(fret) - fretX(fret - 1)
    }

    func slotCenter(_ fret: Int) -> CGFloat {
        fret <= 0 ? openX : (fretX(fret) + fretX(fret - 1)) * 0.5
    }

    func spacing(atX x: CGFloat) -> CGFloat {
        let t = max(-0.08, min(1.0, (x - nutX) / (saddleX - nutX)))
        return spacingNut + (spacingSaddle - spacingNut) * t
    }

    func stringY(_ s: Int, atX x: CGFloat) -> CGFloat {
        centerY + (2.5 - CGFloat(s)) * spacing(atX: x)     // low E at the bottom, like TAB
    }

    func boardHalf(atX x: CGFloat) -> CGFloat { spacing(atX: x) * 2.95 }
    func boardTop(atX x: CGFloat) -> CGFloat { centerY - boardHalf(atX: x) }
    func boardBottom(atX x: CGFloat) -> CGFloat { centerY + boardHalf(atX: x) }

    /// Where the fingertip (gem) sits: just behind the fret wire; open strings glow at the nut label.
    func gemCenter(_ p: FretPosition) -> CGPoint {
        if p.fret <= 0 { return CGPoint(x: openX, y: stringY(p.string, atX: nutX)) }
        let x = slotCenter(p.fret) + slotWidth(p.fret) * 0.10
        return CGPoint(x: x, y: stringY(p.string, atX: x))
    }

    func gemRadius(_ p: FretPosition) -> CGFloat {
        let sp = spacing(atX: p.fret <= 0 ? nutX : slotCenter(p.fret))
        return min(sp * 0.42, slotWidth(max(1, p.fret)) * 0.40)
    }

    /// Each fret slot is a six-lane micro-TAB: lanes left → right are strings low → high.
    func laneSpread(_ fret: Int) -> CGFloat {
        fret <= 0 ? 36 * u : slotWidth(fret) * 0.82
    }

    func laneX(_ p: FretPosition) -> CGFloat {
        slotCenter(p.fret) + (CGFloat(p.string) - 2.5) / 5.0 * laneSpread(p.fret)
    }

    func ribbonWidth(_ fret: Int) -> CGFloat {
        max(3.4 * u, min(11.0 * u, laneSpread(fret) / 5.0 * 0.74))
    }

    /// X where the sounding length of a string starts (the fret wire it is pressed against, or the nut).
    func soundingStartX(_ p: FretPosition) -> CGFloat { fretX(p.fret) }
}

// MARK: - Palette

enum FretboardPalette {
    static let obsidian = Color(red: 8.0 / 255.0, green: 9.0 / 255.0, blue: 14.0 / 255.0)   // #08090E
    static let gold = Color(red: 1.0, green: 0.85, blue: 0.42)
    static let ink = Color(red: 0.10, green: 0.065, blue: 0.02)

    /// Phosphor-bronze wound strings glow copper → gold; plain steel strings glow ice-silver.
    static let glowRGB: [(Double, Double, Double)] = [
        (1.00, 0.52, 0.22),   // E  ember copper
        (1.00, 0.64, 0.25),   // A  amber
        (1.00, 0.77, 0.32),   // D  gold
        (1.00, 0.88, 0.50),   // G  pale gold
        (0.80, 0.93, 1.00),   // B  ice
        (0.62, 0.84, 1.00)    // e  blue-silver
    ]
    static let metalRGB: [(Double, Double, Double)] = [
        (0.74, 0.54, 0.33), (0.78, 0.57, 0.35), (0.81, 0.61, 0.37), (0.84, 0.65, 0.41),
        (0.80, 0.82, 0.86), (0.84, 0.86, 0.90)
    ]
    static let gauge: [CGFloat] = [3.5, 2.9, 2.35, 1.85, 1.35, 1.05]
    static let stringNames: [String] = ["E", "A", "D", "G", "B", "e"]
    static let sustainTau: [Double] = [2.3, 2.1, 1.9, 1.6, 1.35, 1.15]

    static func glow(_ s: Int, _ opacity: Double = 1.0) -> Color {
        let c = glowRGB[max(0, min(5, s))]
        return Color(red: c.0, green: c.1, blue: c.2).opacity(opacity)
    }

    static func metal(_ s: Int, _ opacity: Double = 1.0, lift: Double = 0.0) -> Color {
        let c = metalRGB[max(0, min(5, s))]
        return Color(red: min(1, c.0 + lift), green: min(1, c.1 + lift), blue: min(1, c.2 + lift)).opacity(opacity)
    }

    static func pitchClassName(_ midi: Int) -> String {
        let names = ["C", "C♯", "D", "E♭", "E", "F", "F♯", "G", "A♭", "A", "B♭", "B"]
        return names[((midi % 12) + 12) % 12]
    }
}

// MARK: - Deterministic sparks (no per-frame particle state)

private struct SplitMix64 {
    var state: UInt64
    mutating func next() -> Double {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        z = z ^ (z >> 31)
        return Double(z >> 11) / Double(1 << 53)
    }
    mutating func range(_ lo: Double, _ hi: Double) -> Double { lo + (hi - lo) * next() }
}

// MARK: - The view

struct FretboardGlowView: View {
    @ObservedObject var vm: JamStudioViewModel
    @ObservedObject var vis: RousseauVisualizerState
    /// nil = fill the offered space (looks best around 2 : 1). RousseauStageView uses a fixed 224.
    var height: CGFloat?
    /// Freeze the clock for deterministic snapshots / previews.
    var frozenHostTime: Double?

    @StateObject private var mapper = GuitarFingeringMapper()

    init(vm: JamStudioViewModel, vis: RousseauVisualizerState, height: CGFloat? = nil, frozenHostTime: Double? = nil) {
        self.vm = vm
        self.vis = vis
        self.height = height
        self.frozenHostTime = frozenHostTime
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 120.0, paused: frozenHostTime != nil)) { timeline in
            Canvas { ctx, size in
                let _ = timeline.date
                let now = frozenHostTime ?? ProcessInfo.processInfo.systemUptime
                mapper.sync(ribbons: vis.ribbons, now: now)
                let overlay = FretboardOverlayModel(
                    readout: vis.detectedReadout,
                    subLabel: vis.detectedSubLabel,
                    showMic: vm.phase == .soloMonitor,
                    micLevel: vm.micLevel,
                    chart: vm.phase == .jamming ? "\(vm.currentChord)  →  \(vm.nextChord)" : nil
                )
                var scene = FretboardScene(
                    geo: FretboardGeometry(size: size),
                    now: now,
                    ribbons: vis.ribbons,
                    voices: mapper.voices,
                    hand: mapper.hand,
                    pulseHost: vis.lastHorizonPulseHost,
                    pulseStrength: vis.lastHorizonPulseStrength,
                    overlay: overlay
                )
                scene.draw(&ctx)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .frame(height: height)
    }
}

struct FretboardOverlayModel {
    let readout: String
    let subLabel: String
    let showMic: Bool
    let micLevel: Double
    let chart: String?
}

// MARK: - Scene renderer

struct FretboardScene {
    let geo: FretboardGeometry
    let now: Double
    let ribbons: [RisingGuitarRibbon]
    let voices: [UInt64: GuitarFingeringMapper.Voice]
    let hand: GuitarFingeringMapper.Hand
    let pulseHost: Double
    let pulseStrength: Double
    let overlay: FretboardOverlayModel

    /// One sounding note per string, resolved for this frame.
    private struct StringVoice {
        let pos: FretPosition
        let midi: Int
        let age: Double          // seconds since the pluck
        let velocity: Double
        let gate: Double         // 1 while ringing, snaps to 0 within ~50 ms of release / palm mute
        let voiceID: UInt64
    }

    private var stringVoices: [StringVoice?] = Array(repeating: nil, count: 6)
    private var energy: Double = 0
    private var energyX: CGFloat = 0

    init(
        geo: FretboardGeometry, now: Double, ribbons: [RisingGuitarRibbon],
        voices: [UInt64: GuitarFingeringMapper.Voice], hand: GuitarFingeringMapper.Hand,
        pulseHost: Double, pulseStrength: Double, overlay: FretboardOverlayModel
    ) {
        self.geo = geo
        self.now = now
        self.ribbons = ribbons
        self.voices = voices
        self.hand = hand
        self.pulseHost = pulseHost
        self.pulseStrength = pulseStrength
        self.overlay = overlay
        resolveStrings()
    }

    private mutating func resolveStrings() {
        var weightSum = 0.0
        var xSum = 0.0
        for r in ribbons {
            guard let v = voices[r.voiceID], v.ownsString, r.onsetHostSec <= now else { continue }
            let age = now - r.onsetHostSec
            var gate = 1.0
            if let rel = r.releaseHostSec {
                let dt = now - rel
                if dt >= 0 { gate = exp(-dt / 0.045) }
            }
            if gate < 0.012 { continue }
            let pos = FretPosition(string: v.string, fret: v.fret)
            let candidate = StringVoice(pos: pos, midi: v.midi, age: age, velocity: r.velocity, gate: gate, voiceID: r.voiceID)
            if let cur = stringVoices[v.string] {
                // The newest pluck owns the string; a still-audible older one only wins if the new one is gated off.
                if candidate.gate * (candidate.age < cur.age ? 2.0 : 1.0) > cur.gate * (cur.age < candidate.age ? 2.0 : 1.0) {
                    stringVoices[v.string] = candidate
                }
            } else {
                stringVoices[v.string] = candidate
            }
        }
        for sv in stringVoices {
            guard let sv = sv else { continue }
            let w = sv.gate * sv.velocity * (0.35 + 0.65 * exp(-sv.age / 0.8))
            weightSum += w
            xSum += w * Double(geo.laneX(sv.pos))
        }
        energy = min(1.0, weightSum / 2.6)
        energyX = weightSum > 0.001 ? CGFloat(xSum / weightSum) : geo.size.width * 0.5
    }

    private var pulse: Double {
        let age = now - pulseHost
        return (age >= 0 && age < 0.26) ? exp(-age / 0.065) * pulseStrength : 0.0
    }

    // MARK: Draw order

    mutating func draw(_ ctx: inout GraphicsContext) {
        drawAtmosphere(&ctx)
        drawStageGuides(&ctx)
        drawHandSpill(&ctx)
        drawRibbons(&ctx)
        drawRisingSparks(&ctx)
        drawBody(&ctx)
        drawBoard(&ctx)
        drawHandWindow(&ctx)
        drawLitCells(&ctx)
        drawStrings(&ctx)
        drawGems(&ctx)
        drawHorizon(&ctx)
        drawOverlay(&ctx)
    }

    // MARK: 1 · Stage atmosphere

    private func drawAtmosphere(_ ctx: inout GraphicsContext) {
        let full = CGRect(origin: .zero, size: geo.size)
        ctx.fill(Path(full), with: .color(FretboardPalette.obsidian))
        ctx.fill(Path(full), with: .linearGradient(
            Gradient(stops: [
                .init(color: Color(red: 0.030, green: 0.034, blue: 0.058).opacity(0.0), location: 0.0),
                .init(color: Color(red: 0.058, green: 0.060, blue: 0.094).opacity(0.85), location: 0.52),
                .init(color: Color(red: 0.030, green: 0.028, blue: 0.036), location: 0.60),
                .init(color: Color(red: 0.016, green: 0.015, blue: 0.020), location: 1.0)
            ]),
            startPoint: .zero, endPoint: CGPoint(x: 0, y: geo.size.height)
        ))
        // Warm ambient bloom breathing with pluck energy + the onset pulse.
        let p = pulse
        let amount = 0.045 + 0.15 * energy + 0.14 * p
        let center = CGPoint(x: energyX * 0.55 + geo.size.width * 0.225, y: geo.railY)
        let radius = geo.size.width * (0.42 + 0.10 * energy)
        var bloom = ctx
        bloom.blendMode = .plusLighter
        bloom.fill(Path(full), with: .radialGradient(
            Gradient(stops: [
                .init(color: Color(red: 1.0, green: 0.66, blue: 0.30).opacity(amount), location: 0.0),
                .init(color: Color(red: 1.0, green: 0.52, blue: 0.22).opacity(amount * 0.42), location: 0.34),
                .init(color: Color(red: 0.9, green: 0.40, blue: 0.20).opacity(0.0), location: 1.0)
            ]),
            center: center, startRadius: 0, endRadius: radius
        ))
    }

    private func drawStageGuides(_ ctx: inout GraphicsContext) {
        // Faint fret columns rising out of the board so ribbons read as "which fret" at a glance.
        let top = geo.railY * 0.30
        for n in 0...FretboardGeometry.fretCount {
            let x = geo.fretX(n).rounded() + 0.5
            var p = Path()
            p.move(to: CGPoint(x: x, y: geo.railY))
            p.addLine(to: CGPoint(x: x, y: top))
            let a = n == 0 ? 0.10 : (n == 12 ? 0.085 : 0.045)
            ctx.stroke(p, with: .linearGradient(
                Gradient(colors: [Color.white.opacity(a), Color.white.opacity(0)]),
                startPoint: CGPoint(x: x, y: geo.railY), endPoint: CGPoint(x: x, y: top)
            ), lineWidth: 1)
        }
    }

    // MARK: 2 · Hand-position window

    /// Animated index-finger fret (eases between positions over ~0.24 s).
    private var handLo: CGFloat {
        let t = max(0.0, min(1.0, (now - hand.movedAt) / 0.24))
        let e = 1.0 - pow(1.0 - t, 3.0)
        return CGFloat(Double(hand.previousLo) + (Double(hand.lo) - Double(hand.previousLo)) * e)
    }

    private var handPresence: Double {
        let idle = now - hand.lastFrettedAt
        if idle < 0 { return 0 }
        let fretted = stringVoices.contains { ($0?.pos.fret ?? 0) > 0 && ($0?.gate ?? 0) > 0.5 }
        return fretted ? 1.0 : max(0.0, 1.0 - idle / 2.4)
    }

    private func wireX(fractional f: CGFloat) -> CGFloat {
        let lo = Int(floor(f))
        let frac = f - CGFloat(lo)
        let a = geo.fretX(lo), b = geo.fretX(min(FretboardGeometry.fretCount, lo + 1))
        return a + (b - a) * frac
    }

    private var handXRange: (CGFloat, CGFloat) {
        let lo = handLo
        return (wireX(fractional: lo - 1), wireX(fractional: min(CGFloat(FretboardGeometry.fretCount), lo + 3)))
    }

    private func drawHandSpill(_ ctx: inout GraphicsContext) {
        let a = handPresence
        guard a > 0.02 else { return }
        let (x0, x1) = handXRange
        let h = geo.railY * 0.62
        let rect = CGRect(x: x0, y: geo.railY - h, width: x1 - x0, height: h)
        var c = ctx
        c.blendMode = .plusLighter
        c.fill(Path(rect), with: .linearGradient(
            Gradient(colors: [Color(red: 1.0, green: 0.80, blue: 0.52).opacity(0.075 * a), Color.white.opacity(0)]),
            startPoint: CGPoint(x: 0, y: geo.railY), endPoint: CGPoint(x: 0, y: geo.railY - h)
        ))
    }

    private func drawHandWindow(_ ctx: inout GraphicsContext) {
        let a = handPresence
        guard a > 0.02 else { return }
        let (x0, x1) = handXRange
        let u = geo.u
        var path = Path()
        path.move(to: CGPoint(x: x0, y: geo.boardTop(atX: x0)))
        path.addLine(to: CGPoint(x: x1, y: geo.boardTop(atX: x1)))
        path.addLine(to: CGPoint(x: x1, y: geo.boardBottom(atX: x1)))
        path.addLine(to: CGPoint(x: x0, y: geo.boardBottom(atX: x0)))
        path.closeSubpath()
        var c = ctx
        c.blendMode = .plusLighter
        c.fill(path, with: .linearGradient(
            Gradient(colors: [
                Color(red: 1.0, green: 0.84, blue: 0.58).opacity(0.15 * a),
                Color(red: 1.0, green: 0.78, blue: 0.50).opacity(0.06 * a),
                Color(red: 1.0, green: 0.84, blue: 0.58).opacity(0.12 * a)
            ]),
            startPoint: CGPoint(x: 0, y: geo.boardTop(atX: x1)), endPoint: CGPoint(x: 0, y: geo.boardBottom(atX: x1))
        ))
        for x in [x0, x1] {
            var side = Path()
            side.move(to: CGPoint(x: x, y: geo.boardTop(atX: x)))
            side.addLine(to: CGPoint(x: x, y: geo.boardBottom(atX: x)))
            c.stroke(side, with: .color(Color(red: 1.0, green: 0.86, blue: 0.60).opacity(0.10 * a)), lineWidth: 7 * u)
        }
        // Bracket under the board: the four frets under the fingers.
        let by = geo.boardBottom(atX: x1) + 7 * u
        var bracket = Path()
        bracket.move(to: CGPoint(x: x0 + 2 * u, y: by - 4 * u))
        bracket.addLine(to: CGPoint(x: x0 + 2 * u, y: by))
        bracket.addLine(to: CGPoint(x: x1 - 2 * u, y: by))
        bracket.addLine(to: CGPoint(x: x1 - 2 * u, y: by - 4 * u))
        c.stroke(bracket, with: .color(Color(red: 1.0, green: 0.84, blue: 0.55).opacity(0.20 * a)),
                 style: StrokeStyle(lineWidth: 5 * u, lineCap: .round, lineJoin: .round))
        c.stroke(bracket, with: .color(Color(red: 1.0, green: 0.90, blue: 0.68).opacity(0.85 * a)),
                 style: StrokeStyle(lineWidth: 1.6 * u, lineCap: .round, lineJoin: .round))
    }

    // MARK: 3 · Rising ribbons

    private var riseSpeed: Double { Double(geo.railY) / 1.85 }

    private struct RibbonShape {
        let string: Int
        let x: CGFloat
        let top: CGFloat
        let bottom: CGFloat
        let w0: CGFloat
        let wTail: CGFloat
        let fade: Double
        let tailDecay: Double
    }

    private func ribbonShapes() -> [RibbonShape] {
        let railY = geo.railY
        let speed = riseSpeed
        var out: [RibbonShape] = []
        out.reserveCapacity(ribbons.count)
        for r in ribbons {
            guard let v = voices[r.voiceID] else { continue }
            let ageStart = now - r.onsetHostSec
            if ageStart <= 0 { continue }
            let ageEnd = r.releaseHostSec.map { max(0.0, now - $0) } ?? 0.0
            let yTop = railY - CGFloat(ageStart * speed)
            let yBottom = railY - CGFloat(ageEnd * speed)
            if yBottom <= -4 { continue }
            let w0 = geo.ribbonWidth(v.fret) * CGFloat(0.80 + 0.20 * r.velocity)
            let duration = max(0.001, ageStart - ageEnd)
            let tailDecay = 0.50 + 0.50 * exp(-duration / 1.1)      // a plucked note thins as it rings
            out.append(RibbonShape(
                string: v.string,
                x: geo.laneX(FretPosition(string: v.string, fret: v.fret)),
                top: min(yTop, yBottom - w0),
                bottom: yBottom,
                w0: w0,
                wTail: w0 * CGFloat(0.58 + 0.42 * tailDecay),
                fade: max(0.0, min(1.0, 1.0 - ageEnd / 2.4)) * (0.72 + 0.28 * r.velocity),
                tailDecay: tailDecay
            ))
        }
        return out
    }

    private func drawRibbons(_ ctx: inout GraphicsContext) {
        let railY = geo.railY
        let u = geo.u
        let shapes = ribbonShapes()
        if shapes.isEmpty { return }
        let stage = CGRect(x: 0, y: 0, width: geo.size.width, height: railY)
        ctx.drawLayer { layer in
            // Ribbons dissolve into the dark before reaching the title, never colliding with it.
            layer.clipToLayer { mask in
                mask.fill(Path(stage), with: .linearGradient(
                    Gradient(stops: [
                        .init(color: Color.white.opacity(0.0), location: 0.0),
                        .init(color: Color.white.opacity(0.0), location: 0.11),
                        .init(color: Color.white.opacity(1.0), location: 0.30),
                        .init(color: Color.white, location: 1.0)
                    ]),
                    startPoint: .zero, endPoint: CGPoint(x: 0, y: railY)
                ))
            }
            // Pass 1 — additive bloom: one soft-focus layer for every ribbon (no outlines, no hard edges).
            layer.drawLayer { g in
                g.addFilter(.blur(radius: 9 * u))
                g.blendMode = .plusLighter
                for sh in shapes {
                    let wide = ribbonPath(x: sh.x, top: sh.top - sh.w0 * 0.3, bottom: sh.bottom, wTop: sh.w0 * 2.6, wBottom: sh.wTail * 2.3)
                    let a0 = CGPoint(x: sh.x, y: sh.top), a1 = CGPoint(x: sh.x, y: max(sh.top + 1, sh.bottom))
                    g.fill(wide, with: .linearGradient(
                        Gradient(colors: [FretboardPalette.glow(sh.string, 0.56 * sh.fade), FretboardPalette.glow(sh.string, 0.34 * sh.fade * sh.tailDecay)]),
                        startPoint: a0, endPoint: a1))
                }
            }
            layer.drawLayer { g in
                g.addFilter(.blur(radius: 2.6 * u))
                g.blendMode = .plusLighter
                for sh in shapes {
                    let near = ribbonPath(x: sh.x, top: sh.top - sh.w0 * 0.15, bottom: sh.bottom, wTop: sh.w0 * 1.5, wBottom: sh.wTail * 1.45)
                    let a0 = CGPoint(x: sh.x, y: sh.top), a1 = CGPoint(x: sh.x, y: max(sh.top + 1, sh.bottom))
                    g.fill(near, with: .linearGradient(
                        Gradient(colors: [FretboardPalette.glow(sh.string, 0.50 * sh.fade), FretboardPalette.glow(sh.string, 0.30 * sh.fade * sh.tailDecay)]),
                        startPoint: a0, endPoint: a1))
                }
            }

            // Pass 2 — the luminous ribbon, its white-hot core, and the pluck head.
            for sh in shapes {
                let s = sh.string
                let body = ribbonPath(x: sh.x, top: sh.top, bottom: sh.bottom, wTop: sh.w0, wBottom: sh.wTail)
                let core = ribbonPath(x: sh.x, top: sh.top + sh.w0 * 0.20, bottom: sh.bottom, wTop: sh.w0 * 0.46, wBottom: sh.wTail * 0.36)
                let a0 = CGPoint(x: sh.x, y: sh.top), a1 = CGPoint(x: sh.x, y: max(sh.top + 1, sh.bottom))
                layer.fill(body, with: .linearGradient(
                    Gradient(colors: [FretboardPalette.glow(s, 1.0 * sh.fade), FretboardPalette.glow(s, (0.62 + 0.32 * sh.tailDecay) * sh.fade)]),
                    startPoint: a0, endPoint: a1))
                // White-hot centre, added as light so the ribbon reads as a glowing filament, not a painted bar.
                var hot = layer
                hot.blendMode = .plusLighter
                hot.fill(core, with: .linearGradient(
                    Gradient(colors: [Color.white.opacity(0.92 * sh.fade), Color.white.opacity(0.36 * sh.fade * sh.tailDecay)]),
                    startPoint: a0, endPoint: a1))
                // White-hot pluck head: separates contiguous 134 ms re-plucks on the same string.
                let headR = sh.w0 * 0.5
                let head = CGRect(x: sh.x - headR, y: sh.top, width: headR * 2, height: min(headR * 2, sh.bottom - sh.top))
                layer.fill(Path(ellipseIn: head), with: .color(Color.white.opacity(0.80 * sh.fade)))
                let glowR = sh.w0 * 2.0
                let hc = CGPoint(x: sh.x, y: sh.top + headR)
                layer.fill(Path(ellipseIn: CGRect(x: hc.x - glowR, y: hc.y - glowR, width: glowR * 2, height: glowR * 2)), with: .radialGradient(
                    Gradient(colors: [FretboardPalette.glow(s, 0.30 * sh.fade), FretboardPalette.glow(s, 0)]),
                    center: hc, startRadius: 0, endRadius: glowR))
            }
        }
    }

    /// Luminous capsule that tapers from the pluck (top) toward the present (bottom), both ends rounded.
    private func ribbonPath(x: CGFloat, top: CGFloat, bottom: CGFloat, wTop: CGFloat, wBottom: CGFloat) -> Path {
        let rT = wTop * 0.5, rB = wBottom * 0.5
        let b = max(bottom, top + rT + rB)
        var p = Path()
        p.move(to: CGPoint(x: x - rT, y: top + rT))
        p.addArc(center: CGPoint(x: x, y: top + rT), radius: rT, startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false)
        p.addLine(to: CGPoint(x: x + rB, y: b - rB))
        p.addArc(center: CGPoint(x: x, y: b - rB), radius: rB, startAngle: .degrees(0), endAngle: .degrees(180), clockwise: false)
        p.closeSubpath()
        return p
    }

    private func drawRisingSparks(_ ctx: inout GraphicsContext) {
        var c = ctx
        c.blendMode = .plusLighter
        let width = Double(geo.size.width)
        for r in ribbons {
            let age = now - r.onsetHostSec
            guard age > 0, age < 1.1, let v = voices[r.voiceID] else { continue }
            let pos = FretPosition(string: v.string, fret: v.fret)
            let xN = Double(geo.laneX(pos)) / width
            var rng = SplitMix64(state: r.voiceID &* 0x2545F4914F6CDD1D ^ r.onsetHostSec.bitPattern)
            let count = Int(7 + r.velocity * 9)
            for _ in 0..<count {
                // Same kinematics + type as RousseauVisualizerState's embers, derived deterministically.
                let p = GlowParticle(
                    xNorm: xN + rng.range(-0.004, 0.004),
                    yOffset: rng.range(0, 5),
                    vx: rng.range(-26, 26),
                    vy: rng.range(46, 150),
                    radius: rng.range(1.0, 2.6),
                    bornAt: r.onsetHostSec,
                    lifetime: rng.range(0.38, 1.05),
                    hueColor: FretboardPalette.glow(v.string)
                )
                let frac = age / p.lifetime
                if frac >= 1 { continue }
                let alpha = (1.0 - frac) * (1.0 - frac)
                let px = CGFloat(p.xNorm * width) + CGFloat(p.vx * age) * geo.u
                let py = geo.railY - CGFloat(p.yOffset + p.vy * age - 26.0 * age * age) * geo.u
                if py < 0 || py > geo.railY { continue }
                let rad = CGFloat(p.radius * (1.0 - frac * 0.45)) * geo.u
                let dot = CGRect(x: px - rad, y: py - rad, width: rad * 2, height: rad * 2)
                c.fill(Path(ellipseIn: dot.insetBy(dx: -rad * 1.4, dy: -rad * 1.4)), with: .color(p.hueColor.opacity(alpha * 0.16)))
                c.fill(Path(ellipseIn: dot), with: .color(p.hueColor.opacity(alpha * 0.95)))
            }
        }
    }

    // MARK: 4 · Guitar body, soundhole, bridge

    private func drawBody(_ ctx: inout GraphicsContext) {
        let u = geo.u
        let endX = geo.boardEndX
        let holeR = geo.boardHalf(atX: endX) * 0.80
        let hole = CGPoint(x: endX + holeR * 0.74, y: geo.centerY)
        // Spruce top hint: a very soft warm sheen behind the strings.
        let sheen = CGRect(x: 0, y: geo.railY + 4 * u, width: geo.size.width, height: geo.size.height - geo.railY)
        ctx.fill(Path(sheen), with: .radialGradient(
            Gradient(colors: [Color(red: 0.46, green: 0.30, blue: 0.15).opacity(0.24), Color(red: 0.3, green: 0.2, blue: 0.1).opacity(0)]),
            center: hole, startRadius: holeR * 0.9, endRadius: holeR * 2.2))
        // Rosette rings + the dark soundhole.
        let rings: [(CGFloat, CGFloat, Double)] = [(1.30, 1.2, 0.22), (1.22, 3.2, 0.30), (1.14, 1.0, 0.24)]
        for (k, lw, a) in rings {
            let rr = holeR * k
            ctx.stroke(Path(ellipseIn: CGRect(x: hole.x - rr, y: hole.y - rr, width: rr * 2, height: rr * 2)),
                       with: .conicGradient(
                        Gradient(colors: [
                            Color(red: 0.86, green: 0.70, blue: 0.44).opacity(a),
                            Color(red: 0.55, green: 0.78, blue: 0.74).opacity(a * 0.8),
                            Color(red: 0.90, green: 0.74, blue: 0.52).opacity(a),
                            Color(red: 0.72, green: 0.60, blue: 0.80).opacity(a * 0.8),
                            Color(red: 0.86, green: 0.70, blue: 0.44).opacity(a)
                        ]), center: hole, angle: .degrees(20)),
                       lineWidth: lw * u)
        }
        let holeRect = CGRect(x: hole.x - holeR, y: hole.y - holeR, width: holeR * 2, height: holeR * 2)
        ctx.fill(Path(ellipseIn: holeRect), with: .radialGradient(
            Gradient(colors: [Color.black, Color(red: 0.012, green: 0.012, blue: 0.016), Color(red: 0.035, green: 0.030, blue: 0.030)]),
            center: hole, startRadius: 0, endRadius: holeR))
        ctx.stroke(Path(ellipseIn: holeRect), with: .color(Color(red: 0.62, green: 0.46, blue: 0.28).opacity(0.38)), lineWidth: 1.0 * u)

        // Ebony bridge with compensated bone saddle and six pins.
        let sx = geo.saddleX
        let half = geo.spacing(atX: sx) * 3.02
        let bridge = CGRect(x: sx - 9 * u, y: geo.centerY - half, width: 40 * u, height: half * 2)
        ctx.fill(Path(roundedRect: bridge, cornerRadius: 7 * u), with: .linearGradient(
            Gradient(colors: [Color(red: 0.200, green: 0.140, blue: 0.105), Color(red: 0.085, green: 0.060, blue: 0.050)]),
            startPoint: CGPoint(x: bridge.minX, y: 0), endPoint: CGPoint(x: bridge.maxX, y: 0)))
        ctx.stroke(Path(roundedRect: bridge, cornerRadius: 7 * u), with: .color(Color(red: 0.9, green: 0.74, blue: 0.52).opacity(0.22)), lineWidth: 1)
        var saddle = Path()
        let sTop = geo.stringY(5, atX: sx) - 9 * u, sBot = geo.stringY(0, atX: sx) + 9 * u
        saddle.move(to: CGPoint(x: sx + 1.5 * u, y: sTop))
        saddle.addLine(to: CGPoint(x: sx - 1.5 * u, y: sBot))
        ctx.stroke(saddle, with: .color(Color(red: 0.95, green: 0.92, blue: 0.84)), style: StrokeStyle(lineWidth: 4.2 * u, lineCap: .round))
        ctx.stroke(saddle, with: .color(Color.white.opacity(0.55)), style: StrokeStyle(lineWidth: 1.2 * u, lineCap: .round))
        for s in 0..<6 {
            let py = geo.stringY(s, atX: sx)
            let pin = CGRect(x: sx + 17 * u - 3.6 * u, y: py - 3.6 * u, width: 7.2 * u, height: 7.2 * u)
            ctx.fill(Path(ellipseIn: pin), with: .radialGradient(
                Gradient(colors: [Color(red: 0.98, green: 0.96, blue: 0.90), Color(red: 0.62, green: 0.58, blue: 0.50)]),
                center: CGPoint(x: pin.midX - u, y: pin.midY - u), startRadius: 0, endRadius: 4.5 * u))
            ctx.fill(Path(ellipseIn: pin.insetBy(dx: 2.5 * u, dy: 2.5 * u)), with: .color(Color(red: 0.55, green: 0.80, blue: 0.76).opacity(0.85)))
        }
    }

    // MARK: 5 · Rosewood board, nut, frets, inlays, numbers

    private func drawBoard(_ ctx: inout GraphicsContext) {
        let u = geo.u
        let x0 = geo.nutX, x1 = geo.boardEndX
        var board = Path()
        board.move(to: CGPoint(x: x0, y: geo.boardTop(atX: x0)))
        board.addLine(to: CGPoint(x: x1, y: geo.boardTop(atX: x1)))
        board.addQuadCurve(to: CGPoint(x: x1, y: geo.boardBottom(atX: x1)),
                           control: CGPoint(x: x1 + 9 * u, y: geo.centerY))
        board.addLine(to: CGPoint(x: x0, y: geo.boardBottom(atX: x0)))
        board.closeSubpath()

        // Soft contact shadow so the neck floats over the stage.
        var shadow = ctx
        shadow.addFilter(.blur(radius: 10 * u))
        shadow.fill(board.offsetBy(dx: 0, dy: 9 * u), with: .color(Color.black.opacity(0.70)))

        let topY = geo.boardTop(atX: x1), botY = geo.boardBottom(atX: x1)
        ctx.fill(board, with: .linearGradient(
            Gradient(stops: [
                .init(color: Color(red: 0.300, green: 0.182, blue: 0.118), location: 0.0),
                .init(color: Color(red: 0.222, green: 0.132, blue: 0.086), location: 0.42),
                .init(color: Color(red: 0.172, green: 0.100, blue: 0.066), location: 0.72),
                .init(color: Color(red: 0.118, green: 0.068, blue: 0.048), location: 1.0)
            ]),
            startPoint: CGPoint(x: 0, y: topY), endPoint: CGPoint(x: 0, y: botY)))

        // Rosewood grain: long, slightly wavy streaks (deterministic).
        ctx.drawLayer { g in
            g.clip(to: board)
            var rng = SplitMix64(state: 0xF0E7B0A2D)
            for i in 0..<64 {
                let fy = rng.next()
                let y = topY + (botY - topY) * CGFloat(fy)
                let start = x0 + CGFloat(rng.range(-60, 320)) * u
                let len = CGFloat(rng.range(180, 760)) * u
                let wob = CGFloat(rng.range(-3.0, 3.0)) * u
                var p = Path()
                p.move(to: CGPoint(x: start, y: y))
                p.addCurve(to: CGPoint(x: start + len, y: y + wob * 0.6),
                           control1: CGPoint(x: start + len * 0.33, y: y + wob),
                           control2: CGPoint(x: start + len * 0.66, y: y - wob))
                let dark = i % 3 != 0
                let col = dark ? Color.black.opacity(rng.range(0.14, 0.34))
                               : Color(red: 0.62, green: 0.40, blue: 0.24).opacity(rng.range(0.10, 0.22))
                g.stroke(p, with: .color(col), lineWidth: CGFloat(rng.range(0.6, 1.8)) * u)
            }
            // Lengthwise sheen along the upper third, like lacquered wood under stage light.
            g.fill(Path(CGRect(x: x0, y: topY, width: x1 - x0, height: (botY - topY) * 0.30)), with: .linearGradient(
                Gradient(colors: [Color.white.opacity(0.055), Color.white.opacity(0)]),
                startPoint: CGPoint(x: 0, y: topY), endPoint: CGPoint(x: 0, y: topY + (botY - topY) * 0.30)))
        }

        // Cream binding on both edges.
        var edgeTop = Path()
        edgeTop.move(to: CGPoint(x: x0, y: geo.boardTop(atX: x0)))
        edgeTop.addLine(to: CGPoint(x: x1, y: geo.boardTop(atX: x1)))
        var edgeBot = Path()
        edgeBot.move(to: CGPoint(x: x0, y: geo.boardBottom(atX: x0)))
        edgeBot.addLine(to: CGPoint(x: x1, y: geo.boardBottom(atX: x1)))
        ctx.stroke(edgeTop, with: .color(Color(red: 0.86, green: 0.80, blue: 0.66).opacity(0.62)), lineWidth: 1.6 * u)
        ctx.stroke(edgeBot, with: .color(Color(red: 0.70, green: 0.64, blue: 0.52).opacity(0.45)), lineWidth: 1.6 * u)

        // Mother-of-pearl inlays (they step back when a lit gem sits right beside them).
        func gemLit(_ string: Int, _ fret: Int) -> Bool {
            guard let sv = stringVoices[string] else { return false }
            return sv.pos.fret == fret && sv.gate > 0.3
        }
        for f in FretboardGeometry.inlayFrets {
            let cx = geo.slotCenter(f)
            let sp = geo.spacing(atX: cx)
            let r = min(6.4 * u, geo.slotWidth(f) * 0.17)
            let ys: [CGFloat] = f == 12 ? [geo.centerY - sp * 1.0, geo.centerY + sp * 1.0] : [geo.centerY]
            for (k, y) in ys.enumerated() {
                let rect = CGRect(x: cx - r, y: y - r, width: r * 2, height: r * 2)
                let c = CGPoint(x: cx, y: y)
                // Neighbouring strings: D/G for a single dot, G/B and A/D for the 12th-fret pair.
                let below = f == 12 ? (k == 0 ? 3 : 1) : 2
                var ctx = ctx
                if gemLit(below, f) || gemLit(below + 1, f) { ctx.opacity = 0.16 }
                ctx.fill(Path(ellipseIn: rect.offsetBy(dx: 0, dy: 1.2 * u)), with: .color(Color.black.opacity(0.45)))
                ctx.fill(Path(ellipseIn: rect), with: .radialGradient(
                    Gradient(colors: [Color(red: 0.97, green: 0.96, blue: 0.92), Color(red: 0.72, green: 0.72, blue: 0.70)]),
                    center: CGPoint(x: cx - r * 0.3, y: y - r * 0.35), startRadius: 0, endRadius: r * 1.5))
                ctx.fill(Path(ellipseIn: rect), with: .conicGradient(
                    Gradient(colors: [
                        Color(red: 0.55, green: 0.90, blue: 0.86).opacity(0.34), Color(red: 0.98, green: 0.72, blue: 0.86).opacity(0.30),
                        Color(red: 0.70, green: 0.74, blue: 1.0).opacity(0.32), Color(red: 1.0, green: 0.92, blue: 0.70).opacity(0.26),
                        Color(red: 0.55, green: 0.90, blue: 0.86).opacity(0.34)
                    ]), center: c, angle: .degrees(Double(f) * 37)))
                ctx.stroke(Path(ellipseIn: rect), with: .color(Color.black.opacity(0.35)), lineWidth: 0.6 * u)
            }
        }

        // Fret wires: shadow, nickel-bronze crown, specular highlight.
        for n in 1...FretboardGeometry.fretCount {
            let x = geo.fretX(n)
            let t = geo.boardTop(atX: x) - 0.5 * u, b = geo.boardBottom(atX: x) + 0.5 * u
            var w = Path()
            w.move(to: CGPoint(x: x, y: t))
            w.addLine(to: CGPoint(x: x, y: b))
            ctx.stroke(w.offsetBy(dx: 2.0 * u, dy: 0), with: .color(Color.black.opacity(0.42)), lineWidth: 2.6 * u)
            ctx.stroke(w, with: .linearGradient(
                Gradient(colors: [
                    Color(red: 0.93, green: 0.90, blue: 0.82), Color(red: 0.70, green: 0.66, blue: 0.58),
                    Color(red: 0.84, green: 0.78, blue: 0.66), Color(red: 0.56, green: 0.52, blue: 0.46)
                ]), startPoint: CGPoint(x: 0, y: t), endPoint: CGPoint(x: 0, y: b)), lineWidth: 3.0 * u)
            ctx.stroke(w.offsetBy(dx: -0.7 * u, dy: 0), with: .color(Color.white.opacity(0.62)), lineWidth: 0.8 * u)
        }

        // Bone nut.
        let nutW = 8.5 * u
        let nt = geo.boardTop(atX: x0) - 2.5 * u, nb = geo.boardBottom(atX: x0) + 2.5 * u
        let nut = CGRect(x: x0 - nutW, y: nt, width: nutW, height: nb - nt)
        ctx.fill(Path(roundedRect: nut.offsetBy(dx: 2 * u, dy: 2 * u), cornerRadius: 2 * u), with: .color(Color.black.opacity(0.5)))
        ctx.fill(Path(roundedRect: nut, cornerRadius: 2 * u), with: .linearGradient(
            Gradient(colors: [
                Color(red: 0.99, green: 0.97, blue: 0.90), Color(red: 0.90, green: 0.86, blue: 0.75), Color(red: 0.74, green: 0.70, blue: 0.60)
            ]), startPoint: CGPoint(x: nut.minX, y: 0), endPoint: CGPoint(x: nut.maxX, y: 0)))
        ctx.stroke(Path(roundedRect: nut, cornerRadius: 2 * u), with: .color(Color.white.opacity(0.35)), lineWidth: 0.6 * u)

        // Fret numbers under the inlay frets (lit when that fret is fingered).
        var litFrets = Set<Int>()
        for sv in stringVoices { if let sv = sv, sv.gate > 0.3 { litFrets.insert(sv.pos.fret) } }
        for f in FretboardGeometry.inlayFrets {
            let lit = litFrets.contains(f)
            let text = Text("\(f)")
                .font(.system(size: 12.5 * u, weight: lit ? .heavy : .semibold, design: .rounded))
                .foregroundColor(lit ? FretboardPalette.gold : Color.white.opacity(0.50))
            ctx.draw(text, at: CGPoint(x: geo.slotCenter(f), y: geo.numbersY), anchor: .center)
        }
    }

    // MARK: 6 · Lit fret cells (the guitar's "lit key")

    private func gemLevel(_ sv: StringVoice) -> Double {
        let attack = 0.45 * exp(-sv.age / 0.08)
        let sustain = sv.velocity * (0.60 + 0.26 * exp(-sv.age / 1.4))
        return min(1.0, sustain + attack) * sv.gate
    }

    private func drawLitCells(_ ctx: inout GraphicsContext) {
        var c = ctx
        c.blendMode = .plusLighter
        for sv in stringVoices {
            guard let sv = sv, sv.pos.fret > 0 else { continue }
            let g = gemLevel(sv)
            if g < 0.02 { continue }
            let xa = geo.fretX(sv.pos.fret - 1) + 2.5 * geo.u, xb = geo.fretX(sv.pos.fret) - 2.0 * geo.u
            let xm = (xa + xb) * 0.5
            let y = geo.stringY(sv.pos.string, atX: xm)
            let half = geo.spacing(atX: xm) * 0.5
            let cell = CGRect(x: xa, y: y - half, width: xb - xa, height: half * 2)
            c.fill(Path(roundedRect: cell, cornerRadius: 4 * geo.u), with: .radialGradient(
                Gradient(stops: [
                    .init(color: FretboardPalette.glow(sv.pos.string, 0.34 * g), location: 0.0),
                    .init(color: FretboardPalette.glow(sv.pos.string, 0.10 * g), location: 0.55),
                    .init(color: FretboardPalette.glow(sv.pos.string, 0.0), location: 1.0)
                ]),
                center: CGPoint(x: xm, y: y), startRadius: 0, endRadius: cell.width * 0.62))
        }
    }

    // MARK: 7 · Strings + standing-wave physics

    /// Peak transverse amplitude in points for this frame.
    private func amplitude(_ sv: StringVoice) -> CGFloat {
        let x0 = geo.soundingStartX(sv.pos)
        let full = geo.saddleX - geo.nutX
        let lenFactor = max(0.50, min(1.0, sqrt(Double((geo.saddleX - x0) / full))))
        let tau = FretboardPalette.sustainTau[sv.pos.string]
        let env = (0.26 + 0.74 * exp(-sv.age / tau)) * (1.0 - exp(-sv.age / 0.010))
        let peak = Double(geo.spacingSaddle) * 0.40 * lenFactor
        return CGFloat(peak * pow(sv.velocity, 0.7) * env * sv.gate)
    }

    private func drawStrings(_ ctx: inout GraphicsContext) {
        let u = geo.u
        let leftX = geo.nutX - 52 * u
        let sx = geo.saddleX
        let pinX = sx + 17 * u

        // Shadows on the wood give the strings height above the board.
        ctx.drawLayer { sh in
            sh.addFilter(.blur(radius: 1.6 * u))
            for s in 0..<6 {
                var p = Path()
                p.move(to: CGPoint(x: geo.nutX, y: geo.stringY(s, atX: geo.nutX) + 3.4 * u))
                p.addLine(to: CGPoint(x: geo.boardEndX, y: geo.stringY(s, atX: geo.boardEndX) + 3.4 * u))
                sh.stroke(p, with: .color(Color.black.opacity(0.46)), lineWidth: FretboardPalette.gauge[s] * u + 0.8 * u)
            }
        }

        for s in 0..<6 {
            let gauge = FretboardPalette.gauge[s] * u
            let wound = s <= 3
            let sv = stringVoices[s]
            let amp: CGFloat = sv.map { amplitude($0) } ?? 0
            let vibrating = amp > 0.25 * u
            let x0: CGFloat = sv.map { geo.soundingStartX($0.pos) } ?? geo.nutX

            // Headstock stub fading out to the left.
            var stub = Path()
            stub.move(to: CGPoint(x: leftX, y: geo.stringY(s, atX: leftX)))
            stub.addLine(to: CGPoint(x: geo.nutX, y: geo.stringY(s, atX: geo.nutX)))
            ctx.stroke(stub, with: .linearGradient(
                Gradient(colors: [FretboardPalette.metal(s, 0.0), FretboardPalette.metal(s, 0.85)]),
                startPoint: CGPoint(x: leftX, y: 0), endPoint: CGPoint(x: geo.nutX - 10 * u, y: 0)), lineWidth: gauge)

            // Still part: nut → pressed fret (or the whole string at rest).
            let stillEnd = vibrating ? x0 : sx
            var still = Path()
            still.move(to: CGPoint(x: geo.nutX, y: geo.stringY(s, atX: geo.nutX)))
            still.addLine(to: CGPoint(x: stillEnd, y: geo.stringY(s, atX: stillEnd)))
            strokeMetal(&ctx, path: still, string: s, gauge: gauge, wound: wound, dim: vibrating ? 0.72 : 1.0)

            // Saddle → bridge pin.
            var tail = Path()
            tail.move(to: CGPoint(x: sx, y: geo.stringY(s, atX: sx)))
            tail.addLine(to: CGPoint(x: pinX, y: geo.stringY(s, atX: sx)))
            ctx.stroke(tail, with: .color(FretboardPalette.metal(s, 0.9)), lineWidth: gauge)

            guard vibrating, let voice = sv else { continue }
            drawVibration(&ctx, voice: voice, x0: x0, x1: sx, amp: amp, gauge: gauge, wound: wound)
        }
    }

    private func strokeMetal(_ ctx: inout GraphicsContext, path: Path, string s: Int, gauge: CGFloat, wound: Bool, dim: Double) {
        ctx.stroke(path, with: .color(FretboardPalette.metal(s, 1.0 * dim, lift: -0.16)), style: StrokeStyle(lineWidth: gauge, lineCap: .butt))
        ctx.stroke(path.offsetBy(dx: 0, dy: -gauge * 0.16), with: .color(FretboardPalette.metal(s, 0.95 * dim, lift: 0.10)),
                   style: StrokeStyle(lineWidth: gauge * 0.56, lineCap: .butt))
        if wound {
            // Winding: fine alternating glints along the wrap wire.
            ctx.stroke(path, with: .color(Color.white.opacity(0.17 * dim)),
                       style: StrokeStyle(lineWidth: gauge * 0.9, lineCap: .butt, dash: [1.0 * geo.u, 1.5 * geo.u]))
        } else {
            ctx.stroke(path.offsetBy(dx: 0, dy: -gauge * 0.22), with: .color(Color.white.opacity(0.55 * dim)), lineWidth: max(0.5, gauge * 0.28))
        }
    }

    /// Plucked-string standing wave: y(ξ,t) = A · Σ hₖ(t) · sin(kπξ) · cos(k·ωt), with the pluck-point spectrum
    /// hₖ = sin(kπp) / k² and higher partials dying faster — so at t = 0 the string IS the plucked triangle.
    private func drawVibration(
        _ ctx: inout GraphicsContext, voice sv: StringVoice, x0: CGFloat, x1: CGFloat,
        amp: CGFloat, gauge: CGFloat, wound: Bool
    ) {
        let s = sv.pos.string
        let u = geo.u
        let segments = max(24, min(140, Int((x1 - x0) / (5.0 * u))))
        let pluckPoint = 0.80
        var h: [Double] = []
        var norm = 0.0
        for k in 1...5 {
            let kk = Double(k)
            let hk = sin(kk * Double.pi * pluckPoint) / (kk * kk) * exp(-sv.age * (kk - 1.0) * 1.5)
            h.append(hk)
            norm += abs(hk)
        }
        norm = max(norm, 0.0001)
        // Slow-motion visual frequency (real 82–660 Hz would alias at 120 Hz): higher notes shimmer faster.
        let visHz = 5.2 + Double(sv.midi - 40) * 0.115
        let phase = 2.0 * Double.pi * visHz * sv.age

        func curve(_ phaseOffset: Double) -> Path {
            var p = Path()
            for i in 0...segments {
                let xi = Double(i) / Double(segments)
                var d = 0.0
                for k in 1...5 {
                    let kk = Double(k)
                    d += h[k - 1] * sin(kk * Double.pi * xi) * cos(kk * (phase + phaseOffset))
                }
                let x = x0 + (x1 - x0) * CGFloat(xi)
                let y = geo.stringY(s, atX: x) + amp * CGFloat(d / norm)
                if i == 0 { p.move(to: CGPoint(x: x, y: y)) } else { p.addLine(to: CGPoint(x: x, y: y)) }
            }
            return p
        }

        // Motion-blur spindle: the envelope the eye sees on a real vibrating string.
        var spindle = Path()
        var lower: [CGPoint] = []
        for i in 0...segments {
            let xi = Double(i) / Double(segments)
            let e = amp * CGFloat(pow(sin(Double.pi * xi), 0.82))
            let x = x0 + (x1 - x0) * CGFloat(xi)
            let y = geo.stringY(s, atX: x)
            if i == 0 { spindle.move(to: CGPoint(x: x, y: y - e)) } else { spindle.addLine(to: CGPoint(x: x, y: y - e)) }
            lower.append(CGPoint(x: x, y: y + e))
        }
        for pt in lower.reversed() { spindle.addLine(to: pt) }
        spindle.closeSubpath()

        let level = Double(min(1.0, amp / (geo.spacingSaddle * 0.30)))
        let flash = 1.0 + 0.9 * exp(-sv.age / 0.09)
        var c = ctx
        c.blendMode = .plusLighter
        c.fill(spindle, with: .color(FretboardPalette.glow(s, min(0.30, (0.07 + 0.11 * level) * flash))))
        c.stroke(spindle, with: .color(FretboardPalette.glow(s, 0.10 * level * flash)), lineWidth: 5 * u)

        let main = curve(0)
        let ghostA = curve(2.0 * Double.pi / 3.0)
        let ghostB = curve(-2.0 * Double.pi / 3.0)
        let line = gauge + 0.5 * u
        // Stroboscopic ghosts, then phosphor glow, then the white-hot string itself.
        c.stroke(ghostA, with: .color(FretboardPalette.glow(s, 0.34)), style: StrokeStyle(lineWidth: line * 0.8, lineCap: .round, lineJoin: .round))
        c.stroke(ghostB, with: .color(FretboardPalette.glow(s, 0.24)), style: StrokeStyle(lineWidth: line * 0.8, lineCap: .round, lineJoin: .round))
        c.stroke(main, with: .color(FretboardPalette.glow(s, min(0.5, 0.11 * flash + 0.08 * level))),
                 style: StrokeStyle(lineWidth: line + 11 * u, lineCap: .round, lineJoin: .round))
        c.stroke(main, with: .color(FretboardPalette.glow(s, min(0.7, 0.24 * flash))),
                 style: StrokeStyle(lineWidth: line + 4.5 * u, lineCap: .round, lineJoin: .round))
        ctx.stroke(main, with: .color(FretboardPalette.glow(s, 1.0)), style: StrokeStyle(lineWidth: line, lineCap: .round, lineJoin: .round))
        ctx.stroke(main, with: .color(Color.white.opacity(0.80)), style: StrokeStyle(lineWidth: max(0.6, line * 0.45), lineCap: .round, lineJoin: .round))
        if wound {
            ctx.stroke(main, with: .color(FretboardPalette.metal(s, 0.30, lift: -0.2)),
                       style: StrokeStyle(lineWidth: line, lineCap: .butt, dash: [1.0 * u, 1.5 * u]))
        }
    }

    // MARK: 8 · Fret-contact gems + open-string labels

    private func drawGems(_ ctx: inout GraphicsContext) {
        let u = geo.u
        // Resting nut labels E A D G B e (the open-string gem ignites in place of the label).
        for s in 0..<6 {
            let pos = FretPosition(string: s, fret: 0)
            let c = geo.gemCenter(pos)
            let r = geo.gemRadius(pos) * 0.86
            let open = stringVoices[s].flatMap { $0.pos.fret == 0 ? $0 : nil }
            let g = open.map { gemLevel($0) } ?? 0
            if g < 0.5 {
                let rect = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
                ctx.fill(Path(ellipseIn: rect), with: .color(Color(red: 0.045, green: 0.047, blue: 0.066).opacity(0.94)))
                ctx.stroke(Path(ellipseIn: rect), with: .color(FretboardPalette.metal(s, 0.34)), lineWidth: 1.0 * u)
                let label = Text(FretboardPalette.stringNames[s])
                    .font(.system(size: max(7, r * 1.08), weight: .bold, design: .rounded))
                    .foregroundColor(Color.white.opacity(0.62))
                ctx.draw(label, at: c, anchor: .center)
            }
        }

        for sv in stringVoices {
            guard let sv = sv else { continue }
            let g = gemLevel(sv)
            if g < 0.03 { continue }
            let s = sv.pos.string
            let c = geo.gemCenter(sv.pos)
            let r = geo.gemRadius(sv.pos) * CGFloat(1.0 + 0.16 * exp(-sv.age / 0.07))

            var add = ctx
            add.blendMode = .plusLighter
            // Soft radial bloom.
            let bloomR = r * 3.4
            add.fill(Path(ellipseIn: CGRect(x: c.x - bloomR, y: c.y - bloomR, width: bloomR * 2, height: bloomR * 2)), with: .radialGradient(
                Gradient(stops: [
                    .init(color: FretboardPalette.glow(s, 0.62 * g), location: 0.0),
                    .init(color: FretboardPalette.glow(s, 0.22 * g), location: 0.42),
                    .init(color: FretboardPalette.glow(s, 0.0), location: 1.0)
                ]), center: c, startRadius: r * 0.5, endRadius: bloomR))
            // Pluck shock ring.
            if sv.age < 0.30 {
                let t = sv.age / 0.30
                let rr = r * CGFloat(1.0 + 2.4 * t)
                add.stroke(Path(ellipseIn: CGRect(x: c.x - rr, y: c.y - rr, width: rr * 2, height: rr * 2)),
                           with: .color(FretboardPalette.glow(s, (1.0 - t) * 0.75 * sv.velocity)), lineWidth: 2.2 * u * CGFloat(1.0 - t) + 0.6 * u)
            }
            // Velocity sparks bursting from the contact point.
            if sv.age < 0.62 {
                var rng = SplitMix64(state: sv.voiceID &* 0x9E3779B97F4A7C15 ^ 0xC0FFEE)
                let count = Int(8 + sv.velocity * 10)
                for _ in 0..<count {
                    let ang = rng.range(0, 2 * Double.pi)
                    let spd = rng.range(46, 170) * sv.velocity
                    let life = rng.range(0.22, 0.60)
                    let size = rng.range(0.9, 2.3)
                    if sv.age >= life { continue }
                    let f = sv.age / life
                    let travel = spd * life * (1.0 - (1.0 - f) * (1.0 - f))      // decelerating
                    let px = c.x + CGFloat(cos(ang) * travel) * u
                    let py = c.y + CGFloat(sin(ang) * travel * 0.82) * u
                    let pr = CGFloat(size * (1.0 - 0.5 * f)) * u
                    let a = (1.0 - f) * (1.0 - f)
                    add.fill(Path(ellipseIn: CGRect(x: px - pr * 2.4, y: py - pr * 2.4, width: pr * 4.8, height: pr * 4.8)),
                             with: .color(FretboardPalette.glow(s, 0.16 * a)))
                    add.fill(Path(ellipseIn: CGRect(x: px - pr, y: py - pr, width: pr * 2, height: pr * 2)),
                             with: .color(Color.white.opacity(0.92 * a)))
                }
            }

            // The gem: white-hot centre, string-coloured rim, crisp dark note name.
            let rect = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
            ctx.fill(Path(ellipseIn: rect.offsetBy(dx: 0, dy: 1.6 * u)), with: .color(Color.black.opacity(0.42 * g)))
            var gem = ctx
            gem.opacity = min(1.0, g * 1.5)
            gem.fill(Path(ellipseIn: rect), with: .radialGradient(
                Gradient(stops: [
                    .init(color: Color.white, location: 0.0),
                    .init(color: FretboardPalette.glow(s).opacity(1.0), location: 0.62),
                    .init(color: FretboardPalette.glow(s).opacity(1.0), location: 1.0)
                ]), center: CGPoint(x: c.x - r * 0.22, y: c.y - r * 0.28), startRadius: 0, endRadius: r * 1.25))
            gem.stroke(Path(ellipseIn: rect.insetBy(dx: 0.6 * u, dy: 0.6 * u)), with: .color(Color.white.opacity(0.92)), lineWidth: 1.2 * u)
            if r >= 6.0 {
                let name = FretboardPalette.pitchClassName(sv.midi)
                let fs = r * (name.count > 1 ? 0.98 : 1.20)
                let label = Text(name)
                    .font(.system(size: fs, weight: .heavy, design: .rounded))
                    .foregroundColor(FretboardPalette.ink)
                gem.draw(label, at: CGPoint(x: c.x, y: c.y - 0.2 * u), anchor: .center)
            }
        }
    }

    // MARK: 9 · LED horizon

    private func drawHorizon(_ ctx: inout GraphicsContext) {
        let u = geo.u
        let p = pulse
        let y = geo.railY
        let w = geo.size.width
        var c = ctx
        c.blendMode = .plusLighter
        let warm = Color(red: 1.0, green: 0.86, blue: 0.50)
        // Rail: bright over the neck, feathered at both ends.
        func rail(_ rect: CGRect, _ a: Double) {
            c.fill(Path(rect), with: .linearGradient(
                Gradient(stops: [
                    .init(color: warm.opacity(0), location: 0.0),
                    .init(color: warm.opacity(a), location: 0.07),
                    .init(color: warm.opacity(a), location: 0.93),
                    .init(color: warm.opacity(0), location: 1.0)
                ]), startPoint: CGPoint(x: 0, y: 0), endPoint: CGPoint(x: w, y: 0)))
        }
        rail(CGRect(x: 0, y: y - 1.5 * u, width: w, height: 3 * u), 0.17 + p * 0.72)
        if p > 0.03 {
            rail(CGRect(x: 0, y: y - 7 * u, width: w, height: 14 * u), p * 0.20)
            rail(CGRect(x: 0, y: y - 16 * u, width: w, height: 32 * u), p * 0.07)
        }
        // Per-note emitters where each ribbon is born.
        for sv in stringVoices {
            guard let sv = sv, sv.gate > 0.02 else { continue }
            let x = geo.laneX(sv.pos)
            let a = (0.55 + 0.9 * exp(-sv.age / 0.12)) * sv.gate * (0.6 + 0.4 * sv.velocity)
            let rw = (16 + 22 * CGFloat(exp(-sv.age / 0.12))) * u
            var flare = c
            flare.translateBy(x: x, y: y)
            flare.scaleBy(x: 1.0, y: 0.42)
            flare.fill(Path(ellipseIn: CGRect(x: -rw, y: -rw, width: rw * 2, height: rw * 2)), with: .radialGradient(
                Gradient(colors: [FretboardPalette.glow(sv.pos.string, min(1.0, 0.70 * a)), FretboardPalette.glow(sv.pos.string, 0)]),
                center: .zero, startRadius: 0, endRadius: rw))
            let hot = geo.ribbonWidth(sv.pos.fret) * 0.5 + 1.2 * u
            c.fill(Path(ellipseIn: CGRect(x: x - hot, y: y - 1.6 * u, width: hot * 2, height: 3.2 * u)),
                   with: .color(Color.white.opacity(min(1.0, 0.75 * a))))
        }
    }

    // MARK: 10 · Overlay (hero chord, voicing, neck zone, MIC pill)

    private var zoneLabel: String? {
        let ringing = stringVoices.compactMap { $0 }.filter { $0.gate > 0.3 }
        guard !ringing.isEmpty else { return nil }
        let fretted = ringing.filter { $0.pos.fret > 0 }
        if fretted.isEmpty { return "Open Strings" }
        let hasOpen = ringing.count > fretted.count
        if hand.lo <= 1 || (hand.lo <= 2 && hasOpen) { return "Open Position" }
        return "Frets \(hand.lo)–\(hand.lo + GuitarFingeringMapper.handSpan - 1)"
    }

    private func drawOverlay(_ ctx: inout GraphicsContext) {
        let u = geo.u
        // Scrim so type stays crisp over any light behind it.
        let scrim = CGRect(x: 0, y: 0, width: geo.size.width, height: 118 * u)
        ctx.fill(Path(scrim), with: .linearGradient(
            Gradient(colors: [FretboardPalette.obsidian.opacity(0.80), FretboardPalette.obsidian.opacity(0)]),
            startPoint: .zero, endPoint: CGPoint(x: 0, y: scrim.height)))

        let left = 24 * u
        let isHero = overlay.readout.count <= 7
        let heroSize = (isHero ? 44 : 22) * u
        let hero = ctx.resolve(Text(overlay.readout)
            .font(.system(size: heroSize, weight: .black, design: .rounded))
            .foregroundColor(FretboardPalette.gold))
        let heroSize2 = hero.measure(in: CGSize(width: geo.size.width, height: 200))
        let heroTop = 13 * u
        ctx.draw(hero, at: CGPoint(x: left, y: heroTop), anchor: .topLeading)

        // Voicing + zone sit to the right of a short hero ("D"), or below a long idle sentence.
        let sub = ctx.resolve(Text(overlay.subLabel)
            .font(.system(size: 13.5 * u, weight: .medium, design: .monospaced))
            .foregroundColor(Color.white.opacity(0.74)))
        let subSize = sub.measure(in: CGSize(width: geo.size.width, height: 100))
        var subOrigin = CGPoint(x: left + heroSize2.width + 16 * u, y: heroTop + 9 * u)
        var zoneOrigin = CGPoint(x: subOrigin.x, y: subOrigin.y + subSize.height + 6 * u)
        if !isHero {
            subOrigin = CGPoint(x: left, y: heroTop + heroSize2.height + 3 * u)
            zoneOrigin = CGPoint(x: left, y: subOrigin.y + subSize.height + 6 * u)
        }
        ctx.draw(sub, at: subOrigin, anchor: .topLeading)

        if let zone = zoneLabel {
            let zt = ctx.resolve(Text(zone.uppercased())
                .font(.system(size: 10 * u, weight: .heavy, design: .rounded))
                .kerning(1.1 * u)
                .foregroundColor(Color(red: 1.0, green: 0.90, blue: 0.66)))
            let zs = zt.measure(in: CGSize(width: 400 * u, height: 40))
            let padX = 8 * u, dot = 5 * u
            let pill = CGRect(x: zoneOrigin.x, y: zoneOrigin.y, width: zs.width + padX * 2 + dot + 5 * u, height: zs.height + 6 * u)
            ctx.fill(Path(roundedRect: pill, cornerRadius: pill.height / 2), with: .color(Color(red: 1.0, green: 0.80, blue: 0.45).opacity(0.13)))
            ctx.stroke(Path(roundedRect: pill, cornerRadius: pill.height / 2), with: .color(Color(red: 1.0, green: 0.84, blue: 0.55).opacity(0.42)), lineWidth: 1)
            ctx.fill(Path(ellipseIn: CGRect(x: pill.minX + padX, y: pill.midY - dot / 2, width: dot, height: dot)),
                     with: .color(Color(red: 1.0, green: 0.86, blue: 0.55)))
            ctx.draw(zt, at: CGPoint(x: pill.minX + padX + dot + 5 * u, y: pill.midY), anchor: .leading)
        }

        // Top-right pill: calm MIC level (solo) or the chart (jamming) — same roles as RousseauStageView.
        let right = geo.size.width - 22 * u
        let pillH = 24 * u
        let pillY = 18 * u
        if overlay.showMic {
            let live = overlay.micLevel > 0.08
            let barW = 56 * u
            let label = ctx.resolve(Text("MIC")
                .font(.system(size: 10 * u, weight: .bold, design: .monospaced))
                .foregroundColor(Color.white.opacity(0.60)))
            let ls = label.measure(in: CGSize(width: 200, height: 40))
            let dot = 7 * u
            let wTotal = 11 * u + dot + 7 * u + ls.width + 8 * u + barW + 12 * u
            let pill = CGRect(x: right - wTotal, y: pillY, width: wTotal, height: pillH)
            ctx.fill(Path(roundedRect: pill, cornerRadius: pillH / 2), with: .color(Color.black.opacity(0.50)))
            ctx.stroke(Path(roundedRect: pill, cornerRadius: pillH / 2), with: .color(Color.white.opacity(0.09)), lineWidth: 1)
            let green = Color(red: 0.22, green: 0.88, blue: 0.56)
            let dc = CGPoint(x: pill.minX + 11 * u + dot / 2, y: pill.midY)
            if live {
                ctx.fill(Path(ellipseIn: CGRect(x: dc.x - dot * 1.5, y: dc.y - dot * 1.5, width: dot * 3, height: dot * 3)), with: .radialGradient(
                    Gradient(colors: [green.opacity(0.55), green.opacity(0)]), center: dc, startRadius: 0, endRadius: dot * 1.5))
            }
            ctx.fill(Path(ellipseIn: CGRect(x: dc.x - dot / 2, y: dc.y - dot / 2, width: dot, height: dot)),
                     with: .color(live ? green : Color.white.opacity(0.28)))
            ctx.draw(label, at: CGPoint(x: dc.x + dot / 2 + 7 * u, y: pill.midY), anchor: .leading)
            let bar = CGRect(x: pill.maxX - 12 * u - barW, y: pill.midY - 2.5 * u, width: barW, height: 5 * u)
            ctx.fill(Path(roundedRect: bar, cornerRadius: 2.5 * u), with: .color(Color.white.opacity(0.13)))
            let fill = CGRect(x: bar.minX, y: bar.minY, width: max(3 * u, barW * CGFloat(max(0, min(1, overlay.micLevel)))), height: bar.height)
            ctx.fill(Path(roundedRect: fill, cornerRadius: 2.5 * u), with: .color(Color(red: 1.0, green: 0.82, blue: 0.36)))
        } else if let chart = overlay.chart {
            let tag = ctx.resolve(Text("CHART")
                .font(.system(size: 10 * u, weight: .bold, design: .monospaced))
                .foregroundColor(Color.white.opacity(0.5)))
            let body = ctx.resolve(Text(chart)
                .font(.system(size: 15 * u, weight: .heavy, design: .rounded))
                .foregroundColor(.white))
            let ts = tag.measure(in: CGSize(width: 200, height: 40))
            let bs = body.measure(in: CGSize(width: 400, height: 40))
            let wTotal = 13 * u + ts.width + 7 * u + bs.width + 13 * u
            let pill = CGRect(x: right - wTotal, y: pillY, width: wTotal, height: pillH)
            ctx.fill(Path(roundedRect: pill, cornerRadius: pillH / 2), with: .color(Color.black.opacity(0.50)))
            ctx.draw(tag, at: CGPoint(x: pill.minX + 13 * u, y: pill.midY), anchor: .leading)
            ctx.draw(body, at: CGPoint(x: pill.minX + 13 * u + ts.width + 7 * u, y: pill.midY), anchor: .leading)
        }
    }
}
