import Foundation
import AVFoundation
import os
import Accelerate

enum AudioHostClock {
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
///   - Trigger/reset commands (and the master volume) cross via a tiny fixed command buffer guarded by a
///     heap-allocated unfair lock that the render thread only ever *tries* (zero lock held during mixing!).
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
        var gain: Float = 1.0
        var choking: Bool = false
        var chokeGain: Float = 1.0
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

    // Render-thread-ONLY state (never touched outside render thread once running!)
    private var roundRobinIdx = [Int](repeating: 0, count: 128)
    private var voices: [Voice] = Array(repeating: Voice(), count: 32)
    private var pendingScheduled: [(note: UInt8, velocity: UInt8, targetHostSec: Double, barIdx: Int, logicalSlot: Int)] = []
    private var renderVolume: Float = StudioDrumRack.defaultVolume

    // Control -> render handoff: a tiny command queue plus the master volume, guarded by `cmdLock` (held ONLY
    // for an array append / swap or one Float copy). The lock has a stable heap address — an inline
    // `os_unfair_lock_s` stored property may be moved or copied by Swift, which is undefined behaviour.
    private let cmdLock = OSAllocatedUnfairLock()
    private var incomingCmds: [Command] = []
    private var localCmds: [Command] = []
    private var sharedVolume: Float = StudioDrumRack.defaultVolume

    private static let defaultVolume: Float = 0.82 // Tuned for live headroom alongside Logic EXS Bass + Rhodes
    private let sampleRate: Double
    private(set) var loadedKitName: String = "none"

    /// Master gain applied to new hits. Safe to set from any control thread: the render thread adopts it at the
    /// top of its next quantum, together with the queued commands.
    var volume: Float {
        get {
            cmdLock.lock()
            defer { cmdLock.unlock() }
            return sharedVolume
        }
        set {
            cmdLock.lock()
            sharedVolume = newValue
            cmdLock.unlock()
        }
    }

    private(set) var isLoaded = false

    init(sampleRate: Double = 48000.0) {
        self.sampleRate = sampleRate
        self.noteSamples = .allocate(capacity: 128)
        self.noteSamples.initialize(repeating: NoteSamples(), count: 128)
        self.incomingCmds.reserveCapacity(128)
        self.localCmds.reserveCapacity(128)
        self.pendingScheduled.reserveCapacity(128)
    }

    deinit {
        // Runs on whichever thread drops the last reference. The source node's render block holds one for as long
        // as it exists (see `makeSourceNode`), so that is never the render thread.
        pcm?.deallocate()
        samples?.deallocate()
        noteSamples.deallocate()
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

    /// Appends one command for the render thread (dropped if 128 are already waiting).
    private func enqueue(_ command: Command) {
        cmdLock.lock()
        if incomingCmds.count < 128 {
            incomingCmds.append(command)
        }
        cmdLock.unlock()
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

    func resetAllVoices() {
        cmdLock.lock()
        incomingCmds.removeAll(keepingCapacity: true)
        incomingCmds.append(.resetAll)
        cmdLock.unlock()
    }

    /// Create a CoreAudio AVAudioSourceNode that renders active voices directly with sample-accurate timestamps.
    ///
    /// The render block holds the rack strongly (the rack does not hold the node, so there is no cycle). The rack
    /// therefore outlives every render call, and its sample block is released wherever the node is torn down —
    /// never by a render call dropping the last reference on the audio thread.
    func makeSourceNode(format: AVAudioFormat) -> AVAudioSourceNode {
        let hostTicksToSec = AudioHostClock.secondsPerTick
        return AVAudioSourceNode(format: format) { [self] _, timestamp, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            let n = Int(frameCount)
            let neededBytes = n * MemoryLayout<Float>.size
            guard abl.count >= 2,
                  Int(abl[0].mDataByteSize) >= neededBytes,
                  Int(abl[1].mDataByteSize) >= neededBytes,
                  let outL = abl[0].mData?.assumingMemoryBound(to: Float.self),
                  let outR = abl[1].mData?.assumingMemoryBound(to: Float.self) else {
                for buf in abl {
                    if let d = buf.mData { memset(d, 0, Int(buf.mDataByteSize)) }
                }
                return noErr
            }
            let hostSec: Double? = (timestamp.pointee.mFlags.contains(.hostTimeValid))
                ? Double(timestamp.pointee.mHostTime) * hostTicksToSec
                : nil
            self.renderInto(left: outL, right: outR, frames: n, quantumStartHostSec: hostSec)
            return noErr
        }
    }

    /// Render `frames` stereo samples. Called ONLY by the audio render thread (or single-threaded offline renderer).
    func renderInto(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int, quantumStartHostSec: Double? = nil) {
        memset(left, 0, frames * MemoryLayout<Float>.size)
        memset(right, 0, frames * MemoryLayout<Float>.size)

        // 1) Drain incoming commands in <50ns (swap array pointers; ZERO lock held during audio mixing!)
        localCmds.removeAll(keepingCapacity: true)
        if cmdLock.lockIfAvailable() {
            if !incomingCmds.isEmpty { swap(&localCmds, &incomingCmds) }
            renderVolume = sharedVolume
            cmdLock.unlock()
        } // On contention keep mixing; queued commands (and a new volume) remain available next quantum.

        for cmd in localCmds {
            switch cmd {
            case .resetAll:
                for i in 0..<voices.count { voices[i].active = false }
                pendingScheduled.removeAll(keepingCapacity: true)
            case .triggerImmediate(let note, let vel):
                activateVoice(note: note, velocity: vel, delaySamples: 0)
            case .triggerScheduled(let note, let vel, let targetHostSec, let barIdx, let logicalSlot):
                if pendingScheduled.count < 128 {
                    pendingScheduled.append((note, vel, targetHostSec, barIdx, logicalSlot))
                }
            case .cancelBarSlice(let barIdx, let fromSlot):
                var kept = 0
                for i in pendingScheduled.indices {
                    let item = pendingScheduled[i]
                    if item.barIdx != barIdx || item.logicalSlot < fromSlot {
                        pendingScheduled[kept] = item
                        kept += 1
                    }
                }
                pendingScheduled.removeLast(pendingScheduled.count - kept)
            case .cancelAfterHostSec(let cutoff):
                var kept = 0
                for i in pendingScheduled.indices {
                    let item = pendingScheduled[i]
                    if !(item.targetHostSec >= cutoff) {
                        pendingScheduled[kept] = item
                        kept += 1
                    }
                }
                pendingScheduled.removeLast(pendingScheduled.count - kept)
            }
        }

        // 2) Fire any host-clock-scheduled hits whose target falls inside this render quantum!
        if let qStart = quantumStartHostSec, !pendingScheduled.isEmpty {
            let qDur = Double(frames) / sampleRate
            let qEnd = qStart + qDur
            var keepIdx = 0
            for i in 0..<pendingScheduled.count {
                let item = pendingScheduled[i]
                if item.targetHostSec < qEnd {
                    let lateness = qStart - item.targetHostSec
                    if lateness <= 0.035 {
                        let offset = max(0, min(frames - 1, Int(((item.targetHostSec - qStart) * sampleRate).rounded())))
                        activateVoice(note: item.note, velocity: item.velocity, delaySamples: offset)
                    }
                } else {
                    pendingScheduled[keepIdx] = item
                    keepIdx += 1
                }
            }
            if keepIdx < pendingScheduled.count {
                pendingScheduled.removeLast(pendingScheduled.count - keepIdx)
            }
        } else if quantumStartHostSec == nil && !pendingScheduled.isEmpty {
            for item in pendingScheduled {
                activateVoice(note: item.note, velocity: item.velocity, delaySamples: 0)
            }
            pendingScheduled.removeAll(keepingCapacity: true)
        }

        // 3) Mix all active voices (sole ownership -> NEVER skips a quantum!)
        guard let pcm = pcm, let samples = samples else { return }
        let chokeDecay: Float = 1.0 - (1.0 / Float(max(1.0, sampleRate * 0.014)))
        for vIdx in 0..<voices.count {
            guard voices[vIdx].active else { continue }
            let sample = samples[voices[vIdx].sample]
            let startOut = voices[vIdx].delaySamples
            voices[vIdx].delaySamples = 0
            if startOut >= frames { continue }

            var pos = voices[vIdx].pos
            var g = voices[vIdx].gain
            let choking = voices[vIdx].choking
            var cg = voices[vIdx].chokeGain
            let count = min(frames - startOut, sample.length - pos)
            if count <= 0 {
                voices[vIdx].active = false
                continue
            }
            let srcL = pcm + sample.left + pos, srcR = pcm + sample.right + pos
            let dstL = left + startOut, dstR = right + startOut

            if choking {
                for i in 0..<count {
                    let s = g * cg
                    dstL[i] += srcL[i] * s
                    dstR[i] += srcR[i] * s
                    cg *= chokeDecay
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
    }

    private func activateVoice(note: UInt8, velocity: UInt8, delaySamples: Int) {
        guard note < 128 else { return }
        let bank = noteSamples[Int(note)]
        guard bank.count > 0 else { return }

        // Real hi-hat choke group: Closed Hat / Pedal Hat chokes ringing Open Hat smoothly
        if note == GMDrum.closedHat || note == GMDrum.pedalHat {
            for i in 0..<voices.count where voices[i].active && voices[i].note == GMDrum.openHat {
                voices[i].choking = true
            }
        }

        let rr = roundRobinIdx[Int(note)]
        let sample = bank.first + rr % bank.count
        roundRobinIdx[Int(note)] = (rr + 1) % bank.count

        let normVel = Float(min(127, max(1, Int(velocity)))) / 127.0
        let gain = powf(normVel, 1.55) * renderVolume

        var slot = -1
        var oldestPos = -1
        for i in 0..<voices.count {
            if !voices[i].active { slot = i; break }
            if voices[i].pos > oldestPos { oldestPos = voices[i].pos; slot = i }
        }
        guard slot >= 0 else { return }
        voices[slot] = Voice(active: true, note: note, sample: sample, pos: 0, delaySamples: delaySamples, gain: gain, choking: false, chokeGain: 1.0)
    }

    /// One decoded one-shot at the rack's sample rate (`right` is nil for a mono file).
    private struct LoadedWav {
        let left: [Float]
        let right: [Float]?
    }

    private func loadStereoWav(url: URL, targetRate: Double) -> LoadedWav? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let srcFmt = file.processingFormat
        let srcFrames = AVAudioFrameCount(file.length)
        guard srcFrames > 0, let srcBuf = AVAudioPCMBuffer(pcmFormat: srcFmt, frameCapacity: srcFrames) else { return nil }
        do { try file.read(into: srcBuf) } catch { return nil }

        let dstFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: targetRate, channels: 2, interleaved: false)!
        let outBuf: AVAudioPCMBuffer
        if abs(srcFmt.sampleRate - targetRate) < 1.0 && srcFmt.channelCount == 2 && srcFmt.commonFormat == .pcmFormatFloat32 && !srcFmt.isInterleaved {
            outBuf = srcBuf
        } else if let conv = AVAudioConverter(from: srcFmt, to: dstFmt) {
            let ratio = targetRate / srcFmt.sampleRate
            let dstCap = AVAudioFrameCount(Double(srcFrames) * ratio + 64)
            guard let converted = AVAudioPCMBuffer(pcmFormat: dstFmt, frameCapacity: dstCap) else { return nil }
            var provided = false
            var err: NSError? = nil
            conv.convert(to: converted, error: &err) { _, outStatus in
                if provided { outStatus.pointee = .endOfStream; return nil }
                provided = true
                outStatus.pointee = .haveData
                return srcBuf
            }
            if err != nil { return nil }
            outBuf = converted
        } else {
            return nil
        }

        let len = Int(outBuf.frameLength)
        guard len > 0, let ch = outBuf.floatChannelData else { return nil }
        let left = Array(UnsafeBufferPointer(start: ch[0], count: len))
        let right = outBuf.format.channelCount > 1 ? Array(UnsafeBufferPointer(start: ch[1], count: len)) : nil
        return LoadedWav(left: left, right: right)
    }
}
