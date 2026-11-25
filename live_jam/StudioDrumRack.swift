import Foundation
import AVFoundation
import os
import Synchronization
import RealtimeAudio
import Accelerate

enum AudioHostClock {
    /// Nil when the flag is clear, or set on a zero timestamp (seen while a device restarts): a zero taken at face
    /// value would put every pending hit "in the future".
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

/// The render thread solely owns voice state. Triggers, resets and the master volume cross through a fixed SPSC
/// queue and an atomic gain. All sample PCM lives in one contiguous heap block addressed by offsets: the render
/// thread touches no array storage, takes no reference counts and never allocates or frees.
final class StudioDrumRack {
    static let requiredNotes: [UInt8] = [
        GMDrum.kick, GMDrum.rim, GMDrum.snare,
        GMDrum.closedHat, GMDrum.lowTom, GMDrum.pedalHat,
        GMDrum.openHat, GMDrum.midTom, GMDrum.crash,
        GMDrum.hiTom, GMDrum.ride,
    ]

    private struct Sample {
        let left: Int
        let right: Int
        let length: Int
    }

    private struct NoteSamples {
        var first = 0
        var count = 0
    }

    private struct Voice {
        var active: Bool = false
        var note: UInt8 = 0
        var sample: Int = 0
        var pos: Int = 0
        var delaySamples: Int = 0
        var gain: Float = 1.0 // velocity only: the master volume is applied while mixing
        var choking: Bool = false
        var chokeGain: Float = 1.0
        var fadeStartOffset: Int = 0
        var fastFade: Bool = false
    }

    private enum Command {
        case triggerImmediate(note: UInt8, velocity: UInt8)
        case triggerScheduled(note: UInt8, velocity: UInt8, targetHostSec: Double, barIdx: Int, logicalSlot: Int)
        case cancelBarSlice(barIdx: Int, fromSlot: Int)
        case cancelAfterHostSec(Double)
        case resetAll
    }

    // Written once by `loadKit` before the first render, immutable afterwards: the render thread reads it unsynchronised.
    private var pcm: UnsafeMutablePointer<Float>?
    private var samples: UnsafeMutablePointer<Sample>?
    private let noteSamples: UnsafeMutablePointer<NoteSamples>

    // Render-thread-only. Fixed heap blocks, so the render path has no copy-on-write check or reallocation branch.
    private let roundRobinIdx: UnsafeMutablePointer<Int>
    private static let playingVoices = 32
    private static let voiceCapacity = playingVoices * 2
    private let voices: UnsafeMutablePointer<Voice>
    private var renderVoiceCount = playingVoices
    private struct PendingHit {
        var note: UInt8
        var velocity: UInt8
        var targetHostSec: Double
        var barIdx: Int
        var logicalSlot: Int
    }
    private static let maxPendingHits = 128
    private let pendingScheduled: UnsafeMutablePointer<PendingHit>
    private var pendingCount = 0
    /// Where the previous quantum ended: a quantum without a usable timestamp continues from here.
    private var clockContinuationHostSec: Double?
    private var mixedVolume: Float = StudioDrumRack.defaultVolume

    // Producers serialize only with each other. A slot is immutable from publication until the consumer releases
    // its tail; the two overflow cutoffs carry control commands even at capacity.
    private let producerLock = OSAllocatedUnfairLock()
    private let incomingCmds: UnsafeMutablePointer<Command>
    private let head = Atomic<Int>(0)
    private let tail = Atomic<Int>(0)
    private let resetThrough = Atomic<Int>(-1)
    private let cancelThrough = Atomic<Int>(-1)
    private let sharedVolume = Atomic<UInt32>(StudioDrumRack.defaultVolume.bitPattern)
    fileprivate let secondsPerTick = AudioHostClock.secondsPerTick

    private static let defaultVolume: Float = 0.82
    private let sampleRate: Double
    private let chokeDecay: Float // 14 ms hi-hat choke
    private let fastFadeDecay: Float // 4 ms reset / mute fade: click-free
    private(set) var loadedKitName: String = "none"

    /// Any control thread may set it: the render thread adopts it at its next quantum and ramps across that quantum.
    var volume: Float {
        get { Float(bitPattern: sharedVolume.load(ordering: .relaxed)) }
        set { sharedVolume.store(newValue.bitPattern, ordering: .relaxed) }
    }

    var isLoaded: Bool { pcm != nil }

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
        // Runs wherever the last reference drops. The source node holds one while it exists, so never on the render thread.
        pcm?.deallocate()
        samples?.deallocate()
        noteSamples.deallocate()
        roundRobinIdx.deallocate()
        voices.deallocate()
        incomingCmds.deallocate()
        pendingScheduled.deallocate()
    }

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
        return install(loaded, kitName: directory.lastPathComponent)
    }

    static let builtInAcousticKitName = "Built-in Acoustic"

    func loadBuiltInAcousticKit() -> Bool {
        guard !isLoaded else { return false }
        var loaded = [[LoadedWav]](repeating: [], count: 128)
        for (note, shots) in BuiltInAcousticKit.oneShots(sampleRate: sampleRate) {
            loaded[Int(note)] = shots
        }
        return install(loaded, kitName: Self.builtInAcousticKitName)
    }

    private func install(_ loaded: [[LoadedWav]], kitName: String) -> Bool {
        assert(!isLoaded && loaded.count == 128)
        for req in StudioDrumRack.requiredNotes {
            guard !loaded[Int(req)].isEmpty else { return false }
        }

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
        loadedKitName = kitName
        return true
    }

    private static let maxQueuedTriggers = 128
    private static let commandCapacity = maxQueuedTriggers + 64

    /// A full queue drops triggers only: a lost cancel or reset would leave retracted hits sounding as ghost notes.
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

    func trigger(note: UInt8, velocity: UInt8) {
        enqueue(.triggerImmediate(note: note, velocity: velocity))
    }

    func scheduleTrigger(note: UInt8, velocity: UInt8, atHostSec targetHostSec: Double, barIdx: Int, logicalSlot: Int) {
        enqueue(.triggerScheduled(note: note, velocity: velocity, targetHostSec: targetHostSec, barIdx: barIdx, logicalSlot: logicalSlot))
    }

    func cancelBarSlice(barIdx: Int, fromSlot: Int) {
        enqueue(.cancelBarSlice(barIdx: barIdx, fromSlot: fromSlot))
    }

    func cancelAfterHostSec(_ hostSec: Double) {
        enqueue(.cancelAfterHostSec(hostSec))
    }

    func resetAllVoices() {
        enqueue(.resetAll)
    }

    /// The node retains the rack (not the reverse), so the rack outlives every render call and is never freed on the audio thread.
    func makeSourceNode(format: AVAudioFormat) -> AVAudioSourceNode {
        LJDrumSource(format, self)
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
            if voices[i].pos == 0 { voices[i].active = false } else { voices[i].choking = true; voices[i].fastFade = true; voices[i].fadeStartOffset = 0 }
        }
    }

    /// Render thread only (or the single-threaded offline renderer).
    func renderInto(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int, quantumStartHostSec: Double? = nil) {
        memset(left, 0, frames * MemoryLayout<Float>.size)
        memset(right, 0, frames * MemoryLayout<Float>.size)

        let read = tail.load(ordering: .relaxed)
        let end = head.load(ordering: .acquiring)
        let reset = resetThrough.load(ordering: .acquiring)
        let cancel = cancelThrough.load(ordering: .acquiring)
        let targetVolume = volume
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
            // An overflowing control arrived after this slot: apply it in FIFO order before commands published later.
            if index + 1 == reset {
                releaseVoices()
                lastAppliedReset = reset
                pendingCount = 0
            } else if index + 1 == cancel { pendingCount = 0 }

        }

        tail.store(end, ordering: .releasing)

        // A quantum without a timestamp continues the clock from the previous one. Before the first timestamp, scheduled
        // hits wait: dumping them on frame 0 would play a bar of future hits as one flam.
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

        guard let pcm = pcm, let samples = samples else { return }
        // The master volume scales voices while mixing (a fader move reaches ringing cymbals), ramped across this quantum.
        let volFrom = mixedVolume, volTo = targetVolume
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

        // Choke group: a closed or pedal hat fades a ringing open hat from the sample the closing hit lands on.
        if note == GMDrum.closedHat || note == GMDrum.pedalHat {
            for i in 0..<renderVoiceCount where voices[i].active && voices[i].note == GMDrum.openHat && !voices[i].choking {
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

    fileprivate struct LoadedWav: Sendable {
        let left: [Float]
        let right: [Float]?
    }

    private func loadStereoWav(url: URL, targetRate: Double) -> LoadedWav? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let srcFmt = file.processingFormat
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

/// One `convert` call can stop at `.haveData` with the resampler's tail still inside: loop until `.endOfStream`.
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

/// Nothing here is recorded or derived from a recording: sine modes, FM operators and filtered noise with a fixed
/// seed per take, so every build renders the same kit. Runs once per sample rate, never on the render thread.
private enum BuiltInAcousticKit {
    typealias OneShot = StudioDrumRack.LoadedWav
    typealias Kit = [(note: UInt8, shots: [OneShot])]

    private static let cache = OSAllocatedUnfairLock<(sampleRate: Double, kit: Kit)?>(initialState: nil)

    static func oneShots(sampleRate: Double) -> Kit {
        cache.withLock { cached in
            if let cached, cached.sampleRate == sampleRate { return cached.kit }
            let kit = synthesise(sampleRate)
            cached = (sampleRate, kit)
            return kit
        }
    }

    private static func synthesise(_ sr: Double) -> Kit {
        [
            (GMDrum.kick, (0..<3).map { kick($0, sr) }),
            (GMDrum.rim, (0..<2).map { rim($0, sr) }),
            (GMDrum.snare, (0..<3).map { snare($0, sr) }),
            (GMDrum.closedHat, (0..<3).map { hat(.closed, $0, sr) }),
            (GMDrum.lowTom, (0..<2).map { tom(.low, $0, sr) }),
            (GMDrum.pedalHat, (0..<2).map { hat(.pedal, $0, sr) }),
            (GMDrum.openHat, (0..<2).map { hat(.open, $0, sr) }),
            (GMDrum.midTom, (0..<2).map { tom(.mid, $0, sr) }),
            (GMDrum.crash, (0..<2).map { crash($0, sr) }),
            (GMDrum.hiTom, (0..<2).map { tom(.high, $0, sr) }),
            (GMDrum.ride, (0..<3).map { ride($0, sr) }),
        ]
    }

    private static func kick(_ take: Int, _ sr: Double) -> OneShot {
        let tune = [1.0, 0.985, 1.012][take], beater = [1.0, 0.84, 1.12][take], sustain = [1.0, 1.07, 0.94][take]
        let n = Int(0.62 * sr)
        var drum = [Double](repeating: 0, count: n)
        membrane(&drum, sr, restHz: 50.5 * tune, strikeHz: 142 * tune, glide: 0.024, decay: 0.085 * sustain, gain: 1.0, attack: 0.0015)
        membrane(&drum, sr, restHz: 80 * tune, strikeHz: 176 * tune, glide: 0.014, decay: 0.045, gain: 0.30, attack: 0.001)
        ring(&drum, sr, hz: 228 * tune, decay: 0.028, gain: 0.09)
        ring(&drum, sr, hz: 396 * tune, decay: 0.016, gain: 0.045)
        for i in 0..<n { drum[i] = tanh(1.1 * drum[i]) }

        let felt = noise(Int(0.05 * sr), seed: 0x4B10 + UInt64(take),
                         [Biquad(.bandpass, hz: 2400, q: 0.8, sr), Biquad(.lowpass, hz: 6500, q: 0.707, sr)])
        strike(&drum, felt, sr, attack: 0.0004, decay: 0.004, gain: 0.34 * beater)
        ring(&drum, sr, hz: 1700, decay: 0.0035, gain: 0.16 * beater)
        ring(&drum, sr, hz: 3400, decay: 0.002, gain: 0.09 * beater)

        var out = Stereo(frames: n)
        out.add(drum, pan: 0)
        room(drum, sr, rt60: 0.28, highpassHz: 180, amount: 0.07, into: &out)
        return finish(out, peak: 0.88, sr)
    }

    private static func snare(_ take: Int, _ sr: Double) -> OneShot {
        let tune = [1.0, 0.988, 1.013][take], crack = [1.0, 0.88, 1.10][take], wireRing = [1.0, 1.10, 0.92][take]
        let n = Int(0.62 * sr)
        var head = [Double](repeating: 0, count: n)
        membrane(&head, sr, restHz: 188 * tune, strikeHz: 252 * tune, glide: 0.009, decay: 0.085, gain: 1.0, attack: 0.0005)
        membrane(&head, sr, restHz: 334 * tune, strikeHz: 424 * tune, glide: 0.007, decay: 0.055, gain: 0.55, attack: 0.0005)
        ring(&head, sr, hz: 472 * tune, decay: 0.032, gain: 0.16)
        ring(&head, sr, hz: 618 * tune, decay: 0.022, gain: 0.09)
        ring(&head, sr, hz: 905 * tune, decay: 0.012, gain: 0.06)

        var close = head
        strike(&close, noise(Int(0.02 * sr), seed: 0x5701 + UInt64(take), [Biquad(.highpass, hz: 2200, q: 0.707, sr)]),
               sr, attack: 0.0002, decay: 0.0016, gain: 0.45 * crack)

        func wires(seed: UInt64) -> [Double] {
            let broad = noise(n, seed: seed, [Biquad(.highpass, hz: 1300, q: 0.707, sr), Biquad(.lowpass, hz: 8000, q: 0.707, sr)])
            let presence = noise(n, seed: seed, [Biquad(.bandpass, hz: 3400, q: 0.9, sr)])
            return (0..<n).map { broad[$0] + 0.7 * presence[$0] }
        }
        let wireMid = wires(seed: 0x5710 + UInt64(take)), wireSide = wires(seed: 0x5720 + UInt64(take))
        var side = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / sr
            let envelope = (1 - exp(-t / 0.0018)) * (0.72 * exp(-t / 0.050) + 0.28 * exp(-t / (0.150 * wireRing)))
            let buzz = envelope * max(0, 1 + 0.45 * head[i])
            close[i] += wireMid[i] * buzz * 0.17
            side[i] = wireSide[i] * buzz * 0.06
        }

        var out = Stereo(frames: n)
        out.add(close, pan: -0.08)
        for i in 0..<n { out.left[i] += side[i]; out.right[i] -= side[i] }
        room(close, sr, rt60: 0.32, highpassHz: 250, amount: 0.16, into: &out)
        return finish(out, peak: 0.86, sr)
    }

    private static func rim(_ take: Int, _ sr: Double) -> OneShot {
        let tune = [1.0, 1.022][take], bite = [1.0, 0.86][take]
        let n = Int(0.30 * sr)
        var stick = [Double](repeating: 0, count: n)
        ring(&stick, sr, hz: 232 * tune, decay: 0.040, gain: 0.30)
        ring(&stick, sr, hz: 428 * tune, decay: 0.020, gain: 0.60)
        ring(&stick, sr, hz: 1126 * tune, decay: 0.014, gain: 0.70)
        ring(&stick, sr, hz: 1764 * tune, decay: 0.010, gain: 0.60)
        ring(&stick, sr, hz: 2590 * tune, decay: 0.007, gain: 0.60 * bite)
        ring(&stick, sr, hz: 3870 * tune, decay: 0.004, gain: 0.50 * bite)
        ring(&stick, sr, hz: 5300 * tune, decay: 0.003, gain: 0.35 * bite)
        strike(&stick, noise(Int(0.01 * sr), seed: 0x5210 + UInt64(take), [Biquad(.bandpass, hz: 5000, q: 0.7, sr)]),
               sr, attack: 0.0001, decay: 0.0009, gain: 0.90 * bite)

        var out = Stereo(frames: n)
        out.add(stick, pan: -0.10)
        room(stick, sr, rt60: 0.30, highpassHz: 300, amount: 0.15, into: &out)
        return finish(out, peak: 0.80, sr)
    }

    private enum Tom { case low, mid, high }

    private static func tom(_ which: Tom, _ take: Int, _ sr: Double) -> OneShot {
        let hz: Double, decay: Double, pan: Double, seed: UInt64
        switch which {
        case .low:  (hz, decay, pan, seed) = (82, 0.30, 0.42, 0x7010)
        case .mid:  (hz, decay, pan, seed) = (110, 0.27, 0.10, 0x7020)
        case .high: (hz, decay, pan, seed) = (147, 0.235, -0.28, 0x7030)
        }
        let note = hz * [1.0, 1.011][take], stick = [1.0, 0.86][take]
        let n = Int(1.02 * sr)
        var drum = [Double](repeating: 0, count: n)
        membrane(&drum, sr, restHz: note, strikeHz: note * 1.22, glide: 0.050, decay: decay, gain: 1.0, attack: 0.001)
        membrane(&drum, sr, restHz: note * 1.52, strikeHz: note * 1.76, glide: 0.030, decay: decay * 0.42, gain: 0.36, attack: 0.0008)
        ring(&drum, sr, hz: note * 2.14, decay: decay * 0.22, gain: 0.15)
        ring(&drum, sr, hz: note * 2.65, decay: decay * 0.15, gain: 0.08)
        ring(&drum, sr, hz: note * 3.16, decay: decay * 0.10, gain: 0.05)
        for i in 0..<n { drum[i] = tanh(1.2 * drum[i]) }

        strike(&drum, noise(Int(0.03 * sr), seed: seed + UInt64(take),
                            [Biquad(.highpass, hz: 700, q: 0.707, sr), Biquad(.lowpass, hz: 5200, q: 0.707, sr)]),
               sr, attack: 0.0003, decay: 0.0035, gain: 0.30 * stick)
        strike(&drum, noise(Int(0.08 * sr), seed: seed + 8 + UInt64(take), [Biquad(.bandpass, hz: 1800, q: 0.8, sr)]),
               sr, attack: 0.0005, decay: 0.012, gain: 0.05 * stick)

        var out = Stereo(frames: n)
        out.add(drum, pan: pan)
        room(drum, sr, rt60: 0.38, highpassHz: 150, amount: 0.15, into: &out)
        return finish(out, peak: 0.76, sr)
    }

    private enum Hat { case closed, pedal, open }

    private static func hat(_ kind: Hat, _ take: Int, _ sr: Double) -> OneShot {
        let seconds: Double, band: ClosedRange<Double>, peak: Double, seed: UInt64
        switch kind {
        case .closed: (seconds, band, peak, seed) = (0.32, 4500...15000, 0.70, 0x4810)
        case .pedal:  (seconds, band, peak, seed) = (0.26, 3600...13000, 0.64, 0x4820)
        case .open:   (seconds, band, peak, seed) = (1.60, 2800...11500, 0.74, 0x4830)
        }
        let tune = [1.0, 1.017, 0.989][take], length = [1.0, 1.22, 0.85][take]
        let n = Int(seconds * sr)
        var near = metal(n, sr, tune: tune, band: band, seed: seed + UInt64(take) * 16)
        var far = metal(n, sr, tune: tune, band: band, seed: seed + UInt64(take) * 16 + 5)
        for i in 0..<n {
            let t = Double(i) / sr
            let envelope: Double
            switch kind {
            case .closed: envelope = 0.70 * exp(-t / 0.011) + 0.30 * exp(-t / (0.048 * length))
            case .pedal:  envelope = min(1, t / 0.0015) * exp(-t / (0.020 * length))
            case .open:   envelope = 0.30 * exp(-t / 0.050) + 0.70 * exp(-t / (0.50 * length))
            }
            near[i] *= envelope
            far[i] *= envelope
        }
        if kind == .pedal {
            ring(&near, sr, hz: 410, decay: 0.010, gain: 0.10)
        } else {
            let tick = noise(Int(0.006 * sr), seed: seed + 9 + UInt64(take), [Biquad(.highpass, hz: 5000, q: 0.707, sr)])
            strike(&near, tick, sr, attack: 0.0001, decay: 0.0008, gain: 0.9)
        }
        var out = Stereo(frames: n)
        let (toLeft, toRight) = Stereo.gains(pan: -0.30)
        for i in 0..<n {
            out.left[i] = toLeft * (near[i] + 0.35 * far[i])
            out.right[i] = toRight * (far[i] + 0.35 * near[i])
        }
        return finish(out, peak: peak, sr)
    }

    private static func crash(_ take: Int, _ sr: Double) -> OneShot {
        let tune = [1.0, 1.06][take], sustain = [1.0, 0.90][take]
        let n = Int(2.6 * sr)
        var rng = Noise(seed: 0xC4A5 + UInt64(take) * 977)
        var out = Stereo(frames: n)
        for _ in 0..<80 {
            let hz = 250 * pow(6000.0 / 250, rng.unit()) * tune
            let level = (0.5 + 0.5 * rng.unit()) * min(1, hz / 700) / (1 + pow(hz / 2200, 2))
            let decay = min(1.6, max(0.20, 2.2 * pow(450 / hz, 0.55))) * sustain * (0.8 + 0.4 * rng.unit())
            let pan = (rng.unit() < 0.5 ? -1 : 1) * (0.6 + 0.4 * rng.unit())
            let twin = 1.0015 + 0.004 * rng.unit()
            ring(&out, sr, hz: hz, decay: decay, gain: level, phase: rng.unit() * 2 * .pi, pan: pan)
            ring(&out, sr, hz: hz * twin, decay: decay, gain: level * 0.7, phase: rng.unit() * 2 * .pi, pan: -pan)
        }
        out.normalise(overFirst: Int(0.25 * sr))
        for i in 0..<n {
            let bloom = 0.6 + 0.4 * (1 - exp(-Double(i) / (0.015 * sr)))
            out.left[i] *= bloom
            out.right[i] *= bloom
        }
        wash(&out, sr, seed: 0xC4B0 + UInt64(take), band: 1800...11000, settleHz: 3000, darken: 0.30, fast: 0.08, slow: 0.55 * sustain, gain: 1.1)
        let stick = noise(Int(0.04 * sr), seed: 0xC4C0 + UInt64(take), [Biquad(.highpass, hz: 1500, q: 0.707, sr)])
        var hit = [Double](repeating: 0, count: n)
        strike(&hit, stick, sr, attack: 0.0002, decay: 0.006, gain: 1.1)
        out.add(hit, pan: 0)
        out.scale(left: 1.0, right: 0.82)
        return finish(out, peak: 0.78, sr)
    }

    private static func ride(_ take: Int, _ sr: Double) -> OneShot {
        let tune = [1.0, 1.013, 0.991][take], pingLevel = [1.0, 0.90, 1.08][take]
        let n = Int(1.6 * sr)
        var rng = Noise(seed: 0x41DE + UInt64(take) * 613)
        var out = Stereo(frames: n)
        for _ in 0..<56 {
            let hz = 700 * pow(6000.0 / 700, rng.unit()) * tune
            let level = (0.5 + 0.5 * rng.unit()) * min(1, pow(hz / 2500, 1.5)) / (1 + pow(hz / 4000, 3))
            let decay = min(0.8, max(0.12, 1.1 * pow(500 / hz, 0.5))) * (0.8 + 0.4 * rng.unit())
            let pan = (rng.unit() < 0.5 ? -1 : 1) * (0.6 + 0.4 * rng.unit())
            let twin = 1.002 + 0.003 * rng.unit()
            ring(&out, sr, hz: hz, decay: decay, gain: level, phase: rng.unit() * 2 * .pi, pan: pan)
            ring(&out, sr, hz: hz * twin, decay: decay, gain: level * 0.6, phase: rng.unit() * 2 * .pi, pan: -pan)
        }
        out.normalise(overFirst: Int(0.25 * sr))
        out.scale(left: 0.22, right: 0.22)
        wash(&out, sr, seed: 0x41E0 + UInt64(take), band: 5000...15000, settleHz: 6500, darken: 0.30, fast: 0.04, slow: 0.30, gain: 0.45)

        let pingModes: [(hz: Double, decay: Double, gain: Double, pan: Double)] = [
            (3520, 0.110, 0.30, 0.9), (4710, 0.090, 0.70, -0.3), (5930, 0.075, 1.00, 0.6), (7280, 0.060, 0.90, 0.0),
            (8840, 0.050, 0.75, 0.8), (10900, 0.035, 0.55, -0.5), (12700, 0.025, 0.35, 0.4),
        ]
        for mode in pingModes {
            ring(&out, sr, hz: mode.hz * tune, decay: mode.decay, gain: mode.gain * 0.5 * pingLevel, phase: 0, pan: mode.pan)
        }
        var stick = [Double](repeating: 0, count: n)
        ring(&stick, sr, hz: 588 * tune, decay: 0.7, gain: 0.03)
        ring(&stick, sr, hz: 884 * tune, decay: 0.5, gain: 0.025)
        let tick = noise(Int(0.01 * sr), seed: 0x41F0 + UInt64(take), [Biquad(.highpass, hz: 5000, q: 0.707, sr)])
        strike(&stick, tick, sr, attack: 0.0001, decay: 0.0012, gain: 1.6 * pingLevel)
        out.add(stick, pan: 0.30)
        out.scale(left: 0.85, right: 1.0)
        return finish(out, peak: 0.72, sr)
    }

    private struct Stereo {
        var left: [Double]
        var right: [Double]

        init(frames: Int) {
            left = [Double](repeating: 0, count: frames)
            right = [Double](repeating: 0, count: frames)
        }

        static func gains(pan: Double) -> (left: Double, right: Double) {
            let angle = (max(-1, min(1, pan)) + 1) * .pi / 4
            return (cos(angle) * 2.0.squareRoot(), sin(angle) * 2.0.squareRoot())
        }

        mutating func add(_ mono: [Double], pan: Double) {
            let (toLeft, toRight) = Stereo.gains(pan: pan)
            for i in 0..<min(mono.count, left.count) {
                left[i] += mono[i] * toLeft
                right[i] += mono[i] * toRight
            }
        }

        mutating func scale(left l: Double, right r: Double) {
            for i in left.indices {
                left[i] *= l
                right[i] *= r
            }
        }

        mutating func normalise(overFirst frames: Int) {
            let count = max(1, min(frames, left.count))
            var energy = 0.0
            for i in 0..<count { energy += left[i] * left[i] + right[i] * right[i] }
            let rms = (energy / Double(2 * count)).squareRoot()
            if rms > 0 { scale(left: 1 / rms, right: 1 / rms) }
        }
    }

    private struct Noise {
        private var state: UInt64

        init(seed: UInt64) {
            state = (seed &+ 1) &* 0x9E37_79B9_7F4A_7C15
            if state == 0 { state = 0x9E37_79B9_7F4A_7C15 }
        }

        mutating func unit() -> Double {
            state ^= state >> 12
            state ^= state << 25
            state ^= state >> 27
            return Double((state &* 0x2545_F491_4F6C_DD1D) >> 11) * (1.0 / 9_007_199_254_740_992.0)
        }

        mutating func bipolar() -> Double { unit() * 2 - 1 }
    }

    private struct Biquad {
        enum Shape { case lowpass, highpass, bandpass }
        private var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0
        private var z1 = 0.0, z2 = 0.0

        init(_ shape: Shape, hz: Double, q: Double, _ sr: Double) {
            let w = 2 * Double.pi * min(hz, sr * 0.45) / sr
            let cosine = cos(w), alpha = sin(w) / (2 * q)
            let a0 = 1 + alpha
            switch shape {
            case .lowpass:
                b0 = (1 - cosine) / 2 / a0
                b1 = (1 - cosine) / a0
                b2 = b0
            case .highpass:
                b0 = (1 + cosine) / 2 / a0
                b1 = -(1 + cosine) / a0
                b2 = b0
            case .bandpass:
                b0 = alpha / a0
                b1 = 0
                b2 = -alpha / a0
            }
            a1 = -2 * cosine / a0
            a2 = (1 - alpha) / a0
        }

        mutating func process(_ x: Double) -> Double {
            let y = b0 * x + z1
            z1 = b1 * x - a1 * y + z2
            z2 = b2 * x - a2 * y
            return y
        }
    }

    private static func noise(_ count: Int, seed: UInt64, _ filters: [Biquad]) -> [Double] {
        var rng = Noise(seed: seed), chain = filters
        var out = [Double](repeating: 0, count: count)
        var energy = 0.0
        for i in 0..<count {
            var x = rng.bipolar()
            for f in chain.indices { x = chain[f].process(x) }
            out[i] = x
            energy += x * x
        }
        let rms = (energy / Double(max(1, count))).squareRoot()
        if rms > 0 { for i in 0..<count { out[i] /= rms } }
        return out
    }

    private static func strike(_ out: inout [Double], _ source: [Double], _ sr: Double, attack: Double, decay: Double, gain: Double) {
        let attackFrames = max(1.0, attack * sr), fall = exp(-1 / (decay * sr))
        var level = gain
        for i in 0..<min(source.count, out.count) {
            out[i] += source[i] * level * min(1, Double(i) / attackFrames)
            level *= fall
        }
    }

    private static func membrane(_ out: inout [Double], _ sr: Double, restHz: Double, strikeHz: Double, glide: Double,
                                 decay: Double, gain: Double, attack: Double) {
        let attackFrames = max(1.0, attack * sr)
        let glideFall = exp(-1 / (glide * sr)), fall = exp(-1 / (decay * sr))
        var phase = 0.0, bend = strikeHz - restHz, level = gain
        for i in out.indices {
            out[i] += sin(phase) * level * min(1, Double(i) / attackFrames)
            phase += 2 * .pi * (restHz + bend) / sr
            bend *= glideFall
            level *= fall
        }
    }

    /// gain · e^(-t/decay) · sin(2π·hz·t + phase) as a two-pole recursion, stopped once it is 90 dB down.
    private static func ring(_ out: inout [Double], _ sr: Double, hz: Double, decay: Double, gain: Double, phase: Double = 0) {
        guard hz < sr * 0.45 else { return }
        let w = 2 * Double.pi * hz / sr, r = exp(-1 / (decay * sr))
        let k1 = 2 * r * cos(w), k2 = r * r
        var y1 = gain * sin(phase - w) / r, y2 = gain * sin(phase - 2 * w) / (r * r)
        for i in 0..<min(out.count, Int(decay * sr * 10.4)) {
            let y = k1 * y1 - k2 * y2
            out[i] += y
            y2 = y1
            y1 = y
        }
    }

    private static func ring(_ out: inout Stereo, _ sr: Double, hz: Double, decay: Double, gain: Double, phase: Double, pan: Double) {
        guard hz < sr * 0.45 else { return }
        let (toLeft, toRight) = Stereo.gains(pan: pan)
        let w = 2 * Double.pi * hz / sr, r = exp(-1 / (decay * sr))
        let k1 = 2 * r * cos(w), k2 = r * r
        var y1 = gain * sin(phase - w) / r, y2 = gain * sin(phase - 2 * w) / (r * r)
        for i in 0..<min(out.left.count, Int(decay * sr * 10.4)) {
            let y = k1 * y1 - k2 * y2
            out.left[i] += y * toLeft
            out.right[i] += y * toRight
            y2 = y1
            y1 = y
        }
    }

    private static func metal(_ n: Int, _ sr: Double, tune: Double, band: ClosedRange<Double>, seed: UInt64) -> [Double] {
        let operators: [(hz: Double, ratio: Double, index: Double)] = [
            (1047, 1.4471, 2.8), (1481, 1.6170, 2.6), (1893, 1.3183, 2.4), (2637, 1.5279, 2.1), (3229, 1.7093, 1.8), (4183, 1.4142, 1.5),
        ]
        var rng = Noise(seed: seed)
        var out = [Double](repeating: 0, count: n)
        let jitter = 0.34 * (48000 / sr).squareRoot()
        for op in operators {
            let carrierStep = 2 * Double.pi * op.hz * tune / sr, modulatorStep = carrierStep * op.ratio
            var carrier = rng.unit() * 2 * .pi, modulator = rng.unit() * 2 * .pi
            for i in 0..<n {
                out[i] += sin(carrier + op.index * sin(modulator))
                carrier += carrierStep + jitter * rng.bipolar()
                modulator += modulatorStep
            }
        }
        let air = noise(n, seed: seed + 3, [Biquad(.highpass, hz: 6000, q: 0.707, sr)])
        var first = Biquad(.highpass, hz: band.lowerBound, q: 0.8, sr), second = Biquad(.highpass, hz: band.lowerBound * 0.6, q: 0.6, sr)
        var top = Biquad(.lowpass, hz: band.upperBound, q: 0.707, sr)
        var energy = 0.0
        for i in 0..<n {
            let y = top.process(second.process(first.process(out[i] * 0.4 + air[i] * 0.5)))
            out[i] = y
            energy += y * y
        }
        let rms = (energy / Double(max(1, n))).squareRoot()
        if rms > 0 { for i in 0..<n { out[i] /= rms } }
        return out
    }

    private static func wash(_ out: inout Stereo, _ sr: Double, seed: UInt64, band: ClosedRange<Double>, settleHz: Double, darken: Double,
                             fast: Double, slow: Double, gain: Double) {
        let n = out.left.count
        for channel in 0..<2 {
            let hiss = noise(n, seed: seed + UInt64(channel) * 31, [Biquad(.highpass, hz: band.lowerBound, q: 0.707, sr)])
            let shimmerPhase = Double(channel) * 1.9
            var pole = 0.0, first = 0.0, second = 0.0
            for i in 0..<n {
                let t = Double(i) / sr
                if i % 32 == 0 {
                    let edge = min(sr * 0.45, settleHz + (band.upperBound - settleHz) * exp(-t / darken))
                    pole = 1 - exp(-2 * .pi * edge / sr)
                }
                first += (hiss[i] - first) * pole
                second += (first - second) * pole
                let envelope = (1 - exp(-t / 0.003)) * (0.5 * exp(-t / fast) + 0.5 * exp(-t / slow))
                let y = second * envelope * (1 + 0.12 * sin(2 * .pi * 2.7 * t + shimmerPhase)) * gain
                if channel == 0 { out.left[i] += y } else { out.right[i] += y }
            }
        }
    }

    private static func room(_ dry: [Double], _ sr: Double, rt60: Double, highpassHz: Double, amount: Double, into out: inout Stereo) {
        let combMs: [[Double]] = [[9.7, 11.9, 13.3, 15.1, 17.9, 20.3], [10.3, 12.7, 14.3, 16.3, 18.7, 21.1]]
        let allpassMs: [[Double]] = [[4.1, 1.3], [4.7, 1.5]]
        var dryEnergy = 0.0
        for x in dry { dryEnergy += x * x }
        for channel in 0..<2 {
            var wet = [Double](repeating: 0, count: dry.count)
            for ms in combMs[channel] {
                let length = max(1, Int(ms * 0.001 * sr))
                let feedback = pow(10, -3 * ms * 0.001 / rt60)
                var line = [Double](repeating: 0, count: length), at = 0, damped = 0.0
                for i in dry.indices {
                    let y = line[at]
                    damped = y * 0.62 + damped * 0.38
                    line[at] = dry[i] + damped * feedback
                    at = at + 1 == length ? 0 : at + 1
                    wet[i] += y
                }
            }
            for ms in allpassMs[channel] {
                let length = max(1, Int(ms * 0.001 * sr))
                var line = [Double](repeating: 0, count: length), at = 0
                for i in wet.indices {
                    let delayed = line[at]
                    let fed = wet[i] + delayed * 0.5
                    line[at] = fed
                    at = at + 1 == length ? 0 : at + 1
                    wet[i] = delayed - fed * 0.5
                }
            }
            var highpass = Biquad(.highpass, hz: highpassHz, q: 0.707, sr), lowpass = Biquad(.lowpass, hz: 7000, q: 0.707, sr)
            var wetEnergy = 0.0
            for i in wet.indices {
                wet[i] = lowpass.process(highpass.process(wet[i]))
                wetEnergy += wet[i] * wet[i]
            }
            guard wetEnergy > 0 else { continue }
            let level = amount * (dryEnergy / wetEnergy).squareRoot()
            for i in wet.indices {
                if channel == 0 { out.left[i] += wet[i] * level } else { out.right[i] += wet[i] * level }
            }
        }
    }

    private static func finish(_ sound: Stereo, peak: Double, _ sr: Double) -> OneShot {
        let n = sound.left.count
        let fade = max(1, min(n, Int(0.015 * sr)))
        var top = 1e-12
        for i in 0..<n { top = max(top, abs(sound.left[i]), abs(sound.right[i])) }
        let scale = peak / top
        var left = [Float](repeating: 0, count: n), right = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let tail = i >= n - fade ? Double(n - 1 - i) / Double(fade) : 1
            left[i] = Float(sound.left[i] * scale * tail)
            right[i] = Float(sound.right[i] * scale * tail)
        }
        return OneShot(left: left, right: right)
    }
}
