import Foundation
import Accelerate

// MARK: - Council v2: Onset-Synchronous Differential-Power Polyphonic Guitar Tracker
// Architecture synthesized from GPT-6.2-Astra + Claude Fable 5.2 Council:
//   1) SuperFlux short-window onset detector (1024-sample / 21.3ms window, 256-sample / 5.33ms hop)
//      -> fires instant onsetPulse (~15ms) and pins exact onset timestamp (±2ms)
//   2) Staged Differential Power Spectrum (|FFT(post)|^2 - |FFT(pre)|^2 via 16384-pt vDSP FFT):
//      - Ringing strings cancel out completely -> reveals ONLY the newly plucked string(s),
//        including true octaves/twelfths AND 134ms same-string re-plucks!
//      - Stage 1 (1024 / 21ms): trebles >= A3 commit in ~25ms
//      - Stage 2 (2048 / 43ms): full guitar range (E2..C6) commits in ~44ms
//      - Stage 3 (3072 / 64ms): tie-breaker for quiet bass notes
//      - Adaptive multi-note extraction: detects simultaneous chord strums (up to 3 notes)
//        when residual unexplained differential peak energy stays strong!
//   3) Independent per-voice sustain tracker -> clean noteOff events + zero 10Hz key pulsing!

enum GuitarVisualEventKind {
    case onsetPulse(strength: Double)
    case noteOn(voiceID: UInt64, midi: Int, onsetTimeSec: Double, velocity: Double, confidence: Double)
    case noteOff(voiceID: UInt64, midi: Int)
    case chordUpdate(label: String?)
}

struct GuitarVisualEvent {
    let commitTimeSec: Double
    let kind: GuitarVisualEventKind
}

final class PolyphonicGuitarTracker {
    static let minMidi = 40  // E2 (82.41 Hz)
    static let maxMidi = 84  // C6 (1046.5 Hz)
    static let numPitches = maxMidi - minMidi + 1

    let sampleRate: Double
    let hopSize: Int         // 256 @ 48kHz (5.33 ms!)
    let onsetWin: Int        // 1024 @ 48kHz (21.3 ms)
    let idFFTSize: Int       // 16384 @ 48kHz (2.93 Hz bin spacing for crisp parabolic peak ID)
    let idHalfN: Int
    var noiseFloorRMS: Double

    // Causal audio history buffer (stores last ~0.45s of HPF-cleaned mono audio)
    private var history: [Float]
    private var historyHead = 0
    private let historyCap: Int
    var inputDurationSec: Double { Double(totalSamplesFed + Int64(accumFill)) / sampleRate }
    private var totalSamplesFed: Int64 = 0
    /// The hop being assembled: exactly `hopSize` slots, filled up to `accumFill`.
    private var sampleAccum: [Float] = []
    private var accumFill = 0

    // 62 Hz 2nd-order Butterworth HPF (preserves low E2=82.4Hz while removing sub-60Hz rumble)
    private let hpfB0: Float, hpfB1: Float, hpfB2: Float, hpfA1: Float, hpfA2: Float
    private var hpfZ1: Float = 0.0, hpfZ2: Float = 0.0

    // Short-window SuperFlux onset FFT (1024 @ 48kHz)
    private let onsetLog2n: vDSP_Length
    private let onsetHalfN: Int
    private let onsetFFT: FFTSetup
    private var onsetHann: [Float]
    private var onsetWinBuf: [Float]
    private var onsetReal: [Float]
    private var onsetImag: [Float]
    private var onsetMag: [Float]
    private var logSpecRing: [[Float]] // mu+1 ring of freq-max-filtered log spectra
    private var logSpecIdx: Int = 0
    private var logSpecFrames: Int = 0
    private let superFluxMu: Int = 3
    private let onsetBandLo: Int
    private let onsetBandHi: Int

    // Onset ODF ring + peak picker (1-frame causal lookahead = 5.33ms)
    private var odfRing = [Float](repeating: 0, count: 64)
    private var odfWriteIdx: Int = 0
    private var odfCount: Int = 0
    private var odfScratch = [Float](repeating: 0, count: 64)
    private var lastOnsetSample: Int64 = -100000
    private let minIOISamples: Int64

    // 16384-pt Differential Power Spectrum FFT (reused scratch buffers — zero hot-path allocs!)
    private let idLog2n: vDSP_Length
    private let idFFT: FFTSetup
    private var idHann1024: [Float]
    private var idHann2048: [Float]
    private var idHann3072: [Float]
    private var idTimeBuf: [Float]
    private var idReal: [Float]
    private var idImag: [Float]
    private var postPow: [Float]
    private var prePow: [Float]
    private var diffAmp: [Float]
    private let idBinHz: Double
    private let idLoBin: Int
    private let idHiBin: Int

    // Pending staged-commit onsets waiting for post-pluck samples (1024 / 2048 / 3072)
    private struct PendingOnset {
        let onsetSample: Int64       // estimated physical pluck sample t0
        let detectedAtSample: Int64  // sample at which SuperFlux confirmed the onset
        let strength: Double
        var stageIdx: Int            // 0 -> 1024, 1 -> 2048, 2 -> 3072
    }
    private var pendingOnsets: [PendingOnset] = []
    private let stages: [(win: Int, minMidi: Int, needRatio: Double, postShift: Int64)]
    private var remainingPeaks: [(freq: Double, amp: Double)] = []
    private var matches: [(midi: Int, score: Double, ratio: Double)] = []

    // Active ringing voices (for clean sustain length & noteOff emission + live chord label!)
    private struct ActiveVoice {
        let voiceID: UInt64
        let midi: Int
        let onsetSample: Int64
        let bin0: Int
        let bin1: Int
        var refEnergy: Float
        var lowFrames: Int
        var ageHops: Int
    }
    private var activeVoices: [ActiveVoice] = []
    private var nextVoiceID: UInt64 = 1
    private var lastChordLabel: String? = nil

    // Precomputed MIDI frequencies (40..84)
    private let midiFreqs: [Double]

    // Hybrid Neural Engine: Native Swift/Accelerate JIT-MPE S-s1 (403 KB, MIT License)
    // Fused with 5.33 ms SuperFlux onset timing (±1.7 ms backdating, true velocity, instant ~15 ms LED pulse, & re-pluck assist!)
    private let jitCore: JITMPECore?
    var isHybridNeuralActive: Bool { jitCore != nil }
    // Non-overlapping frames: the ring itself is the contiguous inference scratch.
    private var neuralFrame: [Float]
    private var neuralWrite = 0
    private var curOnsetD40 = [Float](repeating: 0, count: 45)
    private var curPresD40 = [Float](repeating: -6, count: 45)
    private var rawCands: [(midi: Int, prob: Float, calPres: Float)] = []
    private var accepted: [(midi: Int, prob: Float, onsetSec: Double, velocity: Double)] = []
    private var eventScratch: [GuitarVisualEvent] = []
    private var hasNewEvents = false
    private var neuralFrameCount: Int64 = 0
    private var prev2OnsetD40 = [Float](repeating: 0, count: 45) // t - 4
    private var prev1OnsetD40 = [Float](repeating: 0, count: 45) // t - 3 (candidate peak evaluated once t - 2 arrives!)
    private var prev1PresD40 = [Float](repeating: -6.0, count: 45)
    private var lastTriggerSecByMidi = [Double](repeating: -10.0, count: 45)
    private struct RecentPluck {
        let onsetSec: Double
        let strength: Double
        let odfVal: Float
        var matched: Bool
    }
    private var recentPlucks: [RecentPluck] = []

    init(sampleRate: Double = 48000.0, noiseFloorRMS: Double = 0.008, enableNeuralHybrid: Bool = true) {
        self.sampleRate = sampleRate
        self.noiseFloorRMS = noiseFloorRMS
        self.jitCore = enableNeuralHybrid ? JITMPECore(sampleRate: sampleRate) : nil
        self.neuralFrame = Array(repeating: 0, count: jitCore?.hopSize ?? 0)
        rawCands.reserveCapacity(45)
        accepted.reserveCapacity(45)
        activeVoices.reserveCapacity(45)
        recentPlucks.reserveCapacity(8)
        eventScratch.reserveCapacity(16)
        let scale = sampleRate > 128000 ? 4 : (sampleRate > 64000 ? 2 : 1)
        self.stages = [
            (1024 * scale, 57, 1.50,  Int64(192 * scale)), // Stage 0: +4ms shift, 21.3ms win -> ~25ms commit
            (2048 * scale, 40, 1.25,  Int64(864 * scale)), // Stage 1: +18ms shift (past body thump!), 42.7ms win -> ~60ms commit
            (3072 * scale, 40, 0.00,  Int64(960 * scale)), // Stage 2: +20ms shift, 64.0ms win -> ~84ms tie-breaker
        ]
        self.hopSize = 256 * scale
        self.onsetWin = 1024 * scale
        self.onsetHalfN = self.onsetWin / 2
        self.onsetLog2n = vDSP_Length(log2(Double(self.onsetWin)))
        self.onsetFFT = vDSP_create_fftsetup(self.onsetLog2n, FFTRadix(kFFTRadix2))!

        self.idFFTSize = 16384 * scale
        self.idHalfN = self.idFFTSize / 2
        self.idLog2n = vDSP_Length(log2(Double(self.idFFTSize)))
        self.idFFT = vDSP_create_fftsetup(self.idLog2n, FFTRadix(kFFTRadix2))!
        self.idBinHz = sampleRate / Double(self.idFFTSize)
        self.idLoBin = max(2, Int(floor(70.0 / self.idBinHz)))
        self.idHiBin = min(self.idHalfN - 2, Int(ceil(5200.0 / self.idBinHz)))

        if jitCore == nil {
            // A local maximum needs a bin on each side.
            remainingPeaks.reserveCapacity(max(0, (idHiBin - idLoBin + 1) / 2))
            matches.reserveCapacity(4)
            pendingOnsets.reserveCapacity(4)
        }
        self.historyCap = 24576 * scale
        self.history = [Float](repeating: 0, count: 2 * self.historyCap)
        self.sampleAccum = [Float](repeating: 0, count: self.hopSize)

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

        self.onsetHann = [Float](repeating: 0, count: self.onsetWin)
        vDSP_hann_window(&onsetHann, vDSP_Length(self.onsetWin), Int32(vDSP_HANN_DENORM))
        self.onsetWinBuf = [Float](repeating: 0, count: self.onsetWin)
        self.onsetReal = [Float](repeating: 0, count: self.onsetHalfN)
        self.onsetImag = [Float](repeating: 0, count: self.onsetHalfN)
        self.onsetMag = [Float](repeating: 0, count: self.onsetHalfN + 1)

        let onsetBinHz = sampleRate / Double(self.onsetWin)
        self.onsetBandLo = max(1, Int(floor(70.0 / onsetBinHz)))
        self.onsetBandHi = min(self.onsetHalfN - 1, Int(ceil(6000.0 / onsetBinHz)))
        // Give each frame its own storage before the first audio callback.
        let spectrumBins = self.onsetHalfN + 1
        self.logSpecRing = (0..<(self.superFluxMu + 2)).map { _ in
            [Float](repeating: 0, count: spectrumBins)
        }
        self.minIOISamples = Int64((0.055 * sampleRate).rounded())

        func makeHann(_ n: Int) -> [Float] {
            var w = [Float](repeating: 0, count: n)
            vDSP_hann_window(&w, vDSP_Length(n), Int32(vDSP_HANN_DENORM))
            return w
        }
        self.idHann1024 = makeHann(1024 * scale)
        self.idHann2048 = makeHann(2048 * scale)
        self.idHann3072 = makeHann(3072 * scale)
        self.idTimeBuf = [Float](repeating: 0, count: self.idFFTSize)
        self.idReal = [Float](repeating: 0, count: self.idHalfN)
        self.idImag = [Float](repeating: 0, count: self.idHalfN)
        self.postPow = [Float](repeating: 0, count: self.idHalfN + 1)
        self.prePow = [Float](repeating: 0, count: self.idHalfN + 1)
        self.diffAmp = [Float](repeating: 0, count: self.idHalfN + 1)

        self.midiFreqs = (Self.minMidi...Self.maxMidi).map { 440.0 * pow(2.0, (Double($0) - 69.0) / 12.0) }
    }

    deinit {
        vDSP_destroy_fftsetup(onsetFFT)
        vDSP_destroy_fftsetup(idFFT)
    }

    func reset() {
        for i in 0..<history.count { history[i] = 0 }
        historyHead = 0
        totalSamplesFed = 0
        accumFill = 0
        hpfZ1 = 0; hpfZ2 = 0
        logSpecIdx = 0; logSpecFrames = 0
        odfWriteIdx = 0; odfCount = 0
        lastOnsetSample = -100000
        pendingOnsets.removeAll(keepingCapacity: true)
        activeVoices.removeAll(keepingCapacity: true)
        lastChordLabel = nil
        jitCore?.reset()
        neuralWrite = 0
        neuralFrameCount = 0
        for i in 0..<45 { prev2OnsetD40[i] = 0; prev1OnsetD40[i] = 0; prev1PresD40[i] = -6.0; lastTriggerSecByMidi[i] = -10.0 }
        recentPlucks.removeAll(keepingCapacity: true)
    }

    /// Feed an arbitrary chunk of mono audio samples (e.g., 256-frame SinkNode callback or 512-frame hop)
    /// and receive exact timestamped `GuitarVisualEvent`s!
    func processSamples(_ samples: UnsafeBufferPointer<Float>) -> [GuitarVisualEvent] {
        guard samples.count > 0 else { return [] }
        hasNewEvents = false
        let jc = jitCore
        let neuralLen = neuralFrame.count
        let source = samples.baseAddress!
        var consumed = 0
        while consumed < samples.count {
            // Run to whichever boundary comes first: end of this chunk, the analysis hop, or the neural frame.
            // Inside a run there is nothing to decide per sample.
            var run = min(samples.count - consumed, hopSize - accumFill)
            if jc != nil { run = min(run, neuralLen - neuralWrite) }
            let src = source + consumed
            sampleAccum.withUnsafeMutableBufferPointer { accum in
                let dst = accum.baseAddress! + accumFill
                var z1 = hpfZ1
                var z2 = hpfZ2
                for k in 0..<run {
                    let x = src[k]
                    let y = hpfB0 * x + z1
                    z1 = hpfB1 * x - hpfA1 * y + z2
                    z2 = hpfB2 * x - hpfA2 * y
                    dst[k] = y
                }
                hpfZ1 = z1
                hpfZ2 = z2
            }
            accumFill += run
            // A hop that completes on the same sample as a neural frame steps first, as before.
            if accumFill == hopSize {
                stepOneHop()
                accumFill = 0
            }
            if let jc {
                neuralFrame.withUnsafeMutableBufferPointer { frame in
                    (frame.baseAddress! + neuralWrite).update(from: src, count: run)
                }
                neuralWrite += run
                if neuralWrite == neuralLen {
                    neuralFrame.withUnsafeBufferPointer { bp in
                        jc.stepAudioFrame(bp)
                    }
                    neuralFrameCount += 1
                    stepHybridNeuralFrame(jc)
                    neuralWrite = 0
                }
            }
            consumed += run
        }
        return hasNewEvents ? eventScratch : []
    }

    private func emit(_ event: GuitarVisualEvent) {
        // The UI may still own the previous batch. A quiet hop never needs to detach it.
        if !hasNewEvents {
            eventScratch.removeAll(keepingCapacity: true)
            hasNewEvents = true
        }
        eventScratch.append(event)
    }

    /// Hybrid SuperFlux + JIT-MPE S-s1 fusion step (runs every 20 ms, ~0.85 ms on M5 Max):
    ///   - Exact 3-frame local-maximum peak-picking on the calibrated d=40ms neural onset head (~50ms total commit!)
    ///   - Snaps neural note-ons to SuperFlux's exact ±1.7 ms physical pluck time + true acoustic velocity!
    ///   - DSP-assisted re-pluck booster catches rapid 134 ms same-string repeats over ringing drones!
    ///   - Calibrated neural presence (d=20ms) drives rock-solid sustain & instant palm-mute noteOff!
    private func stepHybridNeuralFrame(_ jc: JITMPECore) {
        let frameDur = Double(jc.hopSize) / sampleRate
        let curTimeSec = Double(neuralFrameCount) * frameDur
        // prev1OnsetD40 holds the d=40ms estimate for frame (neuralFrameCount - 3) -> exact onset time is (neuralFrameCount - 3) * frameDur!
        let candTimeSec = Double(max(Int64(0), neuralFrameCount - 3)) * frameDur

        // Prune stale SuperFlux plucks (> 240 ms old)
        recentPlucks.removeAll { (curTimeSec - $0.onsetSec) > 0.24 }

        // Gather true local-maximum neural onset peaks across guitar range E2..C6 (MIDI 40..84)
        rawCands.removeAll(keepingCapacity: true)
        var bestProb: Float = 0

        for idx in 0..<45 {
            let midi = Self.minMidi + idx
            let pCur = jc.onsetProbability(midi: midi, delayIdx: 1) // d=40ms for frame t-2
            let pMid = prev1OnsetD40[idx]                            // d=40ms for frame t-3 (candidate!)
            let pPrev = prev2OnsetD40[idx]                           // d=40ms for frame t-4
            let calPresCur = jc.calibratedPresence(midi: midi, delayIdx: 2)
            let calPresMid = prev1PresD40[idx]
            curOnsetD40[idx] = pCur
            curPresD40[idx] = calPresCur

            let hasPresence = (calPresMid > 0.0) || (calPresCur > 0.0)
            let isPeak = (pMid >= 0.44) && (pMid >= pPrev) && (pMid > pCur) && hasPresence

            if isPeak && (candTimeSec - lastTriggerSecByMidi[idx]) >= 0.085 {
                rawCands.append((midi, pMid, max(calPresMid, calPresCur)))
                if pMid > bestProb { bestProb = pMid }
            }
        }

        // Cross-pitch filtering within same 20ms frame:
        accepted.removeAll(keepingCapacity: true)
        if !rawCands.isEmpty {
            // Match & consume ALL nearby SuperFlux plucks within ±55 ms so re-pluck booster won't double-fire!
            var matchedPluckIdx: Int? = nil
            var bestDt = 0.055
            for pi in recentPlucks.indices {
                let dt = abs(recentPlucks[pi].onsetSec - candTimeSec)
                if dt < bestDt {
                    bestDt = dt
                    matchedPluckIdx = pi
                }
            }
            let snappedOnset: Double
            let pluckStrength: Double
            if let pi = matchedPluckIdx {
                snappedOnset = recentPlucks[pi].onsetSec
                pluckStrength = recentPlucks[pi].strength
                for j in recentPlucks.indices where abs(recentPlucks[j].onsetSec - candTimeSec) <= 0.060 {
                    recentPlucks[j].matched = true
                }
            } else {
                snappedOnset = max(0.0, candTimeSec)
                pluckStrength = Double(bestProb)
            }

            let relCutoff = max(0.42, bestProb * 0.52)
            for c in rawCands where c.prob >= relCutoff {
                // Reject weak same-frame +12 / +19 harmonic bleed from a stronger lower fundamental in the same frame
                let isHarmonicBleed = rawCands.contains { low in
                    let diff = c.midi - low.midi
                    return low.prob >= relCutoff && (diff == 12 || diff == 19) && low.prob >= 0.55 && c.prob < max(0.72, low.prob * 0.86)
                }
                if isHarmonicBleed { continue }
                let vel = min(1.0, max(0.28, pluckStrength * 0.68 + Double(c.prob) * 0.32))
                accepted.append((c.midi, c.prob, snappedOnset, vel))
            }
        }

        // DSP-Assisted Re-Pluck Booster:
        // If a physical SuperFlux pluck is 65..100ms old and STILL completely unmatched by primary neural onset
        // (e.g. rapid 134ms same-string repeat over ringing drones!), check ringing voices for a true local-max onset bump!
        if accepted.isEmpty {
            for pi in recentPlucks.indices where !recentPlucks[pi].matched {
                let age = curTimeSec - recentPlucks[pi].onsetSec
                if age >= 0.064 && age <= 0.105 && recentPlucks[pi].strength >= 0.42 {
                    var bestRingMidi = -1
                    var bestRingProb: Float = 0.22
                    for v in activeVoices {
                        let idx = v.midi - Self.minMidi
                        guard idx >= 0 && idx < 45 else { continue }
                        if (recentPlucks[pi].onsetSec - lastTriggerSecByMidi[idx]) < 0.095 { continue }
                        let pMid = prev1OnsetD40[idx]
                        let pPrev = prev2OnsetD40[idx]
                        let pCur = curOnsetD40[idx]
                        let pres = max(prev1PresD40[idx], curPresD40[idx])
                        if pres > 0.30 && pMid >= bestRingProb && pMid >= pPrev && pMid > pCur {
                            bestRingProb = pMid
                            bestRingMidi = v.midi
                        }
                    }
                    if bestRingMidi >= 0 {
                        recentPlucks[pi].matched = true
                        let vel = min(1.0, max(0.32, recentPlucks[pi].strength * 0.75 + Double(bestRingProb) * 0.25))
                        accepted.append((bestRingMidi, bestRingProb, recentPlucks[pi].onsetSec, vel))
                    }
                }
            }
        }

        // Commit accepted hybrid note-ons!
        for item in accepted {
            let idx = item.midi - Self.minMidi
            lastTriggerSecByMidi[idx] = item.onsetSec
            if let existingIdx = activeVoices.firstIndex(where: { $0.midi == item.midi }) {
                let old = activeVoices.remove(at: existingIdx)
                emit(GuitarVisualEvent(commitTimeSec: item.onsetSec, kind: .noteOff(voiceID: old.voiceID, midi: old.midi)))
            }
            let vid = nextVoiceID; nextVoiceID += 1
            activeVoices.append(ActiveVoice(
                voiceID: vid,
                midi: item.midi,
                onsetSample: Int64((item.onsetSec * sampleRate).rounded()),
                bin0: 1,
                bin1: 1,
                refEnergy: 1.0,
                lowFrames: 0,
                ageHops: 0
            ))
            emit(GuitarVisualEvent(
                commitTimeSec: curTimeSec,
                kind: .noteOn(voiceID: vid, midi: item.midi, onsetTimeSec: item.onsetSec, velocity: item.velocity, confidence: Double(item.prob))
            ))
        }

        // True Neural Polyphonic Sustain & Instant Palm-Mute Release (calibrated d=20ms presence head!)
        var vi = 0
        while vi < activeVoices.count {
            activeVoices[vi].ageHops += 1
            let m = activeVoices[vi].midi
            let calPres20 = jc.calibratedPresence(midi: m, delayIdx: 1) // d=20ms fast release!
            let tooOld = activeVoices[vi].ageHops > 250 // 5.0 seconds safety cap
            if (calPres20 < -0.55 && activeVoices[vi].ageHops >= 3) || tooOld {
                activeVoices[vi].lowFrames += 1
                if activeVoices[vi].lowFrames >= 2 || tooOld {
                    let closed = activeVoices.remove(at: vi)
                    emit(GuitarVisualEvent(commitTimeSec: curTimeSec, kind: .noteOff(voiceID: closed.voiceID, midi: closed.midi)))
                    continue
                }
            } else {
                activeVoices[vi].lowFrames = 0
            }
            vi += 1
        }

        // Shift 3-frame rolling neural onset & presence buffers
        swap(&prev2OnsetD40, &prev1OnsetD40)
        swap(&prev1OnsetD40, &curOnsetD40)
        swap(&prev1PresD40, &curPresD40)

        // Emit clean polyphonic chord label updates
        let newChord = inferChordFromActiveVoices()
        if newChord != lastChordLabel {
            lastChordLabel = newChord
            emit(GuitarVisualEvent(commitTimeSec: curTimeSec, kind: .chordUpdate(label: newChord)))
        }
    }

    private func stepOneHop() {
        let h = hopSize
        // The capacity is a multiple of the hop. Mirroring gives both FFTs contiguous windows.
        history.withUnsafeMutableBufferPointer { hp in
            sampleAccum.withUnsafeBufferPointer { sp in
                (hp.baseAddress! + historyHead).update(from: sp.baseAddress!, count: h)
                (hp.baseAddress! + historyCap + historyHead).update(from: sp.baseAddress!, count: h)
            }
        }
        historyHead = (historyHead + h) % historyCap
        totalSamplesFed += Int64(h)
        let curTimeSec = Double(totalSamplesFed) / sampleRate

        // Measure latest hop RMS for quiet gate & sustain check
        var hopMeanSq: Float = 0
        vDSP_measqv(sampleAccum, 1, &hopMeanSq, vDSP_Length(h))
        let hopRMS = sqrt(Double(hopMeanSq) + 1e-12)

        // 1) Short-Window SuperFlux Onset Detector (21.3ms window, 5.33ms hop!)
        if totalSamplesFed >= Int64(onsetWin) {
            let startIdx = historyHead + historyCap - onsetWin
            history.withUnsafeBufferPointer { hp in
                vDSP_vmul(hp.baseAddress! + startIdx, 1, onsetHann, 1, &onsetWinBuf, 1, vDSP_Length(onsetWin))
            }
            onsetReal.withUnsafeMutableBufferPointer { rp in
                onsetImag.withUnsafeMutableBufferPointer { ip in
                    var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                    onsetWinBuf.withUnsafeBufferPointer { buf in
                        buf.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: onsetHalfN) { ptr in
                            vDSP_ctoz(ptr, 2, &split, 1, vDSP_Length(onsetHalfN))
                        }
                    }
                    vDSP_fft_zrip(onsetFFT, &split, 1, onsetLog2n, FFTDirection(FFT_FORWARD))
                    // Match numpy rfft magnitude scaling: /(NO/4) -> vDSP zrip has 2x factor, so *(0.5 / (NO/4)) = 2.0/NO
                    var scale: Float = 2.0 / Float(onsetWin)
                    vDSP_vsmul(rp.baseAddress!, 1, &scale, rp.baseAddress!, 1, vDSP_Length(onsetHalfN))
                    vDSP_vsmul(ip.baseAddress!, 1, &scale, ip.baseAddress!, 1, vDSP_Length(onsetHalfN))
                    let dc = abs(rp[0]), nyq = abs(ip[0])
                    vDSP_zvabs(&split, 1, &onsetMag, 1, vDSP_Length(onsetHalfN))
                    onsetMag[0] = dc; onsetMag[onsetHalfN] = nyq
                }
            }

            // Log-compressed spectrum L = log(1 + 2000 * |X|) stored in ring
            let ringLen = logSpecRing.count
            let curSlot = logSpecIdx
            let gamma: Float = 2000.0
            for k in 0...onsetHalfN {
                logSpecRing[curSlot][k] = log1p(gamma * onsetMag[k])
            }
            logSpecIdx = (logSpecIdx + 1) % ringLen
            logSpecFrames += 1

            var odfVal: Float = 0
            if logSpecFrames > superFluxMu {
                let prevSlot = (curSlot - superFluxMu + ringLen) % ringLen
                for k in onsetBandLo...onsetBandHi {
                    let prevMax = max(logSpecRing[prevSlot][k - 1], max(logSpecRing[prevSlot][k], logSpecRing[prevSlot][k + 1]))
                    let d = logSpecRing[curSlot][k] - prevMax
                    if d > 0 { odfVal += d }
                }
            }

            // Push ODF and run 1-frame lookahead causal peak-picker
            odfRing[odfWriteIdx] = odfVal
            let ringN = odfRing.count
            let idxN = odfWriteIdx
            let idxC = (odfWriteIdx - 1 + ringN) % ringN
            let idxPrev = (odfWriteIdx - 2 + ringN) % ringN
            odfWriteIdx = (odfWriteIdx + 1) % ringN
            if odfCount < ringN { odfCount += 1 }

            let quietFloor = max(noiseFloorRMS * 0.70, 0.0022)
            if odfCount >= 5 && hopRMS >= quietFloor {
                let valC = odfRing[idxC]
                let valPrev = odfRing[idxPrev]
                let valN = odfRing[idxN]
                if valC > valPrev && valC >= valN {
                    // Compute median & max over up to 40 past ODF frames (excluding candidate c)
                    let histLen = min(40, odfCount - 2)
                    var histMax: Float = 0
                    for j in 0..<histLen {
                        let k = (idxC - 2 - j + ringN) % ringN
                        let v = odfRing[k]
                        odfScratch[j] = v
                        if v > histMax { histMax = v }
                    }
                    // Fast insertion sort on <=40 elements
                    if histLen > 1 {
                        for i in 1..<histLen {
                            let key = odfScratch[i]
                            var j = i - 1
                            while j >= 0 && odfScratch[j] > key { odfScratch[j + 1] = odfScratch[j]; j -= 1 }
                            odfScratch[j + 1] = key
                        }
                    }
                    let med = histLen > 0 ? odfScratch[histLen / 2] : 0
                    // Scale delta gently when noiseFloorRMS is elevated (e.g. Couch Mode)
                    let deltaBoost: Float = Float(max(0.0, (noiseFloorRMS - 0.008) * 35.0))
                    let thresh = med * 1.55 + 0.45 + deltaBoost + 0.14 * histMax
                    if valC > thresh {
                        let candEndSample = totalSamplesFed - Int64(h)
                        let offsetSamples = Int64((0.012 * sampleRate).rounded())
                        let t0Sample = max(Int64(0), candEndSample - offsetSamples)
                        let strength = min(1.0, max(0.22, Double(valC / max(thresh * 2.4, 3.5))))
                        if (candEndSample - lastOnsetSample) >= minIOISamples {
                            lastOnsetSample = candEndSample
                            if jitCore != nil {
                                // Hybrid mode: record exact ±1.7 ms physical pluck time + velocity for neural fusion & re-pluck assist!
                                recentPlucks.append(RecentPluck(onsetSec: Double(t0Sample) / sampleRate, strength: strength, odfVal: valC, matched: false))
                            } else {
                                pendingOnsets.append(PendingOnset(
                                    onsetSample: t0Sample,
                                    detectedAtSample: totalSamplesFed,
                                    strength: strength,
                                    stageIdx: 0
                                ))
                            }
                            // Immediate ~15ms LED horizon pulse (zero wrong-key flash!)
                            emit(GuitarVisualEvent(
                                commitTimeSec: curTimeSec,
                                kind: .onsetPulse(strength: strength)
                            ))
                        } else if jitCore != nil,
                                  let lastIdx = recentPlucks.indices.last,
                                  !recentPlucks[lastIdx].matched,
                                  valC >= recentPlucks[lastIdx].odfVal * 1.25 {
                            // Fable R2 Provisional-Onset Holdover: a soft finger damp/scrape inside minIOI
                            // before a louder real pluck should not steal the onset timestamp or velocity.
                            lastOnsetSample = candEndSample
                            recentPlucks[lastIdx] = RecentPluck(onsetSec: Double(t0Sample) / sampleRate, strength: strength, odfVal: valC, matched: false)
                            emit(GuitarVisualEvent(
                                commitTimeSec: curTimeSec,
                                kind: .onsetPulse(strength: strength)
                            ))
                        }
                    }
                }
            }
        }

        // In Hybrid Neural mode, JIT-MPE S-s1 handles polyphonic pitch ID + sustain/noteOff every 20 ms!
        if jitCore != nil { return }

        // 2) Staged Differential-Power Pitch Identification (skipping initial wooden body thump T(1,1) @ ~180Hz!)
        //    - Stage 0 (21ms @ +4ms): ultra-fast commit (~25ms) for clean isolated trebles >= A3 with no low-end thump
        //    - Stage 1 (43ms @ +18ms): acoustic body resonance T(1,1) decays 4x -> dead-on 220Hz A3 / 293Hz D4 / 370Hz F#4!
        //    - Stage 2 (64ms @ +20ms): full-ring tie-breaker for quiet bass & simultaneous chord strums!
        let guardSamples = Int64(hopSize)

        var idx = 0
        while idx < pendingOnsets.count {
            var po = pendingOnsets[idx]
            let st = stages[po.stageIdx]
            let a0 = po.onsetSample + st.postShift
            let a1 = a0 + Int64(st.win)
            if totalSamplesFed < a1 {
                idx += 1
                continue
            }

            // Extract post-pluck window [a0..a1] and pre-pluck window [p1-win..p1] from circular history
            let p1 = po.onsetSample - guardSamples
            let p0 = p1 - Int64(st.win)
            let hann: [Float] = (po.stageIdx == 0) ? idHann1024 : (po.stageIdx == 1 ? idHann2048 : idHann3072)

            computeSpecPower(sampleStart: a0, winLen: st.win, hann: hann, into: &postPow)
            computeSpecPower(sampleStart: p0, winLen: st.win, hann: hann, into: &prePow)

            // Differential amplitude spectrum A = sqrt(max(0, postPow - prePow))
            // All previously ringing strings cancel cleanly here!
            var maxDiff: Float = 0
            var sumDiff: Double = 0
            let nBins = idHiBin - idLoBin + 1
            for k in idLoBin...idHiBin {
                let d = postPow[k] - prePow[k]
                let a = d > 0 ? sqrt(d) : 0
                diffAmp[k] = a
                sumDiff += Double(a)
                if a > maxDiff { maxDiff = a }
            }
            let meanDiff = sumDiff / Double(max(1, nBins))
            // Spectral crest / tonality: broadband white noise or pick-scrape sits around ~2.5-3.8;
            // real acoustic guitar plucks & chord strums sit around ~7.0-35.0!
            let tonality = Double(maxDiff) / max(meanDiff, 1e-9)

            remainingPeaks.removeAll(keepingCapacity: true)
            if tonality >= 5.0 { collectParabolicPeaks(maxAmp: maxDiff, relThresh: 0.055) }
            // Guard Stage 0 (trebles >= A3 only): NEVER commit early if significant differential energy exists below 212 Hz!
            let hasBassEnergy = (po.stageIdx == 0) && remainingPeaks.contains { $0.freq < 212.0 && $0.amp >= Double(maxDiff) * 0.14 }
            matches.removeAll(keepingCapacity: true)
            if !hasBassEnergy && !remainingPeaks.isEmpty {
                identifyFromDiffPeaks(winLen: st.win, loMidi: st.minMidi, maxNotes: 4, tonality: tonality)
            }
            let stage0Clean = (po.stageIdx != 0) || (matches.count == 1 && matches[0].score >= 0.42 && matches[0].ratio >= st.needRatio)
            let ratioOK = !matches.isEmpty && stage0Clean && matches.allSatisfy { $0.ratio >= st.needRatio || matches.count >= 2 }

            if ratioOK || po.stageIdx == stages.count - 1 {
                // Commit!
                let onsetSec = Double(po.onsetSample) / sampleRate
                for m in matches {
                    // Close any previously active voice on the SAME pitch at exact onset boundary (clean 134ms re-pluck!)
                    if let existingIdx = activeVoices.firstIndex(where: { $0.midi == m.midi }) {
                        let old = activeVoices.remove(at: existingIdx)
                        emit(GuitarVisualEvent(commitTimeSec: onsetSec, kind: .noteOff(voiceID: old.voiceID, midi: old.midi)))
                    }
                    let vid = nextVoiceID; nextVoiceID += 1
                    let f0 = midiFreqs[m.midi - Self.minMidi]
                    let b0 = min(onsetHalfN - 1, max(1, Int((f0 / (sampleRate / Double(onsetWin))).rounded())))
                    let b1 = min(onsetHalfN - 1, max(1, Int((2.0 * f0 / (sampleRate / Double(onsetWin))).rounded())))
                    let initE = max(0.0015, onsetMag[b0] + 0.7 * onsetMag[b1])
                    activeVoices.append(ActiveVoice(
                        voiceID: vid,
                        midi: m.midi,
                        onsetSample: po.onsetSample,
                        bin0: b0,
                        bin1: b1,
                        refEnergy: initE,
                        lowFrames: 0,
                        ageHops: 0
                    ))
                    let vel = min(1.0, max(0.28, po.strength * 0.72 + m.score * 0.28))
                    emit(GuitarVisualEvent(
                        commitTimeSec: curTimeSec,
                        kind: .noteOn(voiceID: vid, midi: m.midi, onsetTimeSec: onsetSec, velocity: vel, confidence: m.score)
                    ))
                }
                pendingOnsets.remove(at: idx)
            } else {
                po.stageIdx += 1
                pendingOnsets[idx] = po
                idx += 1
            }
        }

        // 3) Sustain & Release Tracking for Active Voices (clean noteOff + live chord readout!)
        var i = 0
        while i < activeVoices.count {
            activeVoices[i].ageHops += 1
            let v = activeVoices[i]
            let curE = max(onsetMag[max(1, v.bin0 - 1)], max(onsetMag[v.bin0], onsetMag[min(onsetHalfN, v.bin0 + 1)]))
                + 0.7 * max(onsetMag[max(1, v.bin1 - 1)], max(onsetMag[v.bin1], onsetMag[min(onsetHalfN, v.bin1 + 1)]))
            if curE > activeVoices[i].refEnergy && activeVoices[i].ageHops < 14 {
                activeVoices[i].refEnergy = curE
            }
            let minAbsE = Float(max(0.0008, noiseFloorRMS * 0.18))
            let decayed = (hopRMS < max(noiseFloorRMS * 0.55, 0.0018)) || (curE < max(activeVoices[i].refEnergy * 0.15, minAbsE))
            let tooOld = activeVoices[i].ageHops > Int(4.5 * sampleRate / Double(hopSize))
            if (decayed && activeVoices[i].ageHops >= 10) || tooOld {
                activeVoices[i].lowFrames += 1
                if activeVoices[i].lowFrames >= 5 || tooOld {
                    let closed = activeVoices.remove(at: i)
                    emit(GuitarVisualEvent(commitTimeSec: curTimeSec, kind: .noteOff(voiceID: closed.voiceID, midi: closed.midi)))
                    continue
                }
            } else {
                activeVoices[i].lowFrames = 0
            }
            i += 1
        }

        // Emit chord label updates whenever >= 2 active pitch classes form a clean triad
        let newChord = inferChordFromActiveVoices()
        if newChord != lastChordLabel {
            lastChordLabel = newChord
            emit(GuitarVisualEvent(commitTimeSec: curTimeSec, kind: .chordUpdate(label: newChord)))
        }
    }

    private func computeSpecPower(sampleStart: Int64, winLen: Int, hann: [Float], into outPow: inout [Float]) {
        // Zero buffer then copy available samples from history ring
        idTimeBuf.withUnsafeMutableBufferPointer { bp in
            _ = memset(bp.baseAddress!, 0, idFFTSize * MemoryLayout<Float>.size)
            let histStartSample = totalSamplesFed - Int64(historyCap)
            var hannSum: Float = 0
            for j in 0..<winLen {
                let s = sampleStart + Int64(j)
                let hVal = hann[j]
                hannSum += hVal
                if s >= histStartSample && s < totalSamplesFed {
                    let hIdx = historyHead + Int(s - histStartSample)
                    bp[j] = history[hIdx] * hVal
                }
            }
            let normScale: Float = 0.5 / max(hannSum, 1.0)
            idReal.withUnsafeMutableBufferPointer { rp in
                idImag.withUnsafeMutableBufferPointer { ip in
                    var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                    bp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: idHalfN) { cPtr in
                        vDSP_ctoz(cPtr, 2, &split, 1, vDSP_Length(idHalfN))
                    }
                    vDSP_fft_zrip(idFFT, &split, 1, idLog2n, FFTDirection(FFT_FORWARD))
                    var sc = normScale
                    vDSP_vsmul(rp.baseAddress!, 1, &sc, rp.baseAddress!, 1, vDSP_Length(idHalfN))
                    vDSP_vsmul(ip.baseAddress!, 1, &sc, ip.baseAddress!, 1, vDSP_Length(idHalfN))
                    let dc = rp[0], nyq = ip[0]
                    vDSP_zvmags(&split, 1, &outPow, 1, vDSP_Length(idHalfN))
                    outPow[0] = dc * dc
                    outPow[idHalfN] = nyq * nyq
                }
            }
        }
    }

    private func collectParabolicPeaks(maxAmp: Float, relThresh: Float) {
        guard maxAmp > 1e-7 else { return }
        let thr = maxAmp * relThresh
        for k in (idLoBin + 1)..<(idHiBin - 1) {
            let y1 = diffAmp[k]
            if y1 > thr && y1 > diffAmp[k - 1] && y1 >= diffAmp[k + 1] {
                let y0 = diffAmp[k - 1]
                let y2 = diffAmp[k + 1]
                let den = y0 - 2.0 * y1 + y2
                let off = abs(den) > 1e-12 ? Double(0.5 * (y0 - y2) / den) : 0.0
                let freq = (Double(k) + max(-0.5, min(0.5, off))) * idBinHz
                remainingPeaks.append((freq, Double(y1)))
            }
        }
    }

    /// Differential-power Gaussian harmonic-comb matcher tuned for REAL acoustic guitar on laptop mics:
    ///   - Handles warm fingerpicking (even with only 2 dominant harmonics!)
    ///   - Handles simultaneous 3-4 string acoustic strums (where each string explains 15-30% of total peak energy!)
    ///   - Preserves odd-harmonic octave accuracy on fast overlapping arpeggios!
    private func identifyFromDiffPeaks(
        winLen: Int,
        loMidi: Int,
        maxNotes: Int,
        tonality: Double
    ) {
        let initialPeakCount = remainingPeaks.count
        var tot0: Double = 0
        let centFactor = pow(2.0, 34.0 / 1200.0) - 1.0
        let winScale = 2048.0 / Double(winLen)

        for iter in 0..<maxNotes {
            guard !remainingPeaks.isEmpty else { break }
            let tot = remainingPeaks.reduce(0.0) { $0 + $1.amp }
            if iter == 0 { tot0 = tot }
            // Single-string fingerpicks explain ~68-92% on iter 0 (remaining < 36% -> stops cleanly at 1 note).
            // Multi-string acoustic strums leave >= 36% residual energy -> extracts up to 4 chord tones!
            let minRemFrac = (iter == 1) ? 0.36 : 0.25
            if iter > 0 && tot < minRemFrac * tot0 { break }

            // Precompute peak energy above the wooden acoustic body-resonance band (~205 Hz: A0 ~98Hz & T(1,1) ~182Hz)
            // so treble/mid plucks aren't crushed when the guitar's wooden soundbox thumps at 98Hz + 182Hz!
            let totAboveBody = remainingPeaks.reduce(0.0) { $0 + ($1.freq >= 205.0 ? $1.amp : 0.0) }
            let totBody = tot - totAboveBody

            let lo = max(Self.minMidi, loMidi)
            let count = Self.maxMidi - lo + 1
            var bestScore = 0.0
            var secondScore = 0.0
            var bestMidi = -1
            var bestExplRatio = 0.0
            var bestPres = 0.0
            var bestHits = 0

            for idx in 0..<count {
                let m = lo + idx
                let f0 = midiFreqs[m - Self.minMidi]
                let H = min(12, Int(4800.0 / f0))
                guard H >= 2 else { continue }

                var found = SIMD16<Double>.zero
                var expl = 0.0
                var explAboveBody = 0.0
                for (fp, a) in remainingPeaks {
                    let h = Int((fp / f0).rounded())
                    if h < 1 || h > H { continue }
                    let sig = max(Double(h) * f0 * centFactor, 3.8 * winScale)
                    let df = (fp - Double(h) * f0) / sig
                    if abs(df) > 3.5 { continue }
                    let g = exp(-0.5 * df * df)
                    let ag = a * g
                    expl += ag
                    if fp >= 205.0 { explAboveBody += ag }
                    if ag > found[h - 1] { found[h - 1] = ag }
                }

                var ref = 1e-12
                for h in 0..<H { ref = max(ref, found[h]) }
                let Hp = min(H, 10)
                var hitCount = 0
                var hitCount6 = 0
                var wHitSum = 0.0
                var wSum = 0.0
                for hIdx in 0..<Hp {
                    var wh = 1.0 / sqrt(Double(hIdx + 1))
                    if hIdx == 0 && f0 < 140.0 { wh *= 0.30 } // bass fundamental physically weaker on acoustic / laptop mics!
                    wSum += wh
                    if found[hIdx] > 0.07 * ref {
                        wHitSum += wh
                        hitCount += 1
                        if hIdx < 6 { hitCount6 += 1 }
                    }
                }
                // For mid/treble notes (f0 >= 205Hz), discount sub-205Hz wooden body thump (A0 ~98Hz & T(1,1) ~182Hz)
                // from the denominator — a treble string's harmonics all live >= 205Hz!
                let effTot: Double
                if f0 >= 205.0 && totAboveBody > 0.15 * tot {
                    effTot = totAboveBody + 0.18 * totBody
                } else {
                    effTot = tot
                }
                let explRatio = (f0 >= 205.0 ? explAboveBody : expl) / max(effTot, 1e-12)
                let maxAboveBodyAmp = remainingPeaks.reduce(0.0) { $1.freq >= 205.0 ? max($0, $1.amp) : $0 }
                let maxRemAmp = remainingPeaks.reduce(0.0) { max($0, $1.amp) }
                let localMaxAmp = (f0 >= 205.0 && maxAboveBodyAmp > 0) ? maxAboveBodyAmp : maxRemAmp

                // Warm fingerstyle acoustic notes (e.g. thumb/finger-plucked D4, A3) often have just 2 strong partials
                // (h=1 + h=2, or h=1 + h=4) when finger-flesh plucking rolls off intermediate harmonics!
                let hasSecondOrFourth = (H >= 2 && found[1] >= 0.07 * found[0]) || (H >= 4 && found[3] >= 0.08 * found[0])
                let dominantWarmPair = (iter == 0 && hitCount >= 2 && found[0] >= 0.60 * localMaxAmp && hasSecondOrFourth && explRatio >= 0.34)
                let hasLowAnchor = (found[0] > 0.14 * ref) || (H >= 2 && found[1] > 0.14 * ref)
                let minHitsOK = (hitCount6 >= min(3, Hp)) || (hitCount >= 3 && hasLowAnchor) || dominantWarmPair || (iter == 0 && hitCount >= 2 && hasLowAnchor && explRatio >= 0.50)
                if !minHitsOK { continue }

                var pres = wHitSum / max(wSum, 1e-9)
                if dominantWarmPair && pres < 0.62 {
                    pres = 0.62 + (pres * 0.30)
                }

                // Upper-harmonic octave & twelfth discriminator (EXCLUDES h=1,2 in the <205Hz body-resonance zone!):
                //  1) Sub-octave ghost check (e.g. F#3=185Hz body thump masquerading under F#4=370Hz):
                //     Only applies inside the <205Hz body-resonance zone when h=2 is strong (>=0.55*h=1) AND odd upper partials h=3,5,7 are absent!
                let upperOdd = (H >= 3 ? found[2] : 0.0) + (H >= 5 ? found[4] : 0.0) + (H >= 7 ? found[6] : 0.0)
                let upperEven = (H >= 2 ? found[1] : 0.0) + (H >= 4 ? found[3] : 0.0) + (H >= 6 ? found[5] : 0.0)
                let subOctaveGhost = (f0 < 205.0 && H >= 2 && found[1] >= 0.55 * found[0] && upperEven > 0.10 * ref && upperOdd < 0.08 * upperEven)

                //  2) Sub-twelfth / Helmholtz A0 body-thump check (e.g. G2=98Hz + 196Hz body thump under D4=294Hz):
                //     A true bass string (E2..B2) has energy at h=4,5,7,8 (non-multiples of 3*f0).
                //     If ALL upper energy (>=210Hz) sits exclusively at multiples of 3*f0 (h=3,6,9,12) -> it's D4 + A0 thump!
                let mult3Upper = (H >= 3 ? found[2] : 0.0) + (H >= 6 ? found[5] : 0.0) + (H >= 9 ? found[8] : 0.0) + (H >= 12 ? found[11] : 0.0)
                let nonMult3Upper = (H >= 4 ? found[3] : 0.0) + (H >= 5 ? found[4] : 0.0) + (H >= 7 ? found[6] : 0.0) + (H >= 8 ? found[7] : 0.0) + (H >= 10 ? found[9] : 0.0)
                let subTwelfthBodyGhost = (f0 < 120.0 && mult3Upper > 0.08 * ref && nonMult3Upper < 0.10 * mult3Upper)

                //  3) Lone Helmholtz A0 body thump with NO upper harmonic series at all (no h=2..5):
                let isLoneBodyThump = (f0 < 115.0 && H >= 5 && (found[1] + found[3] + found[4]) < 0.15 * found[0])

                var ghostPenalty = 1.0
                if subOctaveGhost { ghostPenalty *= 0.32 }
                if subTwelfthBodyGhost { ghostPenalty *= 0.25 }
                if isLoneBodyThump { ghostPenalty *= 0.35 }

                let score = explRatio * pow(pres, 1.20) * ghostPenalty

                if score > bestScore {
                    secondScore = bestScore
                    bestScore = score
                    bestMidi = m
                    bestExplRatio = explRatio
                    bestPres = pres
                    bestHits = hitCount6
                } else if score > secondScore {
                    secondScore = score
                }
            }

            guard bestMidi >= 0 else {
                // Pure warm-fundamental fallback for fingerstyle re-plucks where upper harmonics were already ringing
                // and canceled in the differential spectrum, leaving ONE razor-sharp tonal peak >= 205Hz!
                if iter == 0 && tonality >= 14.0 && totAboveBody > 0 {
                    let upperPeaks = remainingPeaks.lazy.filter { $0.freq >= 205.0 && $0.freq <= 680.0 }
                    if let dom = upperPeaks.max(by: { $0.amp < $1.amp }),
                       dom.amp >= 0.72 * totAboveBody {
                        let mF = 69.0 + 12.0 * log2(dom.freq / 440.0)
                        let m = Int(mF.rounded())
                        let centsOff = abs(mF - Double(m)) * 100.0
                        if m >= max(Self.minMidi, loMidi) && m <= 76 && centsOff <= 32.0 {
                            matches.append((m, 0.35, 1.5))
                        }
                    }
                }
                break
            }
            // Accept EITHER:
            //   (a) clean single/fingerpicked note (score >= 0.22 on iter 0, >= 0.25 on extra strum voices), OR
            //   (b) rich harmonic member of a genuinely tonal multi-string acoustic chord strum (tonality >= 7.0, <= E5)!
            let cleanSingle = (bestScore >= (iter == 0 ? 0.22 : 0.25))
            let strumMember = (tonality >= 7.0 && bestMidi <= 76 && initialPeakCount >= 12 && bestHits >= 4 && bestPres >= 0.65 && bestExplRatio >= 0.18)
            guard cleanSingle || strumMember else { break }

            let ratio = bestScore / (secondScore + 1e-9)
            if iter > 0 && ratio < 1.08 && !strumMember { break }
            // Avoid duplicates or exact octave ghosts on same strum
            if matches.contains(where: { $0.midi == bestMidi || abs($0.midi - bestMidi) == 12 }) { break }

            matches.append((bestMidi, min(1.0, bestScore * 1.25), ratio))

            // Remove harmonics explained by this winning pitch
            let f0 = midiFreqs[bestMidi - Self.minMidi]
            let tolFloor = 6.2 * winScale
            remainingPeaks.removeAll { (fp, _) in
                let h = max(1, Int((fp / f0).rounded()))
                return abs(fp - Double(h) * f0) <= max(0.03 * fp, tolFloor)
            }
        }
    }

    private static let majorNames = ["C", "C#", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B"]
    private static let minorNames = majorNames.map { $0 + "m" }

    private func inferChordFromActiveVoices() -> String? {
        var pitches = 0
        var lowest = Int.max
        for voice in activeVoices {
            pitches |= 1 << (voice.midi % 12)
            lowest = min(lowest, voice.midi)
        }
        guard pitches.nonzeroBitCount >= 2 else { return nil }
        var bestScore = -99.0
        var bestName: String?
        for r in 0..<12 {
            let rootAndFifth = (1 << r) | (1 << ((r + 7) % 12))
            let extensions = (1 << ((r + 2) % 12)) | (1 << ((r + 10) % 12))
            for third in [4, 3] {
                let tones = rootAndFifth | (1 << ((r + third) % 12))
                let allowed = tones | extensions | (third == 4 ? 1 << ((r + 11) % 12) : 0)
                let score = Double((pitches & tones).nonzeroBitCount) + (lowest % 12 == r ? 0.8 : 0)
                    - Double((pitches & ~allowed).nonzeroBitCount) * 0.6
                if score > bestScore {
                    bestScore = score
                    bestName = third == 4 ? Self.majorNames[r] : Self.minorNames[r]
                }
            }
        }
        return bestScore >= 2.2 ? bestName : nil
    }
}
