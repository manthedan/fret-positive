import Foundation
import Accelerate

// MARK: - Native Swift/Accelerate Streaming Port of JIT-MPE S-s1 (86k params, MIT License)
// Original model & weights: Yoshiyuki Kobayashi (2026), https://github.com/Frieve-A/jit-mpe
// Runs causal 20 ms streaming frames with zero Python/PyTorch dependencies using Apple vDSP + cblas_sgemm!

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
    private let asymWin0: [Float]
    private let asymWin1: [Float]

    private struct SparseBand {
        let startBin: Int
        let weights: [Float]
    }
    private let bank0: [SparseBand]
    private let bank1: [SparseBand]

    // Audio history ring for causal frontend (holds max(winLen1) + hopSize)
    private var audioHist: [Float]
    private let audioHistCap: Int
    private var audioScratch0: [Float]
    private var audioScratch1: [Float]
    private var real0: [Float]; private var imag0: [Float]; private var mag0: [Float]
    private var real1: [Float]; private var imag1: [Float]; private var mag1: [Float]
    private var featBuf = [Float](repeating: 0, count: 2 * numBands)

    // Loaded Float32 model weights (from jit_mpe_s1.bin)
    private let affineMean: [Float]      // [2, 300]
    private let affineInvStd: [Float]    // [2, 300]
    private let l0Weight: [Float]        // [24, 2, 3, 7]
    private let l0Bias: [Float]          // [24]
    private let dwWeights: [[Float]]     // 7 x [24, 3, 7]
    private let dwBiases: [[Float]]      // 7 x [24]
    private let pwWeights: [[Float]]     // 7 x [24, 24]
    private let pwBiases: [[Float]]      // 7 x [24]
    private let gatherWeight: [Float]    // [432, 64] (18 * 24 x 64)
    private let gatherBias: [Float]      // [64]
    private let noteBias: [Float]        // [88, 64]
    private let intervalWeight: [Float]  // [960, 16] (15 * 64 x 16)
    private let intervalBias: [Float]    // [16]
    private let intervalOutWeightT: [Float] // [16, 64] (pre-transposed for zero-warning vDSP_mmul!)
    private let intervalOutBias: [Float] // [64]
    private let normWeight: [Float]      // [64]
    private let normBias: [Float]        // [64]
    private let gruWihT: [Float]         // [64, 192]
    private let gruWhhT: [Float]         // [64, 192]
    private let gruBih: [Float]          // [192]
    private let gruBhh: [Float]          // [192]
    private let presWeightT: [Float]     // [64, 5]
    private let presBias: [Float]        // [5]
    private let presNoteBias: [Float]    // [88, 5]
    private let onsetWeight: [Float]     // [88, 64, 3]
    private let onsetBias: [Float]       // [88, 3]
    let calibrationBias: [Float]         // [88, 5]

    // Streaming recurrent state (zero-initialized)
    private var convCachePrev2: [[Float]] // layer 0: [2*300], layers 1..7: [24*300]
    private var convCachePrev1: [[Float]]
    private var gruH = [Float](repeating: 0, count: numNotes * encD)

    // Preallocated scratch buffers (zero hot-path allocations!)
    private var hCur = [Float](repeating: 0, count: stemC * numBands)
    private var dwOut = [Float](repeating: 0, count: stemC * numBands)
    private var pwOut = [Float](repeating: 0, count: stemC * numBands)
    private var uTrans = [Float](repeating: 0, count: numBands * stemC)
    private var gathered = [Float](repeating: 0, count: numNotes * 18 * stemC)
    private var vFeat = [Float](repeating: 0, count: numNotes * encD)
    private var intIn = [Float](repeating: 0, count: numNotes * 15 * encD)
    private var mFeat = [Float](repeating: 0, count: numNotes * intRank)
    private var intOutBuf = [Float](repeating: 0, count: numNotes * encD)
    private var zFeat = [Float](repeating: 0, count: numNotes * encD)
    private var giBuf = [Float](repeating: 0, count: numNotes * 3 * encD)
    private var ghBuf = [Float](repeating: 0, count: numNotes * 3 * encD)
    var presenceLogits = [Float](repeating: 0, count: numNotes * numDelays)
    var onsetProbs = [Float](repeating: 0, count: numNotes * numOnsetDelays)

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
        guard let url = weightsURL, let data = try? Data(contentsOf: url), data.count >= 12 else {
            return nil
        }
        // Check header "JMPE", version=1, floatCount
        guard data[0] == 0x4A, data[1] == 0x4D, data[2] == 0x50, data[3] == 0x45 else {
            return nil
        }
        let version: UInt32 = data.subdata(in: 4..<8).withUnsafeBytes { $0.load(as: UInt32.self) }
        let totalFloats: UInt32 = data.subdata(in: 8..<12).withUnsafeBytes { $0.load(as: UInt32.self) }
        guard version == 1, data.count >= 12 + Int(totalFloats) * 4 else { return nil }

        let allFloats: [Float] = data.subdata(in: 12..<(12 + Int(totalFloats) * 4)).withUnsafeBytes { raw in
            Array(raw.bindMemory(to: Float.self))
        }

        var cursor = 0
        func take(_ n: Int) -> [Float] {
            let slice = Array(allFloats[cursor..<(cursor + n)])
            cursor += n
            return slice
        }

        self.affineMean = take(2 * Self.numBands)
        let stdRaw = take(2 * Self.numBands)
        self.affineInvStd = stdRaw.map { 1.0 / max($0, 1e-8) }
        self.l0Weight = take(24 * 2 * 3 * 7)
        self.l0Bias = take(24)

        var dwW: [[Float]] = [], dwB: [[Float]] = [], pwW: [[Float]] = [], pwB: [[Float]] = []
        for _ in 1...7 {
            dwW.append(take(24 * 3 * 7))
            dwB.append(take(24))
            pwW.append(take(24 * 24))
            pwB.append(take(24))
        }
        self.dwWeights = dwW; self.dwBiases = dwB; self.pwWeights = pwW; self.pwBiases = pwB

        func transpose(_ src: [Float], rows: Int, cols: Int) -> [Float] {
            var dst = [Float](repeating: 0, count: rows * cols)
            vDSP_mtrans(src, 1, &dst, 1, vDSP_Length(cols), vDSP_Length(rows))
            return dst
        }

        self.gatherWeight = take(18 * 24 * 64)
        self.gatherBias = take(64)
        self.noteBias = take(88 * 64)
        self.intervalWeight = take(15 * 64 * 16)
        self.intervalBias = take(16)
        self.intervalOutWeightT = transpose(take(64 * 16), rows: 64, cols: 16)
        self.intervalOutBias = take(64)
        self.normWeight = take(64)
        self.normBias = take(64)
        self.gruWihT = transpose(take(192 * 64), rows: 192, cols: 64)
        self.gruWhhT = transpose(take(192 * 64), rows: 192, cols: 64)
        self.gruBih = take(192)
        self.gruBhh = take(192)
        self.presWeightT = transpose(take(5 * 64), rows: 5, cols: 64)
        self.presBias = take(5)
        self.presNoteBias = take(88 * 5)
        self.onsetWeight = take(88 * 64 * 3)
        self.onsetBias = take(88 * 3)
        self.calibrationBias = take(88 * 5)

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
            let inv = Float(1.0 / max(sum, 1e-9))
            for i in 0..<n { w[i] *= inv }
            var nfft = 1
            while nfft < n { nfft <<= 1 }
            return (w, nfft)
        }

        let (w0, nf0) = makeAsymWindow(ms: 4096.0 / 48.0, fallMs: 10.0)
        let (w1, nf1) = makeAsymWindow(ms: 16384.0 / 48.0, fallMs: 20.0)
        self.asymWin0 = w0; self.winLen0 = w0.count; self.nfft0 = nf0
        self.asymWin1 = w1; self.winLen1 = w1.count; self.nfft1 = nf1
        self.log2n0 = vDSP_Length(log2(Double(nf0)))
        self.log2n1 = vDSP_Length(log2(Double(nf1)))
        self.fft0 = vDSP_create_fftsetup(self.log2n0, FFTRadix(kFFTRadix2))!
        self.fft1 = vDSP_create_fftsetup(self.log2n1, FFTRadix(kFFTRadix2))!

        func makeLogFreqBank(nfft: Int) -> [SparseBand] {
            let halfBins = nfft / 2 + 1
            let df = sampleRate / Double(nfft)
            func midiHz(_ m: Double) -> Double { 440.0 * pow(2.0, (m - 69.0) / 12.0) }
            var bands: [SparseBand] = []
            bands.reserveCapacity(Self.numBands)
            for k in 0..<Self.numBands {
                let centre = 21.0 + (Double(k) - 1.0) / 3.0
                let fc = midiHz(centre)
                let fl = midiHz(centre - 1.0 / 3.0)
                let fh = midiHz(centre + 1.0 / 3.0)
                if (fh - fl) / 2.0 > df {
                    let bLo = max(0, Int(floor(fl / df)))
                    let bHi = min(halfBins - 1, Int(ceil(fh / df)))
                    var ws = [Float](repeating: 0, count: max(1, bHi - bLo + 1))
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
                        bands.append(SparseBand(startBin: bLo, weights: ws))
                        continue
                    }
                }
                let j = fc / df
                let j0 = max(0, min(halfBins - 2, Int(floor(j))))
                let frac = Float(max(0.0, min(1.0, j - Double(j0))))
                bands.append(SparseBand(startBin: j0, weights: [1.0 - frac, frac]))
            }
            return bands
        }

        self.bank0 = makeLogFreqBank(nfft: nf0)
        self.bank1 = makeLogFreqBank(nfft: nf1)

        self.audioHistCap = max(w1.count, nf1)
        self.audioHist = [Float](repeating: 0, count: self.audioHistCap)
        self.audioScratch0 = [Float](repeating: 0, count: nf0)
        self.audioScratch1 = [Float](repeating: 0, count: nf1)
        self.real0 = [Float](repeating: 0, count: nf0 / 2)
        self.imag0 = [Float](repeating: 0, count: nf0 / 2)
        self.mag0 = [Float](repeating: 0, count: nf0 / 2 + 1)
        self.real1 = [Float](repeating: 0, count: nf1 / 2)
        self.imag1 = [Float](repeating: 0, count: nf1 / 2)
        self.mag1 = [Float](repeating: 0, count: nf1 / 2 + 1)

        var c2: [[Float]] = [], c1: [[Float]] = []
        for l in 0..<8 {
            let sz = (l == 0 ? 2 : Self.stemC) * Self.numBands
            c2.append([Float](repeating: 0, count: sz))
            c1.append([Float](repeating: 0, count: sz))
        }
        self.convCachePrev2 = c2
        self.convCachePrev1 = c1
    }

    deinit {
        vDSP_destroy_fftsetup(fft0)
        vDSP_destroy_fftsetup(fft1)
    }

    func reset() {
        for i in 0..<audioHist.count { audioHist[i] = 0 }
        for l in 0..<8 {
            for i in 0..<convCachePrev2[l].count { convCachePrev2[l][i] = 0; convCachePrev1[l][i] = 0 }
        }
        for i in 0..<gruH.count { gruH[i] = 0 }
        for i in 0..<presenceLogits.count { presenceLogits[i] = -6.0 }
        for i in 0..<onsetProbs.count { onsetProbs[i] = 0 }
    }

    /// Push exactly `hopSize` (20 ms) new mono Float32 samples and run one causal streaming inference step!
    /// Populates `presenceLogits [88 * 5]` and `onsetProbs [88 * 3]`.
    func stepAudioFrame(_ hopSamples: UnsafeBufferPointer<Float>) {
        let h = min(hopSamples.count, audioHistCap)
        if h > 0 {
            audioHist.withUnsafeMutableBufferPointer { dst in
                if h < audioHistCap {
                    _ = memmove(dst.baseAddress!, dst.baseAddress! + h, (audioHistCap - h) * MemoryLayout<Float>.size)
                }
                _ = memcpy(dst.baseAddress! + (audioHistCap - h), hopSamples.baseAddress!, h * MemoryLayout<Float>.size)
            }
        }
        computeFrontendFeatures()
        stepFeatures(featBuf)
    }

    private func computeFrontendFeatures() {
        // Window 0 (85.3ms, 10ms fall)
        computeWindowBands(
            winLen: winLen0, nfft: nfft0, log2n: log2n0, fft: fft0,
            win: asymWin0, bank: bank0,
            scratch: &audioScratch0, real: &real0, imag: &imag0, mag: &mag0,
            outOffset: 0
        )
        // Window 1 (341.3ms, 20ms fall)
        computeWindowBands(
            winLen: winLen1, nfft: nfft1, log2n: log2n1, fft: fft1,
            win: asymWin1, bank: bank1,
            scratch: &audioScratch1, real: &real1, imag: &imag1, mag: &mag1,
            outOffset: Self.numBands
        )
    }

    private func computeWindowBands(
        winLen: Int, nfft: Int, log2n: vDSP_Length, fft: FFTSetup,
        win: [Float], bank: [SparseBand],
        scratch: inout [Float], real: inout [Float], imag: inout [Float], mag: inout [Float],
        outOffset: Int
    ) {
        let halfN = nfft / 2
        let startIdx = audioHistCap - winLen
        scratch.withUnsafeMutableBufferPointer { sp in
            if nfft > winLen {
                _ = memset(sp.baseAddress! + winLen, 0, (nfft - winLen) * MemoryLayout<Float>.size)
            }
            audioHist.withUnsafeBufferPointer { hp in
                vDSP_vmul(hp.baseAddress! + startIdx, 1, win, 1, sp.baseAddress!, 1, vDSP_Length(winLen))
            }
            real.withUnsafeMutableBufferPointer { rp in
                imag.withUnsafeMutableBufferPointer { ip in
                    var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                    sp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfN) { cPtr in
                        vDSP_ctoz(cPtr, 2, &split, 1, vDSP_Length(halfN))
                    }
                    vDSP_fft_zrip(fft, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                    // Undo vDSP_fft_zrip's 2x scaling to match torch.fft.rfft exactly!
                    var halfScale: Float = 0.5
                    vDSP_vsmul(rp.baseAddress!, 1, &halfScale, rp.baseAddress!, 1, vDSP_Length(halfN))
                    vDSP_vsmul(ip.baseAddress!, 1, &halfScale, ip.baseAddress!, 1, vDSP_Length(halfN))
                    let dc = abs(rp[0])
                    let nyq = abs(ip[0])
                    vDSP_zvabs(&split, 1, &mag, 1, vDSP_Length(halfN))
                    mag[0] = dc
                    mag[halfN] = nyq
                }
            }
        }
        let gain: Float = 10000.0
        for k in 0..<Self.numBands {
            let b = bank[k]
            var acc: Float = 0
            let sb = b.startBin
            let ws = b.weights
            for j in 0..<ws.count {
                acc += mag[sb + j] * ws[j]
            }
            featBuf[outOffset + k] = log1p(gain * acc)
        }
    }

    /// Runs one causal neural step on precomputed `[2, 300]` frontend features (exposed for exact PyTorch parity tests!).
    func stepFeatures(_ x2: [Float]) {
        let F = Self.numBands
        let C = Self.stemC
        let N = Self.numNotes
        let D = Self.encD
        let R = Self.intRank

        // 1) Affine standardisation [2, 300]
        var xNorm = [Float](repeating: 0, count: 2 * F)
        for i in 0..<(2 * F) {
            xNorm[i] = (x2[i] - affineMean[i]) * affineInvStd[i]
        }

        // 2) Layer 0: Conv2d(2 -> 24, kernel=(3,7), pad=(0,3)) + ReLU
        let c0p2 = convCachePrev2[0]
        let c0p1 = convCachePrev1[0]
        for oc in 0..<C {
            let bVal = l0Bias[oc]
            let wBaseOC = oc * 2 * 3 * 7
            let outBase = oc * F
            for f in 0..<F {
                var sum = bVal
                for ic in 0..<2 {
                    let wBaseIC = wBaseOC + ic * 21
                    let inBase = ic * F
                    for kf in 0..<7 {
                        let fi = f + kf - 3
                        if fi >= 0 && fi < F {
                            let idx = inBase + fi
                            sum += c0p2[idx] * l0Weight[wBaseIC + kf]
                            sum += c0p1[idx] * l0Weight[wBaseIC + 7 + kf]
                            sum += xNorm[idx] * l0Weight[wBaseIC + 14 + kf]
                        }
                    }
                }
                hCur[outBase + f] = sum > 0 ? sum : 0
            }
        }
        convCachePrev2[0] = convCachePrev1[0]
        convCachePrev1[0] = xNorm

        // 3) Layers 1..7: Separable(C=24, dilation d) + residual h = h + ReLU(y)
        for l in 1...7 {
            let dil = Self.dilations[l]
            let padF = 3 * dil
            let dwW = dwWeights[l - 1]
            let dwB = dwBiases[l - 1]
            let pwW = pwWeights[l - 1]
            let pwB = pwBiases[l - 1]
            let prev2 = convCachePrev2[l]
            let prev1 = convCachePrev1[l]

            // Depthwise 3x7 with frequency dilation
            for ch in 0..<C {
                let wBase = ch * 21
                let bVal = dwB[ch]
                let rowBase = ch * F
                for f in 0..<F {
                    var sum = bVal
                    for kf in 0..<7 {
                        let fi = f + kf * dil - padF
                        if fi >= 0 && fi < F {
                            let idx = rowBase + fi
                            sum += prev2[idx] * dwW[wBase + kf]
                            sum += prev1[idx] * dwW[wBase + 7 + kf]
                            sum += hCur[idx] * dwW[wBase + 14 + kf]
                        }
                    }
                    dwOut[rowBase + f] = sum
                }
            }

            // Update cache with input hCur BEFORE adding residual
            convCachePrev2[l] = convCachePrev1[l]
            convCachePrev1[l] = hCur

            // Pointwise 1x1 conv: pwOut [24, 300] = pwW [24, 24] @ dwOut [24, 300]
            vDSP_mmul(pwW, 1, dwOut, 1, &pwOut, 1, vDSP_Length(C), vDSP_Length(F), vDSP_Length(C))
            // Add pwBias, ReLU, and residual hCur += ReLU(pwOut + pwBias)
            for ch in 0..<C {
                let bVal = pwB[ch]
                let rowBase = ch * F
                for f in 0..<F {
                    let y = pwOut[rowBase + f] + bVal
                    if y > 0 { hCur[rowBase + f] += y }
                }
            }
        }

        // 4) Transpose hCur [24, 300] -> uTrans [300, 24]
        for ch in 0..<C {
            let srcBase = ch * F
            for f in 0..<F {
                uTrans[f * C + ch] = hCur[srcBase + f]
            }
        }

        // 5) Harmonic gather: pack gathered [88, 18 * 24] and run ONE cblas_sgemm -> vFeat [88, 64]
        let K = 18
        let KC = K * C // 432
        for i in 0..<gathered.count { gathered[i] = 0 }
        for p in 0..<N {
            let pBase = p * KC
            for k in 0..<K {
                let b = 3 * p + Self.harmonicBands[k]
                if b >= 0 && b < F {
                    let srcOff = b * C
                    let dstOff = pBase + k * C
                    for c in 0..<C { gathered[dstOff + c] = uTrans[srcOff + c] }
                }
            }
        }
        vDSP_mmul(gathered, 1, gatherWeight, 1, &vFeat, 1, vDSP_Length(N), vDSP_Length(D), vDSP_Length(KC))
        for p in 0..<N {
            let base = p * D
            for d in 0..<D {
                let val = vFeat[base + d] + gatherBias[d] + noteBias[base + d]
                vFeat[base + d] = val > 0 ? val : 0
            }
        }

        // 6) Interval aggregation: pack intIn [88, 15 * 64] -> mFeat [88, 16] -> intOutBuf [88, 64] -> LayerNorm
        let O = 15
        let OD = O * D // 960
        for i in 0..<intIn.count { intIn[i] = 0 }
        for p in 0..<N {
            let pBase = p * OD
            for k in 0..<O {
                let q = p + Self.offsets[k]
                if q >= 0 && q < N {
                    let srcOff = q * D
                    let dstOff = pBase + k * D
                    for d in 0..<D { intIn[dstOff + d] = vFeat[srcOff + d] }
                }
            }
        }
        vDSP_mmul(intIn, 1, intervalWeight, 1, &mFeat, 1, vDSP_Length(N), vDSP_Length(R), vDSP_Length(OD))
        for p in 0..<N {
            let base = p * R
            for r in 0..<R {
                let val = mFeat[base + r] + intervalBias[r]
                mFeat[base + r] = val > 0 ? val : 0
            }
        }
        // interval_out: [88, 16] @ intervalOutWeightT [16, 64]
        vDSP_mmul(mFeat, 1, intervalOutWeightT, 1, &intOutBuf, 1, vDSP_Length(N), vDSP_Length(D), vDSP_Length(R))
        // Residual + LayerNorm(D=64, eps=1e-5)
        for p in 0..<N {
            let base = p * D
            var mean: Float = 0
            for d in 0..<D {
                let s = vFeat[base + d] + intOutBuf[base + d] + intervalOutBias[d]
                zFeat[base + d] = s
                mean += s
            }
            mean /= Float(D)
            var varSum: Float = 0
            for d in 0..<D {
                let diff = zFeat[base + d] - mean
                varSum += diff * diff
            }
            let invStd = 1.0 / sqrt(varSum / Float(D) + 1e-5)
            for d in 0..<D {
                zFeat[base + d] = (zFeat[base + d] - mean) * invStd * normWeight[d] + normBias[d]
            }
        }

        // 7) Per-note shared GRU(64 -> 64) via TWO vDSP_mmul calls!
        let D3 = 3 * D // 192
        vDSP_mmul(zFeat, 1, gruWihT, 1, &giBuf, 1, vDSP_Length(N), vDSP_Length(D3), vDSP_Length(D))
        vDSP_mmul(gruH, 1, gruWhhT, 1, &ghBuf, 1, vDSP_Length(N), vDSP_Length(D3), vDSP_Length(D))
        for p in 0..<N {
            let gBase = p * D3
            let hBase = p * D
            for j in 0..<D {
                let rIn = giBuf[gBase + j] + gruBih[j] + ghBuf[gBase + j] + gruBhh[j]
                let zIn = giBuf[gBase + D + j] + gruBih[D + j] + ghBuf[gBase + D + j] + gruBhh[D + j]
                let r = 1.0 / (1.0 + exp(-rIn))
                let zg = 1.0 / (1.0 + exp(-zIn))
                let nIn = giBuf[gBase + 2 * D + j] + gruBih[2 * D + j] + r * (ghBuf[gBase + 2 * D + j] + gruBhh[2 * D + j])
                let n = tanh(nIn)
                gruH[hBase + j] = (1.0 - zg) * n + zg * gruH[hBase + j]
            }
        }

        // 8) Presence head [88, 5]: gruH [88, 64] @ presWeightT [64, 5] + presBias + presNoteBias
        vDSP_mmul(gruH, 1, presWeightT, 1, &presenceLogits, 1, vDSP_Length(N), vDSP_Length(Self.numDelays), vDSP_Length(D))
        for p in 0..<N {
            let base = p * Self.numDelays
            for d in 0..<Self.numDelays {
                presenceLogits[base + d] += presBias[d] + presNoteBias[base + d]
            }
        }

        // 9) Onset head [88, 3]: einsum('nd,ndk->nk', gruH, onsetWeight) + onsetBias -> sigmoid
        for p in 0..<N {
            let hBase = p * D
            let wBase = p * D * Self.numOnsetDelays
            let oBase = p * Self.numOnsetDelays
            var s0 = onsetBias[oBase]
            var s1 = onsetBias[oBase + 1]
            var s2 = onsetBias[oBase + 2]
            for d in 0..<D {
                let hv = gruH[hBase + d]
                let wd = wBase + d * 3
                s0 += hv * onsetWeight[wd]
                s1 += hv * onsetWeight[wd + 1]
                s2 += hv * onsetWeight[wd + 2]
            }
            onsetProbs[oBase]     = 1.0 / (1.0 + exp(-s0))
            onsetProbs[oBase + 1] = 1.0 / (1.0 + exp(-s1))
            onsetProbs[oBase + 2] = 1.0 / (1.0 + exp(-s2))
        }
    }

    @inline(__always)
    func calibratedPresence(midi: Int, delayIdx: Int) -> Float {
        let p = midi - 21
        guard p >= 0 && p < Self.numNotes else { return -10.0 }
        let idx = p * Self.numDelays + delayIdx
        return presenceLogits[idx] + calibrationBias[idx]
    }

    @inline(__always)
    func onsetProbability(midi: Int, delayIdx: Int) -> Float {
        let p = midi - 21
        guard p >= 0 && p < Self.numNotes else { return 0.0 }
        return onsetProbs[p * Self.numOnsetDelays + delayIdx]
    }
}
