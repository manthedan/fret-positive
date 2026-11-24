import Foundation
import AVFoundation
import AudioToolbox

// Council v2 Strict Benchmark for PolyphonicGuitarTracker:
//   - Strict ±50 ms AND ±25 ms exact-pitch matching (Astra & Fable standard!)
//   - Reports Commit Latency (median & p90) AND Backdated Onset Error SD!
//   - Fixes same-pitch MIDI note-off ownership (Astra bug catch!)
//   - Tests: 1) Melody+Repeats, 2) Gymnopédie, 3) Simultaneous Triads,
//            4) Death with Dignity (134ms, 32 plucks),
//            5) Astra's Council Milestone: 134ms SAME-STRING repeats over 4 ringing drone strings,
//            6) Fable's Robustness Stress Test (RT60 0.45s room reverb + 130Hz laptop mic roll-off + 28dB SNR)!

struct GTNote {
    let timeSec: Double
    let durSec: Double
    let midi: Int
    let vel: UInt8
}

func renderAcousticGuitarFixture(notes: [GTNote], durationSec: Double, sr: Double = 48000.0) throws -> [Float] {
    let totalSamples = Int64((durationSec * sr).rounded())
    let engine = AVAudioEngine()
    let fmt = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2)!
    let guitar = AVAudioUnitSampler()
    engine.attach(guitar)
    engine.connect(guitar, to: engine.mainMixerNode, format: fmt)
    let maxChunk: AVAudioFrameCount = 512
    try engine.enableManualRenderingMode(.offline, format: fmt, maximumFrameCount: maxChunk)
    try engine.start()

    let bankURL = URL(fileURLWithPath: "/System/Library/Components/CoreAudio.component/Contents/Resources/gs_instruments.dls")
    try guitar.loadSoundBankInstrument(at: bankURL, program: 25, bankMSB: UInt8(kAUSampler_DefaultMelodicBankMSB), bankLSB: UInt8(kAUSampler_DefaultBankLSB))

    struct Act { let id: Int; let s: Int64; let on: Bool; let m: UInt8; let v: UInt8 }
    var acts: [Act] = []
    for (idx, n) in notes.enumerated() {
        let s0 = max(Int64(0), Int64((n.timeSec * sr).rounded()))
        let s1 = min(totalSamples, max(s0 + 128, Int64(((n.timeSec + n.durSec) * sr).rounded())))
        acts.append(Act(id: idx + 1, s: s0, on: true, m: UInt8(n.midi), v: n.vel))
        acts.append(Act(id: idx + 1, s: s1, on: false, m: UInt8(n.midi), v: 0))
    }
    acts.sort { a, b in a.s != b.s ? a.s < b.s : (!a.on && b.on) }

    var activeOwner: [UInt8: Int] = [:]
    var mono = [Float](repeating: 0, count: Int(totalSamples))
    let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: maxChunk)!
    var cur: Int64 = 0, idx = 0
    while cur < totalSamples {
        while idx < acts.count && acts[idx].s <= cur {
            let a = acts[idx]
            if a.on {
                if activeOwner[a.m] != nil { guitar.stopNote(a.m, onChannel: 0) }
                activeOwner[a.m] = a.id
                guitar.startNote(a.m, withVelocity: a.v, onChannel: 0)
            } else if activeOwner[a.m] == a.id {
                guitar.stopNote(a.m, onChannel: 0)
                activeOwner.removeValue(forKey: a.m)
            }
            idx += 1
        }
        var nextBound = min(totalSamples, cur + Int64(maxChunk))
        if idx < acts.count && acts[idx].s < nextBound { nextBound = acts[idx].s }
        let frames = AVAudioFrameCount(max(Int64(1), nextBound - cur))
        if try engine.renderOffline(frames, to: buf) == .success, let ch = buf.floatChannelData {
            let n = Int(buf.frameLength)
            for i in 0..<n { mono[Int(cur) + i] = 0.5 * (ch[0][i] + ch[1][i]) }
            cur += Int64(n)
        } else { break }
    }
    engine.stop()
    var pk: Float = 1e-6
    for v in mono { pk = max(pk, abs(v)) }
    let sc: Float = 0.70 / pk
    for i in 0..<mono.count { mono[i] *= sc }
    return mono
}

/// Simulates real room reverb + MacBook Pro mic 130 Hz bass roll-off + room noise (Fable's robustness check!)
func degradeRoomMic(_ x: [Float], sr: Double = 48000.0, rt60: Double = 0.45, drrDb: Double = 5.0, hpfHz: Double = 130.0, snrDb: Double = 28.0) -> [Float] {
    var rng: UInt64 = 0x123456789ABCDEF
    func nextRand() -> Double {
        rng = rng &* 6364136223846793005 &+ 1442695040888963407
        let u1 = max(1e-9, Double((rng >> 33)) / Double(1 << 31))
        rng = rng &* 6364136223846793005 &+ 1442695040888963407
        let u2 = Double((rng >> 33)) / Double(1 << 31)
        return sqrt(-2.0 * log(u1)) * cos(2.0 * .pi * u2)
    }
    // Simple early + sparse exponential tail reverb (fast O(N * taps) for deterministic room coloration)
    let taps: [(Int, Float)] = [
        (Int(0.009 * sr), 0.22), (Int(0.017 * sr), -0.18), (Int(0.029 * sr), 0.15),
        (Int(0.047 * sr), -0.12), (Int(0.071 * sr), 0.09), (Int(0.113 * sr), -0.06),
        (Int(0.179 * sr), 0.04), (Int(0.263 * sr), -0.025),
    ]
    let wetScale = Float(pow(10.0, -drrDb / 20.0))
    var y = x
    for i in 0..<x.count {
        var acc: Float = 0
        for (d, g) in taps where i >= d { acc += x[i - d] * g }
        y[i] += acc * wetScale
    }
    // 130 Hz laptop-mic bass roll-off HPF
    let w = 2.0 * Double.pi * hpfHz / sr
    let al = sin(w) / sqrt(2.0), c = cos(w), a0 = 1.0 + al
    let b0 = Float(((1 + c) / 2) / a0), b1 = Float(-(1 + c) / a0), b2 = b0
    let a1 = Float((-2 * c) / a0), a2 = Float((1 - al) / a0)
    var z1: Float = 0, z2: Float = 0
    var z = [Float](repeating: 0, count: y.count)
    var sumSq: Double = 0
    for i in 0..<y.count {
        let out = b0 * y[i] + z1
        z1 = b1 * y[i] - a1 * out + z2
        z2 = b2 * y[i] - a2 * out
        z[i] = out
        sumSq += Double(out * out)
    }
    let rms = sqrt(sumSq / Double(max(1, z.count)))
    let noiseStd = rms * pow(10.0, -snrDb / 20.0)
    var pk: Float = 1e-6
    for i in 0..<z.count {
        z[i] += Float(nextRand() * noiseStd)
        pk = max(pk, abs(z[i]))
    }
    let norm: Float = 0.70 / pk
    for i in 0..<z.count { z[i] *= norm }
    return z
}

struct CaseScore {
    let name: String
    let f1: Double
    let tp: Int
    let fp: Int
    let fn: Int
}

@discardableResult
func evaluateCase(name: String, mono: [Float], gtNotes: [GTNote], sr: Double = 48000.0, noiseFloorRMS: Double = 0.008) -> CaseScore {
    let tracker = PolyphonicGuitarTracker(sampleRate: sr, noiseFloorRMS: noiseFloorRMS)
    let hopN = tracker.hopSize
    var chunk = [Float](repeating: 0, count: hopN)
    var preds: [(commitSec: Double, onsetSec: Double, midi: Int)] = []
    var totalMs = 0.0
    var hops = 0
    var pos = 0

    while pos + hopN <= mono.count {
        for j in 0..<hopN { chunk[j] = mono[pos + j] }
        chunk.withUnsafeBufferPointer { ptr in
            let t0 = ProcessInfo.processInfo.systemUptime
            let evs = tracker.processSamples(ptr)
            totalMs += (ProcessInfo.processInfo.systemUptime - t0) * 1000.0
            for e in evs {
                if case .noteOn(_, let midi, let onsetSec, _, _) = e.kind {
                    preds.append((e.commitTimeSec, onsetSec, midi))
                }
            }
        }
        hops += 1
        pos += hopN
    }

    func score(tol: Double) -> (prec: Double, rec: Double, f1: Double, tp: Int, fp: Int, fn: Int, lats: [Double], errs: [Double]) {
        var matchedGT = Set<Int>()
        var tp = 0
        var lats: [Double] = []
        var errs: [Double] = []
        for p in preds {
            var bestIdx: Int? = nil
            var bestDt = tol + 1.0
            for (gi, g) in gtNotes.enumerated() where !matchedGT.contains(gi) {
                if g.midi == p.midi {
                    let dt = abs(p.onsetSec - g.timeSec)
                    if dt <= tol && dt < bestDt { bestDt = dt; bestIdx = gi }
                }
            }
            if let bi = bestIdx {
                matchedGT.insert(bi)
                tp += 1
                lats.append((p.commitSec - gtNotes[bi].timeSec) * 1000.0)
                errs.append((p.onsetSec - gtNotes[bi].timeSec) * 1000.0)
            }
        }
        let fp = preds.count - tp
        let fn = gtNotes.count - tp
        let prec = preds.isEmpty ? 0.0 : Double(tp) / Double(preds.count)
        let rec = gtNotes.isEmpty ? 0.0 : Double(tp) / Double(gtNotes.count)
        let f1 = (prec + rec) > 0 ? 2 * prec * rec / (prec + rec) : 0
        return (prec, rec, f1, tp, fp, fn, lats.sorted(), errs)
    }

    let s50 = score(tol: 0.050)
    let s25 = score(tol: 0.025)
    let medLat = s50.lats.isEmpty ? 0.0 : s50.lats[s50.lats.count / 2]
    let p90Lat = s50.lats.isEmpty ? 0.0 : s50.lats[min(s50.lats.count - 1, Int(Double(s50.lats.count) * 0.90))]
    let meanErr = s50.errs.isEmpty ? 0.0 : s50.errs.reduce(0, +) / Double(s50.errs.count)
    let sdErr = s50.errs.isEmpty ? 0.0 : sqrt(s50.errs.reduce(0) { $0 + ($1 - meanErr) * ($1 - meanErr) } / Double(s50.errs.count))

    print(String(format: "\n[%@] GT=%d | speed=%.3f ms/hop", name, gtNotes.count, totalMs / Double(max(1, hops))))
    print(String(format: "  Council v2 (±50ms): F1=%.1f%% (P=%.1f%% R=%.1f%% | TP=%d FP=%d FN=%d) | ±25ms F1=%.1f%%",
                 s50.f1 * 100, s50.prec * 100, s50.rec * 100, s50.tp, s50.fp, s50.fn, s25.f1 * 100))
    print(String(format: "  Commit latency: med=%.0f ms, p90=%.0f ms | Backdated onset err: mean=%+.1f ms, sd=%.1f ms",
                 medLat, p90Lat, meanErr, sdErr))
    if s50.f1 < 0.90 {
        let names = ["C","C#","D","Eb","E","F","F#","G","Ab","A","Bb","B"]
        let gtStr = gtNotes.map { "\(names[$0.midi%12])\($0.midi/12-1)@\(String(format:"%.2f",$0.timeSec))" }.joined(separator: " ")
        let prStr = preds.map { "\(names[$0.midi%12])\($0.midi/12-1)@\(String(format:"%.2f",$0.onsetSec))" }.joined(separator: " ")
        print("    GT:   \(gtStr)")
        print("    PRED: \(prStr)")
    }
    return CaseScore(name: name, f1: s50.f1, tp: s50.tp, fp: s50.fp, fn: s50.fn)
}

/// Decodes any AVAudioFile-readable recording (WAV, M4A/AAC, ...) to mono Float32 at its native sample rate.
func loadMonoRecording(_ path: String) throws -> (mono: [Float], sampleRate: Double) {
    let f = try AVAudioFile(forReading: URL(fileURLWithPath: path))
    let fmt = f.processingFormat
    let frames = AVAudioFrameCount(f.length)
    guard frames > 0, let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames) else {
        throw NSError(domain: "bench", code: 1, userInfo: [NSLocalizedDescriptionKey: "empty recording: \(path)"])
    }
    try f.read(into: buf)
    let n = Int(buf.frameLength)
    let chCount = Int(fmt.channelCount)
    guard let ch = buf.floatChannelData, chCount > 0 else {
        throw NSError(domain: "bench", code: 2, userInfo: [NSLocalizedDescriptionKey: "non-float recording: \(path)"])
    }
    var mono = [Float](repeating: 0, count: n)
    let inv = 1.0 / Float(chCount)
    for c in 0..<chCount {
        for i in 0..<n { mono[i] += ch[c][i] * inv }
    }
    return (mono, fmt.sampleRate)
}

/// Reads a Council R2 reference label file: `# header` then `timeSec<TAB>midi` per line.
func loadReferenceTSV(_ path: String) throws -> [GTNote] {
    let text = try String(contentsOfFile: path, encoding: .utf8)
    var out: [GTNote] = []
    for line in text.split(separator: "\n") where !line.hasPrefix("#") {
        let cols = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
        guard cols.count >= 2, let t = Double(cols[0]), let m = Int(cols[1]) else { continue }
        out.append(GTNote(timeSec: t, durSec: 0.0, midi: m, vel: 0))
    }
    return out
}

let case1GT: [GTNote] = [
    GTNote(timeSec: 0.2, durSec: 0.45, midi: 50, vel: 100),
    GTNote(timeSec: 0.7, durSec: 0.45, midi: 50, vel: 100),
    GTNote(timeSec: 1.2, durSec: 0.45, midi: 54, vel: 100),
    GTNote(timeSec: 1.7, durSec: 0.45, midi: 57, vel: 100),
    GTNote(timeSec: 2.2, durSec: 0.45, midi: 62, vel: 100),
    GTNote(timeSec: 2.7, durSec: 0.45, midi: 66, vel: 100),
    GTNote(timeSec: 3.2, durSec: 0.45, midi: 64, vel: 100),
    GTNote(timeSec: 3.7, durSec: 0.45, midi: 62, vel: 100),
    GTNote(timeSec: 4.2, durSec: 0.45, midi: 62, vel: 100),
    GTNote(timeSec: 4.7, durSec: 0.65, midi: 57, vel: 100),
]

let case2GT: [GTNote] = [
    GTNote(timeSec: 0.20, durSec: 1.80, midi: 43, vel: 95),
    GTNote(timeSec: 0.70, durSec: 1.10, midi: 59, vel: 88),
    GTNote(timeSec: 1.20, durSec: 0.80, midi: 62, vel: 92),
    GTNote(timeSec: 1.70, durSec: 0.60, midi: 66, vel: 96),
    GTNote(timeSec: 2.40, durSec: 1.80, midi: 50, vel: 95),
    GTNote(timeSec: 2.90, durSec: 1.10, midi: 57, vel: 88),
    GTNote(timeSec: 3.40, durSec: 0.80, midi: 61, vel: 92),
    GTNote(timeSec: 3.90, durSec: 0.60, midi: 66, vel: 96),
    GTNote(timeSec: 4.60, durSec: 1.80, midi: 40, vel: 95),
    GTNote(timeSec: 5.10, durSec: 1.10, midi: 55, vel: 88),
    GTNote(timeSec: 5.60, durSec: 0.80, midi: 59, vel: 92),
    GTNote(timeSec: 6.10, durSec: 0.60, midi: 62, vel: 96),
]

let case3GT: [GTNote] = [
    GTNote(timeSec: 0.20, durSec: 1.2, midi: 50, vel: 96), GTNote(timeSec: 0.21, durSec: 1.2, midi: 57, vel: 92), GTNote(timeSec: 0.22, durSec: 1.2, midi: 66, vel: 94),
    GTNote(timeSec: 1.60, durSec: 1.2, midi: 45, vel: 96), GTNote(timeSec: 1.61, durSec: 1.2, midi: 52, vel: 92), GTNote(timeSec: 1.62, durSec: 1.2, midi: 60, vel: 94),
    GTNote(timeSec: 3.00, durSec: 1.2, midi: 48, vel: 96), GTNote(timeSec: 3.01, durSec: 1.2, midi: 55, vel: 92), GTNote(timeSec: 3.02, durSec: 1.2, midi: 64, vel: 94),
    GTNote(timeSec: 4.40, durSec: 1.2, midi: 43, vel: 96), GTNote(timeSec: 4.41, durSec: 1.2, midi: 50, vel: 92), GTNote(timeSec: 4.42, durSec: 1.2, midi: 59, vel: 94),
]

func makeDeathWithDignityStyleGT() -> [GTNote] {
    let step = 60.0 / 112.0 / 4.0 // 0.1339s per 16th-note pluck (~7.5 plucks/sec!)
    let barPatterns: [[Int]] = [
        [44, 59, 51, 63, 56, 66, 51, 63, 44, 59, 51, 63, 56, 63, 51, 59],
        [40, 59, 52, 63, 56, 59, 52, 63, 40, 59, 52, 63, 56, 63, 52, 59],
    ]
    var out: [GTNote] = []
    var t = 0.20
    for pat in barPatterns {
        for (idx, m) in pat.enumerated() {
            let vel: UInt8 = (idx % 4 == 0) ? 84 : (idx % 2 == 0 ? 74 : 68)
            out.append(GTNote(timeSec: t, durSec: step * 5.2, midi: m, vel: vel))
            t += step
        }
    }
    return out
}

// Astra's Council Milestone: ONE quiet pitch plucked TWICE 134 ms apart over FOUR ringing drone strings!
func makeAstraMilestone134msRepeatGT() -> [GTNote] {
    let step = 0.134
    return [
        // 4 ringing drone strings established cleanly
        GTNote(timeSec: 0.20, durSec: 2.2, midi: 44, vel: 82), // Ab2
        GTNote(timeSec: 0.35, durSec: 2.0, midi: 51, vel: 78), // Eb3
        GTNote(timeSec: 0.50, durSec: 1.8, midi: 56, vel: 76), // Ab3
        GTNote(timeSec: 0.65, durSec: 1.6, midi: 59, vel: 76), // B3
        // Quiet 5th voice (Eb4=63) plucked TWICE 134 ms apart over all 4 ringing drones!
        GTNote(timeSec: 0.90, durSec: 0.5, midi: 63, vel: 72),
        GTNote(timeSec: 0.90 + step, durSec: 0.6, midi: 63, vel: 72),
        // And again on F#4=66 (134 ms apart) over ringing drones!
        GTNote(timeSec: 1.45, durSec: 0.5, midi: 66, vel: 70),
        GTNote(timeSec: 1.45 + step, durSec: 0.6, midi: 66, vel: 70),
    ]
}

@main
enum BenchMain {
    static func main() {
        print("=== Council v2 Polyphonic Guitar Tracker — Strict ±50ms Benchmark ===")
        do {
            var scores: [CaseScore] = []
            scores.append(evaluateCase(name: "1. Single-Note Acoustic Melody + Repeats", mono: try renderAcousticGuitarFixture(notes: case1GT, durationSec: 5.8), gtNotes: case1GT))
            scores.append(evaluateCase(name: "2. Gymnopédie Overlapping Fingerpicking", mono: try renderAcousticGuitarFixture(notes: case2GT, durationSec: 7.2), gtNotes: case2GT))
            scores.append(evaluateCase(name: "3. Simultaneous Acoustic Triads (D-Am-C-G)", mono: try renderAcousticGuitarFixture(notes: case3GT, durationSec: 6.0), gtNotes: case3GT))

            let dwdGT = makeDeathWithDignityStyleGT()
            let dwdMono = try renderAcousticGuitarFixture(notes: dwdGT, durationSec: 5.4)
            scores.append(evaluateCase(name: "4. Death with Dignity Fast 16th (134ms, 32 plucks — Clean)", mono: dwdMono, gtNotes: dwdGT))
            scores.append(evaluateCase(name: "5. Death with Dignity (Room Reverb + 130Hz Laptop Mic + 28dB SNR)", mono: degradeRoomMic(dwdMono), gtNotes: dwdGT))

            let astraGT = makeAstraMilestone134msRepeatGT()
            scores.append(evaluateCase(name: "6. Astra Milestone: 134ms Same-String Repeats over 4 Drones", mono: try renderAcousticGuitarFixture(notes: astraGT, durationSec: 2.8), gtNotes: astraGT))

            // Real acoustic guitar recordings scored against the Council R2 reference labels (whole file, ±50 ms).
            let realCases: [(name: String, audio: String, reference: String)] = [
                ("7. Real Guitar A — Solo (solo_mic_dry.wav)", "fixtures/real_guitar/solo_mic_dry.wav", "research/council_r2_astra/A.reference.tsv"),
                ("8. Real Guitar B — Memo (new_recording.m4a)", "fixtures/real_guitar/new_recording.m4a", "research/council_r2_astra/B.reference.tsv"),
            ]
            for rc in realCases {
                let (mono, sr) = try loadMonoRecording(rc.audio)
                scores.append(evaluateCase(name: rc.name, mono: mono, gtNotes: try loadReferenceTSV(rc.reference), sr: sr))
            }

            print("\n=== 8-Benchmark Guitar Accuracy (strict ±50 ms, exact pitch) ===")
            for sc in scores {
                print(String(format: "  F1=%6.2f%%  TP=%2d FP=%2d FN=%2d  %@", sc.f1 * 100, sc.tp, sc.fp, sc.fn, sc.name))
            }
            let mean = scores.reduce(0.0) { $0 + $1.f1 } / Double(max(1, scores.count))
            print(String(format: "  8-BENCHMARK MEAN F1 = %.2f%%", mean * 100))

            // Real studio dry acoustic guitar recording sanity check
            for relPath in ["fixtures/acoustic_bench/acoustic_contrails_bm_110.wav", "fixtures/acoustic_bench/acoustic_chill_bm_100.wav"] {
                let u = URL(fileURLWithPath: relPath)
                guard FileManager.default.fileExists(atPath: u.path) else { continue }
                let f = try AVAudioFile(forReading: u)
                let nF = AVAudioFrameCount(f.length)
                let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: nF)!
                try f.read(into: b)
                let arr = Array(UnsafeBufferPointer(start: b.floatChannelData![0], count: Int(nF)))
                let poly = PolyphonicGuitarTracker(sampleRate: f.processingFormat.sampleRate, noiseFloorRMS: 0.008)
                var attacks: [String] = []
                var chords: [String] = []
                let names = ["C","C#","D","Eb","E","F","F#","G","Ab","A","Bb","B"]
                arr.withUnsafeBufferPointer { ptr in
                    for ev in poly.processSamples(ptr) {
                        switch ev.kind {
                        case .noteOn(_, let m, _, _, _):
                            attacks.append("\(names[m % 12])\((m / 12) - 1)")
                        case .chordUpdate(let c):
                            if let c = c, chords.last != c { chords.append(c) }
                        default: break
                        }
                    }
                }
                print("\n[Real Studio: \(u.lastPathComponent)]")
                print("  Detected \(attacks.count) note attacks (first 24): \(attacks.prefix(24).joined(separator: " "))")
                print("  Chords: \(chords.prefix(12).joined(separator: " -> "))")
            }
        } catch {
            fputs("Benchmark error: \(error)\n", stderr)
            exit(1)
        }
    }
}
