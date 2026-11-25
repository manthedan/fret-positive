import Foundation

// MARK: - First-Class Custom Chord Chart & On-Device Audio Chord Detector

enum ChordQuality: String, Codable, Equatable {
    case major
    case minor
    case dominant7
    case major7
    case minor7
    case minorMajor7
    case major6
    case sus2
    case sus4
    case dim
    case halfDim
    case aug
    case power

    var isMajor3rd: Bool {
        switch self {
        case .major, .major6, .dominant7, .major7, .aug: return true
        default: return false
        }
    }

    var primaryIntervals: [Int] {
        switch self {
        case .major:     return [0, 4, 7, 12]
        case .minor:     return [0, 3, 7, 12]
        case .dominant7: return [0, 4, 7, 10]
        case .major7:    return [0, 4, 7, 11]
        case .minorMajor7: return [0, 3, 7, 11]
        case .major6:    return [0, 4, 7, 9]
        case .minor7:    return [0, 3, 7, 10]
        case .sus2:      return [0, 2, 7, 12]
        case .sus4:      return [0, 5, 7, 12]
        case .dim:       return [0, 3, 6, 9]
        case .halfDim:   return [0, 3, 6, 10]
        case .aug:       return [0, 4, 8, 12]
        case .power:     return [0, 7, 12, 19]
        }
    }

    var colorIntervals: [Int] {
        switch self {
        case .major:     return [2, 4, 7, 12]   // add9 shimmer
        case .minor:     return [2, 3, 7, 12]   // madd9
        case .dominant7: return [4, 7, 10, 14]  // dom9
        case .major7:    return [4, 7, 11, 14]  // maj9
        case .minorMajor7: return [0, 3, 7, 11]
        case .major6:    return [0, 4, 7, 9]
        case .minor7:    return [3, 7, 10, 14]  // m9
        case .sus2:      return [2, 7, 12, 14]
        case .sus4:      return [5, 7, 10, 12]
        case .dim:       return [0, 3, 6, 9]
        case .halfDim:   return [0, 3, 6, 10]
        case .aug:       return [0, 4, 8, 12]
        case .power:     return [0, 7, 12, 19]
        }
    }

    var scaleIntervals: [Int] {
        switch self {
        case .major, .major6, .major7, .sus2, .sus4, .power:
            return [0, 2, 4, 5, 7, 9, 11]
        case .dominant7:
            return [0, 2, 4, 5, 7, 9, 10]
        case .minorMajor7: return [0, 2, 3, 5, 7, 9, 11]
        case .minor, .minor7:
            return [0, 2, 3, 5, 7, 9, 10]
        case .dim:
            return [0, 2, 3, 5, 6, 8, 9, 11]
        case .halfDim:
            return [0, 2, 3, 5, 6, 8, 10]
        case .aug:
            return [0, 2, 4, 6, 8, 10]
        }
    }

    var shortSuffix: String {
        switch self {
        case .major:     return ""
        case .minor:     return "m"
        case .dominant7: return "7"
        case .major7:    return "maj7"
        case .minorMajor7: return "mMaj7"
        case .major6:    return "6"
        case .minor7:    return "m7"
        case .sus2:      return "sus2"
        case .sus4:      return "sus4"
        case .dim:       return "dim"
        case .halfDim:   return "m7b5"
        case .aug:       return "aug"
        case .power:     return "5"
        }
    }
}

struct ChordSymbol: Codable, Equatable {
    let rawSymbol: String
    let rootPC: Int      // 0=C .. 11=B
    let bassPC: Int      // Slash chord bass PC (defaults to rootPC)
    let quality: ChordQuality

    static let noteNames = ["C", "C#", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B"]

    static func parseNotePC(_ s: String) -> (pc: Int, consumed: Int)? {
        guard let first = s.first else { return nil }
        let base: Int
        switch first.uppercased() {
        case "C": base = 0
        case "D": base = 2
        case "E": base = 4
        case "F": base = 5
        case "G": base = 7
        case "A": base = 9
        case "B": base = 11
        default: return nil
        }
        if s.count >= 2 {
            let idx2 = s.index(after: s.startIndex)
            let acc = s[idx2]
            if acc == "#" || acc == "♯" {
                return ((base + 1) % 12, 2)
            } else if acc == "b" || acc == "♭" {
                return ((base + 11) % 12, 2)
            }
        }
        return (base, 1)
    }

    /// `♯` / `♭` anywhere in a token read as `#` / `b` (so `Bm7♭5` and `F♯m7♭5` parse like their ASCII spellings).
    static func normalizeAccidentals(_ s: String) -> String {
        s.replacingOccurrences(of: "♯", with: "#").replacingOccurrences(of: "♭", with: "b")
    }

    /// Splits a slash bass off a chord token: ONLY at the last `/`, and only when what follows is a complete
    /// note name. `C6/9` therefore stays whole, `C6/9/E` is C6/9 over E, and `D/F#` is D over F#.
    static func splitSlashBass(_ token: String) -> (main: String, bass: String?) {
        guard let slash = token.lastIndex(of: "/") else { return (token, nil) }
        let bass = String(token[token.index(after: slash)...])
        guard let (_, used) = parseNotePC(bass), used == bass.count else { return (token, nil) }
        return (String(token[..<slash]), bass)
    }

    /// What a symbol's spelling adds to its quality family: the tones `ChordQuality` alone cannot carry.
    struct QualityDetails: Equatable {
        /// A written sixth on a minor chord (`Am6`): the major sixth joins the triad.
        var addsSixth = false
        /// A seventh written before a suspension (`C7sus2`, `C9sus4`): the minor seventh stays in the chord.
        var addsMinorSeventh = false
        var flatFive = false
        var sharpFive = false
        var sharpEleven = false
        var flatThirteen = false
        var flatNine = false
        var sharpNine = false
        /// A written thirteenth (`C13`, `Cmaj13`, `Cm13`): the major sixth above the seventh is a chord tone.
        var naturalThirteenth = false
        /// A major seventh written on an augmented triad (`Caugmaj7`, `C+maj7`).
        var addsMajorSeventh = false
        /// An added fourth / eleventh (`Cadd11`, `Cadd4`).
        var addsEleventh = false
    }

    /// Strict quality grammar: `[family][extension][alterations]`, consumed to the last character.
    /// Anything left over (`Ambanana`, `Cfoo7bar`) is not a chord.
    static func parseQuality(_ qualRaw: String) -> ChordQuality? {
        parseQualityDetails(qualRaw)?.quality
    }

    static func parseQualityDetails(_ qualRaw: String) -> (quality: ChordQuality, details: QualityDetails)? {
        var depth = 0
        for ch in qualRaw {
            if ch == "(" { depth += 1 }
            if ch == ")" { depth -= 1 }
            guard depth >= 0 else { return nil }
        }
        guard depth == 0 else { return nil }
        var q = qualRaw.replacingOccurrences(of: "∆", with: "△")
            .replacingOccurrences(of: "º", with: "°").replacingOccurrences(of: "–", with: "-")
        if q.hasPrefix("Madd") || q.hasPrefix("Msus") { q.removeFirst() }
        // A capital M is major (`CM`, `CM7`): read it before lowercasing would turn it into a minor chord.
        if q.first == "M", q.count == 1 || q.dropFirst().first.map({ $0.isNumber || $0 == "(" }) == true {
            q = "maj" + q.dropFirst()
        }
        // ... and a capital M in front of an extension is a MAJOR seventh wherever it stands: `AmM7`, `C-M7`
        // and `Am(M7)` are minor-major sevenths, which lowercasing would garble into "mm7".
        var spelled = ""
        var chars = Substring(q)
        while let ch = chars.first {
            chars = chars.dropFirst()
            spelled += (ch == "M" && chars.first?.isNumber == true) ? "maj" : String(ch)
        }
        q = spelled.lowercased().replacingOccurrences(of: "(", with: "").replacingOccurrences(of: ")", with: "")
        q = q.replacingOccurrences(of: "major", with: "maj").replacingOccurrences(of: "minor", with: "min")
        if q.contains("δ") || q.contains("△") {
            q = q.replacingOccurrences(of: "δ", with: "maj").replacingOccurrences(of: "△", with: "maj")
            if q.hasSuffix("maj") { q += "7" }
        }

        var rest = Substring(q)
        var details = QualityDetails()
        func eat(_ options: String...) -> String? {
            for o in options where rest.hasPrefix(o) {
                rest = rest.dropFirst(o.count)
                return o
            }
            return nil
        }
        /// Trailing alterations and additions (`b5`, `#9`, `-9`, `add11` …). Each needs its prefix, so `713` is
        /// not a chord. True when the whole remainder was consumed.
        func alterationsOnly() -> Bool {
            while !rest.isEmpty {
                guard let sign = eat("add", "#", "b", "+", "-"), let degree = eat("13", "11", "9", "6", "5", "4", "2") else {
                    return false
                }
                let flat = sign == "b" || sign == "-", sharp = sign == "#" || sign == "+"
                if degree == "5" { details.flatFive = details.flatFive || flat; details.sharpFive = details.sharpFive || sharp }
                if degree == "11" && sharp { details.sharpEleven = true }
                if sign == "add" && (degree == "11" || degree == "4") { details.addsEleventh = true }
                if degree == "13" && flat { details.flatThirteen = true }
                if degree == "9" { details.flatNine = details.flatNine || flat; details.sharpNine = details.sharpNine || sharp }
            }
            return true
        }
        func result(_ quality: ChordQuality?) -> (quality: ChordQuality, details: QualityDetails)? {
            quality.map { ($0, details) }
        }

        if eat("ø") != nil {
            _ = eat("7")
            return result(alterationsOnly() ? .halfDim : nil)
        }
        if eat("dim", "°") != nil {
            _ = eat("7")
            return result(rest.isEmpty ? .dim : nil)
        }
        if eat("aug", "+") != nil {
            let extensionName = eat("maj7", "7", "9", "5")
            details.addsMinorSeventh = extensionName == "7" || extensionName == "9"
            details.addsMajorSeventh = extensionName == "maj7"
            return result(alterationsOnly() ? .aug : nil)
        }
        if eat("maj") != nil {
            if let extensionName = eat("13", "11", "9", "7") {
                details.naturalThirteenth = extensionName == "13"
                return result(alterationsOnly() ? .major7 : nil)
            }
            let six = eat("6/9", "69", "6") != nil
            return result(alterationsOnly() ? (six ? .major6 : .major) : nil)
        }
        if eat("min", "mi", "m", "-") != nil {
            // m(maj7) / mMaj7 is a MINOR triad with a major seventh: it must never be read as a major chord.
            if eat("maj") != nil {
                guard eat("13", "11", "9", "7") != nil else { return nil }
                return result(alterationsOnly() ? .minorMajor7 : nil)
            }
            if eat("7b5", "7-5") != nil { return result(alterationsOnly() ? .halfDim : nil) }
            if let extensionName = eat("13", "11", "9", "7") {
                details.naturalThirteenth = extensionName == "13"
                return result(alterationsOnly() ? .minor7 : nil)
            }
            details.addsSixth = eat("6/9", "69", "6") != nil
            return result(alterationsOnly() ? .minor : nil)
        }
        let extensionName = eat("13", "11", "9", "7")
        let hasSeventh = extensionName != nil
        if eat("sus") != nil {
            let kind = eat("2", "4")
            details.addsMinorSeventh = hasSeventh
            return result(alterationsOnly() ? (kind == "2" ? .sus2 : .sus4) : nil)
        }
        if hasSeventh {
            if rest == "alt" { return result(.dominant7) }
            if rest == "+" { details.addsMinorSeventh = true; return result(.aug) }
            details.naturalThirteenth = extensionName == "13"
            return result(alterationsOnly() ? .dominant7 : nil)
        }
        if rest == "5" { return result(.power) }
        if rest == "2" { return result(.sus2) }
        let six = eat("6/9", "69", "6") != nil
        return result(alterationsOnly() ? (six ? .major6 : .major) : nil)
    }

    static func parse(_ token: String) -> ChordSymbol? {
        let trimmed = normalizeAccidentals(token.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !trimmed.isEmpty else { return nil }

        // Optional slash bass note (e.g. D/F#, Am7/G) — never the "/9" of a 6/9 chord.
        let (mainStr, bassStr) = splitSlashBass(trimmed)
        guard let (rPC, consumed) = parseNotePC(mainStr) else { return nil }
        let bPC = bassStr.flatMap { parseNotePC($0)?.pc } ?? rPC
        guard let quality = parseQuality(String(mainStr.dropFirst(consumed))) else { return nil }
        return ChordSymbol(rawSymbol: trimmed, rootPC: rPC, bassPC: bPC, quality: quality)
    }

    var spellsNaturalNinth: Bool {
        let main = Self.splitSlashBass(Self.normalizeAccidentals(rawSymbol)).main
        let quality = main.dropFirst(Self.parseNotePC(main)?.consumed ?? 0).lowercased()
        return quality.contains("9") && !["add9", "6/9", "69", "b9", "#9", "-9", "+9"].contains { quality.contains($0) }
    }

    var bassRootMidi: Int {
        // Place bass note comfortably in E1..D#3 (MIDI 36..47)
        let candidate = 36 + bassPC
        return candidate > 47 ? candidate - 12 : candidate
    }

    /// The spelling-level tones of this symbol (see `QualityDetails`). Detected and hand-built symbols with a
    /// plain name have none.
    var qualityDetails: QualityDetails {
        let main = Self.splitSlashBass(Self.normalizeAccidentals(rawSymbol)).main
        guard let consumed = Self.parseNotePC(main)?.consumed,
              let parsed = Self.parseQualityDetails(String(main.dropFirst(consumed))), parsed.quality == quality else {
            return QualityDetails()
        }
        return parsed.details
    }

    /// Swaps the natural fifth for the written ♭5 / ♯5 (`C7b5` has no G in it).
    private static func alteringFifth(_ intervals: [Int], _ details: QualityDetails) -> [Int] {
        guard details.flatFive != details.sharpFive else { return intervals }
        return intervals.map { $0 % 12 == 7 ? $0 - 7 + (details.flatFive ? 6 : 8) : $0 }
    }

    /// The chord tones as written: the quality's own, plus what the spelling adds or alters.
    var primaryIntervals: [Int] {
        let details = qualityDetails
        var intervals = quality.primaryIntervals
        // The doubled octave is the slot a fourth chord tone takes.
        if quality == .aug, details.addsMinorSeventh { intervals = [0, 4, 8, 10] }
        if quality == .aug, details.addsMajorSeventh { intervals = [0, 4, 8, 11] }
        if quality == .minor, details.addsSixth { intervals = [0, 3, 7, 9] }
        if quality == .major, details.addsEleventh { intervals = [0, 4, 7, 17] }
        if quality == .minor, details.addsEleventh, !details.addsSixth { intervals = [0, 3, 7, 17] }
        if quality == .sus2, details.addsMinorSeventh { intervals = [0, 2, 7, 10] }
        if quality == .sus4, details.addsMinorSeventh { intervals = [0, 5, 7, 10] }
        return Self.alteringFifth(intervals, details)
    }

    var chordPCs: [Int] {
        var pcs: [Int] = []
        for iv in primaryIntervals {
            let pc = (rootPC + iv) % 12
            if !pcs.contains(pc) { pcs.append(pc) }
        }
        return pcs
    }

    var colorIntervals: [Int] {
        if quality == .major6 && (rawSymbol.contains("6/9") || rawSymbol.contains("69")) { return [2, 4, 7, 9] }
        let details = qualityDetails
        var intervals = quality.colorIntervals
        switch quality {
        case .dominant7:
            // Only the ninth that was written: `C7b9` / `C7-9` and `C7#9` / `C7+9` never get a natural 9 too.
            if details.flatNine { intervals = [4, 7, 10, 13] } else if details.sharpNine { intervals = [4, 7, 10, 15] }
            if details.sharpEleven || details.flatThirteen || details.naturalThirteenth {
                intervals = [4, 10]
                if details.flatNine { intervals.append(13) }
                if details.sharpNine { intervals.append(15) }
                if details.sharpEleven { intervals.append(18) }
                if details.flatThirteen { intervals.append(20) } else if details.naturalThirteenth { intervals.append(21) }
                // A plain thirteenth is voiced 3-♭7-9-13; any other shell keeps its fifth.
                if intervals.count < 4 { intervals.insert(details.naturalThirteenth ? 14 : 7, at: details.naturalThirteenth ? 2 : 1) }
            }
        case .major7 where details.sharpEleven || details.naturalThirteenth:
            // The written ♯11 / 13 is the colour: it takes the fifth's slot (and then the ninth's).
            intervals = [4, 11]
            if !(details.sharpEleven && details.naturalThirteenth) { intervals.append(14) }
            if details.sharpEleven { intervals.append(18) }
            if details.naturalThirteenth { intervals.append(21) }
        case .minor7 where details.naturalThirteenth:
            intervals = [3, 10, 14, 21]
        case .aug where details.addsMinorSeventh:
            intervals = [4, 8, 10, 12]
        case .aug where details.addsMajorSeventh:
            intervals = [4, 8, 11, 12]
        case .major where details.addsEleventh:
            intervals = [4, 7, 12, 17]
        case .minor where details.addsEleventh && !details.addsSixth:
            intervals = [3, 7, 12, 17]
        case .minor where details.addsSixth:
            intervals = [3, 7, 9, 14]   // m6/9 colour
        case .sus2 where details.addsMinorSeventh:
            intervals = [2, 7, 10, 14]
        default:
            break
        }
        return Self.alteringFifth(intervals, details)
    }

    var scalePCs: [Int] {
        let details = qualityDetails
        var intervals = quality.scaleIntervals
        // A suspended dominant is still a dominant: its scale has the ♭7, not the major seventh.
        if details.addsMinorSeventh, quality == .sus2 || quality == .sus4 { intervals = [0, 2, 4, 5, 7, 9, 10] }
        // An augmented major seventh has the major seventh in its scale (lydian augmented), not the whole-tone ♭7.
        if details.addsMajorSeventh, quality == .aug { intervals = [0, 2, 4, 6, 8, 9, 11] }
        return Self.alteringFifth(intervals, details).map { (rootPC + $0) % 12 }
    }

    /// Smoothly voice-led 4-note voicing centered near `centerMidi` (avoids jarring octave leaps!).
    func voiced(around centerMidi: Int = 64) -> (chordA: [Int], chordB: [Int]) {
        func buildVoicing(_ intervals: [Int]) -> [Int] {
            // Start with root near centerMidi - 4, then fold each chord tone into [centerMidi - 6, centerMidi + 10]
            let lowBound = centerMidi - 6
            let highBound = centerMidi + 10
            var notes: [Int] = []
            for iv in intervals {
                var n = 60 + ((rootPC + iv) % 12)
                while n < lowBound { n += 12 }
                while n > highBound { n -= 12 }
                if iv >= 12 && notes.contains(n) { n += 12 }
                if !notes.contains(n) { notes.append(n) }
            }
            notes.sort()
            if notes.count < 4, let first = notes.first {
                notes.append(min(86, first + 12))
            }
            return notes
        }
        return (buildVoicing(primaryIntervals), buildVoicing(colorIntervals))
    }

    var displayName: String {
        if !rawSymbol.isEmpty { return rawSymbol }
        let rootStr = ChordSymbol.noteNames[rootPC % 12]
        let base = rootStr + quality.shortSuffix
        if bassPC != rootPC {
            return "\(base)/\(ChordSymbol.noteNames[bassPC % 12])"
        }
        return base
    }
}

struct ChordBar: Codable, Equatable {
    let first: ChordSymbol
    let second: ChordSymbol?

    var displayLabel: String {
        if let s = second { return "\(first.displayName) \(s.displayName)" }
        return first.displayName
    }
}

struct ChordChart: Codable, Equatable {
    let bars: [ChordBar]
    let sourceLabel: String

    /// Round-trips through `parse`: a chart that is ONE split bar keeps a trailing pipe ("C G |"), because
    /// without any pipe "C G" reads as two bars.
    var summaryString: String {
        let joined = bars.map { $0.displayLabel }.joined(separator: " | ")
        return bars.count == 1 && bars[0].second != nil ? joined + " |" : joined
    }

    func bar(at barIdx: Int) -> ChordBar {
        // A decoded or hand-built chart can be empty: never divide by zero on the audio path.
        guard !bars.isEmpty else {
            return ChordBar(first: ChordSymbol(rawSymbol: "C", rootPC: 0, bassPC: 0, quality: .major), second: nil)
        }
        let i = ((barIdx % bars.count) + bars.count) % bars.count
        return bars[i]
    }

    func chord(at barIdx: Int, slot: Int) -> ChordSymbol {
        let b = bar(at: barIdx)
        if slot >= 8, let second = b.second { return second }
        return b.first
    }

    /// Parses user chord progressions:
    ///   - Pipe-separated bars: `"D | Am | C | G"` or split bars `"D | Am | C G"` or repeats `"D | % | G | A"`
    ///   - Space/comma-separated: `"D Am C G"` or `"Em, C, G, D"` (1 chord per bar)
    static func parse(_ spec: String, sourceLabel: String = "Custom") -> ChordChart? {
        let cleaned = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }

        var parsedBars: [ChordBar] = []
        if cleaned.contains("|") {
            var rawSegments: [Substring] = []
            for line in cleaned.split(whereSeparator: { $0.isNewline }) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty { continue }
                var segments = trimmed.split(separator: "|", maxSplits: 258, omittingEmptySubsequences: false)[...]
                if segments.first == "" { segments = segments.dropFirst() }
                if segments.last == "" { segments = segments.dropLast() }
                guard !segments.isEmpty, rawSegments.count + segments.count <= 256 else { return nil }
                rawSegments.append(contentsOf: segments)
            }
            for raw in rawSegments {
                let seg = raw.trimmingCharacters(in: .whitespaces)
                guard !seg.isEmpty else { return nil }
                if seg == "%", let prev = parsedBars.last {
                    parsedBars.append(prev)
                    continue
                }
                let tokens = seg.split(maxSplits: 2, whereSeparator: { $0.isWhitespace || $0 == "," })
                // A bar holds one chord or two (a beat-3 split): silently dropping a third would play the wrong song.
                guard (1...2).contains(tokens.count) else { return nil }
                guard let c1 = ChordSymbol.parse(String(tokens[0])) else { return nil }
                let c2: ChordSymbol?
                if tokens.count == 2 {
                    if tokens[1] == "%" { c2 = nil }
                    else if let parsed2 = ChordSymbol.parse(String(tokens[1])) { c2 = parsed2 }
                    else { return nil }
                } else {
                    c2 = nil
                }
                parsedBars.append(ChordBar(first: c1, second: c2))
            }
        } else {
            let tokens = cleaned.split(maxSplits: 256, whereSeparator: { $0.isWhitespace || $0 == "," })
            guard tokens.count <= 256 else { return nil }
            for tok in tokens {
                if tok == "%", let prev = parsedBars.last {
                    parsedBars.append(prev)
                    continue
                }
                guard let c = ChordSymbol.parse(String(tok)) else { return nil }
                parsedBars.append(ChordBar(first: c, second: nil))
            }
        }
        guard !parsedBars.isEmpty else { return nil }
        return ChordChart(bars: parsedBars, sourceLabel: sourceLabel)
    }

    // MARK: - 100% On-Device Local Audio -> Chord Chart Detector (Zero Cloud, Zero Streaming)

    /// The chord detector's analysis window: the power of two that covers 85 ms at this sample rate — 4096 at
    /// 44.1 / 48 kHz, 8192 at 88.2 / 96 kHz, 16384 at 176.4 / 192 kHz. The window must grow with the rate: a
    /// fixed 4096 samples is only 21 ms at 192 kHz, far too short to tell neighbouring semitones apart in the
    /// bass register, and the detector then names the wrong chords.
    static func analysisWindowSamples(sampleRate: Double) -> Int {
        let target = min(0.085 * max(0, sampleRate), Double(1 << 20))
        var n = 1024
        while Double(n) < target.rounded(.down) { n <<= 1 }
        return n
    }

    /// Analyzes a local mono audio buffer bar-by-bar using a bass-weighted 12-tone musical DFT
    /// (MIDI 36..83, C2..B5) to infer the chord progression and optional repeating cycle!
    ///
    /// Returns nil when the audio is inconclusive — digital silence, shorter than one analysis window, or a
    /// nonsensical tempo / sample rate — so a caller keeps the chart it already has instead of inventing one.
    static func detect(fromMono samples: [Float], sampleRate: Double, bpm: Double, cancelCheck: () -> Bool = { false }) -> (chart: ChordChart, detectedBars: [ChordSymbol], cycleLen: Int)? {
        guard bpm.isFinite, bpm > 0, sampleRate.isFinite, sampleRate > 0, !samples.isEmpty else { return nil }
        let barSec = (60.0 / bpm) * 4.0
        let barSamples = max(1, Int(min(Double(samples.count + 1), barSec * sampleRate).rounded()))
        let numBars = max(1, Int(floor(Double(samples.count) / Double(barSamples))))

        // Precompute exact musical frequencies for MIDI 36 (C2 = 65.4Hz) .. 83 (B5 = 987.8Hz)
        let midiNotes = Array(36...83)
        let freqs = midiNotes.map { 440.0 * pow(2.0, (Double($0) - 69.0) / 12.0) }

        // Evaluate energy at each musical pitch in ~85-93ms Hann-windowed frames across a bar (50% overlap).
        let winN = analysisWindowSamples(sampleRate: sampleRate)
        let hopN = winN / 2
        var hann = [Double](repeating: 0, count: winN)
        for i in 0..<winN {
            hann[i] = 0.5 - 0.5 * cos(2.0 * Double.pi * Double(i) / Double(winN - 1))
        }
        // Precompute Goertzel coefficients 2*cos(2*pi*f/sr) for fast O(N) musical pitch bank
        let goertzelCoeff = freqs.map { 2.0 * cos(2.0 * Double.pi * $0 / sampleRate) }

        // Candidate templates: 12 Major + 12 Minor triads (with gentle 7th tolerance)
        struct Template {
            let rootPC: Int
            let quality: ChordQuality
            let weights: [Double]
        }
        var templates: [Template] = []
        for r in 0..<12 {
            var majW = [Double](repeating: -0.15, count: 12)
            majW[r] = 1.15
            majW[(r + 4) % 12] = 0.95
            majW[(r + 7) % 12] = 0.85
            majW[(r + 2) % 12] = 0.05 // tolerate add9
            majW[(r + 10) % 12] = 0.05
            majW[(r + 11) % 12] = 0.05
            templates.append(Template(rootPC: r, quality: .major, weights: majW))

            var minW = [Double](repeating: -0.15, count: 12)
            minW[r] = 1.15
            minW[(r + 3) % 12] = 0.95
            minW[(r + 7) % 12] = 0.85
            minW[(r + 2) % 12] = 0.05
            minW[(r + 10) % 12] = 0.10 // tolerate m7
            templates.append(Template(rootPC: r, quality: .minor, weights: minW))
        }

        var barChords: [ChordSymbol?] = []
        var buf = [Double](repeating: 0, count: winN)

        for b in 0..<min(256, numBars) {
            if cancelCheck() { return nil }
            let start = b * barSamples
            let end = min(samples.count, start + barSamples)
            // Compute bar RMS to detect silent/breathing bars cleanly
            var sumSq = 0.0
            for i in start..<end {
                if i & 8191 == 0, cancelCheck() { return nil }
                let v = Double(samples[i])
                sumSq += v * v
            }
            let rms = sqrt(sumSq / Double(max(1, end - start)))
            if rms < 0.010 {
                barChords.append(nil)
                continue
            }

            var chroma = [Double](repeating: 0.0, count: 12)
            var bassChroma = [Double](repeating: 0.0, count: 12)

            // A bar shorter than one analysis window has no chroma at all: unknown, not "C".
            guard start + winN <= end else {
                barChords.append(nil)
                continue
            }
            var pos = start
            while pos + winN <= end {
                if cancelCheck() { return nil }
                for i in 0..<winN { buf[i] = Double(samples[pos + i]) * hann[i] }
                for mIdx in 0..<midiNotes.count {
                    let c = goertzelCoeff[mIdx]
                    var s0 = 0.0, s1 = 0.0, s2 = 0.0
                    for i in 0..<winN {
                        s0 = buf[i] + c * s1 - s2
                        s2 = s1
                        s1 = s0
                    }
                    let power = max(0.0, s1 * s1 + s2 * s2 - c * s1 * s2)
                    let mag = sqrt(power)
                    let midi = midiNotes[mIdx]
                    let pc = midi % 12
                    // Weight midrange chord body (E3..E5) strongly; track low register (C2..B3) separately for bass root!
                    let w = (midi >= 48 && midi <= 76) ? 1.0 : 0.65
                    chroma[pc] += mag * w
                    if midi <= 59 {
                        // Lower strings carry the bass root!
                        let lowW = midi <= 52 ? 1.35 : 0.90
                        bassChroma[pc] += mag * lowW
                    }
                }
                pos += hopN
            }

            let cSum = chroma.reduce(0, +) + 1e-9
            let bSum = bassChroma.reduce(0, +) + 1e-9
            for k in 0..<12 {
                chroma[k] /= cSum
                bassChroma[k] /= bSum
            }

            // Broadband noise distributes its energy across all twelve pitch classes.
            guard (chroma.max() ?? 0) >= 0.15 else {
                barChords.append(nil)
                continue
            }
            var bestScore = -1e9
            var bestRoot = 0
            var bestQual: ChordQuality = .major
            for tpl in templates {
                var score = 0.0
                for k in 0..<12 { score += chroma[k] * tpl.weights[k] }
                // Crucial bass-root bonus: cleanly separates Am (bass A) from C (bass C) and Em from G!
                score += 0.55 * bassChroma[tpl.rootPC]
                // Slight bonus if fifth is also present in bass
                score += 0.12 * bassChroma[(tpl.rootPC + 7) % 12]
                if score > bestScore {
                    bestScore = score
                    bestRoot = tpl.rootPC
                    bestQual = tpl.quality
                }
            }
            let name = ChordSymbol.noteNames[bestRoot] + bestQual.shortSuffix
            barChords.append(ChordSymbol(rawSymbol: name, rootPC: bestRoot, bassPC: bestRoot, quality: bestQual))
        }

        // Nothing but silence (or too little audio to analyse): there is no progression to report.
        guard let fallback = barChords.compactMap({ $0 }).first else { return nil }

        // Fill any silent bar with its harmonic neighbor (for full-sequence display)
        var filled: [ChordSymbol] = []
        for idx in 0..<barChords.count {
            if let c = barChords[idx] {
                filled.append(c)
            } else {
                // If repeating 4-bar cycle already exists earlier, mirror bar (idx - 4)
                if idx >= 4 {
                    filled.append(filled[idx - 4])
                } else {
                    filled.append(filled.last ?? fallback)
                }
            }
        }

        // Check if active bars strongly match a clean repeating cycle (4 bars, 2 bars, or 8 bars)
        var bestCycle = min(filled.count, 4)
        var bestCycleAcc = -1.0
        for candLen in [4, 2, 8] where filled.count >= candLen {
            // Vote most frequent chord at each phase slot (from non-silent bars!)
            var voted: [ChordSymbol] = []
            var matches = 0
            var totalActive = 0
            for slot in 0..<candLen {
                var counts: [String: (ChordSymbol, Int)] = [:]
                for b in stride(from: slot, to: barChords.count, by: candLen) {
                    if let c = barChords[b] {
                        let k = c.displayName
                        counts[k] = (c, (counts[k]?.1 ?? 0) + 1)
                    }
                }
                let winner = counts.values.max(by: { $0.1 < $1.1 })?.0 ?? filled[slot]
                voted.append(winner)
            }
            for b in 0..<barChords.count {
                if let c = barChords[b] {
                    totalActive += 1
                    if c.displayName == voted[b % candLen].displayName { matches += 1 }
                }
            }
            let acc = Double(matches) / Double(max(1, totalActive))
            // Prefer 4-bar cycle when accuracy >= 0.72 (most pop/indie/rock/folk progressions!)
            let bonus = (candLen == 4) ? 0.08 : 0.0
            if acc + bonus > bestCycleAcc && acc >= 0.65 {
                bestCycleAcc = acc + bonus
                bestCycle = candLen
            }
        }

        if bestCycleAcc >= 0.65 {
            var cycleBars: [ChordBar] = []
            for slot in 0..<bestCycle {
                var counts: [String: (ChordSymbol, Int)] = [:]
                for b in stride(from: slot, to: barChords.count, by: bestCycle) {
                    if let c = barChords[b] {
                        let k = c.displayName
                        counts[k] = (c, (counts[k]?.1 ?? 0) + 1)
                    }
                }
                let winner = counts.values.max(by: { $0.1 < $1.1 })?.0 ?? filled[slot]
                cycleBars.append(ChordBar(first: winner, second: nil))
            }
            return (ChordChart(bars: cycleBars, sourceLabel: "On-Device Detected (\(bestCycle)-bar cycle)"), filled, bestCycle)
        }

        let fullBars = filled.map { ChordBar(first: $0, second: nil) }
        return (ChordChart(bars: fullBars, sourceLabel: "On-Device Detected (\(fullBars.count) bars)"), filled, fullBars.count)
    }
}
