import Foundation
import Accelerate

// MARK: - Native Swift/Accelerate Streaming Port of JIT-MPE S-s1 (86k params, MIT License)
// Original model & weights: Yoshiyuki Kobayashi (2026), https://github.com/Frieve-A/jit-mpe
// Runs causal 20 ms streaming frames with zero Python/PyTorch dependencies using Apple vDSP!

final class JITMPECore {
    static let numNotes = 88   // MIDI 21 (A0) ... 108 (C8)
    static let numBands = 300  // MIDI 21..120, 3 bins/semitone
    static let stemC = 24
    static let encD = 64
    static let intRank = 16
    static let numDelays = 5   // (0, 20, 40, 80, 160 ms)
    static let numOnsetDelays = 3 // (20, 40, 80 ms)

    private static let dilations = [1, 1, 2, 4, 8, 16, 32, 64]
    private static let harmonics: [Double] = [0.5, 1, 1.5, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]
    private static let harmonicBands: [Int] = harmonics.map { 1 + Int(floor(36.0 * log2($0) + 0.5)) }
    private static let offsets = [0, 1, -1, 2, -2, 5, -5, 7, -7, 12, -12, 19, -19, 24, -24]

    // Frontend (asymmetric causal 2-window FFT -> 300 log-freq bands)
    let sampleRate: Double
    let hopSize: Int // 20 ms (960 @ 48kHz, 882 @ 44.1kHz)
    private let winLen0: Int
    private let winLen1: Int
    private let nfft0: Int
    private let nfft1: Int
    private let log2n0: vDSP_Length
    private let log2n1: vDSP_Length
    private let fft0: FFTSetup
    private let fft1: FFTSetup
    // Each asymmetric window is pre-scaled by 0.5 (see `makeAsymWindow`) and stored split into its even and odd
    // samples: the FFT wants its input de-interleaved, so the audio is split first and windowed in place.
    private let winEven0: [Float]
    private let winOdd0: [Float]
    private let winEven1: [Float]
    private let winOdd1: [Float]

    /// Sparse triangular log-frequency filterbank in CSR form: band `k` is the dot product of
    /// `weights[weightOffset[k] ..< weightOffset[k + 1]]` with the magnitude spectrum starting at `startBin[k]`.
    /// Each band's weights are zero-padded to a multiple of 8 so the dot product is a plain SIMD8 loop (the
    /// magnitude buffers carry `LogBandBank.padding` spare floats for the last band's overhang).
    private struct LogBandBank {
        static let padding = 8
        var startBin: [Int] = []
        var weightOffset: [Int] = [0]
        var weights: [Float] = []
        /// One past the highest spectrum bin any band weights; magnitudes above it are never computed.
        var binCount = 0

        mutating func append(startBin bin: Int, weights ws: [Float]) {
            startBin.append(bin)
            weights.append(contentsOf: ws)
            weights.append(contentsOf: [Float](repeating: 0, count: (8 - ws.count % 8) % 8))
            weightOffset.append(weights.count)
            binCount = max(binCount, bin + ws.count)
        }
    }
    private let bank0: LogBandBank
    private let bank1: LogBandBank

    // Causal audio history as a mirrored ring: every sample is stored at `i` and `i + audioHistCap`, so the
    // newest `audioHistCap` samples are always one contiguous run ending at `audioHead + audioHistCap`
    // (a 20 ms push costs two short copies instead of sliding the whole 64 KB history).
    private var audioRing: [Float]
    private var audioHead = 0
    private let audioHistCap: Int
    private var real0: [Float]; private var imag0: [Float]; private var mag0: [Float]
    private var real1: [Float]; private var imag1: [Float]; private var mag1: [Float]
    private var featBuf = [Float](repeating: 0, count: 2 * numBands)

    // Loaded Float32 model weights (from jit_mpe_s1.bin).
    //
    // Every `…Left` matrix is the constant left operand of a `multiply` call, kept in the layout that call wants
    // (see `leftOperand`). Depthwise kernels are stored one [3 (time), 8] block per channel: 7 frequency taps
    // plus a zero pad.
    private let affineMean: [Float]      // [2, 300]
    private let affineInvStd: [Float]    // [2, 300]
    private let l0Left: [Float]          // 3 x [24, 42]: the stem kernel against `stemCols`, one per `ringPhase`
    private let l0Bias: [Float]          // [24]
    private let dwKernels: [Float]       // [7, 24] x [3, 8]
    private let dwBias: [Float]          // [7, 24]
    private let pwLeft: [Float]          // 7 x [24, 24]
    private let pwBias: [Float]          // [7, 24]
    private let tapRuns: [[TapRun]]      // per depthwise layer: output runs that share one set of in-range taps
    private let gatherLeft: [Float]      // [64, 432] (18 harmonics x 24 channels)
    private let gatherBiasT: [Float]     // [64, 88] = gatherBias + noteBias
    private let gatherSpans: [Span]      // gatheredT[k·24 + c, p] <- towerPhases[band_k mod 3][c][p + band_k div 3]
    private let intervalLeft: [Float]    // [240, 64] (15 neighbour offsets x rank 16)
    private let intervalBias: [Float]    // [16]
    private let intervalSpans: [Span]    // mT[r, p] += intervalProj[k·16 + r, p + offsets[k]]
    private let intervalOutLeft: [Float] // [64, 16]
    private let intervalOutBias: [Float] // [64]
    private let normWeight: [Float]      // [64]
    private let normBias: [Float]        // [64]
    private let gruWihLeft: [Float]      // [192, 64]
    private let gruWhhLeft: [Float]      // [192, 64]
    private let gruBiasRZ: [Float]       // [128] = (gruBih + gruBhh) for the reset / update gates
    private let gruBihN: [Float]         // [64] input bias of the candidate gate
    private let gruBhhN: [Float]         // [64] hidden bias of the candidate gate
    private let presLeft: [Float]        // [5, 64]
    private let presBiasFull: [Float]    // [88, 5] = presBias + presNoteBias
    private let onsetWeightT: [Float]    // [64, 3, 88] (per-note weights; one 88-note row per (feature, delay))
    private let onsetBiasT: [Float]      // [3, 88]
    let calibrationBias: [Float]         // [88, 5]

    // Streaming recurrent state (zero-initialized).
    //
    // Every conv layer needs its input at frames t-2, t-1 and t, kept in three slots per layer; advancing time is
    // one `ringPhase` rotation — no copies, no allocations.
    //
    // Layer 0 (the full 3x7 stem conv) is one matrix product against `stemCols`: its 42 rows are the three
    // frames' two feature rows, each at the seven frequency shifts of the kernel (zero where a shift runs off
    // the band edge), so a frame only writes its own 14 rows. Layers 1..7 keep [24, 300] slots in `convRing`,
    // each layer writing its output straight into the next layer's slot for frame t; the tower's final output
    // [24, 300] lives in one extra slot at `towerOut`.
    private static let stemTaps = 7
    private static let stemSlot = 2 * stemTaps * numBands
    private static let towerSlot = stemC * numBands
    private static let towerOut = 7 * 3 * towerSlot
    private var stemCols = [Float](repeating: 0, count: 3 * stemSlot)   // [3 (frame slot), 2, 7 (shift)] x [300]
    private var convRing = [Float](repeating: 0, count: towerOut + towerSlot)
    private var ringPhase = 0   // which of the three slots holds frame t
    private var gruHT = [Float](repeating: 0, count: encD * numNotes)

    // Preallocated scratch buffers (zero hot-path allocations!).
    //
    // The note encoder works in a note-LAST layout: every per-note tensor is stored [feature, note] (suffix `T`).
    // A PyTorch `Linear` is then literally `W · X` with the constant weight on the left, so no matrix is ever
    // transposed per frame, and every per-note loop (biases, LayerNorm, GRU gates, onset head) runs across the
    // 88 notes of one contiguous row.
    private static let phaseBands = numBands / 3
    private var dwOut = [Float](repeating: 0, count: stemC * numBands)
    private var pwOut = [Float](repeating: 0, count: stemC * numBands)
    private var towerPhases = [Float](repeating: 0, count: 3 * stemC * phaseBands)       // [3, 24, 100]
    private var gatheredT = [Float](repeating: 0, count: harmonics.count * stemC * numNotes) // [432, 88]
    private var vT = [Float](repeating: 0, count: encD * numNotes)
    private var intervalProj = [Float](repeating: 0, count: offsets.count * intRank * numNotes) // [240, 88]
    private var mT = [Float](repeating: 0, count: intRank * numNotes)
    private var intOutT = [Float](repeating: 0, count: encD * numNotes)
    private var zT = [Float](repeating: 0, count: encD * numNotes)
    private var giT = [Float](repeating: 0, count: 3 * encD * numNotes)
    private var ghT = [Float](repeating: 0, count: 3 * encD * numNotes)
    private var gateRZ = [Float](repeating: 0, count: 2 * encD * numNotes)
    private var gateN = [Float](repeating: 0, count: encD * numNotes)
    private var presT = [Float](repeating: 0, count: numDelays * numNotes)
    private var onsetT = [Float](repeating: 0, count: numOnsetDelays * numNotes)
    private(set) var presenceLogits = [Float](repeating: 0, count: numNotes * numDelays)
    private(set) var onsetProbs = [Float](repeating: 0, count: numNotes * numOnsetDelays)

    /// One contiguous run of floats inside a precomputed gather plan (offsets in floats).
    private struct Span {
        let dst: Int
        let src: Int
        let count: Int
    }

    /// Output bands `start ..< end` of a conv row all see frequency taps `firstTap ... lastTap` in range.
    private struct TapRun {
        let start: Int
        var end: Int
        let firstTap: Int
        let lastTap: Int
    }

    #if JITMPE_PROFILE
    /// Per-stage wall-clock accumulators for `evals/bench_hotpaths.swift` (only in -DJITMPE_PROFILE builds).
    static let stageNames = ["Frontend (FFT0+FFT1+Bank)", "L0 Conv", "L1-7 Depthwise", "L1-7 Pointwise",
                             "Harmonic Gather", "Interval+LayerNorm", "GRU", "Presence+Onset Heads"]
    var stageNanos = [UInt64](repeating: 0, count: 8)
    private var stageMark: UInt64 = 0
    @inline(__always) private func markStage() { stageMark = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
    @inline(__always) private func lap(_ stage: Int) {
        let t = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        stageNanos[stage] &+= t &- stageMark
        stageMark = t
    }
    #else
    @inline(__always) private func markStage() {}
    @inline(__always) private func lap(_ stage: Int) {}
    #endif

    static func resolveWeightsURL() -> URL? {
        let exeDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        var candidates: [URL] = []
        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appendingPathComponent("jit_mpe_s1.bin"))
            candidates.append(resURL.appendingPathComponent("models/jit_mpe_s1.bin"))
        }
        candidates.append(contentsOf: [
            exeDir.appendingPathComponent("models/jit_mpe_s1.bin"),
            exeDir.appendingPathComponent("../Resources/jit_mpe_s1.bin").standardizedFileURL,
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("live_jam/models/jit_mpe_s1.bin"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("models/jit_mpe_s1.bin"),
        ])
        for c in candidates where FileManager.default.fileExists(atPath: c.path) {
            return c
        }
        return nil
    }

    init?(sampleRate: Double = 48000.0, weightsURL: URL? = JITMPECore.resolveWeightsURL()) {
        // The frontend sizes its windows from the rate: a zero, negative, NaN or absurd device rate must fail
        // the init (the tracker then runs DSP-only) instead of trapping on a nonsensical buffer size.
        guard sampleRate >= 8000.0 && sampleRate <= 384000.0 else { return nil }
        guard let url = weightsURL,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = (attrs[.size] as? NSNumber)?.intValue,
              fileSize >= 12 && fileSize <= 32 * 1024 * 1024,
              let data = try? Data(contentsOf: url), data.count >= 12 else {
            return nil
        }
        // Check header "JMPE", version=1, floatCount
        guard data[0] == 0x4A, data[1] == 0x4D, data[2] == 0x50, data[3] == 0x45 else {
            return nil
        }
        let version = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self) }
        let totalFloats = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self) }
        let payloadBytes = Int(totalFloats) * MemoryLayout<Float>.stride
        guard version == 1, data.count >= 12 + payloadBytes else { return nil }

        let N = Self.numNotes, D = Self.encD, C = Self.stemC, R = Self.intRank
        let affine = 4 * Self.numBands
        let stem = C * 2 * 21 + C
        let tower = (Self.dilations.count - 1) * (C * 21 + C + C * C + C)
        let gather = Self.harmonicBands.count * C * D + D + N * D
        let interval = Self.offsets.count * D * R + R + D * R + 3 * D
        let gru = 2 * (3 * D * D + 3 * D)
        let presence = Self.numDelays * (D + 1 + 2 * N) // includes calibration
        let onset = N * Self.numOnsetDelays * (D + 1)
        let expectedTotalFloats = affine + stem + tower + gather + interval + gru + presence + onset
        guard Int(totalFloats) >= expectedTotalFloats else { return nil }
        var allFloats = [Float](repeating: 0, count: expectedTotalFloats)
        _ = allFloats.withUnsafeMutableBytes { data.copyBytes(to: $0, from: 12..<(12 + $0.count)) }
        // One NaN / Inf weight poisons every activation after it: a corrupt file is rejected, never run.
        guard allFloats.allSatisfy(\.isFinite) else { return nil }

        var cursor = 0
        func take(_ n: Int) -> [Float] {
            let slice = Array(allFloats[cursor..<(cursor + n)])
            cursor += n
            return slice
        }

        // The row loops below walk the 88 notes in SIMD8 steps, and the harmonic gather splits the bands 12 at a time.
        precondition(N % 8 == 0 && Self.numBands % 12 == 0, "JITMPECore: unsupported note / band count")

        self.affineMean = take(2 * Self.numBands)
        let stdRaw = take(2 * Self.numBands)
        self.affineInvStd = stdRaw.map { 1.0 / max($0, 1e-8) }
        // Stem kernel, file layout [24, 2, 3 (time: t-2, t-1, t), 7]. Against `stemCols` the column of frame slot
        // `s` belongs to kernel time `(s - phase + 2) mod 3` when `phase` is the slot of frame t.
        let l0Kernel = take(C * 2 * 21)
        var l0L: [Float] = []
        for phase in 0..<3 {
            var w = [Float](repeating: 0, count: C * 42)
            for oc in 0..<C {
                for slot in 0..<3 {
                    let time = (slot - phase + 5) % 3
                    for j in 0..<14 { w[oc * 42 + slot * 14 + j] = l0Kernel[(oc * 2 + j / 7) * 21 + time * 7 + j % 7] }
                }
            }
            l0L.append(contentsOf: Self.leftOperand(w, rows: C, inner: 42))
        }
        self.l0Left = l0L
        self.l0Bias = take(C)

        var dwK: [Float] = [], dwB: [Float] = [], pwL: [Float] = [], pwB: [Float] = []
        for _ in 1...7 {
            dwK.append(contentsOf: Self.padKernels(take(C * 21)))
            dwB.append(contentsOf: take(C))
            pwL.append(contentsOf: Self.leftOperand(take(C * C), rows: C, inner: C))
            pwB.append(contentsOf: take(C))
        }
        self.dwKernels = dwK; self.dwBias = dwB; self.pwLeft = pwL; self.pwBias = pwB
        self.tapRuns = Self.dilations.dropFirst().map { Self.makeTapRuns(dilation: $0) }

        // Harmonic gather. File layout [432, 64]: v[p, d] = Σ_j gathered[p, j] · W[j, d], i.e. vT = Wᵀ · gatheredT.
        let KC = Self.harmonicBands.count * C
        self.gatherLeft = Self.leftOperand(Self.transpose(take(KC * D), rows: KC, cols: D), rows: D, inner: KC)
        let gatherBias = take(D)
        var gatherPlan: [Span] = []
        for (k, band) in Self.harmonicBands.enumerated() {
            // Band 3p + band_k is entry (p + q0) of phase `phase` once the tower is split into every-third-band rows.
            let phase = ((band % 3) + 3) % 3
            let q0 = (band - phase) / 3
            let pLo = max(0, -q0), pHi = min(N, Self.phaseBands - q0)
            guard pLo < pHi else { continue }
            for c in 0..<C {
                gatherPlan.append(Span(dst: (k * C + c) * N + pLo, src: (phase * C + c) * Self.phaseBands + q0 + pLo, count: pHi - pLo))
            }
        }
        self.gatherSpans = gatherPlan
        let noteBias = take(N * D)
        var gBiasT = [Float](repeating: 0, count: D * N)
        for d in 0..<D {
            for p in 0..<N { gBiasT[d * N + p] = gatherBias[d] + noteBias[p * D + d] }
        }
        self.gatherBiasT = gBiasT

        // Interval aggregation. File layout [15 · 64, 16]: m[p, r] = Σ_k Σ_d v[p + offsets[k], d] · W[k·64 + d, r].
        // Projecting every note once through all 15 offset blocks ([240, 64] · vT) and then summing the shifted
        // rows gives the same result without materialising the [88, 960] neighbourhood matrix.
        let intervalW = take(Self.offsets.count * D * R)
        var intervalNatural = [Float](repeating: 0, count: Self.offsets.count * R * D)
        for k in 0..<Self.offsets.count {
            for r in 0..<R {
                for d in 0..<D { intervalNatural[(k * R + r) * D + d] = intervalW[(k * D + d) * R + r] }
            }
        }
        self.intervalLeft = Self.leftOperand(intervalNatural, rows: Self.offsets.count * R, inner: D)
        self.intervalBias = take(R)
        var intervalPlan: [Span] = []
        for (k, offset) in Self.offsets.enumerated() {
            let pLo = max(0, -offset), pHi = min(N, N - offset)
            guard pLo < pHi else { continue }
            for r in 0..<R {
                intervalPlan.append(Span(dst: r * N + pLo, src: (k * R + r) * N + pLo + offset, count: pHi - pLo))
            }
        }
        self.intervalSpans = intervalPlan
        self.intervalOutLeft = Self.leftOperand(take(D * R), rows: D, inner: R)
        self.intervalOutBias = take(D)
        self.normWeight = take(D)
        self.normBias = take(D)

        self.gruWihLeft = Self.leftOperand(take(3 * D * D), rows: 3 * D, inner: D)
        self.gruWhhLeft = Self.leftOperand(take(3 * D * D), rows: 3 * D, inner: D)
        let bih = take(3 * D), bhh = take(3 * D)
        self.gruBiasRZ = (0..<(2 * D)).map { bih[$0] + bhh[$0] }
        self.gruBihN = Array(bih[(2 * D)...])
        self.gruBhhN = Array(bhh[(2 * D)...])

        self.presLeft = Self.leftOperand(take(Self.numDelays * D), rows: Self.numDelays, inner: D)
        let presBias = take(Self.numDelays), presNoteBias = take(N * Self.numDelays)
        self.presBiasFull = (0..<(N * Self.numDelays)).map { presBias[$0 % Self.numDelays] + presNoteBias[$0] }
        // Stored as [88, 64, 3]; regrouping to [64, 3, 88] turns each onset logit into a running sum across notes.
        let K = Self.numOnsetDelays
        let onsetW = take(N * D * K)
        var onsetWT = [Float](repeating: 0, count: onsetW.count)
        for p in 0..<N {
            for d in 0..<D {
                for k in 0..<K { onsetWT[(d * K + k) * N + p] = onsetW[(p * D + d) * K + k] }
            }
        }
        self.onsetWeightT = onsetWT
        let onsetBias = take(N * K)
        var onsetBT = [Float](repeating: 0, count: K * N)
        for p in 0..<N {
            for k in 0..<K { onsetBT[k * N + p] = onsetBias[p * K + k] }
        }
        self.onsetBiasT = onsetBT
        self.calibrationBias = take(N * Self.numDelays)

        // Frontend setup (asymmetric windows matching jit_mpe/frontend.py at native sampleRate!)
        self.sampleRate = sampleRate
        self.hopSize = Int((0.020 * sampleRate).rounded())

        func makeAsymWindow(ms: Double, fallMs: Double) -> ([Float], Int) {
            let n = Int((ms * sampleRate / 1000.0).rounded())
            let nf = Int((fallMs * sampleRate / 1000.0).rounded())
            let nr = max(1, n - nf)
            var w = [Float](repeating: 0, count: n)
            var sum: Double = 0
            for i in 0..<nr {
                let v = 0.5 * (1.0 - cos(Double.pi * (Double(i) + 0.5) / Double(nr)))
                w[i] = Float(v); sum += v
            }
            for i in 0..<nf {
                let v = 0.5 * (1.0 + cos(Double.pi * (Double(i) + 0.5) / Double(nf)))
                w[nr + i] = Float(v); sum += v
            }
            // The extra 0.5 undoes vDSP_fft_zrip's 2x scaling (to match torch.fft.rfft); folding it into the window
            // is exact (a power of two) and saves two full-spectrum scaling passes per frame.
            let inv = Float(1.0 / max(sum, 1e-9))
            for i in 0..<n { w[i] = w[i] * inv * 0.5 }
            var nfft = 1
            while nfft < n { nfft <<= 1 }
            return (w, nfft)
        }

        let (w0, nf0) = makeAsymWindow(ms: 4096.0 / 48.0, fallMs: 10.0)
        let (w1, nf1) = makeAsymWindow(ms: 16384.0 / 48.0, fallMs: 20.0)
        // Even / odd samples of a window, both (n + 1) / 2 long (an odd-length window's odd half ends in a zero).
        func evenOdd(_ w: [Float]) -> ([Float], [Float]) {
            let pairs = (w.count + 1) / 2
            return ((0..<pairs).map { w[2 * $0] }, (0..<pairs).map { 2 * $0 + 1 < w.count ? w[2 * $0 + 1] : 0 })
        }
        (self.winEven0, self.winOdd0) = evenOdd(w0); self.winLen0 = w0.count; self.nfft0 = nf0
        (self.winEven1, self.winOdd1) = evenOdd(w1); self.winLen1 = w1.count; self.nfft1 = nf1
        self.log2n0 = vDSP_Length(log2(Double(nf0)))
        self.log2n1 = vDSP_Length(log2(Double(nf1)))
        self.fft0 = vDSP_create_fftsetup(self.log2n0, FFTRadix(kFFTRadix2))!
        self.fft1 = vDSP_create_fftsetup(self.log2n1, FFTRadix(kFFTRadix2))!

        func makeLogFreqBank(nfft: Int) -> LogBandBank {
            let halfBins = nfft / 2 + 1
            let df = sampleRate / Double(nfft)
            func midiHz(_ m: Double) -> Double { 440.0 * pow(2.0, (m - 69.0) / 12.0) }
            var bands = LogBandBank()
            for k in 0..<Self.numBands {
                let centre = 21.0 + (Double(k) - 1.0) / 3.0
                let fc = midiHz(centre)
                let fl = midiHz(centre - 1.0 / 3.0)
                let fh = midiHz(centre + 1.0 / 3.0)
                let bLo = max(0, Int(floor(fl / df)))
                let bHi = min(halfBins - 1, Int(ceil(fh / df)))
                if (fh - fl) / 2.0 > df, bLo <= bHi {
                    var ws = [Float](repeating: 0, count: bHi - bLo + 1)
                    var sum: Double = 0
                    for b in bLo...bHi {
                        let fb = Double(b) * df
                        let tri = max(0.0, min((fb - fl) / (fc - fl), (fh - fb) / (fh - fc)))
                        ws[b - bLo] = Float(tri)
                        sum += tri
                    }
                    if sum > 0 {
                        let inv = Float(1.0 / sum)
                        for i in 0..<ws.count { ws[i] *= inv }
                        bands.append(startBin: bLo, weights: ws)
                        continue
                    }
                }
                let j = min(Double(halfBins - 1), max(0, fc / df))
                let j0 = max(0, min(halfBins - 2, Int(floor(j))))
                let frac = Float(max(0.0, min(1.0, j - Double(j0))))
                bands.append(startBin: j0, weights: [1.0 - frac, frac])
            }
            return bands
        }

        self.bank0 = makeLogFreqBank(nfft: nf0)
        self.bank1 = makeLogFreqBank(nfft: nf1)

        self.audioHistCap = max(w1.count, nf1)
        self.audioRing = [Float](repeating: 0, count: 2 * self.audioHistCap)
        self.real0 = [Float](repeating: 0, count: nf0 / 2)
        self.imag0 = [Float](repeating: 0, count: nf0 / 2)
        self.mag0 = [Float](repeating: 0, count: nf0 / 2 + 1 + LogBandBank.padding)
        self.real1 = [Float](repeating: 0, count: nf1 / 2)
        self.imag1 = [Float](repeating: 0, count: nf1 / 2)
        self.mag1 = [Float](repeating: 0, count: nf1 / 2 + 1 + LogBandBank.padding)
    }

    deinit {
        vDSP_destroy_fftsetup(fft0)
        vDSP_destroy_fftsetup(fft1)
    }

    // MARK: Init-time weight layout helpers

    /// Row-major [rows, cols] -> row-major [cols, rows].
    private static func transpose(_ src: [Float], rows: Int, cols: Int) -> [Float] {
        var dst = [Float](repeating: 0, count: rows * cols)
        vDSP_mtrans(src, 1, &dst, 1, vDSP_Length(cols), vDSP_Length(rows))
        return dst
    }

    /// True when `multiply` runs on BLAS (`cblas_sgemm` from the -DACCELERATE_NEW_LAPACK headers, macOS 13.3+);
    /// otherwise it runs on `vDSP_mmul`, which every build and OS has.
    private static var usesBLAS: Bool {
        #if ACCELERATE_NEW_LAPACK
        if #available(macOS 13.3, *) { return true }
        #endif
        return false
    }

    /// Lays out a constant [rows, inner] weight matrix as the left operand `multiply` expects. BLAS reads it
    /// column-contiguous (i.e. its transpose, stored row-major), which lets `cblas_sgemm` run without packing
    /// either operand into a temporary heap workspace; `vDSP_mmul` takes the matrix as written.
    private static func leftOperand(_ natural: [Float], rows: Int, inner: Int) -> [Float] {
        usesBLAS ? transpose(natural, rows: rows, cols: inner) : natural
    }

    /// Re-packs conv kernels from [n, 3 (time), 7 (freq)] to [n, 3, 8] with a zero pad per row.
    private static func padKernels(_ w: [Float]) -> [Float] {
        var out = [Float](repeating: 0, count: w.count / 7 * 8)
        for i in 0..<w.count { out[(i / 7) * 8 + i % 7] = w[i] }
        return out
    }

    /// Splits the 300 output bands of a dilated 7-tap conv row into runs with the same in-range taps
    /// (tap `kf` reads band `f + (kf - 3)·dilation`; the row is zero-padded in frequency).
    private static func makeTapRuns(dilation d: Int) -> [TapRun] {
        var runs: [TapRun] = []
        for f in 0..<numBands {
            let first = max(0, 3 - f / d), last = min(6, 3 + (numBands - 1 - f) / d)
            if let tail = runs.last, tail.firstTap == first, tail.lastTap == last {
                runs[runs.count - 1].end = f + 1
            } else {
                runs.append(TapRun(start: f, end: f + 1, firstTap: first, lastTap: last))
            }
        }
        return runs
    }

    func reset() {
        audioRing.withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
        audioHead = 0
        stemCols.withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
        convRing.withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
        ringPhase = 0
        gruHT.withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
        for i in 0..<presenceLogits.count { presenceLogits[i] = -6.0 }
        for i in 0..<onsetProbs.count { onsetProbs[i] = 0 }
    }

    /// Push exactly `hopSize` (20 ms) new mono Float32 samples and run one causal streaming inference step!
    /// Populates `presenceLogits [88 * 5]` and `onsetProbs [88 * 3]`. Allocation-free.
    func stepAudioFrame(_ hopSamples: UnsafeBufferPointer<Float>) {
        markStage()
        pushAudio(hopSamples)
        computeFrontendFeatures()
        lap(0)
        stepFeatures(featBuf)
    }

    private func pushAudio(_ hopSamples: UnsafeBufferPointer<Float>) {
        let cap = audioHistCap
        let h = min(hopSamples.count, cap)
        guard h > 0, let src = hopSamples.baseAddress else { return }
        let head = audioHead
        let first = min(h, cap - head)   // samples that fit before the ring wraps
        audioRing.withUnsafeMutableBufferPointer { ring in
            let base = ring.baseAddress!
            (base + head).update(from: src, count: first)
            (base + head + cap).update(from: src, count: first)
            if first < h {
                base.update(from: src + first, count: h - first)
                (base + cap).update(from: src + first, count: h - first)
            }
        }
        audioHead = (head + h) % cap
    }

    private func computeFrontendFeatures() {
        // Window 0 (85.3ms, 10ms fall)
        computeWindowBands(
            winLen: winLen0, nfft: nfft0, log2n: log2n0, fft: fft0,
            winEven: winEven0, winOdd: winOdd0, bank: bank0,
            real: &real0, imag: &imag0, mag: &mag0,
            outOffset: 0
        )
        // Window 1 (341.3ms, 20ms fall)
        computeWindowBands(
            winLen: winLen1, nfft: nfft1, log2n: log2n1, fft: fft1,
            winEven: winEven1, winOdd: winOdd1, bank: bank1,
            real: &real1, imag: &imag1, mag: &mag1,
            outOffset: Self.numBands
        )
    }

    private func computeWindowBands(
        winLen: Int, nfft: Int, log2n: vDSP_Length, fft: FFTSetup,
        winEven: [Float], winOdd: [Float], bank: LogBandBank,
        real: inout [Float], imag: inout [Float], mag: inout [Float],
        outOffset: Int
    ) {
        let halfN = nfft / 2
        let pairs = (winLen + 1) / 2
        let startIdx = audioHead + audioHistCap - winLen   // newest `winLen` samples, contiguous in the mirrored ring
        let bins = min(halfN, bank.binCount)                // magnitudes above the top band are never read
        real.withUnsafeMutableBufferPointer { rp in
            imag.withUnsafeMutableBufferPointer { ip in
                let re = rp.baseAddress!, im = ip.baseAddress!
                var split = DSPSplitComplex(realp: re, imagp: im)
                // De-interleave the newest samples straight into the FFT's split-complex input, then window each
                // half in place. (For an odd `winLen` the last pair's second sample is the ring's wrap-around
                // neighbour; its window weight is the zero pad.)
                audioRing.withUnsafeBufferPointer { ring in
                    let audio = ring.baseAddress! + startIdx
                    winEven.withUnsafeBufferPointer { we in
                        winOdd.withUnsafeBufferPointer { wo in
                            var i = 0
                            while i &+ 8 <= pairs {
                                let x = Self.load16(audio + 2 &* i)
                                Self.store(x.evenHalf * Self.load8(we.baseAddress! + i), to: re + i)
                                Self.store(x.oddHalf * Self.load8(wo.baseAddress! + i), to: im + i)
                                i &+= 8
                            }
                            while i < pairs {
                                re[i] = audio[2 * i] * we[i]
                                im[i] = audio[2 * i + 1] * wo[i]
                                i &+= 1
                            }
                        }
                    }
                }
                if halfN > pairs {
                    (re + pairs).update(repeating: 0, count: halfN - pairs)
                    (im + pairs).update(repeating: 0, count: halfN - pairs)
                }
                // vDSP_fft_zrip's 2x scaling is already undone by the half-scaled window.
                vDSP_fft_zrip(fft, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                let dc = abs(re[0])
                let nyq = abs(im[0])   // zrip packs the Nyquist bin into imag[0]
                vDSP_zvabs(&split, 1, &mag, 1, vDSP_Length(bins))
                mag[0] = dc
                if bank.binCount > halfN { mag[halfN] = nyq }
            }
        }
        // 300 log-frequency bands: band energy = sparse triangle · magnitude, then log1p(10000 · energy).
        featBuf.withUnsafeMutableBufferPointer { fp in
            let out = fp.baseAddress! + outOffset
            mag.withUnsafeBufferPointer { mp in
                bank.weights.withUnsafeBufferPointer { wp in
                    for k in 0..<Self.numBands {
                        var w = wp.baseAddress! + bank.weightOffset[k], m = mp.baseAddress! + bank.startBin[k]
                        let end = wp.baseAddress! + bank.weightOffset[k + 1]
                        var sum = SIMD8<Float>.zero
                        while w < end {
                            sum.addProduct(Self.load8(m), Self.load8(w))
                            w += 8
                            m += 8
                        }
                        let half = sum.lowHalf + sum.highHalf
                        out[k] = (half[0] + half[1]) + (half[2] + half[3])
                    }
                }
            }
            var gain: Float = 10000.0
            vDSP_vsmul(out, 1, &gain, out, 1, vDSP_Length(Self.numBands))
            var count = Int32(Self.numBands)
            vvlog1pf(out, out, &count)
        }
    }

    /// Runs one causal neural step on precomputed `[2, 300]` frontend features (exposed for exact PyTorch parity tests!).
    func stepFeatures(_ x2: [Float]) {
        precondition(x2.count >= 2 * Self.numBands, "stepFeatures expects [2, 300] frontend features")
        runConvTower(x2)
        harmonicGather()
        lap(4)
        intervalAggregate()
        lap(5)
        gruStep()
        lap(6)
        readOutHeads()
        lap(7)
    }

    // MARK: SIMD load / store (unaligned; raw access to Float storage)

    @inline(__always) private static func load4(_ p: UnsafePointer<Float>) -> SIMD4<Float> {
        UnsafeRawPointer(p).loadUnaligned(as: SIMD4<Float>.self)
    }
    @inline(__always) private static func load8(_ p: UnsafePointer<Float>) -> SIMD8<Float> {
        UnsafeRawPointer(p).loadUnaligned(as: SIMD8<Float>.self)
    }
    @inline(__always) private static func load16(_ p: UnsafePointer<Float>) -> SIMD16<Float> {
        UnsafeRawPointer(p).loadUnaligned(as: SIMD16<Float>.self)
    }
    @inline(__always) private static func store(_ v: SIMD4<Float>, to p: UnsafeMutablePointer<Float>) {
        UnsafeMutableRawPointer(p).storeBytes(of: v, as: SIMD4<Float>.self)
    }
    @inline(__always) private static func store(_ v: SIMD8<Float>, to p: UnsafeMutablePointer<Float>) {
        UnsafeMutableRawPointer(p).storeBytes(of: v, as: SIMD8<Float>.self)
    }
    @inline(__always) private static func store(_ v: SIMD16<Float>, to p: UnsafeMutablePointer<Float>) {
        UnsafeMutableRawPointer(p).storeBytes(of: v, as: SIMD16<Float>.self)
    }

    /// `max(v, 0)` as one compare + select. (The generic `pointwiseMax` compiles to a far slower lane-by-lane
    /// sequence on this toolchain.)
    @inline(__always) private static func relu(_ v: SIMD4<Float>) -> SIMD4<Float> { v.replacing(with: SIMD4<Float>.zero, where: v .< SIMD4<Float>.zero) }
    @inline(__always) private static func relu(_ v: SIMD8<Float>) -> SIMD8<Float> { v.replacing(with: SIMD8<Float>.zero, where: v .< SIMD8<Float>.zero) }
    @inline(__always) private static func relu(_ v: SIMD16<Float>) -> SIMD16<Float> { v.replacing(with: SIMD16<Float>.zero, where: v .< SIMD16<Float>.zero) }

    // MARK: Conv tower — Conv2d(2 -> 24, 3x7) stem + 7 separable dilated residual layers

    private func runConvTower(_ x2: [Float]) {
        let F = Self.numBands
        let C = Self.stemC
        let slot = Self.towerSlot
        let dilations = Self.dilations

        // Rotate time: the slot that held frame t-3 becomes frame t.
        ringPhase = (ringPhase + 1) % 3
        let cur = ringPhase, prev1 = (ringPhase + 2) % 3, prev2 = (ringPhase + 1) % 3

        // 1) Affine standardisation [2, 300] into this frame's unshifted rows of `stemCols`, then its shifted copies
        //    (row (channel, kf) holds band f + kf - 3 at f; the off-edge ends keep their zeros).
        let taps = Self.stemTaps
        stemCols.withUnsafeMutableBufferPointer { cols in
            let frame = cols.baseAddress! + cur * Self.stemSlot
            for channel in 0..<2 {
                let centre = frame + (channel * taps + taps / 2) * F
                x2.withUnsafeBufferPointer { x in
                    affineMean.withUnsafeBufferPointer { mean in
                        vDSP_vsub(mean.baseAddress! + channel * F, 1, x.baseAddress! + channel * F, 1, centre, 1, vDSP_Length(F))
                    }
                }
                affineInvStd.withUnsafeBufferPointer { invStd in
                    vDSP_vmul(centre, 1, invStd.baseAddress! + channel * F, 1, centre, 1, vDSP_Length(F))
                }
                for kf in 0..<taps where kf != taps / 2 {
                    let shift = kf - taps / 2, first = max(0, -shift)
                    (frame + (channel * taps + kf) * F + first).update(from: centre + first + shift, count: F - abs(shift))
                }
            }
        }
        // 2) Layer 0: Conv2d(2 -> 24, kernel=(3,7), pad=(0,3)) as l0Left[phase] [24, 42] @ stemCols [42, 300]
        Self.multiply(l0Left, at: cur * C * 6 * taps, stemCols, into: &pwOut, rows: C, columns: F, inner: 6 * taps)

        convRing.withUnsafeMutableBufferPointer { ringBuf in
            let ring = ringBuf.baseAddress!

            // ... + bias, ReLU -> layer 1's slot for frame t
            pwOut.withUnsafeBufferPointer { stem in
                for oc in 0..<C {
                    Self.biasReLU(stem.baseAddress! + oc * F, bias: l0Bias[oc], into: ring + cur * slot + oc * F, count: F)
                }
            }
            lap(1)

            // 3) Layers 1..7: Separable(C=24, dilation d) + residual h = h + ReLU(y)
            for l in 1...7 {
                let base = ring + (l - 1) * 3 * slot
                let input = base + cur * slot
                let output = l < 7 ? base + (3 + cur) * slot : ring + Self.towerOut
                let dilation = dilations[l]

                // Depthwise 3x7 with frequency dilation
                dwOut.withUnsafeMutableBufferPointer { dw in
                    dwKernels.withUnsafeBufferPointer { kernels in
                        dwBias.withUnsafeBufferPointer { bias in
                            tapRuns[l - 1].withUnsafeBufferPointer { runs in
                                for ch in 0..<C {
                                    Self.convolveRow(
                                        into: dw.baseAddress! + ch * F, bias: bias[(l - 1) * C + ch],
                                        prev2: base + prev2 * slot + ch * F, prev1: base + prev1 * slot + ch * F, cur: input + ch * F,
                                        kernel: kernels.baseAddress! + ((l - 1) * C + ch) * 24, dilation: dilation, runs: runs)
                                }
                            }
                        }
                    }
                }
                lap(2)

                // Pointwise 1x1 conv: pwOut [24, 300] = pwW [24, 24] @ dwOut [24, 300]
                Self.multiply(pwLeft, at: (l - 1) * C * C, dwOut, into: &pwOut, rows: C, columns: F, inner: C)
                // Next layer's input = this layer's input + ReLU(pwOut + pwBias)
                pwOut.withUnsafeBufferPointer { pw in
                    pwBias.withUnsafeBufferPointer { bias in
                        for ch in 0..<C {
                            Self.addResidualReLU(input: input + ch * F, update: pw.baseAddress! + ch * F, bias: bias[(l - 1) * C + ch],
                                                 into: output + ch * F, count: F)
                        }
                    }
                }
                lap(3)
            }
        }
    }

    /// `result [rows, columns] = left [rows, inner] · right [inner, columns]`, all row-major, where `left` is a
    /// constant weight matrix prepared by `leftOperand` (starting `leftOffset` floats into its array).
    private static func multiply(
        _ left: [Float], at leftOffset: Int = 0, _ right: [Float], into result: inout [Float],
        rows: Int, columns: Int, inner: Int
    ) {
        precondition(leftOffset + rows * inner <= left.count && inner * columns <= right.count && rows * columns <= result.count,
                     "JITMPECore.multiply: operand shape exceeds its buffer")
        left.withUnsafeBufferPointer { l in
            right.withUnsafeBufferPointer { r in
                result.withUnsafeMutableBufferPointer { out in
                    #if ACCELERATE_NEW_LAPACK
                    if #available(macOS 13.3, *) {
                        // `left` is stored transposed ([inner, rows]), hence CblasTrans with a leading dimension of `rows`.
                        cblas_sgemm(CblasRowMajor, CblasTrans, CblasNoTrans, Int32(rows), Int32(columns), Int32(inner),
                                    1, l.baseAddress! + leftOffset, Int32(rows), r.baseAddress!, Int32(columns),
                                    0, out.baseAddress!, Int32(columns))
                        return
                    }
                    #endif
                    // Builds on the older Accelerate headers (and macOS < 13.3): one vDSP matrix product.
                    vDSP_mmul(l.baseAddress! + leftOffset, 1, r.baseAddress!, 1, out.baseAddress!, 1,
                              vDSP_Length(rows), vDSP_Length(columns), vDSP_Length(inner))
                }
            }
        }
    }

    /// One depthwise output row: `out[f] = bias + Σ_kf prev2[f+s]·k[0][kf] + prev1[f+s]·k[1][kf] + cur[f+s]·k[2][kf]`,
    /// `s = (kf - 3)·dilation`, zero-padded in frequency. `kernel` is one [3 (time), 8] block.
    ///
    /// Each run of outputs sees a fixed set of in-range taps; with 300 bands and the model's dilations that is
    /// always 4 to 7 of them. Every tap count has its own branch-free loop that holds the weights and the running
    /// sums in registers — one fused multiply-add per tap, 16 outputs at a time — instead of sweeping the row
    /// once per tap.
    @inline(__always)
    private static func convolveRow(
        into out: UnsafeMutablePointer<Float>, bias: Float,
        prev2: UnsafePointer<Float>, prev1: UnsafePointer<Float>, cur: UnsafePointer<Float>,
        kernel: UnsafePointer<Float>, dilation: Int, runs: UnsafeBufferPointer<TapRun>
    ) {
        for run in runs {
            let shift = (run.firstTap - 3) * dilation   // band offset of the run's first tap
            let srcStart = run.start + shift
            let x2 = prev2 + srcStart, x1 = prev1 + srcStart, x0 = cur + srcStart
            let dst = out + run.start, k = kernel + run.firstTap, count = run.end - run.start
            switch run.lastTap - run.firstTap + 1 {
            case 7: convolve7(dst, bias, x2, x1, x0, k, dilation, count)
            case 6: convolve6(dst, bias, x2, x1, x0, k, dilation, count)
            case 5: convolve5(dst, bias, x2, x1, x0, k, dilation, count)
            case 4: convolve4(dst, bias, x2, x1, x0, k, dilation, count)
            case let taps: convolveRun(taps: taps, dst, bias, x2, x1, x0, k, dilation, count)
            }
        }
    }

    // One out-of-line copy of `convolveRun` per tap count, so each is compiled with `taps` as a constant.
    @inline(never) private static func convolve7(
        _ out: UnsafeMutablePointer<Float>, _ bias: Float, _ x2: UnsafePointer<Float>, _ x1: UnsafePointer<Float>,
        _ x0: UnsafePointer<Float>, _ k: UnsafePointer<Float>, _ d: Int, _ count: Int
    ) { convolveRun(taps: 7, out, bias, x2, x1, x0, k, d, count) }
    @inline(never) private static func convolve6(
        _ out: UnsafeMutablePointer<Float>, _ bias: Float, _ x2: UnsafePointer<Float>, _ x1: UnsafePointer<Float>,
        _ x0: UnsafePointer<Float>, _ k: UnsafePointer<Float>, _ d: Int, _ count: Int
    ) { convolveRun(taps: 6, out, bias, x2, x1, x0, k, d, count) }
    @inline(never) private static func convolve5(
        _ out: UnsafeMutablePointer<Float>, _ bias: Float, _ x2: UnsafePointer<Float>, _ x1: UnsafePointer<Float>,
        _ x0: UnsafePointer<Float>, _ k: UnsafePointer<Float>, _ d: Int, _ count: Int
    ) { convolveRun(taps: 5, out, bias, x2, x1, x0, k, d, count) }
    @inline(never) private static func convolve4(
        _ out: UnsafeMutablePointer<Float>, _ bias: Float, _ x2: UnsafePointer<Float>, _ x1: UnsafePointer<Float>,
        _ x0: UnsafePointer<Float>, _ k: UnsafePointer<Float>, _ d: Int, _ count: Int
    ) { convolveRun(taps: 4, out, bias, x2, x1, x0, k, d, count) }

    /// Computes `count` outputs of a run with `n <= 7` taps. `x2 / x1 / x0` point at the first tap's band for output
    /// 0 and `kernel` at that tap's weight in the kernel's first time row.
    @inline(__always)
    private static func convolveRun(
        taps n: Int, _ out: UnsafeMutablePointer<Float>, _ bias: Float,
        _ x2: UnsafePointer<Float>, _ x1: UnsafePointer<Float>, _ x0: UnsafePointer<Float>,
        _ kernel: UnsafePointer<Float>, _ d: Int, _ count: Int
    ) {
        // A private copy of the run's weights: stores to `out` cannot alias it, so they stay in registers.
        var weights = (SIMD8<Float>.zero, SIMD8<Float>.zero, SIMD8<Float>.zero)
        for i in 0..<n {
            weights.0[i] = kernel[i]
            weights.1[i] = kernel[8 + i]
            weights.2[i] = kernel[16 + i]
        }
        var f = 0
        while f &+ 16 <= count {
            store(tapSum(n, SIMD16<Float>(repeating: bias), x2 + f, x1 + f, x0 + f, d, weights), to: out + f)
            f &+= 16
        }
        while f &+ 4 <= count {
            store(tapSum(n, SIMD4<Float>(repeating: bias), x2 + f, x1 + f, x0 + f, d, weights), to: out + f)
            f &+= 4
        }
        while f < count {
            var y = bias
            for i in 0..<n {
                let o = f &+ i &* d
                y += x2[o] * weights.0[i] + x1[o] * weights.1[i] + x0[o] * weights.2[i]
            }
            out[f] = y
            f &+= 1
        }
    }

    /// `seed + Σ_i x2[i·d]·k[i] + x1[i·d]·k[8 + i] + x0[i·d]·k[16 + i]` over `n` taps, for one vector of outputs.
    /// Written out tap by tap (the `n > i` tests fold away) so no inner loop survives.
    @inline(__always)
    private static func tapSum<V: SIMD>(
        _ n: Int, _ seed: V, _ x2: UnsafePointer<Float>, _ x1: UnsafePointer<Float>, _ x0: UnsafePointer<Float>, _ d: Int,
        _ weights: (SIMD8<Float>, SIMD8<Float>, SIMD8<Float>)
    ) -> V where V.Scalar == Float {
        var sum = seed
        addTap(&sum, x2, x1, x0, weights, 0, d)
        if n > 1 { addTap(&sum, x2, x1, x0, weights, 1, d) }
        if n > 2 { addTap(&sum, x2, x1, x0, weights, 2, d) }
        if n > 3 { addTap(&sum, x2, x1, x0, weights, 3, d) }
        if n > 4 { addTap(&sum, x2, x1, x0, weights, 4, d) }
        if n > 5 { addTap(&sum, x2, x1, x0, weights, 5, d) }
        if n > 6 { addTap(&sum, x2, x1, x0, weights, 6, d) }
        return sum
    }

    /// Tap `i`'s three fused multiply-adds (one per time row).
    @inline(__always)
    private static func addTap<V: SIMD>(
        _ sum: inout V, _ x2: UnsafePointer<Float>, _ x1: UnsafePointer<Float>, _ x0: UnsafePointer<Float>,
        _ weights: (SIMD8<Float>, SIMD8<Float>, SIMD8<Float>), _ i: Int, _ d: Int
    ) where V.Scalar == Float {
        sum.addProduct(UnsafeRawPointer(x2 + i &* d).loadUnaligned(as: V.self), V(repeating: weights.0[i]))
        sum.addProduct(UnsafeRawPointer(x1 + i &* d).loadUnaligned(as: V.self), V(repeating: weights.1[i]))
        sum.addProduct(UnsafeRawPointer(x0 + i &* d).loadUnaligned(as: V.self), V(repeating: weights.2[i]))
    }

    /// `out = ReLU(update + bias)`
    @inline(__always)
    private static func biasReLU(_ update: UnsafePointer<Float>, bias: Float, into out: UnsafeMutablePointer<Float>, count: Int) {
        let b = SIMD16<Float>(repeating: bias)
        var i = 0
        while i + 16 <= count {
            store(relu(load16(update + i) + b), to: out + i)
            i += 16
        }
        while i < count {
            out[i] = max(update[i] + bias, 0)
            i += 1
        }
    }

    /// `out = input + ReLU(update + bias)`
    @inline(__always)
    private static func addResidualReLU(
        input: UnsafePointer<Float>, update: UnsafePointer<Float>, bias: Float, into out: UnsafeMutablePointer<Float>, count: Int
    ) {
        let b = SIMD16<Float>(repeating: bias)
        var i = 0
        while i + 16 <= count {
            store(load16(input + i) + relu(load16(update + i) + b), to: out + i)
            i += 16
        }
        while i < count {
            out[i] = input[i] + max(update[i] + bias, 0)
            i += 1
        }
    }

    // MARK: Note encoder — harmonic gather, interval aggregation + LayerNorm, per-note GRU, heads

    /// 5) Harmonic gather: pack gatheredT [18 * 24, 88] and run ONE GEMM -> vT [64, 88], + biases, ReLU.
    ///
    /// Note `p` reads tower band `3p + band_k` for harmonic `k`. After splitting the tower into its three
    /// every-third-band phases, those 88 bands are one contiguous run, so each (harmonic, channel) row of the
    /// GEMM operand is a single copy. Rows (or parts) outside the model's range keep the zeros they were
    /// allocated with.
    private func harmonicGather() {
        let N = Self.numNotes, D = Self.encD, C = Self.stemC, F = Self.numBands, Q = Self.phaseBands
        convRing.withUnsafeBufferPointer { ring in
            let tower = ring.baseAddress! + Self.towerOut
            towerPhases.withUnsafeMutableBufferPointer { phases in
                for c in 0..<C {
                    Self.splitPhases(tower + c * F, into: phases.baseAddress! + c * Q, phaseStride: C * Q, count: F)
                }
            }
        }
        towerPhases.withUnsafeBufferPointer { src in
            gatheredT.withUnsafeMutableBufferPointer { dst in
                for span in gatherSpans {
                    Self.copy(src.baseAddress! + span.src, into: dst.baseAddress! + span.dst, count: span.count)
                }
            }
        }
        Self.multiply(gatherLeft, gatheredT, into: &vT, rows: D, columns: N, inner: Self.harmonicBands.count * C)
        Self.addBiasReLU(&vT, bias: gatherBiasT, count: D * N)
    }

    /// De-interleaves `src[0 ..< count]` (a multiple of 12) into its three every-third-element phases:
    /// `dst[j·phaseStride + q] = src[3q + j]`.
    @inline(__always)
    private static func splitPhases(_ src: UnsafePointer<Float>, into dst: UnsafeMutablePointer<Float>, phaseStride: Int, count: Int) {
        var i = 0, q = 0
        while i < count {
            let a = load4(src + i), b = load4(src + i + 4), c = load4(src + i + 8)
            store(SIMD4<Float>(a[0], a[3], b[2], c[1]), to: dst + q)
            store(SIMD4<Float>(a[1], b[0], b[3], c[2]), to: dst + phaseStride + q)
            store(SIMD4<Float>(a[2], b[1], c[0], c[3]), to: dst + 2 * phaseStride + q)
            i &+= 12
            q &+= 4
        }
    }

    /// `dst[i] = src[i]` for short runs (cheaper inline than a `memcpy` call per run).
    @inline(__always)
    private static func copy(_ src: UnsafePointer<Float>, into dst: UnsafeMutablePointer<Float>, count: Int) {
        var i = 0
        while i &+ 16 <= count {
            store(load16(src + i), to: dst + i)
            i &+= 16
        }
        if i < count && count >= 16 {
            store(load16(src + count - 16), to: dst + count - 16)   // the last 16, overlapping what is already copied
            return
        }
        while i < count {
            dst[i] = src[i]
            i &+= 1
        }
    }

    /// `x = ReLU(x + bias)` over `count` floats (a multiple of 8).
    private static func addBiasReLU(_ x: UnsafeMutablePointer<Float>, bias: UnsafePointer<Float>, count: Int) {
        var i = 0
        while i < count {
            store(relu(load8(x + i) + load8(bias + i)), to: x + i)
            i += 8
        }
    }

    /// 6) Interval aggregation: project vT through all 15 offset blocks at once -> intervalProj [15 * 16, 88],
    /// sum each note's shifted neighbours -> mT [16, 88] -> intOutT [64, 88] -> residual + LayerNorm -> zT.
    private func intervalAggregate() {
        let N = Self.numNotes, D = Self.encD, R = Self.intRank
        Self.multiply(intervalLeft, vT, into: &intervalProj, rows: Self.offsets.count * R, columns: N, inner: D)
        mT.withUnsafeMutableBufferPointer { m in
            let dst = m.baseAddress!
            for r in 0..<R {
                var bias = intervalBias[r]
                vDSP_vfill(&bias, dst + r * N, 1, vDSP_Length(N))
            }
            intervalProj.withUnsafeBufferPointer { proj in
                for span in intervalSpans {
                    Self.accumulate(proj.baseAddress! + span.src, into: dst + span.dst, count: span.count)
                }
            }
            var i = 0
            while i < R * N {
                Self.store(Self.relu(Self.load8(dst + i)), to: dst + i)
                i += 8
            }
        }
        Self.multiply(intervalOutLeft, mT, into: &intOutT, rows: D, columns: N, inner: R)
        Self.residualLayerNorm(x: vT, update: intOutT, bias: intervalOutBias, gain: normWeight, shift: normBias,
                               into: &zT, notes: N, width: D)
    }

    /// `dst[i] += src[i]`
    @inline(__always)
    private static func accumulate(_ src: UnsafePointer<Float>, into dst: UnsafeMutablePointer<Float>, count: Int) {
        var i = 0
        while i + 16 <= count {
            store(load16(dst + i) + load16(src + i), to: dst + i)
            i += 16
        }
        while i + 4 <= count {
            store(load4(dst + i) + load4(src + i), to: dst + i)
            i += 4
        }
        while i < count {
            dst[i] += src[i]
            i += 1
        }
    }

    /// `out[:, p] = LayerNorm(x[:, p] + update[:, p] + bias) * gain + shift` (eps = 1e-5, statistics over `width`),
    /// for note-last [width, notes] operands. Eight notes are normalised at a time, each in one fused sweep down
    /// its 64 features (sum, centre + sum of squares, scale) with the statistics held in registers.
    private static func residualLayerNorm(
        x: UnsafePointer<Float>, update: UnsafePointer<Float>, bias: UnsafePointer<Float>,
        gain: UnsafePointer<Float>, shift: UnsafePointer<Float>, into out: UnsafeMutablePointer<Float>, notes: Int, width: Int
    ) {
        let invWidth = 1.0 / Float(width)
        var p = 0
        while p < notes {
            var sum = SIMD8<Float>.zero
            for d in 0..<width {
                let y = load8(x + d * notes + p) + load8(update + d * notes + p) + SIMD8<Float>(repeating: bias[d])
                store(y, to: out + d * notes + p)
                sum += y
            }
            let mean = sum * invWidth
            var sumSquares = SIMD8<Float>.zero
            for d in 0..<width {
                let y = load8(out + d * notes + p) - mean
                store(y, to: out + d * notes + p)
                sumSquares.addProduct(y, y)
            }
            let invStd = 1.0 / (sumSquares * invWidth + 1e-5).squareRoot()
            for d in 0..<width {
                let y = load8(out + d * notes + p) * invStd
                store(y * SIMD8<Float>(repeating: gain[d]) + SIMD8<Float>(repeating: shift[d]), to: out + d * notes + p)
            }
            p += 8
        }
    }

    /// 7) Per-note shared GRU(64 -> 64): two GEMMs, then the gate maths batched over all 88 notes.
    private func gruStep() {
        let N = Self.numNotes, D = Self.encD
        Self.multiply(gruWihLeft, zT, into: &giT, rows: 3 * D, columns: N, inner: D)
        Self.multiply(gruWhhLeft, gruHT, into: &ghT, rows: 3 * D, columns: N, inner: D)
        Self.gruGates(gi: giT, gh: ghT, biasRZ: gruBiasRZ, bihN: gruBihN, bhhN: gruBhhN,
                      rz: &gateRZ, n: &gateN, h: &gruHT, notes: N, width: D)
    }

    /// `gi` / `gh` are [3·width, notes] with rows laid out as [reset | update | new]; `rz` [2·width, notes] and
    /// `n` [width, notes] are scratch; `h` [width, notes] is updated in place.
    ///   r, z = σ(gi + gh + biasRZ)      n = tanh(gi_n + bih_n + r · (gh_n + bhh_n))      h = (1 - z) · n + z · h
    /// (`n` holds e^(2·pre-activation) rather than the candidate itself.)
    private static func gruGates(
        gi: UnsafePointer<Float>, gh: UnsafePointer<Float>, biasRZ: UnsafePointer<Float>, bihN: UnsafePointer<Float>,
        bhhN: UnsafePointer<Float>, rz: UnsafeMutablePointer<Float>, n: UnsafeMutablePointer<Float>,
        h: UnsafeMutablePointer<Float>, notes N: Int, width D: Int
    ) {
        let D2 = 2 * D
        for j in 0..<D2 {
            let g = gi + j * N, q = gh + j * N, out = rz + j * N
            let bias = SIMD8<Float>(repeating: biasRZ[j])
            var p = 0
            while p < N {
                store(-(load8(g + p) + load8(q + p) + bias), to: out + p)
                p += 8
            }
        }
        var rzCount = Int32(D2 * N)
        vvexpf(rz, rz, &rzCount)
        var i = 0
        while i < D2 * N {
            store(1.0 / (1.0 + load8(rz + i)), to: rz + i)
            i += 8
        }

        for j in 0..<D {
            let g = gi + (D2 + j) * N, q = gh + (D2 + j) * N, r = rz + j * N, out = n + j * N
            let bi = SIMD8<Float>(repeating: bihN[j]), bh = SIMD8<Float>(repeating: bhhN[j])
            var p = 0
            while p < N {
                let a = load8(g + p) + bi + load8(r + p) * (load8(q + p) + bh)
                store(a + a, to: out + p)
                p += 8
            }
        }
        // tanh(a) = 1 - 2 / (1 + e^(2a)): one more `vvexpf` (about half the cost of `vvtanhf`); exact at both
        // saturated ends (e^(2a) = 0 or +inf).
        var nCount = Int32(D * N)
        vvexpf(n, n, &nCount)

        let z = rz + D * N
        i = 0
        while i < D * N {
            let zi = load8(z + i)
            let candidate = 1.0 - 2.0 / (1.0 + load8(n + i))
            store((1.0 - zi) * candidate + zi * load8(h + i), to: h + i)
            i += 8
        }
    }

    private func readOutHeads() {
        let N = Self.numNotes, D = Self.encD
        // 8) Presence head [88, 5]: presW [5, 64] @ gruHT [64, 88], back to note-major, + presBias + presNoteBias
        Self.multiply(presLeft, gruHT, into: &presT, rows: Self.numDelays, columns: N, inner: D)
        presenceLogits.withUnsafeMutableBufferPointer { out in
            vDSP_mtrans(presT, 1, out.baseAddress!, 1, vDSP_Length(N), vDSP_Length(Self.numDelays))
            vDSP_vadd(out.baseAddress!, 1, presBiasFull, 1, out.baseAddress!, 1, vDSP_Length(N * Self.numDelays))
        }

        // 9) Onset head [88, 3]: einsum('nd,ndk->nk', gruH, onsetWeight) + onsetBias -> sigmoid
        Self.onsetHead(h: gruHT, weightsT: onsetWeightT, biasT: onsetBiasT, scratch: &onsetT, into: &onsetProbs,
                       notes: N, delays: Self.numOnsetDelays, width: D)
    }

    /// `h` is [width, notes], `weightsT` [width, 3, notes], `biasT` / `scratch` [3, notes]; `out` is [notes, 3].
    /// Each hidden feature row is loaded once and feeds all three delays' running sums.
    private static func onsetHead(
        h: UnsafePointer<Float>, weightsT: UnsafePointer<Float>, biasT: UnsafePointer<Float>,
        scratch: UnsafeMutablePointer<Float>, into out: UnsafeMutablePointer<Float>, notes N: Int, delays: Int, width: Int
    ) {
        precondition(delays == 3, "onsetHead is written for the model's three onset delays")
        var p = 0
        while p < N {
            var a0 = SIMD8<Float>.zero, a1 = SIMD8<Float>.zero, a2 = SIMD8<Float>.zero
            for d in 0..<width {
                let hd = load8(h + d * N + p)
                let w = weightsT + d * 3 * N + p
                a0.addProduct(hd, load8(w))
                a1.addProduct(hd, load8(w + N))
                a2.addProduct(hd, load8(w + 2 * N))
            }
            store(-(a0 + load8(biasT + p)), to: scratch + p)
            store(-(a1 + load8(biasT + N + p)), to: scratch + N + p)
            store(-(a2 + load8(biasT + 2 * N + p)), to: scratch + 2 * N + p)
            p += 8
        }
        var count = Int32(3 * N)
        vvexpf(scratch, scratch, &count)
        for i in 0..<N {
            out[i * 3] = 1.0 / (1.0 + scratch[i])
            out[i * 3 + 1] = 1.0 / (1.0 + scratch[N + i])
            out[i * 3 + 2] = 1.0 / (1.0 + scratch[2 * N + i])
        }
    }

    @inline(__always)
    func calibratedPresence(midi: Int, delayIdx: Int) -> Float {
        let p = midi - 21
        guard p >= 0 && p < Self.numNotes, delayIdx >= 0 && delayIdx < Self.numDelays else { return -10.0 }
        let idx = p * Self.numDelays + delayIdx
        return presenceLogits[idx] + calibrationBias[idx]
    }

    @inline(__always)
    func onsetProbability(midi: Int, delayIdx: Int) -> Float {
        let p = midi - 21
        guard p >= 0 && p < Self.numNotes, delayIdx >= 0 && delayIdx < Self.numOnsetDelays else { return 0.0 }
        return onsetProbs[p * Self.numOnsetDelays + delayIdx]
    }
}
