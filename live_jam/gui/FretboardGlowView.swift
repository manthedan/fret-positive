import SwiftUI

struct FretPosition: Equatable {
    /// 0 = low E2 … 5 = high E4
    let string: Int
    let fret: Int
}

@MainActor
final class GuitarFingeringMapper: ObservableObject {
    nonisolated static let openStringMidi: [Int] = [40, 45, 50, 55, 59, 64]
    nonisolated static let stringCount = 6
    nonisolated static let maxFret = 17
    nonisolated static let handSpan = 4

    struct Voice {
        let voiceID: UInt64
        let midi: Int
        var string: Int
        var fret: Int
        let onset: Double
        var release: Double?
        var ownsString: Bool
        var cluster: Int
        /// true when the pitch lies above fret 17 on the high E and is shown an octave lower.
        let octaveFolded: Bool
    }

    struct Hand {
        var lo: Int = 1
        var previousLo: Int = 1
        var movedAt: Double = -100
        var lastFrettedAt: Double = -100
    }

    var strumRevoiceWindowSec: Double = 0.09   // notes this close together are voiced as ONE chord shape
    var strumClusterMaxSec: Double = 0.16
    var handMemorySec: Double = 6.0

    private(set) var voices: [UInt64: Voice] = [:]
    private(set) var hand = Hand()
    /// Capo fret (0 = none). Nothing sounds behind it: it is every string's lowest fret and plays as its open string.
    private(set) var capo = 0

    private var clusterID = 0
    private var clusterStart: Double = -100
    private var clusterBaseHand = Hand()
    private var pitchMemory: [Int: (pos: FretPosition, at: Double)] = [:]
    private var lastZone: String?
    private var syncedVersion: UInt64?

    func reset() {
        syncedVersion = nil
        voices.removeAll()
        pitchMemory.removeAll()
        lastZone = nil
        hand = Hand(lo: capo + 1, previousLo: capo + 1)
        clusterBaseHand = hand
        clusterStart = -100
    }

    func position(for voiceID: UInt64) -> FretPosition? {
        guard let v = voices[voiceID] else { return nil }
        return FretPosition(string: v.string, fret: v.fret)
    }

    func neckZone(at t: Double) -> (label: String, sounding: Bool)? {
        let ringing = voices.values.filter { isRinging($0, at: t) }
        guard !ringing.isEmpty else { return lastZone.map { (label: $0, sounding: false) } }
        let fretted = ringing.filter { $0.fret > capo }
        let label: String
        if fretted.isEmpty {
            label = "Open Strings"
        } else if hand.lo <= capo + 1 || (hand.lo <= capo + 2 && ringing.count > fretted.count) {
            label = "Open Position"
        } else {
            label = "Frets \(hand.lo)–\(hand.lo + Self.handSpan - 1)"
        }
        lastZone = label
        return (label: label, sounding: true)
    }

    static func candidates(forMidi midi: Int, capo: Int = 0) -> [FretPosition] {
        var out: [FretPosition] = []
        for s in 0..<stringCount {
            let f = midi - openStringMidi[s]
            if f >= capo && f <= maxFret { out.append(FretPosition(string: s, fret: f)) }
        }
        return out
    }

    func sync(ribbons: [RisingGuitarRibbon], version: UInt64? = nil, capo newCapo: Int = 0, now: Double) {
        let clamped = max(0, min(Self.maxFret - Self.handSpan, newCapo))
        if clamped != capo {
            capo = clamped
            reset()
        }
        if let version, version == syncedVersion { return }
        syncedVersion = version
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
        while midi < Self.openStringMidi[0] + capo { midi += 12; folded = true }

        // A note can reach the app after one plucked later (each is backdated to its own pluck): that later note holds its string too.
        // Sorted, so the voicing never depends on dictionary order.
        let ringing = voices.values.filter { isRinging($0, at: max(t, $0.onset)) }.sorted { $0.voiceID < $1.voiceID }
        var provisional = ringing.filter {
            $0.cluster == clusterID && abs(t - $0.onset) <= strumRevoiceWindowSec && abs(t - clusterStart) <= strumClusterMaxSec
        }
        if provisional.count > 5 { provisional.removeAll() }
        if provisional.isEmpty {
            clusterID += 1
            clusterStart = t
            clusterBaseHand = hand
        } else {
            clusterStart = min(clusterStart, t)
        }
        let provisionalIDs = Set(provisional.map { $0.voiceID })
        let locked = ringing.filter { !provisionalIDs.contains($0.voiceID) }

        var notes: [(id: UInt64, midi: Int, current: FretPosition?)] = provisional.map {
            (id: $0.voiceID, midi: $0.midi, current: FretPosition(string: $0.string, fret: $0.fret))
        }
        notes.append((id: r.voiceID, midi: midi, current: nil))
        notes.sort { ($0.midi, $0.id) < ($1.midi, $1.id) }

        let base = clusterBaseHand
        let conf = confidence(at: t, hand: base)
        let solution = solve(notes: notes, locked: locked, hand: base, conf: conf, at: t)

        // An unplayable cluster has no one-note-per-string voicing: the newest note owns the string, its strum-mate hands it over.
        let owners = singleOwnerPerString(strings: solution.map { $0.string }, preferred: notes.firstIndex { $0.id == r.voiceID })

        var stolen = Set<Int>()
        for (i, n) in notes.enumerated() {
            let p = solution[i]
            if var v = voices[n.id] {
                v.string = p.string
                v.fret = p.fret
                v.ownsString = owners[i]
                voices[n.id] = v
            } else {
                voices[n.id] = Voice(
                    voiceID: n.id, midi: n.midi, string: p.string, fret: p.fret, onset: t,
                    release: r.releaseHostSec, ownsString: owners[i], cluster: clusterID, octaveFolded: folded
                )
            }
            pitchMemory[n.midi] = (pos: p, at: t)
            stolen.insert(p.string)
        }
        for l in locked where stolen.contains(l.string) {
            if l.onset > t {
                // Plucked after this note: it has already taken the string over.
                for n in notes where voices[n.id]?.string == l.string { voices[n.id]?.ownsString = false }
            } else {
                voices[l.voiceID]?.ownsString = false
            }
        }

        updateHand(from: base, cluster: solution, held: locked.filter { !stolen.contains($0.string) }, at: t)
    }

    private func updateHand(from base: Hand, cluster: [FretPosition], held: [Voice], at t: Double) {
        let clusterFrets = cluster.map { $0.fret }.filter { $0 > capo }
        guard !clusterFrets.isEmpty else { return }
        let allFrets = clusterFrets + held.map { $0.fret }.filter { $0 > capo }
        let lo = allFrets.min() ?? 1
        let hi = allFrets.max() ?? 1
        var newLo = base.lo
        let fits = lo >= newLo && hi <= newLo + Self.handSpan - 1
        if !fits {
            if clusterFrets.count >= 3 || hi - lo >= Self.handSpan - 1 {
                newLo = lo
            } else {
                if lo < newLo { newLo = lo }
                if hi > newLo + Self.handSpan - 1 { newLo = min(lo, hi - (Self.handSpan - 1)) }
            }
        }
        newLo = max(capo + 1, min(Self.maxFret - (Self.handSpan - 1), newLo))
        var h = hand
        if newLo != h.lo {
            h.previousLo = h.lo
            h.lo = newLo
            h.movedAt = t
        }
        h.lastFrettedAt = t
        hand = h
    }

    private func singleCost(_ p: FretPosition, midi: Int, hand h: Hand, conf: Double, at t: Double) -> Double {
        var c = 0.10 * Double(p.fret - capo)
        if p.fret == capo {
            let up = max(0.0, min(1.0, Double(h.lo - capo - 2) / 3.0))
            c += -0.55 + conf * up * (p.string <= 2 ? 0.8 : 1.7)
        }
        // A re-plucked pitch stays where it was (memory from earlier plucks only, never from this strum).
        if let mem = pitchMemory[midi], mem.pos == p, mem.at < clusterStart {
            c -= 0.8 * exp(-max(0, t - mem.at) / 6.0)
        }
        return c
    }

    private func solve(
        notes: [(id: UInt64, midi: Int, current: FretPosition?)],
        locked: [Voice], hand h: Hand, conf: Double, at t: Double
    ) -> [FretPosition] {
        let n = notes.count
        var options: [[(pos: FretPosition, cost: Double)]] = []
        for note in notes {
            var opts = Self.candidates(forMidi: note.midi, capo: capo).map { p -> (pos: FretPosition, cost: Double) in
                var c = singleCost(p, midi: note.midi, hand: h, conf: conf, at: t)
                if let cur = note.current, cur != p { c += 0.25 }
                return (pos: p, cost: c)
            }
            opts.sort { $0.cost < $1.cost }
            options.append(opts)
        }
        var lockedByString: [Int: Voice] = [:]
        for l in locked { lockedByString[l.string] = l }

        var best: [FretPosition] = options.map { $0.first?.pos ?? FretPosition(string: 5, fret: capo) }
        var bestCost = Double.infinity
        var chosen: [FretPosition] = []
        chosen.reserveCapacity(n)

        func shapeCost(_ picks: [FretPosition]) -> Double {
            var c = 0.0
            var used = Set<Int>()
            for p in picks { used.insert(p.string) }
            var frets: [Int] = picks.map { $0.fret }.filter { $0 > capo }
            var pairs: [(midi: Int, string: Int)] = []
            for (i, p) in picks.enumerated() { pairs.append((midi: notes[i].midi, string: p.string)) }
            for l in locked where !used.contains(l.string) {
                if l.fret > capo { frets.append(l.fret) }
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
                if aboveBarre > 3 { c += 1.5 * Double(aboveBarre - 3) }
            }
            for i in 0..<pairs.count {
                for j in (i + 1)..<max(i + 1, pairs.count) {
                    let a = pairs[i], b = pairs[j]
                    if (a.midi < b.midi && a.string > b.string) || (a.midi > b.midi && a.string < b.string) {
                        c += 0.8
                    }
                }
            }
            return c
        }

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
                if usedMask & bit != 0 { continue }
                var c = opt.cost
                if let owner = lockedByString[opt.pos.string] {
                    // Taking over a ringing string is a last resort, except stepwise motion: a legato hand-off, not a chord.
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
            for i in 0..<n { if let f = options[i].first { best[i] = f.pos } }
        }
        return best
    }
}

struct FretboardGeometry {
    static let fretCount = GuitarFingeringMapper.maxFret
    static let inlayFrets: [Int] = [3, 5, 7, 9, 12, 15]

    static let headerHeight: CGFloat = GlowStageHeader.height + 3
    /// The outer strings sit 2.5 spacings from the centre: 3.16 keeps a lit edge gem (radius ≤ 0.42) inside the binding.
    static let boardHalfInSpacings: CGFloat = 3.16

    let size: CGSize
    let u: CGFloat
    let headerY: CGFloat
    let railY: CGFloat
    let nutX: CGFloat
    let boardEndX: CGFloat
    let saddleX: CGFloat
    let openX: CGFloat
    let centerY: CGFloat
    let spacingNut: CGFloat
    let spacingSaddle: CGFloat
    let numbersY: CGFloat
    private let boardLen: CGFloat
    private let fretNorm: CGFloat

    init(size: CGSize, solo: Bool = false) {
        self.size = size
        let uu = min(size.width / 1200.0, size.height / 600.0)
        u = max(0.42, min(1.7, uu))
        headerY = min(Self.headerHeight + (solo ? SoloChordTrail.shelter : 0), size.height * 0.36)
        let boardBottom = size.height - 42 * u
        let boardShare: CGFloat = solo ? 0.30 : 0.415
        let minSky = max(54 * u, (size.height - headerY) * 0.28)
        railY = max(headerY + minSky, boardBottom - size.height * boardShare - 15 * u).rounded()
        nutX = 86 * u
        saddleX = size.width - 62 * u
        boardEndX = nutX + (saddleX - nutX) * 0.835
        openX = nutX - 30 * u
        let boardTop = railY + 15 * u
        centerY = (boardTop + boardBottom) * 0.5
        let boardHalfAtEnd = (boardBottom - boardTop) * 0.5
        spacingSaddle = boardHalfAtEnd / Self.boardHalfInSpacings
        spacingNut = spacingSaddle * 0.86
        numbersY = boardBottom + max(15, 21 * u)
        boardLen = boardEndX - nutX
        fretNorm = 1.0 - CGFloat(pow(2.0, -(Double(Self.fretCount) + 0.6) / 12.0))
    }

    static let fretRatioLUT: [CGFloat] = (0...fretCount).map { 1.0 - CGFloat(pow(2.0, -Double($0) / 12.0)) }

    func fretX(_ n: Int) -> CGFloat {
        if n <= 0 { return nutX }
        let frac = n <= Self.fretCount ? Self.fretRatioLUT[n] : 1.0 - CGFloat(pow(2.0, -Double(n) / 12.0))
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
        centerY + (2.5 - CGFloat(s)) * spacing(atX: x)
    }

    func boardHalf(atX x: CGFloat) -> CGFloat { spacing(atX: x) * Self.boardHalfInSpacings }
    func boardTop(atX x: CGFloat) -> CGFloat { centerY - boardHalf(atX: x) }
    func boardBottom(atX x: CGFloat) -> CGFloat { centerY + boardHalf(atX: x) }

    func gemCenter(_ p: FretPosition) -> CGPoint {
        if p.fret <= 0 { return CGPoint(x: openX, y: stringY(p.string, atX: nutX)) }
        let x = slotCenter(p.fret) + slotWidth(p.fret) * 0.10
        return CGPoint(x: x, y: stringY(p.string, atX: x))
    }

    func gemRadius(_ p: FretPosition) -> CGFloat {
        let sp = spacing(atX: p.fret <= 0 ? nutX : slotCenter(p.fret))
        return min(sp * 0.36, slotWidth(max(1, p.fret)) * 0.34)
    }

    func laneSpread(_ fret: Int) -> CGFloat {
        fret <= 0 ? 36 * u : slotWidth(fret) * 0.82
    }

    func laneX(_ p: FretPosition) -> CGFloat {
        slotCenter(p.fret) + (CGFloat(p.string) - 2.5) / 5.0 * laneSpread(p.fret)
    }

    func ribbonWidth(_ fret: Int) -> CGFloat {
        max(3.4 * u, min(11.0 * u, laneSpread(fret) / 5.0 * 0.74))
    }

    func clusterX(_ p: FretPosition) -> CGFloat {
        let laneGap = laneSpread(p.fret) / 5.0
        let gap = min(19 * u, max(laneGap * 1.25, 14 * u))
        let half = gap * 2.5
        let centre = min(size.width - 10 * u - half, max(10 * u + half, slotCenter(p.fret)))
        return centre + (CGFloat(p.string) - 2.5) * gap
    }

}

enum FretboardPalette {
    static let obsidian = Color(red: 8.0 / 255.0, green: 9.0 / 255.0, blue: 14.0 / 255.0)
    static let ink = Color(red: 0.10, green: 0.065, blue: 0.02)

    static let glowRGB: [(Double, Double, Double)] = [
        (1.00, 0.52, 0.22),
        (1.00, 0.64, 0.25),
        (1.00, 0.77, 0.32),
        (1.00, 0.88, 0.50),
        (0.80, 0.93, 1.00),
        (0.62, 0.84, 1.00)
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

    static func glowShade(_ s: Int, _ opacity: Double = 1.0) -> GraphicsContext.Shading {
        let c = glowRGB[max(0, min(5, s))]
        return .color(.sRGB, red: c.0, green: c.1, blue: c.2, opacity: opacity)
    }

    static func metalShade(_ s: Int, _ opacity: Double = 1.0, lift: Double = 0.0) -> GraphicsContext.Shading {
        let c = metalRGB[max(0, min(5, s))]
        return .color(.sRGB, red: min(1, c.0 + lift), green: min(1, c.1 + lift), blue: min(1, c.2 + lift), opacity: opacity)
    }

    fileprivate static let pitchClassNames = ["C", "C♯", "D", "E♭", "E", "F", "F♯", "G", "A♭", "A", "B♭", "B"]

    static func pitchClassName(_ midi: Int) -> String {
        pitchClassNames[((midi % 12) + 12) % 12]
    }
}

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

/// Glyph runs cached on a grid of font sizes, each with its measured box: a label is drawn from the grid size just below,
/// scaled by the remainder and placed where SwiftUI's own (rounded) box would have centred it.
@MainActor
fileprivate struct GemLabelCache {
    private struct Entry {
        let text: GraphicsContext.ResolvedText
        let size: CGSize
        let baseline: CGFloat
    }

    private var table: [Int: Entry] = [:]
    private var displayScale: CGFloat = 0
    private var colorScheme: ColorScheme?

    private static let stepsPerPoint: CGFloat = 8192
    private static let coarse = 256
    private static let limit = 4096

    private static let fontScale: [CGFloat] = FretboardPalette.pitchClassNames.map { $0.count > 1 ? 1.12 : 1.38 }

    private static func text(_ pitchClass: Int, size: CGFloat) -> Text {
        Text(FretboardPalette.pitchClassNames[pitchClass])
            .font(.system(size: size, weight: .heavy, design: .rounded))
            .foregroundColor(FretboardPalette.ink)
    }

    mutating func prepare(in ctx: GraphicsContext) {
        let environment = ctx.environment
        if environment.displayScale != displayScale || environment.colorScheme != colorScheme || table.count > Self.limit {
            table.removeAll(keepingCapacity: true)
            displayScale = environment.displayScale
            colorScheme = environment.colorScheme
        }
    }

    private mutating func entry(_ pitchClass: Int, _ step: Int, in ctx: GraphicsContext) -> Entry {
        let key = pitchClass << 32 | step
        if let hit = table[key] { return hit }
        let text = ctx.resolve(Self.text(pitchClass, size: CGFloat(step) / Self.stepsPerPoint))
        let room = CGSize(width: 4096, height: 4096)
        let box = text.measure(in: room)
        let made = Entry(text: text, size: box, baseline: text.firstBaseline(in: room))
        table[key] = made
        return made
    }

    mutating func draw(midi: Int, gemRadius radius: CGFloat, at point: CGPoint, in ctx: inout GraphicsContext) {
        let pc = ((midi % 12) + 12) % 12
        let size = radius * Self.fontScale[pc]
        guard size >= 1, size <= 256 else {
            ctx.draw(Self.text(pc, size: size), at: point, anchor: .center)
            return
        }
        let exact = size * Self.stepsPerPoint
        var lo = Int(exact) / Self.coarse * Self.coarse
        var width = Self.coarse
        var below = entry(pc, lo, in: ctx), above = entry(pc, lo + width, in: ctx)
        while below.size != above.size || below.baseline != above.baseline {
            guard width > 1 else {
                ctx.draw(Self.text(pc, size: size), at: point, anchor: .center)
                return
            }
            width /= 2
            let middle = entry(pc, lo + width, in: ctx)
            if exact >= CGFloat(lo + width) {
                lo += width
                below = middle
            } else {
                above = middle
            }
        }
        let k = exact / CGFloat(lo)
        let base = ctx.transform
        ctx.translateBy(x: point.x, y: point.y)
        ctx.scaleBy(x: k, y: k)
        ctx.draw(below.text, at: CGPoint(x: -below.size.width / (2 * k), y: (below.baseline - below.size.height / 2) / k - below.baseline),
                 anchor: .topLeading)
        ctx.transform = base
    }
}

@MainActor
final class FretboardSceneCache: ObservableObject {
    fileprivate let backdrop: StageBitmap
    fileprivate let instrument: StageBitmap
    fileprivate let litInstrument: StageBitmap
    fileprivate let stringShadows: StageBitmap
    fileprivate let nutLabels: StageBitmap
    fileprivate var paints: FretboardScene.Paints?
    fileprivate var labels = StageLabelCache()
    fileprivate var gemLabels = GemLabelCache()
    fileprivate var stringVoices: [FretboardScene.StringVoice?] = []
    fileprivate var mates: [Int: Int] = [:]
    fileprivate var ribbonShapes: [FretboardScene.RibbonShape] = []

    // Stops are rewritten in place: a gradient made from these arrays is consumed by its fill before the next write.
    private var stops2 = [Gradient.Stop](repeating: .init(color: .clear, location: 0), count: 2)
    private var stops3 = [Gradient.Stop](repeating: .init(color: .clear, location: 0), count: 3)
    private var stops4 = [Gradient.Stop](repeating: .init(color: .clear, location: 0), count: 4)

    fileprivate func gradient(_ a: Color, _ b: Color) -> Gradient {
        stops2[0] = .init(color: a, location: 0)
        stops2[1] = .init(color: b, location: 1)
        return Gradient(stops: stops2)
    }

    fileprivate func gradient(_ a: Color, _ b: Color, at middle: Double, _ c: Color) -> Gradient {
        stops3[0] = .init(color: a, location: 0)
        stops3[1] = .init(color: b, location: middle)
        stops3[2] = .init(color: c, location: 1)
        return Gradient(stops: stops3)
    }

    fileprivate func gradient(_ a: Color, _ b: Color, at first: Double, _ c: Color, at second: Double, _ d: Color) -> Gradient {
        stops4[0] = .init(color: a, location: 0)
        stops4[1] = .init(color: b, location: first)
        stops4[2] = .init(color: c, location: second)
        stops4[3] = .init(color: d, location: 1)
        return Gradient(stops: stops4)
    }

    private var glowMemo: [[Color?]] = Array(repeating: [], count: 7)
    private static let glowSteps = 1020
    fileprivate static let white = 6

    fileprivate func glow(_ string: Int, _ opacity: Double) -> Color {
        let s = max(0, min(Self.white, string))
        let step = min(Self.glowSteps, max(0, Int((opacity * Double(Self.glowSteps)).rounded())))
        if glowMemo[s].isEmpty { glowMemo[s] = Array(repeating: nil, count: Self.glowSteps + 1) }
        if let hit = glowMemo[s][step] { return hit }
        let c = s == Self.white ? (1.0, 1.0, 1.0) : FretboardPalette.glowRGB[s]
        let made = Color(.sRGB, red: c.0, green: c.1, blue: c.2, opacity: Double(step) / Double(Self.glowSteps))
        glowMemo[s][step] = made
        return made
    }

    init(colorSpace: CGColorSpace? = nil) {
        backdrop = StageBitmap(colorSpace: colorSpace)
        instrument = StageBitmap(colorSpace: colorSpace)
        litInstrument = StageBitmap(colorSpace: colorSpace)
        stringShadows = StageBitmap(colorSpace: colorSpace)
        nutLabels = StageBitmap(colorSpace: colorSpace)
    }
}

struct FretboardCanvas: View {
    let vis: RousseauVisualizerState
    let mapper: GuitarFingeringMapper
    let theme: StageTheme
    var ghost: GuitarShape? = nil
    var capo: Int = 0
    var solo: Bool = false

    @StateObject private var cache = FretboardSceneCache()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 120.0, paused: vis.previewHostTime != nil)) { timeline in
            Canvas { ctx, size in
                let _ = timeline.date
                guard size.width > 40, size.height > 80 else { return }
                let now = vis.hostTime
                mapper.sync(ribbons: vis.ribbons, version: vis.ribbonsVersion, capo: capo, now: now)
                var scene = FretboardScene(
                    geo: FretboardGeometry(size: size, solo: solo),
                    now: now,
                    ribbons: vis.ribbons,
                    voices: mapper.voices,
                    hand: mapper.hand,
                    pulseHost: vis.lastHorizonPulseHost,
                    pulseStrength: vis.lastHorizonPulseStrength,
                    theme: theme,
                    ghost: ghost,
                    capo: capo,
                    cache: cache
                )
                scene.draw(&ctx)
            }
        }
        .accessibilityHidden(true)
    }
}

struct FretboardGlowView: View {
    @ObservedObject var vm: JamStudioViewModel
    @ObservedObject var vis: RousseauVisualizerState

    @StateObject private var mapper = GuitarFingeringMapper()

    var body: some View {
        ZStack(alignment: .top) {
            FretboardCanvas(vis: vis, mapper: mapper, theme: vm.theme, ghost: ghostShape, capo: vm.capoFret,
                            solo: vm.phase == .soloMonitor)
                .glowStageTopBlend()
            GlowStageHeader(vm: vm, vis: vis, instrument: .fretboard, neckZone: {
                // Sync before the header reads the neck zone: it can never name a zone for a shape the canvas has not fingered.
                let now = vis.hostTime
                mapper.sync(ribbons: vis.ribbons, version: vis.ribbonsVersion, capo: vm.capoFret, now: now)
                return mapper.neckZone(at: now)
            })
            SoloChordTrail(vm: vm, vis: vis)
        }
        .glowStageFrame()
    }

    private var ghostShape: GuitarShape? {
        switch vm.phase {
        case .idle, .countingIn: return GuitarShapes.shape(for: vm.displayChordForGrip(vm.currentChord))
        default: return nil
        }
    }
}

@MainActor
struct FretboardScene {
    let geo: FretboardGeometry
    let now: Double
    let ribbons: [RisingGuitarRibbon]
    let voices: [UInt64: GuitarFingeringMapper.Voice]
    let hand: GuitarFingeringMapper.Hand
    let pulseHost: Double
    let pulseStrength: Double
    let theme: StageTheme
    let ghost: GuitarShape?
    let capo: Int
    let cache: FretboardSceneCache

    fileprivate struct StringVoice {
        let pos: FretPosition
        let midi: Int
        let age: Double
        let velocity: Double
        let gate: Double
        let voiceID: UInt64
        let column: CGFloat
    }

    private var energy: Double = 0
    private var energyX: CGFloat = 0

    init(
        geo: FretboardGeometry, now: Double, ribbons: [RisingGuitarRibbon],
        voices: [UInt64: GuitarFingeringMapper.Voice], hand: GuitarFingeringMapper.Hand,
        pulseHost: Double, pulseStrength: Double, theme: StageTheme,
        ghost: GuitarShape? = nil, capo: Int = 0, cache: FretboardSceneCache
    ) {
        self.geo = geo
        self.now = now
        self.ribbons = ribbons
        self.voices = voices
        self.hand = hand
        self.pulseHost = pulseHost
        self.pulseStrength = pulseStrength
        self.theme = theme
        self.ghost = ghost
        self.capo = max(0, min(FretboardGeometry.fretCount - 5, capo))
        self.cache = cache
    }

    private func isClustered(_ v: GuitarFingeringMapper.Voice) -> Bool {
        (cache.mates[v.cluster &* 32 &+ v.fret] ?? 1) >= (v.fret == 0 ? 3 : 2)
    }

    private func columnX(_ v: GuitarFingeringMapper.Voice) -> CGFloat {
        let pos = FretPosition(string: v.string, fret: v.fret)
        return isClustered(v) ? geo.clusterX(pos) : geo.laneX(pos)
    }

    private mutating func resolveStrings() {
        var weightSum = 0.0
        var xSum = 0.0
        cache.stringVoices.removeAll(keepingCapacity: true)
        for _ in 0..<6 { cache.stringVoices.append(nil) }
        cache.mates.removeAll(keepingCapacity: true)
        cache.mates.reserveCapacity(voices.count)
        for v in voices.values { cache.mates[v.cluster &* 32 &+ v.fret, default: 0] += 1 }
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
            let candidate = StringVoice(pos: pos, midi: v.midi, age: age, velocity: r.velocity, gate: gate, voiceID: r.voiceID,
                                        column: columnX(v))
            if let cur = cache.stringVoices[v.string] {
                if candidate.gate * (candidate.age < cur.age ? 2.0 : 1.0) > cur.gate * (cur.age < candidate.age ? 2.0 : 1.0) {
                    cache.stringVoices[v.string] = candidate
                }
            } else {
                cache.stringVoices[v.string] = candidate
            }
        }
        for sv in cache.stringVoices {
            guard let sv = sv else { continue }
            let w = sv.gate * sv.velocity * (0.35 + 0.65 * exp(-sv.age / 0.8))
            weightSum += w
            xSum += w * Double(sv.column)
        }
        energy = min(1.0, weightSum / 2.6)
        energyX = weightSum > 0.001 ? CGFloat(xSum / weightSum) : geo.size.width * 0.5
    }

    private var pulse: Double {
        let age = now - pulseHost
        return (age >= 0 && age < 0.26) ? exp(-age / 0.065) * pulseStrength : 0.0
    }

    fileprivate struct Paints {
        let size: CGSize
        let railY: CGFloat
        let headerY: CGFloat
        let style: JamStyle
        let guideNut: Path
        let guideOctave: Path
        let guides: Path
        let ribbonMask: Gradient
        let scrim: Gradient
        let bloom: Gradient
        let stubs: [Path]
        let tails: [Path]
        let winding: [CGFloat]

        init(geo: FretboardGeometry, theme: StageTheme) {
            size = geo.size
            railY = geo.railY
            headerY = geo.headerY
            style = theme.style
            let u = geo.u

            func column(_ n: Int, into p: inout Path) {
                let x = geo.fretX(n).rounded() + 0.5
                p.move(to: CGPoint(x: x, y: geo.railY))
                p.addLine(to: CGPoint(x: x, y: geo.headerY))
            }
            var nut = Path(), octave = Path(), others = Path()
            for n in 0...FretboardGeometry.fretCount {
                if n == 0 { column(n, into: &nut) } else if n == 12 { column(n, into: &octave) } else { column(n, into: &others) }
            }
            guideNut = nut
            guideOctave = octave
            guides = others

            let sky = geo.railY - geo.headerY
            let fadeLen = min(110 * u, sky * 0.40)
            let clear = Double(geo.headerY / geo.railY)
            let solid = Double((geo.headerY + fadeLen) / geo.railY)
            ribbonMask = Gradient(stops: [
                .init(color: Color.white.opacity(0.0), location: 0.0),
                .init(color: Color.white.opacity(0.0), location: clear),
                .init(color: Color.white.opacity(0.30), location: clear + (solid - clear) * 0.42),
                .init(color: Color.white.opacity(1.0), location: solid),
                .init(color: Color.white, location: 1.0)
            ])
            let solidH = geo.headerY * 0.94
            let scrimH = geo.headerY + sky * 0.34
            let obsidian = FretboardPalette.obsidian
            scrim = Gradient(stops: [
                .init(color: obsidian.opacity(0.98), location: 0.0),
                .init(color: obsidian.opacity(0.95), location: Double(solidH / scrimH)),
                .init(color: obsidian.opacity(0.0), location: 1.0)
            ])
            bloom = Gradient(stops: [
                .init(color: theme.glowA.opacity(0.115), location: 0.0),
                .init(color: theme.glowA.opacity(0.075), location: 0.42),
                .init(color: theme.glowA.opacity(0.022), location: 0.74),
                .init(color: theme.glowA.opacity(0.0), location: 1.0)
            ])

            let leftX = geo.nutX - 52 * u
            let sx = geo.saddleX
            let pinX = sx + 17 * u
            stubs = (0..<6).map { s in
                var p = Path()
                p.move(to: CGPoint(x: leftX, y: geo.stringY(s, atX: leftX)))
                p.addLine(to: CGPoint(x: geo.nutX, y: geo.stringY(s, atX: geo.nutX)))
                return p
            }
            tails = (0..<6).map { s in
                var p = Path()
                p.move(to: CGPoint(x: sx, y: geo.stringY(s, atX: sx)))
                p.addLine(to: CGPoint(x: pinX, y: geo.stringY(s, atX: sx)))
                return p
            }
            winding = [1.0 * u, 1.5 * u]
        }
    }

    private func currentPaints() -> Paints {
        if let p = cache.paints, p.size == geo.size, p.railY == geo.railY, p.headerY == geo.headerY, p.style == theme.style { return p }
        let made = Paints(geo: geo, theme: theme)
        cache.paints = made
        return made
    }

    private static let guideFade: [Gradient] = [0.10, 0.085, 0.045].map { Gradient(colors: [Color.white.opacity($0), Color.white.opacity(0)]) }
    private static let stubFade: [Gradient] = (0..<6).map { Gradient(colors: [FretboardPalette.metal($0, 0.0), FretboardPalette.metal($0, 0.85)]) }
    private static let gemFace: [Gradient] = (0..<6).map {
        Gradient(stops: [
            .init(color: Color.white, location: 0.0),
            .init(color: FretboardPalette.glow($0).opacity(1.0), location: 0.62),
            .init(color: FretboardPalette.glow($0).opacity(1.0), location: 1.0)
        ])
    }
    private static let clearWhite = Color.white.opacity(0)

    private func glowFade(_ s: Int, _ from: Double, _ to: Double) -> Gradient {
        cache.gradient(cache.glow(s, from), cache.glow(s, to))
    }

    mutating func draw(_ ctx: inout GraphicsContext) {
        resolveStrings()
        let paints = currentPaints()
        cache.labels.prepare(size: geo.size, layout: geo.railY, style: theme.style, in: ctx)
        cache.gemLabels.prepare(in: ctx)
        // One additive context for every light. It shares the canvas with `ctx`, so the draw order below is the landing order.
        var add = ctx
        add.blendMode = .plusLighter

        cache.backdrop.draw(in: &ctx, size: geo.size, bounds: CGRect(origin: .zero, size: geo.size),
                            style: theme.style, layout: geo.railY, paint: drawAtmosphere)
        drawAmbientLight(&add)
        drawStageGuides(&ctx, paints)
        drawHandSpill(&add)
        drawRibbons(&ctx, paints)
        drawRisingSparks(&add)
        drawHeaderScrim(&ctx, &add, paints)
        drawInstrument(&ctx)
        drawHandWindow(&add)
        drawLitCells(&add)
        drawStrings(&ctx, &add, paints)
        drawCapo(&ctx)
        drawGhostChord(&ctx)
        drawGems(&ctx, &add)
        drawHorizon(&add)
    }

    private func drawInstrument(_ ctx: inout GraphicsContext) {
        let top = max(0, geo.railY - 32 * geo.u)
        let bounds = CGRect(x: 0, y: top, width: geo.size.width, height: geo.size.height - top)
        let scale = ctx.environment.displayScale
        func patch(_ x: CGFloat, _ y: CGFloat, radius: CGFloat) -> CGRect {
            let r = CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2)
            return r.applying(CGAffineTransform(scaleX: scale, y: scale)).integral
                .applying(CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
        }
        var highlights = Path()
        var seen: UInt64 = 0
        func add(_ bit: Int, _ rect: @autoclosure () -> CGRect) {
            let mask: UInt64 = 1 << UInt64(bit)
            guard seen & mask == 0 else { return }
            seen |= mask
            highlights.addRect(rect())
        }
        for voice in cache.stringVoices {
            guard let v = voice, v.gate > 0.3, FretboardGeometry.inlayFrets.contains(v.pos.fret) else { continue }
            let f = v.pos.fret, string = v.pos.string
            let x = geo.slotCenter(f)
            add(f, patch(x, geo.numbersY, radius: max(13, 14 * geo.u)))
            if f == 12 {
                if (1...4).contains(string) {
                    let dy = geo.spacing(atX: x) * (string >= 3 ? -1 : 1)
                    add(string >= 3 ? 62 : 63, patch(x, geo.centerY + dy, radius: 9 * geo.u))
                }
            } else if string == 2 || string == 3 {
                add(32 + f, patch(x, geo.centerY, radius: 9 * geo.u))
            }
        }
        var normal = ctx
        if !highlights.isEmpty { normal.clip(to: highlights, options: .inverse) }
        cache.instrument.draw(in: &normal, size: geo.size, bounds: bounds, style: theme.style, layout: geo.railY, paint: { layer in
            drawBody(&layer)
            drawBoard(&layer, highlighted: false)
        })
        if !highlights.isEmpty {
            var lit = ctx
            lit.clip(to: highlights)
            cache.litInstrument.draw(in: &lit, size: geo.size, bounds: bounds, style: theme.style, layout: geo.railY, paint: { layer in
                drawBody(&layer)
                drawBoard(&layer, highlighted: true)
            })
        }
    }

    private var lamp: RGB { RGB(1.0, 0.86, 0.52).mix(theme.accentRGB, 0.55) }
    private var ember: RGB { RGB(1.0, 0.62, 0.27).mix(theme.accentRGB, 0.30) }

    private func drawAtmosphere(_ ctx: inout GraphicsContext) {
        let full = CGRect(origin: .zero, size: geo.size)
        ctx.fill(Path(full), with: .color(FretboardPalette.obsidian))
        let rail = Double(geo.railY / max(1, geo.size.height))
        ctx.fill(Path(full), with: .linearGradient(
            Gradient(stops: [
                .init(color: theme.baseTop.opacity(0.66), location: 0.0),
                .init(color: theme.baseTop.opacity(0.40), location: max(0.05, rail - 0.015)),
                .init(color: theme.baseBottom.opacity(0.46), location: min(0.95, rail + 0.065)),
                .init(color: theme.baseBottom.opacity(0.30), location: 1.0)
            ]),
            startPoint: .zero, endPoint: CGPoint(x: 0, y: geo.size.height)
        ))
    }

    private func drawAmbientLight(_ add: inout GraphicsContext) {
        let full = CGRect(origin: .zero, size: geo.size)
        let p = pulse
        let amount = 0.045 + 0.15 * energy + 0.14 * p
        let center = CGPoint(x: energyX * 0.55 + geo.size.width * 0.225, y: geo.railY)
        let radius = geo.size.width * (0.42 + 0.10 * energy)
        let warm = ember
        add.fill(Path(full), with: .radialGradient(
            cache.gradient(warm.color(opacity: amount),
                           warm.mix(RGB(1.0, 0.46, 0.20), 0.5).color(opacity: amount * 0.42), at: 0.34,
                           warm.mix(RGB(0.9, 0.40, 0.20), 0.6).color(opacity: 0.0)),
            center: center, startRadius: 0, endRadius: radius
        ))
    }

    private func drawStageGuides(_ ctx: inout GraphicsContext, _ paints: Paints) {
        let from = CGPoint(x: 0, y: geo.railY), to = CGPoint(x: 0, y: geo.headerY)
        ctx.stroke(paints.guideNut, with: .linearGradient(Self.guideFade[0], startPoint: from, endPoint: to), lineWidth: 1)
        ctx.stroke(paints.guides, with: .linearGradient(Self.guideFade[2], startPoint: from, endPoint: to), lineWidth: 1)
        ctx.stroke(paints.guideOctave, with: .linearGradient(Self.guideFade[1], startPoint: from, endPoint: to), lineWidth: 1)
    }

    private var handLo: CGFloat {
        let t = max(0.0, min(1.0, (now - hand.movedAt) / 0.24))
        let e = 1.0 - pow(1.0 - t, 3.0)
        return CGFloat(Double(hand.previousLo) + (Double(hand.lo) - Double(hand.previousLo)) * e)
    }

    private var handPresence: Double {
        let idle = now - hand.lastFrettedAt
        if idle < 0 { return 0 }
        let fretted = cache.stringVoices.contains { ($0?.pos.fret ?? 0) > 0 && ($0?.gate ?? 0) > 0.5 }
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

    private func drawHandSpill(_ add: inout GraphicsContext) {
        let a = handPresence
        guard a > 0.02 else { return }
        let (x0, x1) = handXRange
        let h = min(geo.railY * 0.62, geo.railY - geo.headerY)
        let rect = CGRect(x: x0, y: geo.railY - h, width: x1 - x0, height: h)
        add.fill(Path(rect), with: .linearGradient(
            cache.gradient(Color(.sRGB, red: 1.0, green: 0.80, blue: 0.52, opacity: 0.075 * a), Self.clearWhite),
            startPoint: CGPoint(x: 0, y: geo.railY), endPoint: CGPoint(x: 0, y: geo.railY - h)
        ))
    }

    private func drawHandWindow(_ add: inout GraphicsContext) {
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
        add.fill(path, with: .linearGradient(
            cache.gradient(Color(.sRGB, red: 1.0, green: 0.84, blue: 0.58, opacity: 0.15 * a),
                           Color(.sRGB, red: 1.0, green: 0.78, blue: 0.50, opacity: 0.06 * a), at: 0.5,
                           Color(.sRGB, red: 1.0, green: 0.84, blue: 0.58, opacity: 0.12 * a)),
            startPoint: CGPoint(x: 0, y: geo.boardTop(atX: x1)), endPoint: CGPoint(x: 0, y: geo.boardBottom(atX: x1))
        ))
        var sides = Path()
        sides.move(to: CGPoint(x: x0, y: geo.boardTop(atX: x0)))
        sides.addLine(to: CGPoint(x: x0, y: geo.boardBottom(atX: x0)))
        sides.move(to: CGPoint(x: x1, y: geo.boardTop(atX: x1)))
        sides.addLine(to: CGPoint(x: x1, y: geo.boardBottom(atX: x1)))
        add.stroke(sides, with: .color(.sRGB, red: 1.0, green: 0.86, blue: 0.60, opacity: 0.10 * a), lineWidth: 7 * u)
        let by = geo.boardBottom(atX: x1) + 7 * u
        var bracket = Path()
        bracket.move(to: CGPoint(x: x0 + 2 * u, y: by - 4 * u))
        bracket.addLine(to: CGPoint(x: x0 + 2 * u, y: by))
        bracket.addLine(to: CGPoint(x: x1 - 2 * u, y: by))
        bracket.addLine(to: CGPoint(x: x1 - 2 * u, y: by - 4 * u))
        add.stroke(bracket, with: .rgb(lamp, 0.20 * a),
                   style: StrokeStyle(lineWidth: 5 * u, lineCap: .round, lineJoin: .round))
        add.stroke(bracket, with: .rgb(lamp.mix(.white, 0.25), 0.85 * a),
                   style: StrokeStyle(lineWidth: 1.6 * u, lineCap: .round, lineJoin: .round))
    }

    private var riseSpeed: Double { Double(geo.railY - geo.headerY) / 1.5 }

    fileprivate struct RibbonShape {
        let string: Int
        let x: CGFloat
        let clustered: Bool
        let top: CGFloat
        let bottom: CGFloat
        let w0: CGFloat
        let wTail: CGFloat
        let fade: Double
        let tailDecay: Double
    }

    private func prepareRibbonShapes() {
        let railY = geo.railY
        let speed = riseSpeed
        cache.ribbonShapes.removeAll(keepingCapacity: true)
        cache.ribbonShapes.reserveCapacity(ribbons.count)
        for r in ribbons {
            guard let v = voices[r.voiceID] else { continue }
            let ageStart = now - r.onsetHostSec
            if ageStart <= 0 { continue }
            let ageEnd = r.releaseHostSec.map { max(0.0, now - $0) } ?? 0.0
            let yTop = railY - CGFloat(ageStart * speed)
            let yBottom = railY - CGFloat(ageEnd * speed)
            if yBottom <= -4 { continue }
            let clustered = isClustered(v)
            let w0 = geo.ribbonWidth(v.fret) * CGFloat(0.80 + 0.20 * r.velocity) * (clustered ? 0.82 : 1.0)
            let duration = max(0.001, ageStart - ageEnd)
            let tailDecay = 0.50 + 0.50 * exp(-duration / 1.1)
            cache.ribbonShapes.append(RibbonShape(
                string: v.string,
                x: columnX(v),
                clustered: clustered,
                top: min(yTop, yBottom - w0),
                bottom: yBottom,
                w0: w0,
                wTail: w0 * CGFloat(0.58 + 0.42 * tailDecay),
                fade: max(0.0, min(1.0, 1.0 - ageEnd / 2.4)) * (0.72 + 0.28 * r.velocity),
                tailDecay: tailDecay
            ))
        }
    }

    private func drawRibbons(_ ctx: inout GraphicsContext, _ paints: Paints) {
        let railY = geo.railY
        let u = geo.u
        prepareRibbonShapes()
        let shapes = cache.ribbonShapes
        if shapes.isEmpty { return }
        let stage = CGRect(x: 0, y: 0, width: geo.size.width, height: railY)
        ctx.drawLayer { layer in
            layer.clipToLayer { mask in
                mask.fill(Path(stage), with: .linearGradient(paints.ribbonMask, startPoint: .zero, endPoint: CGPoint(x: 0, y: railY)))
            }
            layer.drawLayer { g in
                g.addFilter(.blur(radius: 8 * u))
                g.blendMode = .plusLighter
                for sh in shapes {
                    let k: CGFloat = sh.clustered ? 0.46 : 1.0
                    let wide = ribbonPath(sh, top: sh.top - sh.w0 * 0.3, wTop: sh.w0 * 2.6 * k, wBottom: sh.wTail * 2.3 * k)
                    let a0 = CGPoint(x: sh.x, y: sh.top), a1 = CGPoint(x: sh.x, y: max(sh.top + 1, sh.bottom))
                    g.fill(wide, with: .linearGradient(
                        glowFade(sh.string, 0.56 * sh.fade, 0.34 * sh.fade * sh.tailDecay), startPoint: a0, endPoint: a1))
                }
            }
            layer.drawLayer { g in
                g.addFilter(.blur(radius: 2.6 * u))
                g.blendMode = .plusLighter
                for sh in shapes {
                    let k: CGFloat = sh.clustered ? 0.80 : 1.0
                    let near = ribbonPath(sh, top: sh.top - sh.w0 * 0.15, wTop: sh.w0 * 1.5 * k, wBottom: sh.wTail * 1.45 * k)
                    let a0 = CGPoint(x: sh.x, y: sh.top), a1 = CGPoint(x: sh.x, y: max(sh.top + 1, sh.bottom))
                    g.fill(near, with: .linearGradient(
                        glowFade(sh.string, 0.50 * sh.fade, 0.30 * sh.fade * sh.tailDecay), startPoint: a0, endPoint: a1))
                }
            }

            var hot = layer
            hot.blendMode = .plusLighter
            for sh in shapes {
                let s = sh.string
                let body = ribbonPath(sh, top: sh.top, wTop: sh.w0, wBottom: sh.wTail)
                let core = ribbonPath(sh, top: sh.top + sh.w0 * 0.20, wTop: sh.w0 * 0.46, wBottom: sh.wTail * 0.36)
                let a0 = CGPoint(x: sh.x, y: sh.top), a1 = CGPoint(x: sh.x, y: max(sh.top + 1, sh.bottom))
                layer.fill(body, with: .linearGradient(
                    glowFade(s, 1.0 * sh.fade, (0.62 + 0.32 * sh.tailDecay) * sh.fade), startPoint: a0, endPoint: a1))
                hot.fill(core, with: .linearGradient(
                    glowFade(FretboardSceneCache.white, 0.92 * sh.fade, 0.36 * sh.fade * sh.tailDecay), startPoint: a0, endPoint: a1))
                let headR = sh.w0 * 0.5
                let headX = sh.x
                let head = CGRect(x: headX - headR, y: sh.top, width: headR * 2, height: min(headR * 2, sh.bottom - sh.top))
                layer.fill(Path(ellipseIn: head), with: .white(0.80 * sh.fade))
                let glowR = sh.w0 * 2.0
                let hc = CGPoint(x: headX, y: sh.top + headR)
                layer.fill(Path(ellipseIn: CGRect(x: hc.x - glowR, y: hc.y - glowR, width: glowR * 2, height: glowR * 2)), with: .radialGradient(
                    glowFade(s, 0.30 * sh.fade, 0), center: hc, startRadius: 0, endRadius: glowR))
            }
        }
    }

    private func ribbonPath(_ sh: RibbonShape, top: CGFloat, wTop: CGFloat, wBottom: CGFloat) -> Path {
        let rT = wTop * 0.5, rB = wBottom * 0.5
        let b = max(sh.bottom, top + rT + rB)
        let yA = top + rT, yB = b - rB
        var p = Path()
        p.move(to: CGPoint(x: sh.x - rT, y: yA))
        p.addArc(center: CGPoint(x: sh.x, y: yA), radius: rT, startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false)
        p.addLine(to: CGPoint(x: sh.x + rB, y: yB))
        p.addArc(center: CGPoint(x: sh.x, y: yB), radius: rB, startAngle: .degrees(0), endAngle: .degrees(180), clockwise: false)
        p.closeSubpath()
        return p
    }

    private func drawRisingSparks(_ add: inout GraphicsContext) {
        let width = Double(geo.size.width)
        for r in ribbons {
            let age = now - r.onsetHostSec
            guard age > 0, age < 1.1, let v = voices[r.voiceID] else { continue }
            let xN = Double(columnX(v)) / width
            var rng = SplitMix64(state: r.voiceID &* 0x2545F4914F6CDD1D ^ r.onsetHostSec.bitPattern)
            let count = Int(5 + r.velocity * 6)
            for _ in 0..<count {
                let x0 = xN + rng.range(-0.004, 0.004)
                let yOffset = rng.range(0, 5)
                let vx = rng.range(-16, 16)
                let vy = rng.range(40, 120)
                let radius = rng.range(1.0, 2.6)
                let lifetime = rng.range(0.38, 1.05)
                let frac = age / lifetime
                if frac >= 1 { continue }
                let px = CGFloat(x0 * width) + CGFloat(vx * age) * geo.u
                let py = geo.railY - CGFloat(yOffset + vy * age - 26.0 * age * age) * geo.u
                if py < geo.headerY || py > geo.railY { continue }
                let alpha = (1.0 - frac) * (1.0 - frac) * Double(min(1.0, (py - geo.headerY) / (36 * geo.u)))
                let rad = CGFloat(radius * (1.0 - frac * 0.45)) * geo.u
                let dot = CGRect(x: px - rad, y: py - rad, width: rad * 2, height: rad * 2)
                add.fill(Path(ellipseIn: dot.insetBy(dx: -rad * 1.4, dy: -rad * 1.4)), with: FretboardPalette.glowShade(v.string, alpha * 0.13))
                add.fill(Path(ellipseIn: dot), with: FretboardPalette.glowShade(v.string, alpha * 0.80))
            }
        }
    }

    private func drawHeaderScrim(_ ctx: inout GraphicsContext, _ add: inout GraphicsContext, _ paints: Paints) {
        let w = geo.size.width
        let sky = geo.railY - geo.headerY
        let scrimH = geo.headerY + sky * 0.34
        ctx.fill(Path(CGRect(x: 0, y: 0, width: w, height: scrimH)), with: .linearGradient(
            paints.scrim, startPoint: .zero, endPoint: CGPoint(x: 0, y: scrimH)))
        let bloomR = max(w * 0.50, geo.railY * 0.9)
        let bloomC = CGPoint(x: w * 0.58, y: -bloomR * 0.42)
        add.fill(Path(ellipseIn: CGRect(x: bloomC.x - bloomR, y: bloomC.y - bloomR, width: bloomR * 2, height: bloomR * 2)), with: .radialGradient(
            paints.bloom, center: bloomC, startRadius: 0, endRadius: bloomR))
    }

    private func drawBody(_ ctx: inout GraphicsContext) {
        let u = geo.u
        let endX = geo.boardEndX
        let holeR = geo.boardHalf(atX: endX) * 0.80
        let hole = CGPoint(x: endX + holeR * 0.74, y: geo.centerY)
        let sheen = CGRect(x: 0, y: geo.railY + 4 * u, width: geo.size.width, height: geo.size.height - geo.railY)
        ctx.fill(Path(sheen), with: .radialGradient(
            Gradient(colors: [Color(red: 0.46, green: 0.30, blue: 0.15).opacity(0.24), Color(red: 0.3, green: 0.2, blue: 0.1).opacity(0)]),
            center: hole, startRadius: holeR * 0.9, endRadius: holeR * 2.2))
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

    private func drawBoard(_ ctx: inout GraphicsContext, highlighted: Bool) {
        let u = geo.u
        let x0 = geo.nutX, x1 = geo.boardEndX
        var board = Path()
        board.move(to: CGPoint(x: x0, y: geo.boardTop(atX: x0)))
        board.addLine(to: CGPoint(x: x1, y: geo.boardTop(atX: x1)))
        board.addQuadCurve(to: CGPoint(x: x1, y: geo.boardBottom(atX: x1)),
                           control: CGPoint(x: x1 + 9 * u, y: geo.centerY))
        board.addLine(to: CGPoint(x: x0, y: geo.boardBottom(atX: x0)))
        board.closeSubpath()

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
            g.fill(Path(CGRect(x: x0, y: topY, width: x1 - x0, height: (botY - topY) * 0.30)), with: .linearGradient(
                Gradient(colors: [Color.white.opacity(0.055), Color.white.opacity(0)]),
                startPoint: CGPoint(x: 0, y: topY), endPoint: CGPoint(x: 0, y: topY + (botY - topY) * 0.30)))
        }

        var edgeTop = Path()
        edgeTop.move(to: CGPoint(x: x0, y: geo.boardTop(atX: x0)))
        edgeTop.addLine(to: CGPoint(x: x1, y: geo.boardTop(atX: x1)))
        var edgeBot = Path()
        edgeBot.move(to: CGPoint(x: x0, y: geo.boardBottom(atX: x0)))
        edgeBot.addLine(to: CGPoint(x: x1, y: geo.boardBottom(atX: x1)))
        ctx.stroke(edgeTop, with: .color(Color(red: 0.86, green: 0.80, blue: 0.66).opacity(0.62)), lineWidth: 1.6 * u)
        ctx.stroke(edgeBot, with: .color(Color(red: 0.70, green: 0.64, blue: 0.52).opacity(0.45)), lineWidth: 1.6 * u)

        drawInlays(&ctx, dim: highlighted)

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

        let nutW = 8.5 * u
        let nt = geo.boardTop(atX: x0) - 2.5 * u, nb = geo.boardBottom(atX: x0) + 2.5 * u
        let nut = CGRect(x: x0 - nutW, y: nt, width: nutW, height: nb - nt)
        ctx.fill(Path(roundedRect: nut.offsetBy(dx: 2 * u, dy: 2 * u), cornerRadius: 2 * u), with: .color(Color.black.opacity(0.5)))
        ctx.fill(Path(roundedRect: nut, cornerRadius: 2 * u), with: .linearGradient(
            Gradient(colors: [
                Color(red: 0.99, green: 0.97, blue: 0.90), Color(red: 0.90, green: 0.86, blue: 0.75), Color(red: 0.74, green: 0.70, blue: 0.60)
            ]), startPoint: CGPoint(x: nut.minX, y: 0), endPoint: CGPoint(x: nut.maxX, y: 0)))
        ctx.stroke(Path(roundedRect: nut, cornerRadius: 2 * u), with: .color(Color.white.opacity(0.35)), lineWidth: 0.6 * u)

        drawFretNumbers(&ctx, lit: highlighted)
    }

    private func drawInlays(_ ctx: inout GraphicsContext, dim: Bool) {
        let u = geo.u
        for f in FretboardGeometry.inlayFrets {
            let cx = geo.slotCenter(f)
            let sp = geo.spacing(atX: cx)
            let r = min(6.4 * u, geo.slotWidth(f) * 0.17)
            let ys: [CGFloat] = f == 12 ? [geo.centerY - sp * 1.0, geo.centerY + sp * 1.0] : [geo.centerY]
            for y in ys {
                let rect = CGRect(x: cx - r, y: y - r, width: r * 2, height: r * 2)
                let c = CGPoint(x: cx, y: y)
                var ctx = ctx
                if dim { ctx.opacity = 0.16 }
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

    }

    private func drawFretNumbers(_ ctx: inout GraphicsContext, lit: Bool) {
        let u = geo.u
        for f in FretboardGeometry.inlayFrets {
            let text = Text("\(f)")
                .font(.system(size: max(11.5, 12.5 * u), weight: lit ? .heavy : .bold, design: .rounded))
                .foregroundColor(lit ? lamp.color : Color.white.opacity(0.72))
            ctx.draw(text, at: CGPoint(x: geo.slotCenter(f), y: geo.numbersY), anchor: .center)
        }
    }

    private func gemLevel(_ sv: StringVoice) -> Double {
        let attack = 0.45 * exp(-sv.age / 0.08)
        let sustain = sv.velocity * (0.60 + 0.26 * exp(-sv.age / 1.4))
        return min(1.0, sustain + attack) * sv.gate
    }

    private func drawLitCells(_ add: inout GraphicsContext) {
        for sv in cache.stringVoices {
            guard let sv = sv, sv.pos.fret > 0 else { continue }
            let g = gemLevel(sv)
            if g < 0.02 { continue }
            let s = sv.pos.string
            let xa = geo.fretX(sv.pos.fret - 1) + 2.5 * geo.u, xb = geo.fretX(sv.pos.fret) - 2.0 * geo.u
            let xm = (xa + xb) * 0.5
            let y = geo.stringY(s, atX: xm)
            let half = geo.spacing(atX: xm) * 0.5
            let cell = CGRect(x: xa, y: y - half, width: xb - xa, height: half * 2)
            add.fill(Path(roundedRect: cell, cornerRadius: 4 * geo.u), with: .radialGradient(
                cache.gradient(cache.glow(s, 0.34 * g), cache.glow(s, 0.10 * g), at: 0.55, cache.glow(s, 0.0)),
                center: CGPoint(x: xm, y: y), startRadius: 0, endRadius: cell.width * 0.62))
        }
    }

    private func amplitude(_ sv: StringVoice) -> CGFloat {
        let x0 = geo.fretX(sv.pos.fret)
        let full = geo.saddleX - geo.nutX
        let lenFactor = max(0.50, min(1.0, sqrt(Double((geo.saddleX - x0) / full))))
        let tau = FretboardPalette.sustainTau[sv.pos.string]
        let env = (0.26 + 0.74 * exp(-sv.age / tau)) * (1.0 - exp(-sv.age / 0.010))
        let peak = Double(geo.spacingSaddle) * 0.40 * lenFactor
        return CGFloat(peak * pow(sv.velocity, 0.7) * env * sv.gate)
    }

    private func drawStringShadows(_ ctx: inout GraphicsContext) {
        let u = geo.u
        ctx.drawLayer { sh in
            sh.addFilter(.blur(radius: 1.6 * u))
            for s in 0..<6 {
                var p = Path()
                p.move(to: CGPoint(x: geo.nutX, y: geo.stringY(s, atX: geo.nutX) + 3.4 * u))
                p.addLine(to: CGPoint(x: geo.boardEndX, y: geo.stringY(s, atX: geo.boardEndX) + 3.4 * u))
                sh.stroke(p, with: .color(Color.black.opacity(0.46)), lineWidth: FretboardPalette.gauge[s] * u + 0.8 * u)
            }
        }
    }

    private func drawStrings(_ ctx: inout GraphicsContext, _ add: inout GraphicsContext, _ paints: Paints) {
        let u = geo.u
        let leftX = geo.nutX - 52 * u
        let sx = geo.saddleX

        let shadowTop = geo.stringY(5, atX: geo.boardEndX) - 10 * u
        let shadowBottom = geo.stringY(0, atX: geo.boardEndX) + 17 * u
        cache.stringShadows.draw(
            in: &ctx, size: geo.size,
            bounds: CGRect(x: geo.nutX - 12 * u, y: shadowTop, width: geo.boardEndX - geo.nutX + 24 * u, height: shadowBottom - shadowTop),
            style: theme.style, layout: geo.railY, paint: drawStringShadows)

        for s in 0..<6 {
            let gauge = FretboardPalette.gauge[s] * u
            let wound = s <= 3
            let sv = cache.stringVoices[s]
            let amp: CGFloat = sv.map { amplitude($0) } ?? 0
            let vibrating = amp > 0.25 * u
            let x0: CGFloat = sv.map { geo.fretX($0.pos.fret) } ?? geo.nutX

            ctx.stroke(paints.stubs[s], with: .linearGradient(
                Self.stubFade[s], startPoint: CGPoint(x: leftX, y: 0), endPoint: CGPoint(x: geo.nutX - 10 * u, y: 0)), lineWidth: gauge)

            let stillEnd = vibrating ? x0 : sx
            var still = Path()
            still.move(to: CGPoint(x: geo.nutX, y: geo.stringY(s, atX: geo.nutX)))
            still.addLine(to: CGPoint(x: stillEnd, y: geo.stringY(s, atX: stillEnd)))
            strokeMetal(&ctx, path: still, string: s, gauge: gauge, wound: wound, dim: vibrating ? 0.72 : 1.0, winding: paints.winding)

            ctx.stroke(paints.tails[s], with: FretboardPalette.metalShade(s, 0.9), lineWidth: gauge)

            guard vibrating, let voice = sv else { continue }
            drawVibration(&ctx, &add, voice: voice, x0: x0, x1: sx, amp: amp, gauge: gauge, wound: wound, winding: paints.winding)
        }
    }

    private func strokeMetal(_ ctx: inout GraphicsContext, path: Path, string s: Int, gauge: CGFloat, wound: Bool, dim: Double, winding: [CGFloat]) {
        ctx.stroke(path, with: FretboardPalette.metalShade(s, 1.0 * dim, lift: -0.16), style: StrokeStyle(lineWidth: gauge, lineCap: .butt))
        let base = ctx.transform
        ctx.translateBy(x: 0, y: -gauge * 0.16)
        ctx.stroke(path, with: FretboardPalette.metalShade(s, 0.95 * dim, lift: 0.10), style: StrokeStyle(lineWidth: gauge * 0.56, lineCap: .butt))
        ctx.transform = base
        if wound {
            ctx.stroke(path, with: .white(0.17 * dim),
                       style: StrokeStyle(lineWidth: gauge * 0.9, lineCap: .butt, dash: winding))
        } else {
            ctx.translateBy(x: 0, y: -gauge * 0.22)
            ctx.stroke(path, with: .white(0.55 * dim), lineWidth: max(0.5, gauge * 0.28))
            ctx.transform = base
        }
    }

    private struct WavePoint {
        let fraction: CGFloat
        let envelope: CGFloat
        let harmonics: SIMD8<Double>
    }

    private struct WaveMesh {
        let points: [WavePoint]
        let spindle: Path
    }

    private static let waveMeshes: [WaveMesh] = (24...140).map { segments in
        let points: [WavePoint] = (0...segments).map { i in
            let xi = Double(i) / Double(segments)
            var spatial = SIMD8<Double>.zero
            for k in 1...5 { spatial[k - 1] = sin(Double(k) * Double.pi * xi) }
            return WavePoint(fraction: CGFloat(xi), envelope: CGFloat(pow(spatial[0], 0.82)), harmonics: spatial)
        }
        var spindle = Path()
        for (i, point) in points.enumerated() {
            let top = CGPoint(x: point.fraction, y: -point.envelope)
            if i == 0 { spindle.move(to: top) } else { spindle.addLine(to: top) }
        }
        for point in points.reversed() { spindle.addLine(to: CGPoint(x: point.fraction, y: point.envelope)) }
        spindle.closeSubpath()
        return WaveMesh(points: points, spindle: spindle)
    }

    private static let waveTolerance = 0.004
    private static let ghostSlack = 3.0
    private static let ghostSegments = 70

    /// Plucked-string standing wave: y(ξ,t) = A · Σ hₖ(t) · sin(kπξ) · cos(k·ωt), with the pluck-point spectrum
    /// hₖ = sin(kπp) / k² and higher partials dying faster — so at t = 0 the string IS the plucked triangle.
    private func drawVibration(
        _ ctx: inout GraphicsContext, _ add: inout GraphicsContext, voice sv: StringVoice, x0: CGFloat, x1: CGFloat,
        amp: CGFloat, gauge: CGFloat, wound: Bool, winding: [CGFloat]
    ) {
        let s = sv.pos.string
        let u = geo.u
        let segments = max(24, min(140, Int((x1 - x0) / (5.0 * u))))
        let pluckPoint = 0.80
        // Accumulated in locals and frozen below: a `var` captured by `curve` would be boxed on the heap.
        var partials = SIMD8<Double>.zero
        var sum = 0.0, bendSum = 0.0
        for k in 1...5 {
            let kk = Double(k)
            let hk = sin(kk * Double.pi * pluckPoint) / (kk * kk) * exp(-sv.age * (kk - 1.0) * 1.5)
            partials[k - 1] = hk
            sum += abs(hk)
            bendSum += kk * kk * abs(hk)
        }
        let h = partials
        let norm = max(sum, 0.0001)
        // A chord of a curve with second derivative y″ sags y″·Δξ²/8 below it, and here |y″| ≤ A·π²·Σ k²|hₖ|:
        // the fewest segments that stay within `tolerance` points of the true curve.
        let bend = Double(amp) * bendSum / norm
        func mesh(tolerance: Double, limit: Int) -> [WavePoint] {
            let needed = Int((Double.pi * (bend / (8.0 * tolerance)).squareRoot()).rounded(.up))
            return Self.waveMeshes[max(24, min(segments, limit, needed)) - 24].points
        }
        // Slow-motion visual frequency (real 82–660 Hz would alias at 120 Hz): higher notes shimmer faster.
        let visHz = 5.2 + Double(sv.midi - 40) * 0.115
        let phase = 2.0 * Double.pi * visHz * sv.age

        let y0 = geo.stringY(s, atX: x0), y1 = geo.stringY(s, atX: x1)
        let span = x1 - x0, rise = y1 - y0

        func curve(_ phaseOffset: Double, _ points: [WavePoint]) -> Path {
            var phaseCos = SIMD8<Double>.zero
            for k in 1...5 { phaseCos[k - 1] = cos(Double(k) * (phase + phaseOffset)) }
            let weights = h * phaseCos
            var p = Path()
            p.move(to: CGPoint(x: x0, y: y0))
            for point in points.dropFirst() {
                let terms = weights * point.harmonics
                let d = terms[0] + terms[1] + terms[2] + terms[3] + terms[4]
                p.addLine(to: CGPoint(x: x0 + span * point.fraction, y: y0 + rise * point.fraction + amp * CGFloat(d / norm)))
            }
            return p
        }

        let spindle = Self.waveMeshes[segments - 24].spindle
            .applying(CGAffineTransform(a: span, b: rise, c: 0, d: amp, tx: x0, ty: y0))
        let level = Double(min(1.0, amp / (geo.spacingSaddle * 0.30)))
        let flash = 1.0 + 0.9 * exp(-sv.age / 0.09)
        add.fill(spindle, with: FretboardPalette.glowShade(s, min(0.30, (0.07 + 0.11 * level) * flash)))
        add.stroke(spindle, with: FretboardPalette.glowShade(s, 0.10 * level * flash), lineWidth: 5 * u)

        let main = curve(0, mesh(tolerance: Self.waveTolerance, limit: 140))
        let faint = mesh(tolerance: Self.waveTolerance * Self.ghostSlack, limit: Self.ghostSegments)
        let ghostA = curve(2.0 * Double.pi / 3.0, faint)
        let ghostB = curve(-2.0 * Double.pi / 3.0, faint)
        let line = gauge + 0.5 * u
        add.stroke(ghostA, with: FretboardPalette.glowShade(s, 0.34), style: StrokeStyle(lineWidth: line * 0.8, lineCap: .round, lineJoin: .round))
        add.stroke(ghostB, with: FretboardPalette.glowShade(s, 0.24), style: StrokeStyle(lineWidth: line * 0.8, lineCap: .round, lineJoin: .round))
        add.stroke(main, with: FretboardPalette.glowShade(s, min(0.5, 0.11 * flash + 0.08 * level)),
                   style: StrokeStyle(lineWidth: line + 11 * u, lineCap: .round, lineJoin: .round))
        add.stroke(main, with: FretboardPalette.glowShade(s, min(0.7, 0.24 * flash)),
                   style: StrokeStyle(lineWidth: line + 4.5 * u, lineCap: .round, lineJoin: .round))
        ctx.stroke(main, with: FretboardPalette.glowShade(s, 1.0), style: StrokeStyle(lineWidth: line, lineCap: .round, lineJoin: .round))
        ctx.stroke(main, with: .white(0.80), style: StrokeStyle(lineWidth: max(0.6, line * 0.45), lineCap: .round, lineJoin: .round))
        if wound {
            ctx.stroke(main, with: FretboardPalette.metalShade(s, 0.30, lift: -0.2),
                       style: StrokeStyle(lineWidth: line, lineCap: .butt, dash: winding))
        }
    }

    private func ghostFret(_ shapeFret: Int) -> Int { shapeFret + capo }

    private func drawCapo(_ ctx: inout GraphicsContext) {
        guard capo > 0 else { return }
        let u = geo.u
        let x = geo.slotCenter(capo) + geo.slotWidth(capo) * 0.16
        let w = min(11 * u, geo.slotWidth(capo) * 0.24)
        let t = geo.boardTop(atX: x) - 4 * u, b = geo.boardBottom(atX: x) + 4 * u
        let bar = CGRect(x: x - w / 2, y: t, width: w, height: b - t)
        ctx.fill(Path(roundedRect: bar.offsetBy(dx: 2.2 * u, dy: 2.6 * u), cornerRadius: w / 2), with: .color(Color.black.opacity(0.50)))
        ctx.fill(Path(roundedRect: bar, cornerRadius: w / 2), with: .linearGradient(
            Gradient(colors: [Color(red: 0.34, green: 0.33, blue: 0.36), Color(red: 0.10, green: 0.10, blue: 0.12), Color(red: 0.20, green: 0.19, blue: 0.22)]),
            startPoint: CGPoint(x: bar.minX, y: 0), endPoint: CGPoint(x: bar.maxX, y: 0)))
        ctx.stroke(Path(roundedRect: bar.insetBy(dx: 0.5 * u, dy: 0.5 * u), cornerRadius: w / 2),
                   with: .color(lamp.color.opacity(0.62)), lineWidth: 1.1 * u)
        ctx.fill(Path(roundedRect: CGRect(x: bar.minX + w * 0.24, y: t + 4 * u, width: max(1, w * 0.16), height: (b - t) - 8 * u), cornerRadius: w * 0.08),
                 with: .color(Color.white.opacity(0.20)))
        let tag = Text("CAPO \(capo)")
            .font(.system(size: max(9.5, 9.5 * u), weight: .heavy, design: .rounded))
            .foregroundColor(lamp.color.opacity(0.96))
        ctx.draw(tag, at: CGPoint(x: x, y: geo.numbersY), anchor: .center)
    }

    private var ghostStrings: (open: Set<Int>, muted: Set<Int>) {
        guard let shape = ghost, shape.frets.count == 6, ribbons.isEmpty else { return ([], []) }
        var open = Set<Int>(), muted = Set<Int>()
        for s in 0..<6 {
            if shape.frets[s] < 0 { muted.insert(s) } else if shape.frets[s] == 0, capo == 0 { open.insert(s) }
        }
        return (open, muted)
    }

    private func drawGhostChord(_ ctx: inout GraphicsContext) {
        guard let shape = ghost, shape.frets.count == 6, ribbons.isEmpty else { return }
        let u = geo.u
        let breath = 0.90 + 0.10 * sin(now * 1.7)
        let amber = lamp
        var add = ctx
        add.blendMode = .plusLighter
        for s in 0..<6 {
            let shapeFret = shape.frets[s]
            guard shapeFret >= 0 else { continue }
            let fret = ghostFret(shapeFret)
            guard fret <= FretboardGeometry.fretCount else { continue }
            let isRoot = shape.rootStrings.contains(s)
            let pos = FretPosition(string: s, fret: fret)
            let c = geo.gemCenter(pos)
            if shapeFret == 0 {
                let onCapo = capo > 0
                let cc = onCapo ? CGPoint(x: geo.slotCenter(capo) + geo.slotWidth(capo) * 0.16, y: geo.stringY(s, atX: geo.slotCenter(capo))) : c
                let r = onCapo ? geo.gemRadius(pos) * 0.62 : geo.gemRadius(pos) * 0.86 + 2.4 * u
                let ring = Path(ellipseIn: CGRect(x: cc.x - r, y: cc.y - r, width: r * 2, height: r * 2))
                if onCapo { ctx.fill(ring, with: .color(amber.color.opacity(0.72 * breath))) }
                ctx.stroke(ring, with: .color(amber.mix(.white, 0.18).color.opacity((isRoot ? 1.0 : 0.92) * breath)), lineWidth: (isRoot ? 2.4 : 2.0) * u)
                add.stroke(ring, with: .color(amber.color.opacity(0.26 * breath)), lineWidth: 5.5 * u)
                continue
            }
            let r = geo.gemRadius(pos)
            let rect = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
            add.fill(Path(ellipseIn: rect.insetBy(dx: -r * 0.9, dy: -r * 0.9)), with: .radialGradient(
                Gradient(colors: [amber.color.opacity(0.46 * breath), amber.color.opacity(0.0)]),
                center: c, startRadius: r * 0.4, endRadius: r * 1.9))
            ctx.fill(Path(ellipseIn: rect), with: .color(Color(red: 0.07, green: 0.05, blue: 0.035).opacity(0.78)))
            ctx.fill(Path(ellipseIn: rect), with: .color(amber.color.opacity((isRoot ? 0.46 : 0.30) * breath)))
            ctx.stroke(Path(ellipseIn: rect.insetBy(dx: 0.8 * u, dy: 0.8 * u)),
                       with: .color(amber.mix(.white, 0.18).color.opacity((isRoot ? 1.0 : 0.94) * breath)), lineWidth: (isRoot ? 2.4 : 2.0) * u)
            if r >= 5.0 {
                let name = FretboardPalette.pitchClassName(GuitarFingeringMapper.openStringMidi[s] + fret)
                let label = Text(name)
                    .font(.system(size: r * (name.count > 1 ? 1.06 : 1.30), weight: .heavy, design: .rounded))
                    .foregroundColor(amber.mix(.white, 0.72).color)
                ctx.draw(label, at: CGPoint(x: c.x, y: c.y - 0.2 * u), anchor: .center)
            }
        }
    }

    private var nutLabelRadius: CGFloat { geo.gemRadius(FretPosition(string: 0, fret: 0)) * 0.86 }

    private func drawNutLabel(_ ctx: inout GraphicsContext, string s: Int, ghostOpen: Bool, ghostMuted: Bool, cached: Bool) {
        let c = geo.gemCenter(FretPosition(string: s, fret: 0))
        let r = nutLabelRadius
        let rect = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
        ctx.fill(Path(ellipseIn: rect), with: .color(.sRGB, red: 0.045, green: 0.047, blue: 0.066, opacity: 0.94))
        if ghostOpen { ctx.fill(Path(ellipseIn: rect), with: .rgb(lamp, 0.22)) }
        ctx.stroke(Path(ellipseIn: rect), with: FretboardPalette.metalShade(s, ghostMuted ? 0.20 : 0.34), lineWidth: 1.0 * geo.u)
        func label() -> Text {
            Text(ghostMuted ? "×" : FretboardPalette.stringNames[s])
                .font(.system(size: max(7.5, r * (ghostMuted ? 1.3 : 1.12)), weight: ghostOpen ? .heavy : .bold, design: .rounded))
                .foregroundColor(ghostOpen ? lamp.mix(.white, 0.72).color : Color.white.opacity(ghostMuted ? 0.50 : 0.70))
        }
        if cached {
            ctx.draw(cache.labels.resolved(s + (ghostOpen ? 8 : 0) + (ghostMuted ? 16 : 0), in: ctx, label), at: c, anchor: .center)
        } else {
            ctx.draw(label(), at: c, anchor: .center)
        }
    }

    private func drawRestingNutLabels(_ ctx: inout GraphicsContext) {
        for s in 0..<6 { drawNutLabel(&ctx, string: s, ghostOpen: false, ghostMuted: false, cached: false) }
    }

    private func drawNutLabels(_ ctx: inout GraphicsContext) {
        func igniting(_ s: Int) -> Bool {
            guard let sv = cache.stringVoices[s], sv.pos.fret == 0 else { return false }
            return gemLevel(sv) >= 0.5
        }
        let ghosted = ghostStrings
        guard ghosted.open.isEmpty, ghosted.muted.isEmpty else {
            for s in 0..<6 where !igniting(s) {
                drawNutLabel(&ctx, string: s, ghostOpen: ghosted.open.contains(s), ghostMuted: ghosted.muted.contains(s), cached: true)
            }
            return
        }
        let pad = nutLabelRadius + 3 * geo.u
        let top = geo.gemCenter(FretPosition(string: 5, fret: 0)).y - pad
        let bottom = geo.gemCenter(FretPosition(string: 0, fret: 0)).y + pad
        let bounds = CGRect(x: geo.openX - pad, y: top, width: pad * 2, height: bottom - top)
        var holes = Path()
        for s in 0..<6 where igniting(s) {
            let c = geo.gemCenter(FretPosition(string: s, fret: 0))
            holes.addRect(CGRect(x: c.x - pad, y: c.y - pad, width: pad * 2, height: pad * 2))
        }
        if holes.isEmpty {
            cache.nutLabels.draw(in: &ctx, size: geo.size, bounds: bounds, style: theme.style, layout: geo.railY, paint: drawRestingNutLabels)
        } else {
            var clipped = ctx
            clipped.clip(to: holes, options: .inverse)
            cache.nutLabels.draw(in: &clipped, size: geo.size, bounds: bounds, style: theme.style, layout: geo.railY, paint: drawRestingNutLabels)
        }
    }

    private func drawGems(_ ctx: inout GraphicsContext, _ add: inout GraphicsContext) {
        let u = geo.u
        drawNutLabels(&ctx)

        var gem = ctx
        for sv in cache.stringVoices {
            guard let sv = sv else { continue }
            let g = gemLevel(sv)
            if g < 0.03 { continue }
            let s = sv.pos.string
            let c = geo.gemCenter(sv.pos)
            let r = geo.gemRadius(sv.pos) * CGFloat(1.0 + 0.16 * exp(-sv.age / 0.07))

            let bloomR = r * 3.4
            add.fill(Path(ellipseIn: CGRect(x: c.x - bloomR, y: c.y - bloomR, width: bloomR * 2, height: bloomR * 2)), with: .radialGradient(
                cache.gradient(cache.glow(s, 0.62 * g), cache.glow(s, 0.22 * g), at: 0.42, cache.glow(s, 0.0)),
                center: c, startRadius: r * 0.5, endRadius: bloomR))
            if sv.age < 0.30 {
                let t = sv.age / 0.30
                let rr = r * CGFloat(1.0 + 2.4 * t)
                add.stroke(Path(ellipseIn: CGRect(x: c.x - rr, y: c.y - rr, width: rr * 2, height: rr * 2)),
                           with: FretboardPalette.glowShade(s, (1.0 - t) * 0.75 * sv.velocity), lineWidth: 2.2 * u * CGFloat(1.0 - t) + 0.6 * u)
            }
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
                    let travel = spd * life * (1.0 - (1.0 - f) * (1.0 - f))
                    let px = c.x + CGFloat(cos(ang) * travel) * u
                    let py = c.y + CGFloat(sin(ang) * travel * 0.82) * u
                    let pr = CGFloat(size * (1.0 - 0.5 * f)) * u
                    let a = (1.0 - f) * (1.0 - f)
                    add.fill(Path(ellipseIn: CGRect(x: px - pr * 2.4, y: py - pr * 2.4, width: pr * 4.8, height: pr * 4.8)),
                             with: FretboardPalette.glowShade(s, 0.16 * a))
                    add.fill(Path(ellipseIn: CGRect(x: px - pr, y: py - pr, width: pr * 2, height: pr * 2)),
                             with: .white(0.92 * a))
                }
            }

            let rect = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
            ctx.fill(Path(ellipseIn: rect.offsetBy(dx: 0, dy: 1.6 * u)), with: .black(0.42 * g))
            gem.opacity = min(1.0, g * 1.5)
            gem.fill(Path(ellipseIn: rect), with: .radialGradient(
                Self.gemFace[max(0, min(5, s))], center: CGPoint(x: c.x - r * 0.22, y: c.y - r * 0.28), startRadius: 0, endRadius: r * 1.25))
            gem.stroke(Path(ellipseIn: rect.insetBy(dx: 0.6 * u, dy: 0.6 * u)), with: .white(0.92), lineWidth: 1.2 * u)
            if r >= 5.0 {
                cache.gemLabels.draw(midi: sv.midi, gemRadius: r, at: CGPoint(x: c.x, y: c.y - 0.2 * u), in: &gem)
            }
        }
    }

    private func drawHorizon(_ add: inout GraphicsContext) {
        let u = geo.u
        let p = pulse
        let y = geo.railY
        let w = geo.size.width
        let warm = lamp
        let clear = warm.color(opacity: 0)
        func rail(_ rect: CGRect, _ a: Double) {
            let lit = warm.color(opacity: a)
            add.fill(Path(rect), with: .linearGradient(
                cache.gradient(clear, lit, at: 0.07, lit, at: 0.93, clear), startPoint: CGPoint(x: 0, y: 0), endPoint: CGPoint(x: w, y: 0)))
        }
        rail(CGRect(x: 0, y: y - 1.5 * u, width: w, height: 3 * u), 0.17 + p * 0.72)
        if p > 0.03 {
            rail(CGRect(x: 0, y: y - 7 * u, width: w, height: 14 * u), p * 0.20)
            rail(CGRect(x: 0, y: y - 16 * u, width: w, height: 32 * u), p * 0.07)
        }
        var flare = add
        let flareBase = flare.transform
        for sv in cache.stringVoices {
            guard let sv = sv, sv.gate > 0.02 else { continue }
            let x = sv.column
            let a = (0.55 + 0.9 * exp(-sv.age / 0.12)) * sv.gate * (0.6 + 0.4 * sv.velocity)
            let rw = (13 + 18 * CGFloat(exp(-sv.age / 0.12))) * u
            flare.transform = flareBase
            flare.translateBy(x: x, y: y)
            flare.scaleBy(x: 1.0, y: 0.42)
            flare.fill(Path(ellipseIn: CGRect(x: -rw, y: -rw, width: rw * 2, height: rw * 2)), with: .radialGradient(
                glowFade(sv.pos.string, min(1.0, 0.70 * a), 0), center: .zero, startRadius: 0, endRadius: rw))
            let hot = geo.ribbonWidth(sv.pos.fret) * 0.5 + 1.2 * u
            add.fill(Path(ellipseIn: CGRect(x: x - hot, y: y - 1.6 * u, width: hot * 2, height: 3.2 * u)),
                     with: .white(min(1.0, 0.75 * a)))
        }
    }
}
