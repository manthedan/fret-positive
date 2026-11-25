import Foundation
import AVFoundation
import os
import Synchronization
import RealtimeAudio
import Accelerate

enum AudioHostClock {
    /// The host time of a render quantum in seconds, or nil when CoreAudio did not supply a usable one: the
    /// flag is clear, or the flag is set on a zero timestamp (seen while a device is (re)starting). A zero taken
    /// at face value would put the quantum at the dawn of the host clock and every pending hit "in the future".
    @inline(__always)
    static func hostSeconds(flags: AudioTimeStampFlags, hostTime: UInt64, secondsPerTick: Double) -> Double? {
        guard flags.rawValue & AudioTimeStampFlags.hostTimeValid.rawValue != 0, hostTime > 0 else { return nil }
        return Double(hostTime) * secondsPerTick
    }


    static let secondsPerTick: Double = {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        return Double(timebase.numer) / Double(timebase.denom) * 1e-9
    }()
}

// MARK: - Studio Multi-Sampled Drum Rack (Render-Thread-Owned Voices + Sample-Accurate Queue)

/// Polyphonic, round-robin, velocity-sensitive stereo drum rack backed by real studio WAV one-shots.
/// Codex v2 P1 fixes:
///   - Render thread has SOLE ownership of voice playback state (NEVER drops a quantum to silence!).
///   - Trigger/reset commands (and the master volume) cross via a fixed SPSC queue and an atomic gain.
///   - Supports sample-accurate intra-quantum `targetHostSec` scheduling on the audio render clock!
///   - Validates all 11 required GM articulations on load before accepting the kit.
///   - All sample PCM lives in ONE contiguous heap block, addressed by plain offsets: the render thread
///     touches no array storage, takes no reference counts and never allocates or frees.
final class StudioDrumRack {
    static let requiredNotes: [UInt8] = [
        GMDrum.kick, GMDrum.rim, GMDrum.snare,
        GMDrum.closedHat, GMDrum.lowTom, GMDrum.pedalHat,
        GMDrum.openHat, GMDrum.midTom, GMDrum.crash,
        GMDrum.hiTom, GMDrum.ride,
    ]

    /// One one-shot: channel start offsets (in floats) into `pcm`, and its length in frames.
    /// A mono file has `right == left`.
    private struct Sample {
        let left: Int
        let right: Int
        let length: Int
    }

    /// Round-robin samples of one MIDI note: `samples[first ..< first + count]`.
    private struct NoteSamples {
        var first = 0
        var count = 0
    }

    private struct Voice {
        var active: Bool = false
        var note: UInt8 = 0
        var sample: Int = 0   // index into `samples`
        var pos: Int = 0
        var delaySamples: Int = 0 // sample-accurate intra-quantum onset offset!
        var gain: Float = 1.0     // velocity curve only: the master volume is applied while mixing
        var choking: Bool = false
        var chokeGain: Float = 1.0
        var fadeStartOffset: Int = 0
        var fastFade: Bool = false // reset / mute: a 4 ms fade-out instead of the 14 ms hi-hat choke
    }

    private enum Command {
        case triggerImmediate(note: UInt8, velocity: UInt8)
        case triggerScheduled(note: UInt8, velocity: UInt8, targetHostSec: Double, barIdx: Int, logicalSlot: Int)
        case cancelBarSlice(barIdx: Int, fromSlot: Int)
        case cancelAfterHostSec(Double)
        case resetAll
    }

    // Sample bank. Written once by `loadKit` (before the first render) and immutable from then on, so the render
    // thread reads it without any synchronisation. Raw heap blocks, freed in `deinit`.
    private var pcm: UnsafeMutablePointer<Float>?                 // every sample's channels, back to back
    private var samples: UnsafeMutablePointer<Sample>?            // grouped by note
    private let noteSamples: UnsafeMutablePointer<NoteSamples>    // [128]

    // Render-thread-ONLY state (never touched outside render thread once running!). Fixed heap blocks rather
    // than Swift arrays, so the render path carries no copy-on-write uniqueness check or reallocation branch.
    private let roundRobinIdx: UnsafeMutablePointer<Int>          // [128]
    private static let playingVoices = 32
    // The second half holds stolen voices only while their 4 ms release renders.
    private static let voiceCapacity = playingVoices * 2
    private let voices: UnsafeMutablePointer<Voice>               // [voiceCapacity]
    private var renderVoiceCount = playingVoices
    /// A host-clock hit waiting for the quantum its target falls in.
    private struct PendingHit {
        var note: UInt8
        var velocity: UInt8
        var targetHostSec: Double
        var barIdx: Int
        var logicalSlot: Int
    }
    private static let maxPendingHits = 128
    private let pendingScheduled: UnsafeMutablePointer<PendingHit>   // [maxPendingHits], fixed heap block
    private var pendingCount = 0
    /// Where the previous quantum ended on the host clock: a quantum that arrives without a usable timestamp
    /// continues from here instead of losing the clock. Nil until the first timestamped quantum.
    private var clockContinuationHostSec: Double?
    private var renderVolume: Float = StudioDrumRack.defaultVolume
    private var mixedVolume: Float = StudioDrumRack.defaultVolume // volume the previous quantum ended on

    // Producers serialize only with other producers. A slot is immutable from publication until
    // the consumer releases its tail. The two overflow cutoffs cover control commands even at capacity.
    private let producerLock = OSAllocatedUnfairLock()
    private let incomingCmds: UnsafeMutablePointer<Command>
    private let head = Atomic<Int>(0)
    private let tail = Atomic<Int>(0)
    private let resetThrough = Atomic<Int>(-1)
    private let cancelThrough = Atomic<Int>(-1)
    private let sharedVolume = Atomic<UInt32>(StudioDrumRack.defaultVolume.bitPattern)
    fileprivate let secondsPerTick = AudioHostClock.secondsPerTick

    private static let defaultVolume: Float = 0.82 // Tuned for live headroom alongside Logic EXS Bass + Rhodes
    private let sampleRate: Double
    private let chokeDecay: Float     // hi-hat choke: 14 ms time constant
    private let fastFadeDecay: Float  // reset / mute: down 54 dB in 4 ms — silent to the ear, and click-free
    private(set) var loadedKitName: String = "none"

    /// Master gain of the whole rack, ringing voices included. Safe to set from any control thread: the render
    /// thread adopts it at the top of its next quantum and ramps to it across that quantum (no zipper click).
    var volume: Float {
        get { Float(bitPattern: sharedVolume.load(ordering: .relaxed)) }
        set { sharedVolume.store(newValue.bitPattern, ordering: .relaxed) }
    }

    private(set) var isLoaded = false

    init(sampleRate: Double = 48000.0) {
        self.sampleRate = sampleRate
        self.chokeDecay = 1.0 - (1.0 / Float(max(1.0, sampleRate * 0.014)))
        self.fastFadeDecay = powf(0.002, 1.0 / Float(max(1.0, sampleRate * 0.004)))
        self.noteSamples = .allocate(capacity: 128)
        self.noteSamples.initialize(repeating: NoteSamples(), count: 128)
        self.roundRobinIdx = .allocate(capacity: 128)
        self.roundRobinIdx.initialize(repeating: 0, count: 128)
        self.voices = .allocate(capacity: Self.voiceCapacity)
        self.voices.initialize(repeating: Voice(), count: Self.voiceCapacity)
        self.incomingCmds = .allocate(capacity: Self.commandCapacity)
        self.incomingCmds.initialize(repeating: .resetAll, count: Self.commandCapacity)
        self.pendingScheduled = .allocate(capacity: Self.maxPendingHits)
        self.pendingScheduled.initialize(repeating: PendingHit(note: 0, velocity: 0, targetHostSec: 0, barIdx: 0, logicalSlot: 0),
                                         count: Self.maxPendingHits)
    }

    deinit {
        // Runs on whichever thread drops the last reference. The source node holds one for as long
        // as it exists (see `makeSourceNode`), so that is never the render thread.
        pcm?.deallocate()
        samples?.deallocate()
        noteSamples.deallocate()
        roundRobinIdx.deallocate()
        voices.deallocate()
        incomingCmds.deallocate()
        pendingScheduled.deallocate()
    }

    /// Load and validate all 11 required GM articulations before accepting the studio kit.
    /// One-shot: call it before the rack renders; a rack that already holds a kit refuses another.
    func loadKit(directory: URL) -> Bool {
        guard !isLoaded else { return false }
        let manifestURL = directory.appendingPathComponent("kit_manifest.json")
        guard let data = try? Data(contentsOf: manifestURL),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: [String]] else {
            return false
        }

        var loaded = [[LoadedWav]](repeating: [], count: 128)
        for (noteStr, files) in raw {
            guard let note = Int(noteStr), loaded.indices.contains(note) else { continue }
            var list: [LoadedWav] = []
            for fname in files {
                let url = directory.appendingPathComponent(fname)
                if let wav = loadStereoWav(url: url, targetRate: sampleRate) {
                    list.append(wav)
                }
            }
            if !list.isEmpty {
                loaded[note] = list
            }
        }
        // Validate EVERY required articulation exists so no drum piece ever falls silent!
        for req in StudioDrumRack.requiredNotes {
            guard !loaded[Int(req)].isEmpty else { return false }
        }

        // Pack every one-shot into one contiguous block and record where each channel starts.
        let sampleCount = loaded.reduce(0) { $0 + $1.count }
        let floatCount = loaded.joined().reduce(0) { $0 + $1.left.count + ($1.right?.count ?? 0) }
        let block = UnsafeMutablePointer<Float>.allocate(capacity: max(1, floatCount))
        let table = UnsafeMutablePointer<Sample>.allocate(capacity: max(1, sampleCount))
        var nextFloat = 0, nextSample = 0
        for note in 0..<128 {
            noteSamples[note] = NoteSamples(first: nextSample, count: loaded[note].count)
            for wav in loaded[note] {
                let left = nextFloat
                wav.left.withUnsafeBufferPointer { (block + left).initialize(from: $0.baseAddress!, count: $0.count) }
                nextFloat += wav.left.count
                var right = left
                if let r = wav.right {
                    right = nextFloat
                    r.withUnsafeBufferPointer { (block + right).initialize(from: $0.baseAddress!, count: $0.count) }
                    nextFloat += r.count
                }
                (table + nextSample).initialize(to: Sample(left: left, right: right, length: wav.left.count))
                nextSample += 1
            }
        }
        pcm = block
        samples = table
        isLoaded = true
        loadedKitName = directory.lastPathComponent
        return true
    }

    private static let maxQueuedTriggers = 128
    private static let commandCapacity = maxQueuedTriggers + 64

    /// Appends one command for the render thread. A full queue drops further TRIGGERS only: a cancel or reset is
    /// always accepted, because losing one leaves hits the band already retracted to sound as ghost notes.
    private func enqueue(_ command: Command) {
        producerLock.lock()
        defer { producerLock.unlock() }
        let write = head.load(ordering: .relaxed)
        let used = write - tail.load(ordering: .acquiring)
        switch command {
        case .triggerImmediate, .triggerScheduled:
            guard used < Self.maxQueuedTriggers else { return }
        case .cancelBarSlice, .cancelAfterHostSec, .resetAll:
            if used == Self.commandCapacity {
                if case .resetAll = command { resetThrough.store(write, ordering: .releasing) }
                else { cancelThrough.store(write, ordering: .releasing) }
                return
            }
        }
        incomingCmds[write % Self.commandCapacity] = command
        head.store(write + 1, ordering: .releasing)
    }

    /// Enqueue an immediate hit (used for calibration clicks, count-in, and offline rendering).
    func trigger(note: UInt8, velocity: UInt8) {
        enqueue(.triggerImmediate(note: note, velocity: velocity))
    }

    /// Enqueue a sample-accurately timestamped hit on the CoreAudio host clock (tagged with logical bar+slot)!
    func scheduleTrigger(note: UInt8, velocity: UInt8, atHostSec targetHostSec: Double, barIdx: Int, logicalSlot: Int) {
        enqueue(.triggerScheduled(note: note, velocity: velocity, targetHostSec: targetHostSec, barIdx: barIdx, logicalSlot: logicalSlot))
    }

    func cancelBarSlice(barIdx: Int, fromSlot: Int) {
        enqueue(.cancelBarSlice(barIdx: barIdx, fromSlot: fromSlot))
    }

    func cancelAfterHostSec(_ hostSec: Double) {
        enqueue(.cancelAfterHostSec(hostSec))
    }

    /// Silences the rack: queued and scheduled hits are dropped and ringing voices fade out over 4 ms
    /// (a hard cut mid-waveform is an audible click on every mute and stop).
    func resetAllVoices() {
        enqueue(.resetAll)
    }

    /// Create a CoreAudio AVAudioSourceNode that renders active voices directly with sample-accurate timestamps.
    ///
    /// The node holds the rack strongly (the rack does not hold the node, so there is no cycle). The rack
    /// therefore outlives every render call, and its sample block is released wherever the node is torn down —
    /// never by a render call dropping the last reference on the audio thread.
    func makeSourceNode(format: AVAudioFormat) -> AVAudioSourceNode {
        LJDrumSource(format, self, Unmanaged.passUnretained(self).toOpaque())
    }

    fileprivate func renderCallback(_ timestamp: UnsafePointer<AudioTimeStamp>, _ frameCount: UInt32,
                                    _ audioBufferList: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        let abl = LJBuffers(audioBufferList)
        let buffers = Int(audioBufferList.pointee.mNumberBuffers)
        let n = Int(frameCount)
        let neededBytes = n * MemoryLayout<Float>.size
        guard buffers >= 2,
              Int(abl[0].mDataByteSize) >= neededBytes,
              Int(abl[1].mDataByteSize) >= neededBytes,
              let outL = abl[0].mData?.assumingMemoryBound(to: Float.self),
              let outR = abl[1].mData?.assumingMemoryBound(to: Float.self) else {
            for i in 0..<buffers {   // indexed: the generic iterator would instantiate metadata here
                if let d = abl[i].mData { memset(d, 0, Int(abl[i].mDataByteSize)) }
            }
            return 0
        }
        let hostSec = AudioHostClock.hostSeconds(flags: timestamp.pointee.mFlags, hostTime: timestamp.pointee.mHostTime,
                                       secondsPerTick: secondsPerTick)
        self.renderInto(left: outL, right: outR, frames: n, quantumStartHostSec: hostSec)
        return 0
    }

    private var lastAppliedReset = -1
    private func releaseVoices() {
        for i in 0..<renderVoiceCount where voices[i].active {
            // A voice that has not sounded yet simply never starts; a ringing one fades out.
            if voices[i].pos == 0 { voices[i].active = false } else { voices[i].choking = true; voices[i].fastFade = true; voices[i].fadeStartOffset = 0 }
        }
    }

    /// Render `frames` stereo samples. Called ONLY by the audio render thread (or single-threaded offline renderer).
    func renderInto(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int, quantumStartHostSec: Double? = nil) {
        memset(left, 0, frames * MemoryLayout<Float>.size)
        memset(right, 0, frames * MemoryLayout<Float>.size)

        let read = tail.load(ordering: .relaxed)
        let end = head.load(ordering: .acquiring)
        let reset = resetThrough.load(ordering: .acquiring)
        let cancel = cancelThrough.load(ordering: .acquiring)
        renderVolume = volume
        let pending = pendingScheduled
        if reset == read && lastAppliedReset < reset { releaseVoices(); pendingCount = 0; lastAppliedReset = reset }
        if cancel == read { pendingCount = 0 }
        for index in read..<end {
            let command = incomingCmds[index % Self.commandCapacity]
            switch command {
            case .resetAll:
                releaseVoices()
                pendingCount = 0
            case .triggerImmediate(let note, let vel):
                activateVoice(note: note, velocity: vel, delaySamples: 0)
            case .triggerScheduled(let note, let vel, let targetHostSec, let barIdx, let logicalSlot):
                if pendingCount < Self.maxPendingHits {
                    pending[pendingCount] = PendingHit(note: note, velocity: vel, targetHostSec: targetHostSec, barIdx: barIdx, logicalSlot: logicalSlot)
                    pendingCount += 1
                }
            case .cancelBarSlice(let barIdx, let fromSlot):
                var kept = 0
                for i in 0..<pendingCount {
                    let item = pending[i]
                    if item.barIdx != barIdx || item.logicalSlot < fromSlot {
                        pending[kept] = item
                        kept += 1
                    }
                }
                pendingCount = kept
            case .cancelAfterHostSec(let cutoff):
                var kept = 0
                for i in 0..<pendingCount {
                    let item = pending[i]
                    if !(item.targetHostSec >= cutoff) {
                        pending[kept] = item
                        kept += 1
                    }
                }
                pendingCount = kept
            }
            // An overflowing control arrived after this slot. Apply it in FIFO order before
            // any commands published later. A reset also releases voices already ringing.
            if index + 1 == reset {
                releaseVoices()
                lastAppliedReset = reset
                pendingCount = 0
            } else if index + 1 == cancel { pendingCount = 0 }

        }

        tail.store(end, ordering: .releasing)

        // 2) Fire any host-clock-scheduled hits whose target falls inside this render quantum!
        //    A quantum with no usable timestamp continues the clock from the end of the previous one. Before the
        //    first timestamp there is no clock at all: scheduled hits then WAIT for one — they are never dumped
        //    onto frame 0 (which played a whole bar of future hits as one flam).
        if let qStart = quantumStartHostSec ?? clockContinuationHostSec {
            let qDur = Double(frames) / sampleRate
            let qEnd = qStart + qDur
            clockContinuationHostSec = qEnd
            var keepIdx = 0
            for i in 0..<pendingCount {
                let item = pending[i]
                if item.targetHostSec < qEnd {
                    let lateness = qStart - item.targetHostSec
                    if lateness <= 0.035 {
                        let offset = max(0, min(frames - 1, Int(((item.targetHostSec - qStart) * sampleRate).rounded())))
                        activateVoice(note: item.note, velocity: item.velocity, delaySamples: offset)
                    }
                } else {
                    pending[keepIdx] = item
                    keepIdx += 1
                }
            }
            pendingCount = keepIdx
        }

        // 3) Mix all active voices (sole ownership -> NEVER skips a quantum!)
        guard let pcm = pcm, let samples = samples else { return }
        // The master volume scales every voice while mixing, so a fader move reaches ringing cymbals too. A change
        // is ramped across this quantum; at a steady volume the product below is exactly the old baked-in gain.
        let volFrom = mixedVolume, volTo = renderVolume
        mixedVolume = volTo
        let volStep = (volTo - volFrom) / Float(max(1, frames))
        for vIdx in 0..<renderVoiceCount {
            guard voices[vIdx].active else { continue }
            let sample = samples[voices[vIdx].sample]
            let startOut = voices[vIdx].delaySamples
            voices[vIdx].delaySamples = 0
            if startOut >= frames { continue }

            var pos = voices[vIdx].pos
            var g = voices[vIdx].gain * volTo
            let choking = voices[vIdx].choking
            var cg = voices[vIdx].chokeGain
            let count = min(frames - startOut, sample.length - pos)
            if count <= 0 {
                voices[vIdx].active = false
                continue
            }
            let srcL = pcm + sample.left + pos, srcR = pcm + sample.right + pos
            let dstL = left + startOut, dstR = right + startOut

            if choking || volFrom != volTo {
                let decay: Float = !choking ? 1.0 : (voices[vIdx].fastFade ? fastFadeDecay : chokeDecay)
                let fadeStart = min(count, voices[vIdx].fadeStartOffset)
                voices[vIdx].fadeStartOffset = 0
                let vGain = voices[vIdx].gain
                var vol = volFrom + volStep * Float(startOut)
                for i in 0..<fadeStart {
                    let s = vGain * vol * cg
                    dstL[i] += srcL[i] * s
                    dstR[i] += srcR[i] * s
                    vol += volStep
                }
                for i in fadeStart..<count {
                    let s = vGain * vol * cg
                    dstL[i] += srcL[i] * s
                    dstR[i] += srcR[i] * s
                    cg *= decay
                    vol += volStep
                }
                pos += count
                voices[vIdx].pos = pos
                voices[vIdx].chokeGain = cg
                if pos >= sample.length || cg < 0.002 {
                    voices[vIdx].active = false
                }
            } else {
                // One pass per channel: dst += src * gain.
                vDSP_vsma(srcL, 1, &g, dstL, 1, dstL, 1, vDSP_Length(count))
                vDSP_vsma(srcR, 1, &g, dstR, 1, dstR, 1, vDSP_Length(count))
                pos += count
                voices[vIdx].pos = pos
                if pos >= sample.length {
                    voices[vIdx].active = false
                }
            }
        }
        while renderVoiceCount > Self.playingVoices && !voices[renderVoiceCount - 1].active {
            renderVoiceCount -= 1
        }
    }

    private func activateVoice(note: UInt8, velocity: UInt8, delaySamples: Int) {
        guard note < 128 else { return }
        let bank = noteSamples[Int(note)]
        guard bank.count > 0 else { return }

        // Real hi-hat choke group: Closed Hat / Pedal Hat chokes ringing Open Hat smoothly — from the sample the
        // closing hit lands on, exactly like a voice steal. The open hat keeps ringing untouched up to there.
        if note == GMDrum.closedHat || note == GMDrum.pedalHat {
            for i in 0..<renderVoiceCount where voices[i].active && voices[i].note == GMDrum.openHat && !voices[i].choking {
                // An open hat that has not sounded yet starts `delaySamples` into this quantum; one that only
                // starts AFTER the closing hit is not ringing when it lands, so it is left alone.
                let startsAt = voices[i].pos == 0 ? voices[i].delaySamples : 0
                guard startsAt <= delaySamples else { continue }
                voices[i].choking = true
                voices[i].fadeStartOffset = delaySamples - startsAt
            }
        }

        let rr = roundRobinIdx[Int(note)]
        let sample = bank.first + rr % bank.count
        roundRobinIdx[Int(note)] = (rr + 1) % bank.count

        let normVel = Float(min(127, max(1, Int(velocity)))) / 127.0
        let gain = powf(normVel, 1.55)

        var slot = -1
        var oldestPos = -1
        for i in 0..<Self.playingVoices {
            if !voices[i].active { slot = i; break }
            if voices[i].pos > oldestPos { oldestPos = voices[i].pos; slot = i }
        }
        guard slot >= 0 else { return }
        if voices[slot].active && voices[slot].pos > 0 {
            guard let tail = (Self.playingVoices..<Self.voiceCapacity).first(where: { !voices[$0].active }) else { return }
            voices[tail] = voices[slot]
            voices[tail].choking = true
            voices[tail].fastFade = true
            voices[tail].fadeStartOffset = delaySamples
            renderVoiceCount = max(renderVoiceCount, tail + 1)
        }
        voices[slot] = Voice(active: true, note: note, sample: sample, pos: 0, delaySamples: delaySamples, gain: gain, choking: false, chokeGain: 1.0, fastFade: false)
    }

    /// One decoded one-shot at the rack's sample rate (`right` is nil for a mono file).
    private struct LoadedWav {
        let left: [Float]
        let right: [Float]?
    }

    private func loadStereoWav(url: URL, targetRate: Double) -> LoadedWav? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let srcFmt = file.processingFormat
        // A zero-length or corrupt header must fail the load, not trap converting a negative frame count.
        guard file.length > 0, file.length <= Int64(UInt32.max), srcFmt.sampleRate > 0, targetRate > 0 else { return nil }
        let srcFrames = AVAudioFrameCount(file.length)
        guard let srcBuf = AVAudioPCMBuffer(pcmFormat: srcFmt, frameCapacity: srcFrames) else { return nil }
        do { try file.read(into: srcBuf) } catch { return nil }
        guard srcBuf.frameLength > 0 else { return nil }

        if abs(srcFmt.sampleRate - targetRate) < 1.0 && srcFmt.channelCount == 2 && srcFmt.commonFormat == .pcmFormatFloat32 && !srcFmt.isInterleaved {
            guard let ch = srcBuf.floatChannelData else { return nil }
            let len = Int(srcBuf.frameLength)
            return LoadedWav(left: Array(UnsafeBufferPointer(start: ch[0], count: len)),
                             right: Array(UnsafeBufferPointer(start: ch[1], count: len)))
        }
        guard let dstFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: targetRate, channels: 2, interleaved: false) else { return nil }
        var left: [Float] = [], right: [Float] = []
        let ok = convertWholeBuffer(srcBuf, to: dstFmt) { chunk in
            guard let ch = chunk.floatChannelData else { return }
            let n = Int(chunk.frameLength)
            left.append(contentsOf: UnsafeBufferPointer(start: ch[0], count: n))
            right.append(contentsOf: UnsafeBufferPointer(start: ch[1], count: n))
        }
        guard ok, !left.isEmpty else { return nil }
        return LoadedWav(left: left, right: right)
    }
}

/// Runs `source` through an `AVAudioConverter` to `format` and hands every converted chunk to `consume`.
/// One `convert` call may stop at `.haveData` with the resampler's tail still inside the converter, so this
/// keeps calling until `.endOfStream`. Returns false if the converter cannot be built or reports an error.
func convertWholeBuffer(_ source: AVAudioPCMBuffer, to format: AVAudioFormat, consume: (AVAudioPCMBuffer) -> Void) -> Bool {
    guard source.frameLength > 0, source.format.sampleRate > 0, format.sampleRate > 0,
          let converter = AVAudioConverter(from: source.format, to: format) else { return false }
    let ratio = format.sampleRate / source.format.sampleRate
    let capacity = AVAudioFrameCount(min(Double(UInt32.max / 2), Double(source.frameLength) * ratio + 4096))
    guard let chunk = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return false }
    var provided = false
    while true {
        chunk.frameLength = 0
        var err: NSError? = nil
        let status = converter.convert(to: chunk, error: &err) { _, outStatus in
            if provided {
                outStatus.pointee = .endOfStream
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return source
        }
        if status == .error || err != nil { return false }
        if chunk.frameLength > 0 { consume(chunk) }
        if status == .endOfStream || chunk.frameLength == 0 { return true }
    }
}

@_cdecl("LJRenderDrums")
func renderDrums(_ raw: UnsafeMutableRawPointer, _ timestamp: UnsafePointer<AudioTimeStamp>,
                         _ frames: UInt32, _ buffers: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
    Unmanaged<StudioDrumRack>.fromOpaque(raw)._withUnsafeGuaranteedRef { rack in
        rack.renderCallback(timestamp, frames, buffers)
    }
}
