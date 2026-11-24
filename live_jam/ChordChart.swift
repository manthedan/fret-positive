import Foundation

// MARK: - First-Class Custom Chord Chart & On-Device Audio Chord Detector

enum ChordQuality: String, Codable, Equatable {
    case major
    case minor
    case dominant7
    case major7
    case minor7
    case sus2
    case sus4
    case dim
    case halfDim
    case aug
    case power

    var isMajor3rd: Bool {
        switch self {
        case .major, .dominant7, .major7, .aug: return true
        default: return false
        }
    }

    var primaryIntervals: [Int] {
        switch self {
        case .major:     return [0, 4, 7, 12]
        case .minor:     return [0, 3, 7, 12]
        case .dominant7: return [0, 4, 7, 10]
        case .major7:    return [0, 4, 7, 11]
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
        case .major, .major7, .sus2, .sus4, .power:
            return [0, 2, 4, 5, 7, 9, 11]
        case .dominant7:
            return [0, 2, 4, 5, 7, 9, 10]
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

    static func parse(_ token: String) -> ChordSymbol? {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Optional slash bass note (e.g. D/F#, Am7/G)
        let parts = trimmed.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        let mainStr = String(parts[0])
        guard let (rPC, consumed) = parseNotePC(mainStr) else { return nil }

        var bPC = rPC
        if parts.count == 2 {
            let bassStr = String(parts[1])
            if let (parsedBass, bassConsumed) = parseNotePC(bassStr), bassConsumed == bassStr.count {
                bPC = parsedBass
            } else {
                return nil
            }
        }

        let qualRaw = String(mainStr.dropFirst(consumed))
        let q = qualRaw.lowercased()
        let quality: ChordQuality
        if q.isEmpty || q == "maj" || q == "6" || q == "add9" || q == "add2" || q == "6/9" {
            quality = .major
        } else if q.contains("m7b5") || q.contains("ø") || q.contains("min7b5") {
            quality = .halfDim
        } else if q.contains("dim") || q.contains("°") {
            quality = .dim
        } else if q.contains("aug") || q.contains("+") {
            quality = .aug
        } else if q.contains("maj7") || q.contains("maj9") || q.contains("maj13") || q.contains("Δ") {
            quality = .major7
        } else if q.contains("sus2") {
            quality = .sus2
        } else if q.contains("sus4") || q.contains("sus") {
            quality = .sus4
        } else if q == "5" {
            quality = .power
        } else if q.hasPrefix("m") || q.hasPrefix("min") || q.hasPrefix("-") {
            if q.contains("7") || q.contains("9") || q.contains("11") || q.contains("13") {
                quality = .minor7
            } else {
                quality = .minor
            }
        } else if q.contains("7") || q.contains("9") || q.contains("11") || q.contains("13") {
            quality = .dominant7
        } else {
            return nil
        }

        return ChordSymbol(rawSymbol: trimmed, rootPC: rPC, bassPC: bPC, quality: quality)
    }

    var bassRootMidi: Int {
        // Place bass note comfortably in E1..D#3 (MIDI 36..47)
        let candidate = 36 + bassPC
        return candidate > 47 ? candidate - 12 : candidate
    }

    var chordPCs: [Int] {
        var pcs: [Int] = []
        for iv in quality.primaryIntervals {
            let pc = (rootPC + iv) % 12
            if !pcs.contains(pc) { pcs.append(pc) }
        }
        return pcs
    }

    var scalePCs: [Int] {
        return quality.scaleIntervals.map { (rootPC + $0) % 12 }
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
        return (buildVoicing(quality.primaryIntervals), buildVoicing(quality.colorIntervals))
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

    var summaryString: String {
        bars.map { $0.displayLabel }.joined(separator: " | ")
    }

    func bar(at barIdx: Int) -> ChordBar {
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
            let rawSegments = cleaned.split(separator: "|").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            for seg in rawSegments {
                if seg == "%", let prev = parsedBars.last {
                    parsedBars.append(prev)
                    continue
                }
                let tokens = seg.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map { String($0) }.filter { !$0.isEmpty }
                guard !tokens.isEmpty else { continue }
                guard let c1 = ChordSymbol.parse(tokens[0]) else { return nil }
                let c2: ChordSymbol?
                if tokens.count >= 2 {
                    if tokens[1] == "%" { c2 = nil }
                    else if let parsed2 = ChordSymbol.parse(tokens[1]) { c2 = parsed2 }
                    else { return nil }
                } else {
                    c2 = nil
                }
                parsedBars.append(ChordBar(first: c1, second: c2))
            }
        } else {
            let tokens = cleaned.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map { String($0) }.filter { !$0.isEmpty }
            for tok in tokens {
                if tok == "%", let prev = parsedBars.last {
                    parsedBars.append(prev)
                    continue
                }
                guard let c = ChordSymbol.parse(tok) else { return nil }
                parsedBars.append(ChordBar(first: c, second: nil))
            }
        }
        guard !parsedBars.isEmpty else { return nil }
        return ChordChart(bars: parsedBars, sourceLabel: sourceLabel)
    }

    // MARK: - 100% On-Device Local Audio -> Chord Chart Detector (Zero Cloud, Zero Streaming)

    /// Analyzes a local mono audio buffer bar-by-bar using a bass-weighted 12-tone musical DFT
    /// (MIDI 36..83, C2..B5) to infer the chord progression and optional repeating cycle!
    static func detect(fromMono samples: [Float], sampleRate: Double, bpm: Double) -> (chart: ChordChart, detectedBars: [ChordSymbol], cycleLen: Int) {
        let barSec = (60.0 / bpm) * 4.0
        let barSamples = max(1, Int((barSec * sampleRate).rounded()))
        let numBars = max(1, Int(floor(Double(samples.count) / Double(barSamples))))

        // Precompute exact musical frequencies for MIDI 36 (C2 = 65.4Hz) .. 83 (B5 = 987.8Hz)
        let midiNotes = Array(36...83)
        let freqs = midiNotes.map { 440.0 * pow(2.0, (Double($0) - 69.0) / 12.0) }

        // Evaluate energy at each musical pitch in 85ms Hann-windowed frames across a bar (stride 42.5ms)
        let winN = min(4096, max(1024, Int((0.085 * sampleRate).rounded())))
        let hopN = max(512, winN / 2)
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

        for b in 0..<numBars {
            let start = b * barSamples
            let end = min(samples.count, start + barSamples)
            // Compute bar RMS to detect silent/breathing bars cleanly
            var sumSq = 0.0
            for i in start..<end { let v = Double(samples[i]); sumSq += v * v }
            let rms = sqrt(sumSq / Double(max(1, end - start)))
            if rms < 0.010 {
                barChords.append(nil)
                continue
            }

            var chroma = [Double](repeating: 0.0, count: 12)
            var bassChroma = [Double](repeating: 0.0, count: 12)

            var pos = start
            while pos + winN <= end {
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

        // Fill any silent bar with its harmonic neighbor (for full-sequence display)
        var filled: [ChordSymbol] = []
        let fallback = barChords.compactMap { $0 }.first ?? ChordSymbol(rawSymbol: "D", rootPC: 2, bassPC: 2, quality: .major)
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
