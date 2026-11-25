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

    private struct QualityDetails {
        var alteredDominant = false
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
        /// Natural fourth / eleventh, including C11, Cm11 and add4.
        var addsEleventh = false
    }

    /// Strict quality grammar: `[family][extension][alterations]`, consumed to the last character.
    /// Anything left over (`Ambanana`, `Cfoo7bar`) is not a chord.
    private static func parseQualityDetails(_ qualRaw: String) -> (quality: ChordQuality, details: QualityDetails)? {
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
                switch (sign, degree) {
                case ("b", "5"), ("-", "5"): details.flatFive = true
                case ("#", "5"), ("+", "5"): details.sharpFive = true
                case ("b", "9"), ("-", "9"): details.flatNine = true
                case ("#", "9"), ("+", "9"): details.sharpNine = true
                case ("#", "11"), ("+", "11"): details.sharpEleven = true
                case ("b", "13"), ("-", "13"): details.flatThirteen = true
                case ("add", "4"), ("add", "11"): details.addsEleventh = true
                default: break
                }
            }
            return true
        }
        func eatSeventh() -> Bool {
            guard let degree = eat("13", "11", "9", "7") else {
                return false
            }
            details.naturalThirteenth = degree == "13"
            details.addsEleventh = degree == "11"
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
            if eatSeventh() {
                return result(alterationsOnly() ? .major7 : nil)
            }
            let six = eat("6/9", "69", "6") != nil
            return result(alterationsOnly() ? (six ? .major6 : .major) : nil)
        }
        if eat("min", "mi", "m", "-") != nil {
            // m(maj7) / mMaj7 is a MINOR triad with a major seventh: it must never be read as a major chord.
            if eat("maj") != nil {
                guard eatSeventh() else {
                    return nil
                }
                return result(alterationsOnly() ? .minorMajor7 : nil)
            }
            if eat("7b5", "7-5") != nil { return result(alterationsOnly() ? .halfDim : nil) }
            if eatSeventh() {
                return result(alterationsOnly() ? .minor7 : nil)
            }
            details.addsSixth = eat("6/9", "69", "6") != nil
            return result(alterationsOnly() ? .minor : nil)
        }
        let hasSeventh = eatSeventh()
        if eat("sus") != nil {
            let kind = eat("2", "4")
            details.addsMinorSeventh = hasSeventh
            return result(alterationsOnly() ? (kind == "2" ? .sus2 : .sus4) : nil)
        }
        if hasSeventh {
            if rest == "alt" {
                details.alteredDominant = true
                return result(.dominant7)
            }
            if rest == "+" { details.addsMinorSeventh = true; return result(.aug) }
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
        guard let parsed = parseQualityDetails(String(mainStr.dropFirst(consumed))) else {
            return nil
        }
        return ChordSymbol(rawSymbol: trimmed, rootPC: rPC, bassPC: bPC, quality: parsed.quality)
    }

    var qualitySuffix: Substring {
        let main = Self.splitSlashBass(Self.normalizeAccidentals(rawSymbol)).main
        return main.dropFirst(Self.parseNotePC(main)?.consumed ?? 0)
    }

    var spellsNaturalNinth: Bool {
        let suffix = qualitySuffix.lowercased()
        return suffix.contains("9") && !["add9", "6/9", "69", "b9", "#9", "-9", "+9"].contains { suffix.contains($0) }
    }

    var bassRootMidi: Int {
        let candidate = 36 + bassPC
        return candidate > 47 ? candidate - 12 : candidate
    }

    private var qualityDetails: QualityDetails {
        guard let parsed = Self.parseQualityDetails(String(qualitySuffix)), parsed.quality == quality else {
            return QualityDetails()
        }
        return parsed.details
    }

    /// Swaps the natural fifth for the written ♭5 / ♯5 (`C7b5` has no G in it).
    private static func alteringFifth(_ intervals: [Int], _ details: QualityDetails) -> [Int] {
        guard details.flatFive != details.sharpFive else { return intervals }
        return intervals.map { $0 % 12 == 7 ? $0 - 7 + (details.flatFive ? 6 : 8) : $0 }
    }

    private func primaryIntervals(_ d: QualityDetails) -> [Int] {
        var intervals = quality.primaryIntervals
        switch quality {
        case .dominant7 where d.alteredDominant: return [0, 4, 8, 10]
        case .dominant7 where d.addsEleventh && !d.sharpEleven: intervals = [0, 5, 7, 10]
        case .minor7 where d.addsEleventh && !d.sharpEleven: intervals = [0, 3, 10, 17]
        case .aug where d.addsMajorSeventh: intervals[3] = 11
        case .aug, .sus2, .sus4:
            if d.addsMinorSeventh {
                intervals[3] = 10
            }
        case .minor where d.addsSixth: intervals[3] = 9
        case .major, .minor:
            if d.addsEleventh {
                intervals[3] = 17
            }
        default: break
        }
        return Self.alteringFifth(intervals, d)
    }

    private func colorIntervals(_ d: QualityDetails) -> [Int] {
        var intervals = quality.colorIntervals
        switch quality {
        case .dominant7 where d.alteredDominant:
            return [4, 10, 13, 18]
        case .dominant7, .major7, .minor7, .minorMajor7:
            // Keep the third and seventh. Written tensions take the ninth and fifth slots.
            let seventh = quality == .major7 || quality == .minorMajor7 ? 11 : 10
            let third = quality == .minor7 || quality == .minorMajor7 ? 3 : 4
            let suspended = quality == .dominant7 && d.addsEleventh && !d.sharpEleven
            var tensions: [Int] = []
            if d.flatNine {
                tensions.append(13)
            }
            if d.sharpNine {
                tensions.append(15)
            }
            if d.sharpEleven {
                tensions.append(18)
            } else if d.addsEleventh && !suspended {
                tensions.append(17)
            }
            if d.flatThirteen {
                tensions.append(20)
            } else if d.naturalThirteenth {
                tensions.append(21)
            }
            if !tensions.isEmpty || suspended {
                if tensions.isEmpty || (tensions.count == 1 && !d.flatNine && !d.sharpNine
                    && (d.naturalThirteenth || quality != .dominant7)) {
                    tensions.insert(14, at: 0)
                }
                intervals = [suspended ? 5 : third, seventh] + tensions
                if intervals.count == 3 {
                    intervals.insert(7, at: 1)
                }
            }
        case .major6 where rawSymbol.contains("6/9") || rawSymbol.contains("69"): intervals = [2, 4, 7, 9]
        case .aug where d.addsMinorSeventh: intervals = [4, 8, 10, 12]
        case .aug where d.addsMajorSeventh: intervals = [4, 8, 11, 12]
        case .minor where d.addsSixth: intervals = [3, 7, 9, 14]
        case .major where d.addsEleventh: intervals = [4, 7, 12, 17]
        case .minor where d.addsEleventh: intervals = [3, 7, 12, 17]
        case .sus2 where d.addsMinorSeventh: intervals = [2, 7, 10, 14]
        default: break
        }
        return Self.alteringFifth(intervals, d)
    }

    var scalePCs: [Int] {
        let d = qualityDetails
        var intervals = quality.scaleIntervals
        if d.alteredDominant {
            intervals = [0, 1, 3, 4, 6, 8, 10]
        } else {
            if d.addsMinorSeventh, quality == .sus2 || quality == .sus4 {
                intervals = ChordQuality.dominant7.scaleIntervals
            } else if d.addsMajorSeventh, quality == .aug {
                intervals = [0, 2, 4, 6, 8, 9, 11]
            }
            intervals = Self.alteringFifth(intervals, d)
            if d.flatNine || d.sharpNine || d.sharpEleven || d.flatThirteen {
                var pcs = Set(intervals)
                if d.flatNine || d.sharpNine {
                    pcs.remove(2)
                }
                if d.flatNine {
                    pcs.insert(1)
                }
                if d.sharpNine {
                    pcs.insert(3)
                }
                if d.sharpEleven {
                    pcs.remove(5)
                    pcs.insert(6)
                }
                if d.flatThirteen {
                    pcs.remove(9)
                    pcs.insert(8)
                }
                intervals = pcs.sorted()
            }
        }
        return intervals.map { (rootPC + $0) % 12 }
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
        let details = qualityDetails
        return (buildVoicing(primaryIntervals(details)), buildVoicing(colorIntervals(details)))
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

        guard let fallback = barChords.lazy.compactMap({ $0 }).first else {
            return nil
        }
        var filled: [ChordSymbol] = []
        for (i, chord) in barChords.enumerated() {
            let neighbor = i >= 4 ? filled[i - 4] : filled.last ?? fallback
            filled.append(chord ?? neighbor)
        }

        // Check if active bars strongly match a clean repeating cycle (4 bars, 2 bars, or 8 bars)
        var bestCycle: [ChordSymbol] = []
        var bestScore = -1.0
        let activeCount = barChords.lazy.compactMap { $0 }.count
        for length in [4, 2, 8] where filled.count >= length {
            var cycle: [ChordSymbol] = []
            var matches = 0
            for slot in 0..<length {
                var counts: [String: (chord: ChordSymbol, count: Int)] = [:]
                for bar in stride(from: slot, to: barChords.count, by: length) {
                    guard let chord = barChords[bar] else {
                        continue
                    }
                    counts[chord.displayName, default: (chord, 0)].count += 1
                }
                let winner = counts.values.max { $0.count < $1.count }
                cycle.append(winner?.chord ?? filled[slot])
                matches += winner?.count ?? 0
            }
            let accuracy = Double(matches) / Double(activeCount)
            let score = accuracy + (length == 4 ? 0.08 : 0)
            if accuracy >= 0.65, score > bestScore {
                bestScore = score
                bestCycle = cycle
            }
        }
        if !bestCycle.isEmpty {
            let bars = bestCycle.map { ChordBar(first: $0, second: nil) }
            return (ChordChart(bars: bars, sourceLabel: "On-Device Detected (\(bars.count)-bar cycle)"), filled, bars.count)
        }

        let fullBars = filled.map { ChordBar(first: $0, second: nil) }
        return (ChordChart(bars: fullBars, sourceLabel: "On-Device Detected (\(fullBars.count) bars)"), filled, fullBars.count)
    }
}
