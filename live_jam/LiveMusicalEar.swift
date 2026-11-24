import Foundation
import Accelerate

// MARK: - Data Types

struct OnsetEvent: Codable {
    let timeSec: Double
    let barIdx: Int
    let slot16: Int
    let offsetMs: Double
    let strength: Double
    let brightness: Double
    var midiPitch: Int?
    var pitchConf: Double
}

struct EarFrame {
    let timeSec: Double
    let barIdx: Int
    let beatInBar: Double
    let slot16: Int
    let rmsDb: Double
    let fastEnergy: Double
    let slowEnergy: Double
    let activityState: PlayerActivityState
    var isSilent: Bool { activityState.isSilent }
    var isHeldSustain: Bool { activityState.isHeldSustain }
    let onset: Bool
    let onsetStrength: Double
    let brightness: Double
    let f0Hz: Double
    let f0Midi: Int?
    let f0Conf: Double
    let role: String // "silent" | "comping" | "lead"
}

struct BarSummary: Codable {
    let barIdx: Int
    let onsetCount: Int
    let activeRatio: Double
    let heldRatio: Double
    let meanEnergy: Double
    let dominantRole: String
    let accents: [Double]
    let meanOffsetMs: Double
    let lickNotes: [LickNote]
    let riffSimilarityPrev: Double
}

struct LickNote: Codable {
    let slot16: Int
    let midi: Int
    let strength: Double
}

// MARK: - Rhythm Similarity

func rhythmSimilarity(_ a: [Double], _ b: [Double]) -> Double {
    let na = sqrt(a.reduce(0) { $0 + $1 * $1 })
    let nb = sqrt(b.reduce(0) { $0 + $1 * $1 })
    if na < 0.25 || nb < 0.25 { return 0.0 }
    var ba = [Double](repeating: 0.0, count: 16)
    var bb = [Double](repeating: 0.0, count: 16)
    for i in 0..<16 {
        var sa = a[i]
        var sb = b[i]
        if i > 0 { sa += 0.35 * a[i - 1]; sb += 0.35 * b[i - 1] }
        if i < 15 { sa += 0.35 * a[i + 1]; sb += 0.35 * b[i + 1] }
        ba[i] = sa
        bb[i] = sb
    }
    var dot = 0.0, normA = 0.0, normB = 0.0
    for i in 0..<16 {
        dot += ba[i] * bb[i]
        normA += ba[i] * ba[i]
        normB += bb[i] * bb[i]
    }
    let denom = sqrt(normA) * sqrt(normB) + 1e-9
    return min(1.0, max(0.0, dot / denom))
}

// MARK: - Causal Musical Ear (Accelerate/vDSP + Explicit PlayerActivityFSM + Zero Per-Hop Allocations)

final class LiveMusicalEar {
    let sampleRate: Double
    let hopSize: Int
    let winSize: Int
    var grid: GrooveGrid
    var silenceThresh: Double
    var latencyOffsetSec: Double

    private var beatSec: Double { grid.beatSec }
    private var barSec: Double { grid.barSec }

    private var ring: [Float]
    private var hann: [Float]
    private var fftSetup: FFTSetup
    private let log2n: vDSP_Length
    private let halfN: Int
    private var prevMag: [Float]
    private var hasPrevMag: Bool = false

    // Pre-allocated spectral FFT & role scratch buffers (ZERO per-hop allocations!)
    private var windowed: [Float]
    private var realp: [Float]
    private var imagp: [Float]
    private var mag: [Float]
    private var freqWeights: [Float]
    private var freqs: [Float]
    private var binPitchClass: [Int]
    private var chromaScratch = [Double](repeating: 0.0, count: 12)
    private var bassChromaScratch = [Double](repeating: 0.0, count: 12)
    private var smoothedChroma = [Double](repeating: 0.0, count: 12)
    private var smoothedBassChroma = [Double](repeating: 0.0, count: 12)
    private var fluxRing = [Double](repeating: 0.0, count: 45)
    private var fluxCount = 0
    private var fluxWriteIdx = 0
    private var fluxSortScratch = [Double](repeating: 0.0, count: 45)

    // Acoustic-safe 75 Hz 2nd-order Butterworth High-Pass Filter
    private let hpfB0: Float
    private let hpfB1: Float
    private let hpfB2: Float
    private let hpfA1: Float
    private let hpfA2: Float
    private var hpfZ1: Float = 0.0
    private var hpfZ2: Float = 0.0
    private var hpfBuf: [Float]

    // Pre-allocated YIN FFT scratch buffers (scaled for 96 kHz low E2 support!)
    private let yinFFTSize: Int
    private let yinLog2n: vDSP_Length
    private let yinHalf: Int
    private var yinFFTSetup: FFTSetup
    private var yinX: [Float]
    private var yinPadX: [Float]
    private var yinPadX0: [Float]
    private var yinXR: [Float]
    private var yinXI: [Float]
    private var yinYR: [Float]
    private var yinYI: [Float]
    private var yinZR: [Float]
    private var yinZI: [Float]
    private var yinCorr: [Float]
    private var yinCsum: [Double]
    private var yinD: [Double]
    private var yinCMNDF: [Double]

    // Explicit PlayerActivityFSM + causal accumulators
    private(set) var activityFSM = PlayerActivityFSM()
    private var fastEnergy = 0.0
    private var slowEnergy = 0.0
    private var lastOnsetTime = -10.0

    private var roleConfHist: [Double] = []
    private var roleEntHist: [Double] = []
    private var roleHiRatioHist: [Double] = []
    private var roleCentHist: [Double] = []
    private var roleOctaveRatioHist: [Double] = []

    private var currentBar = 0
    private var barFrames: [EarFrame] = []
    private var barOnsets: [OnsetEvent] = []
    private var pendingPitchOnsetIdx: Int?

    private(set) var barSummaries: [BarSummary] = []
    private(set) var allOnsets: [OnsetEvent] = []

    init(
        bpm: Double,
        style: JamStyle = .funk,
        sampleRate: Double = 48000.0,
        silenceThresh: Double = 0.008,
        latencyOffsetSec: Double = 0.0
    ) {
        self.grid = GrooveGrid(style: style, bpm: bpm)
        self.sampleRate = sampleRate
        self.silenceThresh = silenceThresh
        self.latencyOffsetSec = latencyOffsetSec

        let scaleFactor = sampleRate > 64000.0 ? 2 : 1
        self.hopSize = 512 * scaleFactor
        self.winSize = 2048 * scaleFactor
        self.halfN = self.winSize / 2
        self.log2n = vDSP_Length(log2(Double(self.winSize)))
        self.fftSetup = vDSP_create_fftsetup(self.log2n, FFTRadix(kFFTRadix2))!

        self.yinFFTSize = self.winSize * 2
        self.yinHalf = self.yinFFTSize / 2
        self.yinLog2n = vDSP_Length(log2(Double(self.yinFFTSize)))
        self.yinFFTSetup = vDSP_create_fftsetup(self.yinLog2n, FFTRadix(kFFTRadix2))!

        self.ring = [Float](repeating: 0, count: self.winSize)
        self.hann = [Float](repeating: 0, count: self.winSize)
        self.windowed = [Float](repeating: 0, count: self.winSize)
        self.realp = [Float](repeating: 0, count: self.halfN)
        self.imagp = [Float](repeating: 0, count: self.halfN)
        self.mag = [Float](repeating: 0, count: self.halfN + 1)
        self.prevMag = [Float](repeating: 0, count: self.halfN + 1)
        self.freqs = [Float](repeating: 0, count: self.halfN + 1)
        self.freqWeights = [Float](repeating: 0, count: self.halfN + 1)
        self.binPitchClass = [Int](repeating: -1, count: self.halfN + 1)
        self.hpfBuf = [Float](repeating: 0, count: self.hopSize)

        let fc = 75.0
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

        self.yinX = [Float](repeating: 0, count: self.winSize)
        self.yinPadX = [Float](repeating: 0, count: self.yinFFTSize)
        self.yinPadX0 = [Float](repeating: 0, count: self.yinFFTSize)
        self.yinXR = [Float](repeating: 0, count: self.yinHalf)
        self.yinXI = [Float](repeating: 0, count: self.yinHalf)
        self.yinYR = [Float](repeating: 0, count: self.yinHalf)
        self.yinYI = [Float](repeating: 0, count: self.yinHalf)
        self.yinZR = [Float](repeating: 0, count: self.yinHalf)
        self.yinZI = [Float](repeating: 0, count: self.yinHalf)
        self.yinCorr = [Float](repeating: 0, count: self.yinFFTSize)
        self.yinCsum = [Double](repeating: 0, count: self.winSize + 1)
        self.yinD = [Double](repeating: 0, count: self.halfN)
        self.yinCMNDF = [Double](repeating: 1.0, count: self.halfN)

        self.roleConfHist.reserveCapacity(96)
        self.roleEntHist.reserveCapacity(96)
        self.roleHiRatioHist.reserveCapacity(96)
        self.roleCentHist.reserveCapacity(96)
        self.roleOctaveRatioHist.reserveCapacity(96)

        vDSP_hann_window(&hann, vDSP_Length(self.winSize), Int32(vDSP_HANN_DENORM))
        let binHz = Float(sampleRate) / Float(self.winSize)
        for i in 0...self.halfN {
            let f = Float(i) * binHz
            freqs[i] = f
            freqWeights[i] = min(2.5, max(0.25, f / 1500.0))
            if f >= 80.0 && f <= 1800.0 {
                let midi = Int(round(69.0 + 12.0 * log2(Double(f) / 440.0)))
                binPitchClass[i] = ((midi % 12) + 12) % 12
            }
        }
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
        vDSP_destroy_fftsetup(yinFFTSetup)
    }

    /// Process exactly `hopSize` mono samples causally.
    func processHop(_ hop: UnsafeBufferPointer<Float>, rawTimeSec: Double) -> (EarFrame, [BarSummary]) {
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

        ring.withUnsafeMutableBufferPointer { dst in
            memmove(dst.baseAddress!, dst.baseAddress! + h, (w - h) * MemoryLayout<Float>.size)
            memcpy(dst.baseAddress! + (w - h), &hpfBuf, h * MemoryLayout<Float>.size)
        }

        let t = max(0.0, rawTimeSec - latencyOffsetSec)
        let barIdx = Int(floor(t / barSec))
        let barPos = t - Double(barIdx) * barSec
        let beatInBar = barPos / beatSec
        // Style-aware groove grid quantization (fixes Blues shuffle offbeat bias!)
        let (slot16, slotOffsetMs) = grid.nearestSlot(barPosSec: barPos)

        var completedBars: [BarSummary] = []
        while currentBar < barIdx {
            completedBars.append(finalizeBar(currentBar))
            currentBar += 1
        }

        // 1) Hop RMS (post-HPF)
        var hopMeanSq: Float = 0
        vDSP_measqv(hpfBuf, 1, &hopMeanSq, vDSP_Length(h))
        let hopRMS = sqrt(Double(hopMeanSq) + 1e-12)
        let rmsDb = 20.0 * log10(hopRMS + 1e-9)

        fastEnergy = 0.30 * hopRMS + 0.70 * fastEnergy
        slowEnergy = 0.025 * hopRMS + 0.975 * slowEnergy

        // 2) Spectral Flux + HFC Onset Detection (zero heap allocations)
        vDSP_vmul(ring, 1, hann, 1, &windowed, 1, vDSP_Length(w))
        realp.withUnsafeMutableBufferPointer { rp in
            imagp.withUnsafeMutableBufferPointer { ip in
                var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                windowed.withUnsafeBytes { rawBuf in
                    let cPtr = rawBuf.bindMemory(to: DSPComplex.self)
                    vDSP_ctoz(cPtr.baseAddress!, 2, &split, 1, vDSP_Length(halfN))
                }
                vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                var scale: Float = 0.5
                vDSP_vsmul(rp.baseAddress!, 1, &scale, rp.baseAddress!, 1, vDSP_Length(halfN))
                vDSP_vsmul(ip.baseAddress!, 1, &scale, ip.baseAddress!, 1, vDSP_Length(halfN))

                let dcMag = abs(rp[0])
                let nyqMag = abs(ip[0])
                vDSP_zvabs(&split, 1, &mag, 1, vDSP_Length(halfN))
                mag[0] = dcMag
                mag[halfN] = nyqMag
            }
        }

        var flux = 0.0
        if hasPrevMag {
            var acc: Float = 0
            for i in 1...halfN {
                let d = mag[i] - prevMag[i]
                if d > 0 { acc += d * freqWeights[i] }
            }
            flux = Double(acc) / (Double(halfN + 1) * 0.5)
        }
        memcpy(&prevMag, &mag, (halfN + 1) * MemoryLayout<Float>.size)
        hasPrevMag = true

        // Circular flux buffer + in-place median (zero array allocations!)
        fluxRing[fluxWriteIdx] = flux
        fluxWriteIdx = (fluxWriteIdx + 1) % 45
        if fluxCount < 45 { fluxCount += 1 }
        for k in 0..<fluxCount { fluxSortScratch[k] = fluxRing[k] }
        // Fast insertion sort on <=45 elements (no heap alloc)
        if fluxCount > 1 {
            for i in 1..<fluxCount {
                let key = fluxSortScratch[i]
                var j = i - 1
                while j >= 0 && fluxSortScratch[j] > key {
                    fluxSortScratch[j + 1] = fluxSortScratch[j]
                    j -= 1
                }
                fluxSortScratch[j + 1] = key
            }
        }
        let baseline = fluxCount == 0 ? 0.0 : fluxSortScratch[fluxCount / 2]
        let floorBoost = max(0.0, (silenceThresh - 0.008) * 1.5)
        let adaptiveThresh = max(0.018 + floorBoost, baseline * 2.4 + 0.012 + floorBoost)

        let rawQuiet = fastEnergy < silenceThresh
        var isOnset = false
        var onsetStrength = 0.0
        if !rawQuiet && flux > adaptiveThresh && (t - lastOnsetTime) > 0.068 {
            isOnset = true
            lastOnsetTime = t
            onsetStrength = min(1.0, max(0.18, (flux - baseline) / 0.28))
        }

        // Step explicit PlayerActivityFSM (handles silence hysteresis, held-sustain, and stale role reset!)
        let actStep = activityFSM.step(timeSec: t, fastEnergy: fastEnergy, silenceThresh: silenceThresh, newOnset: isOnset)
        if actStep.shouldClearStaleRoleHistory {
            roleConfHist.removeAll(keepingCapacity: true)
            roleEntHist.removeAll(keepingCapacity: true)
            roleHiRatioHist.removeAll(keepingCapacity: true)
            roleCentHist.removeAll(keepingCapacity: true)
            roleOctaveRatioHist.removeAll(keepingCapacity: true)
        }
        let isSilent = actStep.state.isSilent

        // Brightness (centroid excluding DC bin 0)
        var specSum: Float = 0
        var weightedSum: Float = 0
        mag.withUnsafeBufferPointer { mp in
            freqs.withUnsafeBufferPointer { fp in
                vDSP_sve(mp.baseAddress! + 1, 1, &specSum, vDSP_Length(halfN))
                vDSP_dotpr(mp.baseAddress! + 1, 1, fp.baseAddress! + 1, 1, &weightedSum, vDSP_Length(halfN))
            }
        }
        let centroid = Double(weightedSum / (specSum + 1e-9))
        let brightness = min(1.0, max(0.0, (centroid - 350.0) / 3200.0))

        // 3) Causal YIN Pitch Tracker
        var f0Hz = 0.0
        var f0Conf = 0.0
        var f0Midi: Int? = nil
        if !isSilent && hopRMS > silenceThresh * 1.4 {
            let (hz, conf) = yinPitch()
            f0Hz = hz
            f0Conf = conf
            if conf >= 0.72 && hz >= 75.0 && hz <= 1100.0 {
                f0Midi = Int(round(69.0 + 12.0 * log2(hz / 440.0)))
            }
        }

        if let idx = pendingPitchOnsetIdx, idx < barOnsets.count {
            let dt = t - barOnsets[idx].timeSec
            if dt >= 0.020 && dt <= 0.075 {
                if let m = f0Midi, f0Conf > barOnsets[idx].pitchConf {
                    barOnsets[idx].midiPitch = m
                    barOnsets[idx].pitchConf = f0Conf
                    if !allOnsets.isEmpty {
                        allOnsets[allOnsets.count - 1].midiPitch = m
                        allOnsets[allOnsets.count - 1].pitchConf = f0Conf
                    }
                }
            } else if dt > 0.075 {
                pendingPitchOnsetIdx = nil
            }
        }

        if isOnset {
            let ev = OnsetEvent(
                timeSec: t,
                barIdx: barIdx,
                slot16: slot16,
                offsetMs: slotOffsetMs,
                strength: onsetStrength,
                brightness: brightness,
                midiPitch: f0Midi,
                pitchConf: f0Conf
            )
            barOnsets.append(ev)
            allOnsets.append(ev)
            pendingPitchOnsetIdx = barOnsets.count - 1
        }

        // 4) Acoustic-Ready Comping vs. Lead Role Classifier (zero heap alloc + octave/entropy guard!)
        for k in 0..<12 { chromaScratch[k] = 0.0; bassChromaScratch[k] = 0.0 }
        var loEnergy = 0.0
        var hiEnergy = 0.0
        for i in 1...halfN {
            let f = freqs[i]
            let p2 = Double(mag[i] * mag[i])
            let pc = binPitchClass[i]
            if pc >= 0 {
                chromaScratch[pc] += p2
                if f >= 75.0 && f <= 260.0 { bassChromaScratch[pc] += p2 }
            }
            if f >= 80.0 && f <= 2500.0 {
                loEnergy += p2
                if f >= 400.0 { hiEnergy += p2 }
            }
        }
        let cSum = chromaScratch.reduce(0.0, +) + 1e-12
        let bSum = bassChromaScratch.reduce(0.0, +) + 1e-12
        for k in 0..<12 {
            let nc = chromaScratch[k] / cSum
            let nb = bassChromaScratch[k] / bSum
            smoothedChroma[k] = isSilent ? smoothedChroma[k] * 0.72 : (0.38 * nc + 0.62 * smoothedChroma[k])
            smoothedBassChroma[k] = isSilent ? smoothedBassChroma[k] * 0.72 : (0.38 * nb + 0.62 * smoothedBassChroma[k])
        }
        var chromaEnt = 0.0
        for k in 0..<12 {
            let p = chromaScratch[k] / cSum
            if p > 1e-12 { chromaEnt -= p * log2(p) }
        }
        chromaEnt /= log2(12.0)
        let hiRatio = hiEnergy / (loEnergy + 1e-12)

        // Octave-dyad guard: if f0 is low (<220 Hz) and its 2nd harmonic (2*f0) is stronger than f0
        // while 3rd harmonic (3*f0) is tiny, it's likely a two-string octave dyad rather than a lead melody!
        var octaveDyadScore = 0.0
        if f0Hz >= 75.0 && f0Hz <= 220.0 {
            let binHz = sampleRate / Double(winSize)
            let b1 = min(halfN, max(1, Int(round(f0Hz / binHz))))
            let b2 = min(halfN, max(1, Int(round(2.0 * f0Hz / binHz))))
            let b3 = min(halfN, max(1, Int(round(3.0 * f0Hz / binHz))))
            let e1 = Double(mag[b1])
            let e2 = Double(mag[b2])
            let e3 = Double(mag[b3])
            if e1 > 0 && e2 > e1 * 0.75 && e3 < min(e1, e2) * 0.15 {
                octaveDyadScore = 1.0
            }
        }

        if !isSilent {
            roleConfHist.append(f0Conf)
            roleEntHist.append(chromaEnt)
            roleHiRatioHist.append(hiRatio)
            roleCentHist.append(centroid)
            roleOctaveRatioHist.append(octaveDyadScore)
            if roleConfHist.count > 90 {
                roleConfHist.removeFirst()
                roleEntHist.removeFirst()
                roleHiRatioHist.removeFirst()
                roleCentHist.removeFirst()
                roleOctaveRatioHist.removeFirst()
            }
        }

        let role: String
        if isSilent {
            role = "silent"
        } else {
            let nTail = min(45, roleConfHist.count)
            let meanConf = nTail == 0 ? 0.0 : roleConfHist.suffix(nTail).reduce(0, +) / Double(nTail)
            let meanEnt = nTail == 0 ? 0.75 : roleEntHist.suffix(nTail).reduce(0, +) / Double(nTail)
            let meanHi = nTail == 0 ? 0.30 : roleHiRatioHist.suffix(nTail).reduce(0, +) / Double(nTail)
            let meanCent = nTail == 0 ? 1000.0 : roleCentHist.suffix(nTail).reduce(0, +) / Double(nTail)
            let meanOctDyad = nTail == 0 ? 0.0 : roleOctaveRatioHist.suffix(nTail).reduce(0, +) / Double(nTail)

            let isCleanMonoLead = (meanConf >= 0.48 && meanEnt <= 0.60 && meanOctDyad < 0.55)
            let isHighRegisterSolo = (meanHi >= 0.65 && meanCent >= 1380.0 && meanConf >= 0.42 && meanEnt <= 0.86)
            role = (isCleanMonoLead || isHighRegisterSolo) ? "lead" : "comping"
        }

        let ef = EarFrame(
            timeSec: t,
            barIdx: barIdx,
            beatInBar: beatInBar,
            slot16: slot16,
            rmsDb: rmsDb,
            fastEnergy: fastEnergy,
            slowEnergy: slowEnergy,
            activityState: actStep.state,
            onset: isOnset,
            onsetStrength: onsetStrength,
            brightness: brightness,
            f0Hz: f0Hz,
            f0Midi: f0Midi,
            f0Conf: f0Conf,
            role: role
        )
        barFrames.append(ef)
        return (ef, completedBars)
    }

    func finalizeRemaining() -> BarSummary? {
        guard !barFrames.isEmpty else { return nil }
        return finalizeBar(currentBar)
    }

    private func finalizeBar(_ barIdx: Int) -> BarSummary {
        let n = max(1, barFrames.count)
        var activeCount = 0
        var heldCount = 0
        var leadCnt = 0
        var compCnt = 0
        var energySum = 0.0
        for f in barFrames {
            if !f.isSilent { activeCount += 1 }
            if f.isHeldSustain { heldCount += 1 }
            if f.role == "lead" { leadCnt += 1 } else if f.role == "comping" { compCnt += 1 }
            energySum += f.fastEnergy
        }
        let activeRatio = Double(activeCount) / Double(n)
        let heldRatio = Double(heldCount) / Double(n)
        let meanEnergy = barFrames.isEmpty ? 0.0 : energySum / Double(n)
        let domRole = (activeRatio < 0.18 || barFrames.isEmpty) ? "silent" : (leadCnt > compCnt ? "lead" : "comping")

        var accents = [Double](repeating: 0.0, count: 16)
        var lickNotes: [LickNote] = []
        var offsets: [Double] = []
        offsets.reserveCapacity(barOnsets.count)
        for ev in barOnsets {
            accents[ev.slot16] = max(accents[ev.slot16], ev.strength)
            offsets.append(ev.offsetMs)
            if let m = ev.midiPitch, ev.pitchConf >= 0.72 {
                lickNotes.append(LickNote(slot16: ev.slot16, midi: m, strength: ev.strength))
            }
        }
        offsets.sort()
        let medianOffset = offsets.isEmpty ? 0.0 : offsets[offsets.count / 2]
        let simPrev = barSummaries.last.map { rhythmSimilarity($0.accents, accents) } ?? 0.0

        let summary = BarSummary(
            barIdx: barIdx,
            onsetCount: barOnsets.count,
            activeRatio: activeRatio,
            heldRatio: heldRatio,
            meanEnergy: meanEnergy,
            dominantRole: domRole,
            accents: accents,
            meanOffsetMs: medianOffset,
            lickNotes: lickNotes,
            riffSimilarityPrev: simPrev
        )
        barSummaries.append(summary)
        barFrames.removeAll(keepingCapacity: true)
        barOnsets.removeAll(keepingCapacity: true)
        pendingPitchOnsetIdx = nil
        return summary
    }

    private func yinPitch() -> (Double, Double) {
        let n = winSize
        let w = halfN
        let maxLag = min(w, Int(sampleRate / 75.0))
        let minLag = max(2, Int(sampleRate / 1100.0))
        if maxLag <= minLag { return (0, 0) }

        var mean: Float = 0
        vDSP_meanv(ring, 1, &mean, vDSP_Length(n))
        var negMean = -mean
        vDSP_vsadd(ring, 1, &negMean, &yinX, 1, vDSP_Length(n))

        var energy: Float = 0
        vDSP_dotpr(yinX, 1, yinX, 1, &energy, vDSP_Length(n))
        if energy < 1e-6 { return (0, 0) }

        let fftN = yinFFTSize
        let half = yinHalf
        vDSP_vclr(&yinPadX, 1, vDSP_Length(fftN))
        vDSP_vclr(&yinPadX0, 1, vDSP_Length(fftN))
        memcpy(&yinPadX, &yinX, n * MemoryLayout<Float>.size)
        memcpy(&yinPadX0, &yinX, w * MemoryLayout<Float>.size)

        yinXR.withUnsafeMutableBufferPointer { xrp in
            yinXI.withUnsafeMutableBufferPointer { xip in
                yinYR.withUnsafeMutableBufferPointer { yrp in
                    yinYI.withUnsafeMutableBufferPointer { yip in
                        yinZR.withUnsafeMutableBufferPointer { zrp in
                            yinZI.withUnsafeMutableBufferPointer { zip in
                                var sx = DSPSplitComplex(realp: xrp.baseAddress!, imagp: xip.baseAddress!)
                                var sy = DSPSplitComplex(realp: yrp.baseAddress!, imagp: yip.baseAddress!)
                                var sz = DSPSplitComplex(realp: zrp.baseAddress!, imagp: zip.baseAddress!)

                                yinPadX.withUnsafeBytes { b in
                                    vDSP_ctoz(b.bindMemory(to: DSPComplex.self).baseAddress!, 2, &sx, 1, vDSP_Length(half))
                                }
                                yinPadX0.withUnsafeBytes { b in
                                    vDSP_ctoz(b.bindMemory(to: DSPComplex.self).baseAddress!, 2, &sy, 1, vDSP_Length(half))
                                }
                                vDSP_fft_zrip(yinFFTSetup, &sx, 1, yinLog2n, FFTDirection(FFT_FORWARD))
                                vDSP_fft_zrip(yinFFTSetup, &sy, 1, yinLog2n, FFTDirection(FFT_FORWARD))

                                let dc = xrp[0] * yrp[0]
                                let nyq = xip[0] * yip[0]
                                vDSP_zvcmul(&sy, 1, &sx, 1, &sz, 1, vDSP_Length(half))
                                zrp[0] = dc
                                zip[0] = nyq

                                vDSP_fft_zrip(yinFFTSetup, &sz, 1, yinLog2n, FFTDirection(FFT_INVERSE))
                                yinCorr.withUnsafeMutableBytes { b in
                                    vDSP_ztoc(&sz, 1, b.bindMemory(to: DSPComplex.self).baseAddress!, 2, vDSP_Length(half))
                                }
                                var invScale = 1.0 / Float(4 * fftN)
                                vDSP_vsmul(yinCorr, 1, &invScale, &yinCorr, 1, vDSP_Length(maxLag))
                            }
                        }
                    }
                }
            }
        }

        yinCsum[0] = 0.0
        for i in 0..<n { yinCsum[i + 1] = yinCsum[i] + Double(yinX[i] * yinX[i]) }
        let e0 = yinCsum[w]

        for tau in 0..<maxLag {
            let etau = yinCsum[w + tau] - yinCsum[tau]
            yinD[tau] = max(0.0, e0 + etau - 2.0 * Double(yinCorr[tau]))
        }

        yinCMNDF[0] = 1.0
        var runningSum = 0.0
        for tau in 1..<maxLag {
            runningSum += yinD[tau]
            yinCMNDF[tau] = yinD[tau] * Double(tau) / max(runningSum, 1e-12)
        }

        var bestTau = minLag
        var foundDip = false
        for tau in minLag..<maxLag {
            if yinCMNDF[tau] < 0.22 {
                bestTau = tau
                while bestTau + 1 < maxLag && yinCMNDF[bestTau + 1] < yinCMNDF[bestTau] {
                    bestTau += 1
                }
                foundDip = true
                break
            }
        }
        if !foundDip {
            var minVal = Double.infinity
            for tau in minLag..<maxLag {
                if yinCMNDF[tau] < minVal {
                    minVal = yinCMNDF[tau]
                    bestTau = tau
                }
            }
        }

        let val = yinCMNDF[bestTau]
        var tauF = Double(bestTau)
        if bestTau >= 1 && bestTau < maxLag - 1 {
            let y0 = yinCMNDF[bestTau - 1]
            let y1 = yinCMNDF[bestTau]
            let y2 = yinCMNDF[bestTau + 1]
            let denom = y0 - 2.0 * y1 + y2
            if abs(denom) > 1e-12 {
                tauF += 0.5 * (y0 - y2) / denom
            }
        }
        let hz = sampleRate / max(tauF, 1.0)
        let conf = min(1.0, max(0.0, 1.0 - val))
        return (hz, conf)
    }

    /// Fast real-time chord estimator from smoothed 12-tone harmonic + bass chroma (used by Rousseau visualizer!).
    func currentLiveChord() -> (name: String, midiNotes: [Int])? {
        let total = smoothedChroma.reduce(0.0, +)
        guard total > 0.15 else { return nil }
        let names = ["C", "C#", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B"]
        var bestScore = -1e9
        var bestRoot = 0
        var bestIsMinor = false
        for r in 0..<12 {
            let sMaj = 1.15 * smoothedChroma[r] + 0.95 * smoothedChroma[(r + 4) % 12] + 0.85 * smoothedChroma[(r + 7) % 12]
                - 0.25 * smoothedChroma[(r + 3) % 12] - 0.20 * smoothedChroma[(r + 1) % 12]
                + 0.45 * smoothedBassChroma[r]
            if sMaj > bestScore { bestScore = sMaj; bestRoot = r; bestIsMinor = false }
            let sMin = 1.15 * smoothedChroma[r] + 0.95 * smoothedChroma[(r + 3) % 12] + 0.85 * smoothedChroma[(r + 7) % 12]
                - 0.25 * smoothedChroma[(r + 4) % 12] - 0.20 * smoothedChroma[(r + 1) % 12]
                + 0.45 * smoothedBassChroma[r]
            if sMin > bestScore { bestScore = sMin; bestRoot = r; bestIsMinor = true }
        }
        guard bestScore > 0.36 else { return nil }
        let base = 48 + bestRoot // C3..B3 root
        let third = bestIsMinor ? 3 : 4
        let notes = [base, base + third, base + 7, base + 12]
        return (names[bestRoot] + (bestIsMinor ? "m" : ""), notes)
    }
}
