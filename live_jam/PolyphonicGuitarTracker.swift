import Foundation
import Accelerate

// MARK: - Polyphonic Acoustic Guitar Note Tracker
// 8192-pt Zero-Padded vDSP FFT + Soft Klapuri Harmonic Subtraction + Raw-Envelope Sustain + Per-Key Pluck Segmentation

struct TrackedGuitarNote: Equatable {
    let midi: Int
    let velocity: Double      // 0..1 normalized loudness
    let isFreshAttack: Bool   // true on the exact hop a new note or re-plucked string starts
    let confidence: Double    // 0..1 harmonic salience confidence
}

struct PolyphonicTrackerFrame {
    let timeSec: Double
    let activeNotes: [TrackedGuitarNote]
    let chordLabel: String?
    let rms: Double
}

final class PolyphonicGuitarTracker {
    static let minMidi = 40  // E2 (82.41 Hz)
    static let maxMidi = 84  // C6 (1046.5 Hz)
    static let numPitches = maxMidi - minMidi + 1

    let sampleRate: Double
    let hopSize: Int          // 512 @ 48kHz (10.67 ms)
    let winSize: Int          // 4096 @ 48kHz (85.3 ms temporal window)
    let fftSize: Int          // 8192 @ 48kHz (5.86 Hz bin spacing via 2x zero-padding)
    let halfN: Int
    var noiseFloorRMS: Double

    private var ring: [Float]
    private var hann: [Float]
    private var windowed: [Float]
    private var realp: [Float]
    private var imagp: [Float]
    private var mag: [Float]
    private var prevMag: [Float]
    private var posFlux: [Float]
    private var resMag: [Float]
    private var bgFloor: [Float]
    private var hasPrevMag: Bool = false
    private var globalFluxRing = [Float](repeating: 0, count: 35)
    private var globalFluxIdx = 0
    private var globalFluxCount = 0

    private let log2n: vDSP_Length
    private let fftSetup: FFTSetup

    // 62 Hz 2nd-order Butterworth HPF (preserves low E2 = 82.41 Hz cleanly while rejecting sub-60 Hz rumble!)
    private let hpfB0: Float, hpfB1: Float, hpfB2: Float, hpfA1: Float, hpfA2: Float
    private var hpfZ1: Float = 0.0, hpfZ2: Float = 0.0
    private var hpfBuf: [Float]

    // Precomputed harmonic bin centers for each MIDI pitch (h = 1..6)
    private let harmBins: [[Int]]
    private let harmWeights: [Float] = [1.05, 0.76, 0.50, 0.30, 0.16, 0.08]
    private let softSubRatios: [Float] = [0.95, 0.78, 0.68, 0.58, 0.50, 0.42]

    // Per-key hysteresis & sustain-locked segmentation FSM
    private struct KeyState {
        var active: Bool = false
        var confirmFrames: Int = 0
        var releaseFrames: Int = 0
        var attackRawEnergy: Float = 0.0
        var lastRawEnergy: Float = 0.0
        var smoothedFlux: Float = 0.0
        var lastTriggerSec: Double = -10.0
        var lastSalience: Float = 0.0
    }
    private var keys: [KeyState]
    private var smoothedChroma = [Float](repeating: 0.0, count: 12)
    private var smoothedBassChroma = [Float](repeating: 0.0, count: 12)

    init(sampleRate: Double = 48000.0, noiseFloorRMS: Double = 0.008) {
        self.sampleRate = sampleRate
        self.noiseFloorRMS = noiseFloorRMS
        let scale = sampleRate > 64000.0 ? 2 : 1
        self.hopSize = 512 * scale
        self.winSize = 4096 * scale
        self.fftSize = 8192 * scale
        self.halfN = self.fftSize / 2
        self.log2n = vDSP_Length(log2(Double(self.fftSize)))
        self.fftSetup = vDSP_create_fftsetup(self.log2n, FFTRadix(kFFTRadix2))!

        self.ring = [Float](repeating: 0, count: self.winSize)
        self.hann = [Float](repeating: 0, count: self.winSize)
        self.windowed = [Float](repeating: 0, count: self.fftSize)
        self.realp = [Float](repeating: 0, count: self.halfN)
        self.imagp = [Float](repeating: 0, count: self.halfN)
        self.mag = [Float](repeating: 0, count: self.halfN + 1)
        self.prevMag = [Float](repeating: 0, count: self.halfN + 1)
        self.posFlux = [Float](repeating: 0, count: self.halfN + 1)
        self.resMag = [Float](repeating: 0, count: self.halfN + 1)
        self.bgFloor = [Float](repeating: 0, count: self.halfN + 1)
        self.hpfBuf = [Float](repeating: 0, count: self.hopSize)
        self.keys = [KeyState](repeating: KeyState(), count: Self.numPitches)

        vDSP_hann_window(&hann, vDSP_Length(self.winSize), Int32(vDSP_HANN_DENORM))

        let fc = 62.0
        let omega = 2.0 * Double.pi * fc / sampleRate
        let cosW = cos(omega)
        let sinW = sin(omega)
        let alpha = sinW / sqrt(2.0)
        let a0 = 1.0 + alpha
        self.hpfB0 = Float(((1.0 + cosW) / 2.0) / a0)
        self.hpfB1 = Float((-(1.0 + cosW)) / a0)
        self.hpfB2 = Float(((1.0 + cosW) / 2.0) / a0)
        self.hpfA1 = Float((-2.0 * cosW) / a0)
        self.hpfA2 = Float((1.0 - alpha) / a0)

        let binHz = sampleRate / Double(self.fftSize)
        var hb: [[Int]] = []
        hb.reserveCapacity(Self.numPitches)
        for m in Self.minMidi...Self.maxMidi {
            let f0 = 440.0 * pow(2.0, (Double(m) - 69.0) / 12.0)
            var bins: [Int] = []
            for h in 1...6 {
                let b = Int((Double(h) * f0 / binHz).rounded())
                bins.append(min(self.halfN - 5, max(5, b)))
            }
            hb.append(bins)
        }
        self.harmBins = hb
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
    }

    func reset() {
        for i in 0..<ring.count { ring[i] = 0 }
        for i in 0..<prevMag.count { prevMag[i] = 0 }
        for i in 0..<keys.count { keys[i] = KeyState() }
        for i in 0..<12 { smoothedChroma[i] = 0; smoothedBassChroma[i] = 0 }
        globalFluxCount = 0; globalFluxIdx = 0
        hasPrevMag = false
        hpfZ1 = 0; hpfZ2 = 0
    }

    @inline(__always)
    private func localPeak3(_ arr: [Float], _ c: Int) -> (bin: Int, val: Float) {
        var b = c, v = arr[c]
        if arr[c - 1] > v { v = arr[c - 1]; b = c - 1 }
        if arr[c + 1] > v { v = arr[c + 1]; b = c + 1 }
        return (b, v)
    }

    @inline(__always)
    private func tonalPeak(in arr: [Float], center: Int, minSNR: Float = 2.0) -> Float {
        let (bestB, bestV) = localPeak3(arr, center)
        guard bestV >= arr[bestB - 1] && bestV >= arr[bestB + 1] else { return 0.0 }
        let bg = bgFloor[bestB]
        guard bestV > bg * minSNR else { return 0.0 }
        return max(0.0, bestV - bg)
    }

    func processHop(_ hop: UnsafeBufferPointer<Float>, timeSec: Double) -> PolyphonicTrackerFrame {
        let h = hopSize
        let w = winSize
        let copyCount = min(h, hop.count)

        for i in 0..<h {
            let x: Float = i < copyCount ? hop[i] : 0.0
            let y = hpfB0 * x + hpfZ1
            hpfZ1 = hpfB1 * x - hpfA1 * y + hpfZ2
            hpfZ2 = hpfB2 * x - hpfA2 * y
            hpfBuf[i] = y
        }

        ring.withUnsafeMutableBufferPointer { rp in
            _ = memmove(rp.baseAddress!, rp.baseAddress! + h, (w - h) * MemoryLayout<Float>.size)
            hpfBuf.withUnsafeBufferPointer { hp in
                _ = memcpy(rp.baseAddress! + (w - h), hp.baseAddress!, h * MemoryLayout<Float>.size)
            }
        }

        var hopMeanSq: Float = 0
        vDSP_measqv(hpfBuf, 1, &hopMeanSq, vDSP_Length(h))
        let hopRMS = sqrt(Double(hopMeanSq) + 1e-12)

        vDSP_vmul(ring, 1, hann, 1, &windowed, 1, vDSP_Length(w))
        if fftSize > w {
            windowed.withUnsafeMutableBufferPointer { wp in
                _ = memset(wp.baseAddress! + w, 0, (fftSize - w) * MemoryLayout<Float>.size)
            }
        }

        realp.withUnsafeMutableBufferPointer { rp in
            imagp.withUnsafeMutableBufferPointer { ip in
                var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                windowed.withUnsafeBytes { rawBuf in
                    let cPtr = rawBuf.bindMemory(to: DSPComplex.self)
                    vDSP_ctoz(cPtr.baseAddress!, 2, &split, 1, vDSP_Length(halfN))
                }
                vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                var scale: Float = 0.5 / Float(w)
                vDSP_vsmul(rp.baseAddress!, 1, &scale, rp.baseAddress!, 1, vDSP_Length(halfN))
                vDSP_vsmul(ip.baseAddress!, 1, &scale, ip.baseAddress!, 1, vDSP_Length(halfN))

                let dcMag = abs(rp[0])
                let nyqMag = abs(ip[0])
                vDSP_zvabs(&split, 1, &mag, 1, vDSP_Length(halfN))
                mag[0] = dcMag
                mag[halfN] = nyqMag
            }
        }

        var globalFlux: Float = 0
        let binHz = Float(sampleRate) / Float(fftSize)
        let loBin = max(5, Int(70.0 / binHz))
        let hiBin = min(halfN - 15, Int(5500.0 / binHz))
        if hasPrevMag {
            for k in 0...halfN {
                let d = mag[k] - prevMag[k]
                let pf = d > 0 ? d : 0
                posFlux[k] = pf
                if k >= loBin && k <= hiBin { globalFlux += pf }
            }
        } else {
            for k in 0...halfN { posFlux[k] = 0 }
        }
        memcpy(&prevMag, &mag, (halfN + 1) * MemoryLayout<Float>.size)
        hasPrevMag = true

        globalFluxRing[globalFluxIdx] = globalFlux
        globalFluxIdx = (globalFluxIdx + 1) % globalFluxRing.count
        if globalFluxCount < globalFluxRing.count { globalFluxCount += 1 }

        // Quiet gate -> cleanly release all keys
        let isQuiet = hopRMS < max(noiseFloorRMS * 0.9, 0.0045)
        if isQuiet {
            for i in 0..<Self.numPitches {
                keys[i].confirmFrames = 0
                if keys[i].active {
                    keys[i].releaseFrames += 1
                    if keys[i].releaseFrames >= 3 {
                        keys[i].active = false
                        keys[i].attackRawEnergy = 0
                        keys[i].releaseFrames = 0
                    }
                }
            }
            for c in 0..<12 {
                smoothedChroma[c] *= 0.70
                smoothedBassChroma[c] *= 0.70
            }
            return PolyphonicTrackerFrame(timeSec: timeSec, activeNotes: [], chordLabel: nil, rms: hopRMS)
        }

        // Fast shoulder background noise floor (tighter ±5 bins in low bass so E2/G2 aren't masked by nearby strings!)
        var maxSpecPeak: Float = 1e-6
        for b in loBin...hiBin {
            if mag[b] > maxSpecPeak { maxSpecPeak = mag[b] }
            let off1 = b < 45 ? 4 : 7
            let off2 = b < 45 ? 6 : 10
            let sL = max(mag[max(1, b - off2)], mag[max(1, b - off1)])
            let sR = max(mag[min(halfN, b + off1)], mag[min(halfN, b + off2)])
            bgFloor[b] = min(sL, sR) + 1e-6
        }

        // Copy spectrum to working residual for Soft Klapuri Iterative Harmonic Subtraction
        memcpy(&resMag, &mag, (halfN + 1) * MemoryLayout<Float>.size)

        var extractedSalience = [Float](repeating: 0.0, count: Self.numPitches)
        var extractedOrder: [Int] = []
        var firstPeakSalience: Float = 0.0

        for iter in 0..<4 {
            var bestIdx = -1
            var bestScore: Float = 0.0

            for pIdx in 0..<Self.numPitches {
                if extractedSalience[pIdx] > 0 { continue }
                if (pIdx > 0 && extractedSalience[pIdx - 1] > 0) || (pIdx + 1 < Self.numPitches && extractedSalience[pIdx + 1] > 0) {
                    continue
                }

                let midi = Self.minMidi + pIdx
                let isLowBass = midi <= 48 // E2..C3 (low guitar bass strings!)
                let bins = harmBins[pIdx]
                let snr: Float = isLowBass ? 1.65 : 2.1
                let p0 = tonalPeak(in: resMag, center: bins[0], minSNR: snr)
                let p1 = tonalPeak(in: resMag, center: bins[1], minSNR: 2.0)
                let p2 = tonalPeak(in: resMag, center: bins[2], minSNR: 2.0)
                let p3 = tonalPeak(in: resMag, center: bins[3], minSNR: 2.0)
                let p4 = tonalPeak(in: resMag, center: bins[4], minSNR: 2.0)
                let p5 = tonalPeak(in: resMag, center: bins[5], minSNR: 2.0)

                // Fundamental + harmonic support requirement
                if !isLowBass && p0 <= 0 { continue }
                if isLowBass && p0 <= 0 && (p1 <= 0 || p2 <= 0) { continue }

                let activeHarmCount = (p0 > 0 ? 1 : 0) + (p1 > 0 ? 1 : 0) + (p2 > 0 ? 1 : 0) + (p3 > 0 ? 1 : 0)
                if activeHarmCount < 2 { continue }

                // Odd-harmonic guard (rejects phantom sub-octaves while respecting real low E2/G2 acoustic bass!)
                let oddE = p0 + p2 + p4
                let evenE = p1 + p3 + p5
                if isLowBass {
                    if p0 <= 0 && p2 <= 0 { continue }
                    if oddE < evenE * 0.22 { continue }
                } else {
                    if oddE < evenE * 0.52 { continue }
                }

                let lowBassBoost: Float = (isLowBass && p0 > 0 && p2 > 0) ? 1.28 : 1.0
                var score = (p0 * harmWeights[0] + p1 * harmWeights[1] + p2 * harmWeights[2]
                    + p3 * harmWeights[3] + p4 * harmWeights[4] + p5 * harmWeights[5]) * lowBassBoost

                // Suppress upper-harmonic ghosts (+12, +19, +24, +28) and sub-octave ghosts (-12, -19)
                // against BOTH notes extracted on this hop AND already-ringing lower strings!
                for prevIdx in extractedOrder {
                    let diff = pIdx - prevIdx
                    if diff == 12 || diff == 19 || diff == 24 || diff == 28 {
                        score *= 0.34
                    } else if diff == -12 || diff == -19 {
                        score *= 0.36
                    }
                }
                if pIdx >= 12 && keys[pIdx - 12].active && extractedSalience[pIdx - 12] == 0 {
                    score *= 0.42
                }

                if score > bestScore {
                    bestScore = score
                    bestIdx = pIdx
                }
            }

            guard bestIdx >= 0 else { break }
            if iter == 0 { firstPeakSalience = bestScore }

            let absFloor = Float(max(0.0038, noiseFloorRMS * 0.48))
            let relFloor = firstPeakSalience * (iter == 0 ? 0.0 : (iter <= 2 ? 0.26 : 0.36))
            if bestScore < max(absFloor, relFloor) { break }

            extractedSalience[bestIdx] = bestScore
            extractedOrder.append(bestIdx)

            // Soft Klapuri Harmonic Subtraction: removes expected partial template while preserving shared chord harmonics!
            let bins = harmBins[bestIdx]
            let (_, f0Pk) = localPeak3(resMag, bins[0])
            let (_, f1Pk) = localPeak3(resMag, bins[1])
            let refAmp = max(f0Pk, f1Pk * 0.9)
            for hIdx in 0..<6 {
                let (peakB, localPk) = localPeak3(resMag, bins[hIdx])
                guard localPk > bgFloor[peakB] else { continue }
                let expectedCap = refAmp * softSubRatios[hIdx]
                let subAmp = min(localPk * softSubRatios[hIdx], expectedCap)
                for d in -3...3 {
                    let b = peakB + d
                    if b >= 1 && b <= halfN {
                        let wSub: Float
                        switch abs(d) {
                        case 0, 1: wSub = 1.00
                        case 2:    wSub = 0.72
                        default:   wSub = 0.32
                        }
                        resMag[b] = max(0.0, resMag[b] - subAmp * wSub)
                    }
                }
            }
        }

        // Update smoothed 12-tone chroma from cleanly extracted notes
        var frameChroma = [Float](repeating: 0.0, count: 12)
        var frameBass = [Float](repeating: 0.0, count: 12)
        var totalSal: Float = 1e-6
        var totalBass: Float = 1e-6
        for pIdx in extractedOrder {
            let m = Self.minMidi + pIdx
            let pc = m % 12
            let s = extractedSalience[pIdx]
            frameChroma[pc] += s
            totalSal += s
            if m <= 57 {
                frameBass[pc] += s
                totalBass += s
            }
        }
        for c in 0..<12 {
            let nc = frameChroma[c] / totalSal
            let nb = frameBass[c] / totalBass
            smoothedChroma[c] = 0.28 * nc + 0.72 * smoothedChroma[c]
            smoothedBassChroma[c] = 0.28 * nb + 0.72 * smoothedBassChroma[c]
        }

        // Per-Key Sustain-Locked Hysteresis & Pluck-Gated Segmentation FSM
        var outNotes: [TrackedGuitarNote] = []
        let normDiv = max(firstPeakSalience, 0.02)

        for pIdx in 0..<Self.numPitches {
            let bins = harmBins[pIdx]
            let rawE = localPeak3(mag, bins[0]).val + 0.72 * localPeak3(mag, bins[1]).val
            let rawFlux = localPeak3(posFlux, bins[0]).val + 0.72 * localPeak3(posFlux, bins[1]).val
            let sal = extractedSalience[pIdx]
            var st = keys[pIdx]
            st.smoothedFlux = 0.20 * rawFlux + 0.80 * st.smoothedFlux

            var isFresh = false
            if !st.active {
                if sal > 0 {
                    st.confirmFrames += 1
                    st.releaseFrames = 0
                    // Confirm after 3 consecutive hops (~32ms) AND suppress re-entering right after release without a real flux jump
                    if st.confirmFrames >= 3 {
                        st.active = true
                        st.attackRawEnergy = max(rawE, 1e-4)
                        st.lastTriggerSec = timeSec
                        isFresh = true
                    }
                } else {
                    st.confirmFrames = 0
                }
            } else {
                // SUSTAIN LOCK: while this string's raw f0+2f0 energy stays above 22% of its attack level,
                // keep the key smoothly lit (ZERO blinking / false re-triggers during held chords!)
                let stillRinging = (rawE >= max(st.attackRawEnergy * 0.22, Float(noiseFloorRMS * 0.45)))
                if sal > 0 || stillRinging {
                    st.releaseFrames = 0
                    // Clean re-pluck detection ONLY on a real sharp upward jump in raw energy + flux!
                    let eJump = rawE - st.lastRawEnergy
                    if sal > 0 && (timeSec - st.lastTriggerSec) >= 0.18 &&
                        rawFlux > max(st.smoothedFlux * 2.5, rawE * 0.28) &&
                        eJump > st.lastRawEnergy * 0.45 {
                        st.attackRawEnergy = max(rawE, st.attackRawEnergy * 0.7)
                        st.lastTriggerSec = timeSec
                        isFresh = true
                    } else if rawE > st.attackRawEnergy {
                        st.attackRawEnergy = rawE
                    }
                } else {
                    st.releaseFrames += 1
                    if st.releaseFrames >= 4 {
                        st.active = false
                        st.attackRawEnergy = 0
                        st.confirmFrames = 0
                        st.releaseFrames = 0
                    }
                }
            }

            st.lastRawEnergy = rawE
            st.lastSalience = sal
            keys[pIdx] = st

            if st.active {
                let vel = min(1.0, max(0.20, Double(max(sal, rawE * 0.85) / normDiv)))
                let conf = min(1.0, max(0.45, Double(max(sal, rawE) / max(normDiv, 1e-5))))
                outNotes.append(TrackedGuitarNote(
                    midi: Self.minMidi + pIdx,
                    velocity: vel,
                    isFreshAttack: isFresh,
                    confidence: conf
                ))
            }
        }

        let uniquePCs = Set(outNotes.map { $0.midi % 12 })
        let chordLbl: String? = (uniquePCs.count >= 2) ? matchCleanChordLabel() : nil
        return PolyphonicTrackerFrame(timeSec: timeSec, activeNotes: outNotes, chordLabel: chordLbl, rms: hopRMS)
    }

    private func matchCleanChordLabel() -> String? {
        let names = ["C", "C#", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B"]
        var bestScore: Float = -99
        var bestRoot = 0
        var bestMinor = false
        for r in 0..<12 {
            let sMaj = 1.15 * smoothedChroma[r] + 0.95 * smoothedChroma[(r + 4) % 12] + 0.85 * smoothedChroma[(r + 7) % 12]
                - 0.30 * smoothedChroma[(r + 3) % 12] + 0.45 * smoothedBassChroma[r]
            if sMaj > bestScore { bestScore = sMaj; bestRoot = r; bestMinor = false }
            let sMin = 1.15 * smoothedChroma[r] + 0.95 * smoothedChroma[(r + 3) % 12] + 0.85 * smoothedChroma[(r + 7) % 12]
                - 0.30 * smoothedChroma[(r + 4) % 12] + 0.45 * smoothedBassChroma[r]
            if sMin > bestScore { bestScore = sMin; bestRoot = r; bestMinor = true }
        }
        guard bestScore > 0.44 else { return nil }
        return names[bestRoot] + (bestMinor ? "m" : "")
    }
}
