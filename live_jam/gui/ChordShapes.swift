import SwiftUI

// MARK: - Chord Typography
//
// Chords are typeset the way a good lead sheet does it: a big root letter, a snug superscript accidental,
// a smaller quality suffix and a quieter slash bass — so "F♯m7/A" reads at a glance from across the room.

struct ChordParts: Equatable {
    let root: String
    let accidental: String
    let suffix: String
    let bass: String

    init(_ label: String) {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        var main = trimmed
        var bassRaw = ""
        if let slash = trimmed.lastIndex(of: "/") {
            let after = String(trimmed[trimmed.index(after: slash)...])
            if let c = after.first, "ABCDEFGabcdefg".contains(c) {
                main = String(trimmed[..<slash])
                bassRaw = after
            }
        }
        var chars = Array(main)
        var r = ""
        var acc = ""
        if let first = chars.first {
            r = String(first).uppercased()
            chars.removeFirst()
            if let second = chars.first, second == "#" || second == "♯" {
                acc = "♯"; chars.removeFirst()
            } else if let second = chars.first, second == "b" || second == "♭" {
                acc = "♭"; chars.removeFirst()
            }
        }
        root = r
        accidental = acc
        suffix = ChordParts.prettySuffix(String(chars))
        bass = ChordParts.prettyNote(bassRaw)
    }

    static func prettyNote(_ s: String) -> String {
        guard let first = s.first else { return "" }
        var out = String(first).uppercased()
        let rest = s.dropFirst()
        if rest.hasPrefix("#") || rest.hasPrefix("♯") { out += "♯" }
        else if rest.hasPrefix("b") || rest.hasPrefix("♭") { out += "♭" }
        return out
    }

    static func prettySuffix(_ s: String) -> String {
        var out = s
        for d in ["13", "11", "9", "5"] {
            out = out.replacingOccurrences(of: "b\(d)", with: "♭\(d)")
            out = out.replacingOccurrences(of: "#\(d)", with: "♯\(d)")
        }
        return out
    }

    /// Plain single-line spelling with real accidentals ("F♯m7/A").
    var plain: String {
        root + accidental + suffix + (bass.isEmpty ? "" : "/" + bass)
    }
}

struct ChordGlyph: View {
    let label: String
    let size: CGFloat
    var design: Font.Design = .rounded
    var weight: Font.Weight = .bold
    var color: Color = .white
    var bassColor: Color? = nil
    /// How far a long symbol ("Cmaj7♯11") may shrink to stay on one line.
    var minScale: CGFloat = 0.35

    var body: some View {
        let p = ChordParts(label)
        // Small glyphs (chart pills) need proportionally larger suffixes to stay readable, and the
        // mid-size NEXT chords carry a heavier, slightly larger quality than the hero so "m7" / "♯11"
        // still reads from three metres: `A` and `Am` must never be confused.
        let small = size < 30
        let suffixScale: CGFloat = small ? 0.70 : (size < 66 ? 0.50 : 0.45)
        let hasAcc = !p.accidental.isEmpty
        let suffixDesign: Font.Design = (p.suffix.contains("♭") || p.suffix.contains("♯")) ? .rounded : design
        // Lead-sheet engraving: the accidental hugs the root at 0.62× and rides a moderate ~0.22× above the
        // baseline — its top lands on the cap height instead of floating over it — then the quality tucks
        // straight in behind it.
        let rootText = Text(p.root)
            .font(.system(size: size, weight: weight, design: design))
            .kerning(hasAcc ? -size * 0.012 : 0)
        let accText = Text(p.accidental)
            .font(.system(size: size * 0.62, weight: .bold, design: .rounded))
            .baselineOffset(size * (small ? 0.20 : 0.215))
            .kerning(p.suffix.isEmpty && p.bass.isEmpty ? 0 : -size * (small ? 0.03 : 0.045))
        let suffixText = Text(p.suffix)
            .font(.system(size: size * suffixScale, weight: .bold, design: suffixDesign))
            .foregroundStyle(color.opacity(0.95))
        let bassText = Text(p.bass.isEmpty ? "" : "/\(p.bass)")
            .font(.system(size: size * (small ? 0.66 : 0.42), weight: .semibold, design: .rounded))
            .foregroundStyle((bassColor ?? color).opacity(0.92))
        return Text("\(rootText)\(accText)\(suffixText)\(bassText)")
            .foregroundStyle(color)
            .lineLimit(1)
            .minimumScaleFactor(minScale)
            .accessibilityLabel(Text(p.plain))
    }
}

// MARK: - Guitar Voicing Library

struct GuitarShape: Equatable {
    /// Six entries, low E → high e. `-1` = muted, `0` = open string.
    let frets: [Int]
    /// Strings (0 = low E) that sound the chord root — drawn in the accent colour.
    let rootStrings: [Int]
    /// True when the chart asked for a slash bass we could not voice exactly.
    let bassNote: String?

    static let openStringMidi = [40, 45, 50, 55, 59, 64]

    var minFretted: Int { frets.filter { $0 > 0 }.min() ?? 0 }
    var maxFret: Int { frets.max() ?? 0 }

    /// First fret row shown in the diagram (1 = at the nut).
    var baseFret: Int { maxFret <= 4 ? 1 : max(1, minFretted) }

    /// (fret, fromString, toString) when the lowest fret is held as a barre.
    var barre: (fret: Int, from: Int, to: Int)? {
        let m = minFretted
        guard m > 0 else { return nil }
        let idx = frets.indices.filter { frets[$0] == m }
        guard idx.count >= 2, let lo = idx.first, let hi = idx.last, hi - lo >= 3 else { return nil }
        for s in lo...hi where frets[s] < m { return nil }
        return (m, lo, hi)
    }
}

enum GuitarShapes {
    enum Kind: String {
        case major6, minorMajor7
        case major, minor, dom7, maj7, min7, sus2, sus4, dim, halfDim, aug, power, dom9, min9
    }

    private static let x = -1

    /// Hand-picked open-position grips (everything else falls back to movable CAGED shapes).
    private static let openBook: [(String, String)] = [
        ("C", "x32010"), ("D", "xx0232"), ("G", "320003"),
        ("Dm", "xx0231"),
        ("C7", "x32310"), ("D7", "xx0212"), ("G7", "320001"), ("B7", "x21202"),
        ("Cmaj7", "x32000"), ("Dmaj7", "xx0222"), ("Emaj7", "021100"), ("Fmaj7", "xx3210"), ("Gmaj7", "320002"),
        ("Dm7", "xx0211"), ("Bm7", "x20202"),
        ("Esus2", "024400"), ("Csus2", "x30013"), ("Gsus2", "300033"), ("Fsus2", "xx3011"),
        ("Dsus4", "xx0233"), ("Gsus4", "330013"), ("Csus4", "x33011"),
        ("A9", "x02423"), ("Am9", "x02413"),
        // Slash chords guitarists actually reach for
        ("D/F#", "200232"), ("G/B", "x20003"), ("C/G", "332010"), ("C/E", "032010"), ("C/B", "x22010"),
        ("Am/G", "302210"), ("Am/E", "002210"), ("Am7/G", "302010"), ("F/C", "x33211"), ("F/A", "x03211"),
        ("D/A", "x00232"), ("A/C#", "x42220"), ("A/E", "002220"), ("E/G#", "4x2400"), ("G/D", "xx0003"),
        ("G/F#", "2x0003"), ("Em/D", "xx0000"), ("Em/B", "x22000"), ("Dm/C", "x30231"),
    ]

    private static let book: [String: [Int]] = {
        var out: [String: [Int]] = [:]
        for (name, grip) in openBook {
            guard let sym = ChordSymbol.parse(name) else { continue }
            out[key(sym)] = parseGrip(grip)
        }
        return out
    }()

    private static func parseGrip(_ s: String) -> [Int] {
        s.map { ch in ch == "x" ? -1 : (Int(String(ch)) ?? -1) }
    }

    static func kind(for sym: ChordSymbol) -> Kind {
        let hasNine = sym.spellsNaturalNinth
        switch sym.quality {
        case .major6:    return .major6
        case .minorMajor7: return .minorMajor7
        case .major:     return .major
        case .minor:     return .minor
        case .dominant7: return hasNine ? .dom9 : .dom7
        case .major7:    return .maj7
        case .minor7:    return hasNine ? .min9 : .min7
        case .sus2:      return .sus2
        case .sus4:      return .sus4
        case .dim:       return .dim
        case .halfDim:   return .halfDim
        case .aug:       return .aug
        case .power:     return .power
        }
    }

    private static func key(_ sym: ChordSymbol) -> String {
        "\(sym.rootPC):\(kind(for: sym).rawValue):\(sym.bassPC)"
    }

    /// Movable shapes rooted on the 6th (E), 5th (A) or 4th (D) string at fret `f`.
    private static func movable(_ k: Kind, rootPC: Int) -> [[Int]] {
        let fE = (rootPC - 4 + 12) % 12
        let fA = (rootPC - 9 + 12) % 12
        let fD = (rootPC - 2 + 12) % 12
        var out: [[Int]] = []
        func e(_ g: (Int) -> [Int]) { out.append(g(fE)) }
        func a(_ g: (Int) -> [Int]) { out.append(g(fA)) }
        func d(_ g: (Int) -> [Int]) { out.append(g(fD)) }
        switch k {
        case .major6:
            e { [$0, $0 + 2, x, $0 + 1, $0 + 2, x] }
            a { [x, $0, $0 + 2, $0 + 2, $0 + 2, $0 + 2] }
        case .minorMajor7:
            a { [x, $0, $0 + 2, $0 + 1, $0 + 1, $0] }
            e { [$0, $0 + 2, $0 + 1, $0, $0, $0] }
        case .major:
            e { [$0, $0 + 2, $0 + 2, $0 + 1, $0, $0] }
            a { [x, $0, $0 + 2, $0 + 2, $0 + 2, $0] }
        case .minor:
            e { [$0, $0 + 2, $0 + 2, $0, $0, $0] }
            a { [x, $0, $0 + 2, $0 + 2, $0 + 1, $0] }
        case .dom7:
            e { [$0, $0 + 2, $0, $0 + 1, $0, $0] }
            a { [x, $0, $0 + 2, $0, $0 + 2, $0] }
        case .maj7:
            e { [$0, x, $0 + 1, $0 + 1, $0, x] }
            a { [x, $0, $0 + 2, $0 + 1, $0 + 2, $0] }
        case .min7:
            e { [$0, $0 + 2, $0, $0, $0, $0] }
            a { [x, $0, $0 + 2, $0, $0 + 1, $0] }
        case .sus2:
            a { [x, $0, $0 + 2, $0 + 2, $0, $0] }
            d { [x, x, $0, $0 + 2, $0 + 3, $0] }
        case .sus4:
            e { [$0, $0 + 2, $0 + 2, $0 + 2, $0, $0] }
            a { [x, $0, $0 + 2, $0 + 2, $0 + 3, $0] }
        case .dim:
            d { [x, x, $0, $0 + 1, $0, $0 + 1] }
            if fA >= 1 { a { [x, $0, $0 + 1, $0 - 1, $0 + 1, x] } }
        case .halfDim:
            a { [x, $0, $0 + 1, $0, $0 + 1, x] }
            if fE >= 1 { e { [$0, x, $0, $0, $0 - 1, x] } }
        case .aug:
            e { [$0, $0 + 3, $0 + 2, $0 + 1, $0 + 1, $0] }
            d { [x, x, $0, $0 + 3, $0 + 3, $0 + 2] }
            if fA >= 2 { a { [x, $0, $0 - 1, $0 - 2, $0 - 2, x] } }
        case .power:
            e { [$0, $0 + 2, $0 + 2, x, x, x] }
            a { [x, $0, $0 + 2, $0 + 2, x, x] }
        case .dom9:
            e { [$0, $0 + 2, $0, $0 + 1, $0, $0 + 2] }
            if fA >= 1 { a { [x, $0, $0 - 1, $0, $0, x] } }
        case .min9:
            e { [$0, $0 + 2, $0, $0, $0, $0 + 2] }
            if fA >= 2 { a { [x, $0, $0 - 2, $0, $0, x] } }
        }
        return out
    }

    static func shape(for label: String) -> GuitarShape? {
        guard let sym = ChordSymbol.parse(label) else { return nil }
        return shape(for: sym)
    }

    static func shape(for sym: ChordSymbol) -> GuitarShape? {
        let k = kind(for: sym)
        var frets: [Int]? = book[key(sym)]
        var unvoicedBass: String? = nil
        if frets == nil {
            // Root-position grip (dictionary first, then the lowest movable shape).
            let rootKey = "\(sym.rootPC):\(k.rawValue):\(sym.rootPC)"
            frets = book[rootKey] ?? movable(k, rootPC: sym.rootPC).min(by: { a, b in
                let ma = a.max() ?? 0, mb = b.max() ?? 0
                if ma != mb { return ma < mb }
                return a.filter { $0 >= 0 }.count > b.filter { $0 >= 0 }.count
            })
            if sym.bassPC != sym.rootPC {
                unvoicedBass = ChordParts.prettyNote(ChordSymbol.noteNames[sym.bassPC % 12])
            }
        }
        guard let f = frets, f.count == 6 else { return nil }
        let roots = f.indices.filter { f[$0] >= 0 && (GuitarShape.openStringMidi[$0] + f[$0]) % 12 == sym.rootPC }
        return GuitarShape(frets: f, rootStrings: roots, bassNote: unvoicedBass)
    }
}

// MARK: - Fretboard Diagram

struct ChordDiagramView: View {
    let shape: GuitarShape
    var ink: Color = .white
    var accent: Color = .orange
    /// Capo fret (0 = none). The shape is already the one played behind the capo; the nut is simply
    /// drawn as the capo itself, so "fret 1" of the diagram reads as the first fret above it.
    var capo: Int = 0

    var body: some View {
        Canvas { ctx, size in
            let rows = 4
            let w = size.width
            let h = size.height
            let left = w * 0.16
            let right = w * 0.92
            let top = h * 0.21
            let bottom = h * 0.95
            let gridW = right - left
            let gridH = bottom - top
            let colW = gridW / 5.0
            let rowH = gridH / CGFloat(rows)
            let base = shape.baseFret
            let lineInk = ink.opacity(0.42)

            // Frets
            for r in 0...rows {
                var p = Path()
                let y = top + CGFloat(r) * rowH
                p.move(to: CGPoint(x: left, y: y))
                p.addLine(to: CGPoint(x: right, y: y))
                let isNut = (r == 0 && base == 1)
                if isNut, capo > 0 {
                    // The capo: a rounded accent bar clamped across all six strings where the nut would be.
                    let barH = max(4.5, w * 0.058)
                    let bar = CGRect(x: left - colW * 0.34, y: y - barH * 0.62, width: gridW + colW * 0.68, height: barH)
                    ctx.fill(Path(roundedRect: bar, cornerRadius: barH / 2), with: .color(accent.opacity(0.92)))
                    ctx.stroke(Path(roundedRect: bar.insetBy(dx: 0.5, dy: 0.5), cornerRadius: barH / 2),
                               with: .color(Color.white.opacity(0.30)), lineWidth: 0.8)
                    continue
                }
                ctx.stroke(p, with: .color(isNut ? ink.opacity(0.9) : lineInk),
                           style: StrokeStyle(lineWidth: isNut ? max(2.5, w * 0.035) : 1, lineCap: .round))
            }
            // Strings
            for s in 0..<6 {
                var p = Path()
                let xPos = left + CGFloat(s) * colW
                p.move(to: CGPoint(x: xPos, y: top))
                p.addLine(to: CGPoint(x: xPos, y: bottom))
                ctx.stroke(p, with: .color(lineInk), lineWidth: 1)
            }
            // Position marker: a small "fr" over the PHYSICAL fret of the first row — with a capo on 2,
            // a shape three frets above it reads "fr 5", the fret the hand actually finds on the neck.
            if base > 1 {
                // Right-aligned a clear gap left of the first string, so neither a barre dot nor a
                // two-digit fret ever touches it.
                let physical = base + capo
                let edge = left - w * 0.080
                let cy = top + rowH * 0.5
                ctx.draw(
                    Text("fr").font(.system(size: w * 0.074, weight: .heavy, design: .rounded))
                        .foregroundStyle((capo > 0 ? accent : ink).opacity(0.80)),
                    at: CGPoint(x: edge, y: cy - w * 0.068), anchor: .trailing
                )
                ctx.draw(
                    Text("\(physical)").font(.system(size: w * (physical >= 10 ? 0.078 : 0.118), weight: .bold, design: .rounded)).monospacedDigit()
                        .foregroundStyle((capo > 0 ? accent : ink).opacity(0.94)),
                    at: CGPoint(x: edge, y: cy + w * 0.034), anchor: .trailing
                )
            }

            let dotR = min(colW, rowH) * 0.36

            // Barre
            if let b = shape.barre, b.fret - base >= 0, b.fret - base < rows {
                let y = top + (CGFloat(b.fret - base) + 0.5) * rowH
                let x0 = left + CGFloat(b.from) * colW
                let x1 = left + CGFloat(b.to) * colW
                let rect = CGRect(x: x0 - dotR, y: y - dotR * 0.82, width: (x1 - x0) + dotR * 2, height: dotR * 1.64)
                ctx.fill(Path(roundedRect: rect, cornerRadius: dotR * 0.82), with: .color(ink.opacity(0.88)))
            }

            // Fingers, open and muted strings
            for s in 0..<6 {
                let fret = shape.frets[s]
                let xPos = left + CGFloat(s) * colW
                let isRoot = shape.rootStrings.contains(s)
                if fret < 0 {
                    let c = CGPoint(x: xPos, y: top - h * 0.095)
                    let d = w * 0.032
                    var p = Path()
                    p.move(to: CGPoint(x: c.x - d, y: c.y - d)); p.addLine(to: CGPoint(x: c.x + d, y: c.y + d))
                    p.move(to: CGPoint(x: c.x + d, y: c.y - d)); p.addLine(to: CGPoint(x: c.x - d, y: c.y + d))
                    ctx.stroke(p, with: .color(ink.opacity(0.66)), style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
                } else if fret == 0 {
                    let rr = w * 0.036
                    let rect = CGRect(x: xPos - rr, y: top - h * 0.095 - rr, width: rr * 2, height: rr * 2)
                    ctx.stroke(Path(ellipseIn: rect), with: .color(isRoot ? accent : ink.opacity(0.75)), lineWidth: 1.5)
                } else {
                    let row = fret - base
                    guard row >= 0, row < rows else { continue }
                    let c = CGPoint(x: xPos, y: top + (CGFloat(row) + 0.5) * rowH)
                    let rect = CGRect(x: c.x - dotR, y: c.y - dotR, width: dotR * 2, height: dotR * 2)
                    ctx.fill(Path(ellipseIn: rect), with: .color(isRoot ? accent : ink.opacity(0.92)))
                }
            }
        }
        .aspectRatio(0.86, contentMode: .fit)
        .accessibilityHidden(true)
    }
}

/// Diagram + caption block used beside the soundhole and in the chord editor.
struct ChordGripView: View {
    let label: String
    let theme: StageTheme
    var width: CGFloat = 96

    var body: some View {
        VStack(spacing: 4) {
            if let shape = GuitarShapes.shape(for: label) {
                ChordDiagramView(shape: shape, ink: theme.ink, accent: theme.accent)
                    .frame(width: width)
                if let bass = shape.bassNote {
                    Text("bass \(bass)")
                        .font(.system(size: max(9, width * 0.10), weight: .semibold, design: .rounded))
                        .foregroundStyle(theme.ink.opacity(0.72))
                }
            } else {
                Color.clear.frame(width: width, height: width / 0.86)
            }
        }
    }
}
