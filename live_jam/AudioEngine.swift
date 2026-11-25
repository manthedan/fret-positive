import Foundation
import AVFoundation
import CoreAudio
import AudioToolbox
import Accelerate
import os
import Synchronization
import RealtimeAudio

// MARK: - Audio Device Inspection & Smart Bluetooth-Mic Avoidance

struct AudioDeviceInfo {
    let outputName: String
    let isBluetooth: Bool
    let defaultOffsetSec: Double
}

struct AudioInputDeviceInfo: Identifiable, Hashable {
    let id: AudioDeviceID
    let name: String
    let isBluetooth: Bool
    let isBuiltIn: Bool
    let isVirtual: Bool
    let isHardwareInterface: Bool
    let isSystemDefault: Bool
    var channelCount: Int = 1
}

private func getAudioDeviceName(_ deviceID: AudioDeviceID) -> String {
    var nameRef: Unmanaged<CFString>? = nil
    var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    var nameAddr = AudioObjectPropertyAddress(
        mSelector: kAudioObjectPropertyName,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    let status = withUnsafeMutablePointer(to: &nameRef) { ptr in
        AudioObjectGetPropertyData(deviceID, &nameAddr, 0, nil, &nameSize, ptr)
    }
    if status == noErr, let name = nameRef?.takeRetainedValue() as String? { return name }
    return "Audio Device \(deviceID)"
}

private func getAudioDeviceTransport(_ deviceID: AudioDeviceID) -> UInt32 {
    var transport: UInt32 = 0
    var tSize = UInt32(MemoryLayout<UInt32>.size)
    var tAddr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyTransportType,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    if AudioObjectGetPropertyData(deviceID, &tAddr, 0, nil, &tSize, &transport) == noErr {
        return transport
    }
    return 0
}

private func getAudioDeviceInputChannelCount(_ deviceID: AudioDeviceID) -> Int {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyStreamConfiguration,
        mScope: kAudioDevicePropertyScopeInput,
        mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr, size > 0 else {
        return 0
    }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
    defer { raw.deallocate() }
    let listPtr = raw.assumingMemoryBound(to: AudioBufferList.self)
    guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, listPtr) == noErr else {
        return 0
    }
    let buffers = UnsafeMutableAudioBufferListPointer(listPtr)
    return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
}

func getDefaultOutputDeviceID() -> AudioDeviceID {
    var deviceID = AudioDeviceID(0)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    _ = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID)
    return deviceID
}

/// A device's CoreAudio UID: its identity across re-plugs and reboots. Neither the `AudioDeviceID` (reassigned
/// on every connection) nor the name (two interfaces can share one) identifies a route.
func audioDeviceUID(_ deviceID: AudioDeviceID) -> String? {
    var uidRef: Unmanaged<CFString>? = nil
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDeviceUID,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    let status = withUnsafeMutablePointer(to: &uidRef) { ptr in
        AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, ptr)
    }
    guard status == noErr else { return nil }
    return uidRef?.takeRetainedValue() as String?
}

func getDefaultInputDeviceID() -> AudioDeviceID {
    var deviceID = AudioDeviceID(0)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultInputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    _ = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID)
    return deviceID
}

func listAudioInputDevices() -> [AudioInputDeviceInfo] {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr, size > 0 else {
        return []
    }
    let count = Int(size) / MemoryLayout<AudioDeviceID>.size
    var ids = [AudioDeviceID](repeating: 0, count: count)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
        return []
    }
    let defaultIn = getDefaultInputDeviceID()
    var result: [AudioInputDeviceInfo] = []
    for devID in ids {
        let channels = getAudioDeviceInputChannelCount(devID)
        guard channels > 0 else { continue }
        let name = getAudioDeviceName(devID)
        let tr = getAudioDeviceTransport(devID)
        let isBT = (tr == kAudioDeviceTransportTypeBluetooth || tr == kAudioDeviceTransportTypeBluetoothLE)
        let isBuiltIn = (tr == kAudioDeviceTransportTypeBuiltIn)
        let isVirt = (tr == kAudioDeviceTransportTypeVirtual || tr == kAudioDeviceTransportTypeAggregate)
        let isHW = (tr == kAudioDeviceTransportTypeUSB || tr == kAudioDeviceTransportTypeThunderbolt ||
                    tr == kAudioDeviceTransportTypeFireWire || tr == kAudioDeviceTransportTypePCI)
        result.append(AudioInputDeviceInfo(
            id: devID,
            name: name,
            isBluetooth: isBT,
            isBuiltIn: isBuiltIn,
            isVirtual: isVirt,
            isHardwareInterface: isHW,
            isSystemDefault: devID == defaultIn, channelCount: channels
        ))
    }
    return result
}

/// Smart input resolver: if Auto (`requestedID == nil`) and the System Default Input is Bluetooth (e.g. AirPods),
/// automatically routes mic capture to a USB/Thunderbolt audio interface or the Mac's Built-In Microphone
/// so AirPods stay in full 48 kHz hi-fi stereo A2DP output instead of degrading to 16 kHz mono HFP!
func resolvePreferredInputDevice(
    devices: [AudioInputDeviceInfo] = listAudioInputDevices(),
    requestedID: AudioDeviceID? = nil
) -> (selected: AudioInputDeviceInfo?, avoidedBluetoothName: String?) {
    if let req = requestedID, let match = devices.first(where: { $0.id == req }) {
        return (match, nil)
    }
    let sysDefault = devices.first(where: { $0.isSystemDefault })
    if let def = sysDefault, !def.isBluetooth {
        return (def, nil)
    }
    let avoidedName = sysDefault?.isBluetooth == true ? sysDefault?.name : nil
    // Prefer external USB/Thunderbolt interface -> Built-In Mac mic -> any non-BT non-virtual mic -> fallback
    if let hw = devices.first(where: { $0.isHardwareInterface && !$0.isBluetooth && !$0.isVirtual }) {
        return (hw, avoidedName)
    }
    if let builtIn = devices.first(where: { $0.isBuiltIn && !$0.isBluetooth }) {
        return (builtIn, avoidedName)
    }
    if let nonBT = devices.first(where: { !$0.isBluetooth && !$0.isVirtual }) {
        return (nonBT, avoidedName)
    }
    return (sysDefault ?? devices.first, nil)
}

func inspectDefaultOutputDevice() -> AudioDeviceInfo {
    var deviceID = AudioDeviceID(0)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var name = "Default Output"
    var isBT = false
    if AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID) == noErr {
        name = getAudioDeviceName(deviceID)
        let tr = getAudioDeviceTransport(deviceID)
        isBT = (tr == kAudioDeviceTransportTypeBluetooth || tr == kAudioDeviceTransportTypeBluetoothLE)
    }
    return AudioDeviceInfo(outputName: name, isBluetooth: isBT, defaultOffsetSec: isBT ? 0.145 : 0.015)
}

enum MicPermission {
    case authorized, notDetermined, denied, restricted
}

/// Non-blocking snapshot of the microphone privacy (TCC) state.
func currentMicPermission() -> MicPermission {
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized: return .authorized
    case .notDetermined: return .notDetermined
    case .restricted: return .restricted
    default: return .denied
    }
}

/// `.denied` is something the player can fix in System Settings; `.restricted` (parental controls, a
/// device-management profile) is not, so the two get different words.
func micPermissionBlockedMessage(_ permission: MicPermission) -> String {
    permission == .restricted
        ? "Microphone access is restricted on this Mac (Screen Time or a device-management profile), so the band can't hear you."
        : "Microphone access is turned off. Enable it in System Settings -> Privacy & Security -> Microphone."
}

/// Waits for the answer to a permission request without ever being un-interruptible: `cancelCheck` is polled
/// every `pollSec`, so Ctrl-C / SIGTERM during the first-launch macOS prompt ends the wait instead of hanging
/// the process until the player clicks. Returns nil when cancelled; a late answer is then simply dropped.
func awaitPermissionDecision(
    pollSec: Double = 0.05,
    cancelCheck: (() -> Bool)?,
    request: (@escaping @Sendable (Bool) -> Void) -> Void
) -> Bool? {
    let sem = DispatchSemaphore(value: 0)
    let granted = Atomic<Bool>(false)
    request { ok in
        granted.store(ok, ordering: .releasing)
        sem.signal()
    }
    while sem.wait(timeout: .now() + pollSec) == .timedOut {
        if cancelCheck?() == true { return nil }
    }
    return granted.load(ordering: .acquiring)
}

/// True when the microphone may be used. On first launch this shows the macOS prompt and waits for the answer;
/// nil means `cancelCheck` fired (a shutdown signal) while the prompt was still up.
func checkMicrophoneAuthorized(cancelCheck: (() -> Bool)? = nil) -> Bool? {
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized:
        return true
    case .notDetermined:
        return awaitPermissionDecision(cancelCheck: cancelCheck) { answer in
            AVCaptureDevice.requestAccess(for: .audio) { answer($0) }
        }
    default:
        return false
    }
}

func makeApplePeakLimiter() -> AVAudioUnitEffect {
    let desc = AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: kAudioUnitSubType_PeakLimiter,
        componentManufacturer: kAudioUnitManufacturer_Apple,
        componentFlags: 0,
        componentFlagsMask: 0
    )
    return AVAudioUnitEffect(audioComponentDescription: desc)
}

func makeBusGlueCompressor() -> AVAudioUnitEffect {
    let desc = AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: kAudioUnitSubType_DynamicsProcessor,
        componentManufacturer: kAudioUnitManufacturer_Apple,
        componentFlags: 0,
        componentFlagsMask: 0
    )
    let unit = AVAudioUnitEffect(audioComponentDescription: desc)
    // Gentle 2.5:1 studio bus glue: preserves drum punch (12ms attack) while gelling kit + bass + keys
    AudioUnitSetParameter(unit.audioUnit, kDynamicsProcessorParam_Threshold, kAudioUnitScope_Global, 0, -12.0, 0)
    AudioUnitSetParameter(unit.audioUnit, kDynamicsProcessorParam_HeadRoom, kAudioUnitScope_Global, 0, 6.0, 0)
    AudioUnitSetParameter(unit.audioUnit, kDynamicsProcessorParam_AttackTime, kAudioUnitScope_Global, 0, 0.012, 0)
    AudioUnitSetParameter(unit.audioUnit, kDynamicsProcessorParam_ReleaseTime, kAudioUnitScope_Global, 0, 0.090, 0)
    AudioUnitSetParameter(unit.audioUnit, kDynamicsProcessorParam_OverallGain, kAudioUnitScope_Global, 0, 2.0, 0)
    return unit
}

func makeMasterStudioEQ() -> AVAudioUnitEQ {
    let eq = AVAudioUnitEQ(numberOfBands: 3)
    // Band 0: warm low-end shelf (+1.8 dB @ 85 Hz)
    eq.bands[0].filterType = .lowShelf
    eq.bands[0].frequency = 85.0
    eq.bands[0].gain = 1.8
    eq.bands[0].bypass = false
    // Band 1: gentle low-mid mud carve (-1.5 dB @ 340 Hz)
    eq.bands[1].filterType = .parametric
    eq.bands[1].frequency = 340.0
    eq.bands[1].bandwidth = 1.1
    eq.bands[1].gain = -1.5
    eq.bands[1].bypass = false
    // Band 2: crisp studio cymbal/air shelf (+2.0 dB @ 9 kHz)
    eq.bands[2].filterType = .highShelf
    eq.bands[2].frequency = 9000.0
    eq.bands[2].gain = 2.0
    eq.bands[2].bypass = false
    return eq
}

func makeRhodesEQ() -> AVAudioUnitEQ {
    let eq = AVAudioUnitEQ(numberOfBands: 2)
    // Keep Rhodes out of the bass's low-end pocket + add warm bell shimmer
    eq.bands[0].filterType = .highPass
    eq.bands[0].frequency = 150.0
    eq.bands[0].bypass = false
    eq.bands[1].filterType = .parametric
    eq.bands[1].frequency = 3200.0
    eq.bands[1].bandwidth = 1.4
    eq.bands[1].gain = 2.5
    eq.bands[1].bypass = false
    return eq
}

// MARK: - Queued MIDI Action (Tagged with Logical Bar + Slot for Exact Cancellation!)

private struct QueuedAction {
    let noteId: UInt64
    let barIdx: Int
    let logicalSlot: Int
    var timeSec: Double
    let track: String
    let isNoteOn: Bool
    let note: UInt8
    let vel: UInt8
}

// MARK: - Real-Time Lock-Free SPSC Audio Capture Ring Buffer (Zero Allocations on Audio I/O Thread!)

/// Single-producer / single-consumer ring of mono Float32 samples.
///
/// The producer publishes PCM and its callback descriptors together with a release store. A drain
/// combines contiguous callbacks, but stops at a gap so losses remain attached to the right sample.
/// Capture selects one active input at unity gain across all available channels.
enum MicSampleFormat {
    case float32, int16, int32
}

final class RealtimeMicRingBuffer: @unchecked Sendable {
    /// How long the auto-selected channel is held before another live channel may take over.
    static let channelHoldSec = 1.5
    private var activeChannel = 0 // producer only
    /// Frames the auto-selector keeps its channel after a switch. Set before the producer starts.
    private var channelHoldFrames: Int
    private var framesSinceChannelSwitch = Int.max / 2 // producer only; "long ago", so the first pick is instant
    let selectedChannel: Int?
    private struct Block {
        var end: Int
        var hostEnd: Double
        var cumulativeDrops: Int
    }
    private let blocks: UnsafeMutablePointer<Block>
    private var nextBlock = 0 // consumer only
    private var written = 0 // producer only
    private var expectedNextSampleTime: Double? // producer only
    private var lastHostEndSec: Double?         // producer only: where the previous callback ended on the host clock
    /// A device sample-time step this far past the expected frame is a hole (a one-frame gap is 1.0).
    static let sampleTimeGapFrames = 0.5
    /// Without device sample times, only a host-clock hole longer than this — and longer than three
    /// callbacks — is a loss. Scheduling jitter and clock drift stay far below it.
    static let hostGapFloorSec = 0.045
    private let accepting = Atomic<Bool>(true)
    private let pushing = Atomic<Bool>(false)
    private var lastDrainedDropCount = 0 // consumer only
    let capacity: Int
    private let mask: Int
    private let storage: UnsafeMutablePointer<Float>
    private let published = Atomic<Int>(0) // count of fully initialized block descriptors
    private let consumed = Atomic<Int>(0)
    private var dropping = false   // producer-only: the ring overflowed and has not been drained empty since
    /// Frames the producer had to drop because the consumer stalled (diagnostics; either side may read).
    let droppedFrames = Atomic<Int>(0)

    init(capacity: Int = 65536, selectedChannel: Int? = nil, channelHoldFrames: Int = 72_000) {
        self.selectedChannel = selectedChannel
        self.channelHoldFrames = max(0, channelHoldFrames)
        precondition(capacity > 0 && capacity & (capacity - 1) == 0, "RealtimeMicRingBuffer capacity must be a power of two")
        self.capacity = capacity
        self.mask = capacity - 1
        self.blocks = .allocate(capacity: capacity)
        self.blocks.initialize(repeating: Block(end: 0, hostEnd: 0, cumulativeDrops: 0), count: capacity)
        self.storage = .allocate(capacity: capacity)
        self.storage.initialize(repeating: 0, count: capacity)
    }

    deinit {
        blocks.deinitialize(count: capacity)
        blocks.deallocate()
        storage.deinitialize(count: capacity)
        storage.deallocate()
    }

    /// Discards everything buffered. Consumer-only. The caller must serialize reset with drain on the session queue.
    func reset() {
        let end = published.load(ordering: .acquiring)
        if end > 0 {
            let last = blocks[(end - 1) & mask]
            nextBlock = end
            lastDrainedDropCount = last.cumulativeDrops
            consumed.store(last.end, ordering: .releasing)
        }
    }

    /// The producer never waits. Stop waits only for a bounded memory copy already in progress,
    /// before freezing the final drain. No CoreAudio operation is required to reach this barrier.
    func finishProducing() {
        accepting.store(false, ordering: .sequentiallyConsistent)
        while pushing.load(ordering: .sequentiallyConsistent) { sched_yield() }
    }

    /// Sizes the auto-selector's dwell for the capture rate. Call ONLY before the producer starts pushing.
    func setChannelHold(sampleRate: Double) {
        channelHoldFrames = max(0, Int((Self.channelHoldSec * max(0, sampleRate)).rounded()))
    }

    /// Frames dropped since the newest buffered run began: an overrun still in progress that no drain has
    /// reported (or ever will, if capture stops now). Consumer side; call after the final drain of a take.
    var unreportedDroppedFrames: Int {
        max(0, droppedFrames.load(ordering: .relaxed) - lastDrainedDropCount)
    }

    /// Real-time audio I/O thread producer: lock-free SPSC, ZERO allocations, ZERO Objective-C/Dispatch calls!
    ///
    /// Every frame the device advertised and this ring did not store is counted in `droppedFrames`, and the
    /// count rides on the next stored block so the consumer can pad the hole exactly where it happened:
    ///  - a step in the device's own sample time (`sampleTime`), down to a single frame;
    ///  - with no sample time, a hole in the host clock (needs `sampleRate`) too long to be jitter;
    ///  - a callback whose buffers cannot hold the frames it advertises (no buffer, no data, too few bytes).
    func push(
        audioBufferList: UnsafePointer<AudioBufferList>,
        frameCount: Int,
        endHostSec: Double,
        isInterleaved: Bool,
        channelCount: Int,
        format: MicSampleFormat = .float32,
        sampleTime: Double = 0, sampleTimeValid: Bool = false,
        sampleRate: Double = 0
    ) {
        guard accepting.load(ordering: .acquiring) else { return }
        pushing.store(true, ordering: .sequentiallyConsistent)
        defer { pushing.store(false, ordering: .sequentiallyConsistent) }
        guard accepting.load(ordering: .sequentiallyConsistent), frameCount > 0 else { return }

        // 1) What went missing BEFORE this callback, on the best clock it carries.
        let haveSampleTime = sampleTimeValid && sampleTime.isFinite
        var lost = 0.0
        if haveSampleTime, let expectedNextSampleTime {
            let gap = sampleTime - expectedNextSampleTime
            if gap >= Self.sampleTimeGapFrames { lost = gap }
        } else if sampleRate > 0, endHostSec.isFinite, let lastHostEndSec {
            let blockSec = Double(frameCount) / sampleRate
            let hole = endHostSec - blockSec - lastHostEndSec
            if hole > max(Self.hostGapFloorSec, blockSec * 3.0) { lost = hole * sampleRate }
        }
        if lost > 0 {
            droppedFrames.wrappingAdd(Int(min(lost, Double(Int32.max)).rounded()), ordering: .relaxed)
        }

        // 2) Can this callback's buffers really hold `frameCount` frames? Decided before either clock moves on.
        let abl = LJBuffers(audioBufferList)
        let buffers = Int(audioBufferList.pointee.mNumberBuffers)
        let channels = max(1, channelCount)
        let bytesPerSample = format == .int16 ? MemoryLayout<Int16>.size : MemoryLayout<Float>.size
        // Either one buffer of interleaved frames, or one mono buffer per channel.
        let planar = !isInterleaved
        let strideStep = planar ? 1 : channels
        let inputCount = planar ? min(channels, buffers) : channels
        var readable = buffers > 0
        if let pinned = selectedChannel, !(0..<inputCount).contains(pinned) {
            // Never silently record a different channel when the player pinned a specific input.
            readable = false
        }
        if readable {
            for c in 0..<(planar ? inputCount : 1) {
                // Divide the available bytes first so malformed counts cannot overflow a byte-size product.
                if abl[c].mData == nil || frameCount > Int(abl[c].mDataByteSize) / bytesPerSample / strideStep {
                    readable = false
                }
            }
        }

        // 3) Both clocks now stand at the end of this callback, whether or not its audio can be kept: the
        //    frames it advertised are accounted for exactly once, here or (when unreadable) as a drop.
        expectedNextSampleTime = haveSampleTime ? sampleTime + Double(frameCount) : nil
        if endHostSec.isFinite { lastHostEndSec = endHostSec }
        guard readable else {
            droppedFrames.wrappingAdd(frameCount, ordering: .relaxed)
            return
        }

        let used = written - consumed.load(ordering: .acquiring)
        if dropping {
            guard used == 0 else {
                droppedFrames.wrappingAdd(frameCount, ordering: .relaxed)
                return
            }
            dropping = false
        }
        guard frameCount <= capacity - used else {
            dropping = true
            droppedFrames.wrappingAdd(frameCount, ordering: .relaxed)
            return
        }

        switch format {
        case .float32:
            capture(Float.self, abl, strideStep, inputCount, frameCount, written, scale: 1) { $0 }
        case .int16:
            capture(Int16.self, abl, strideStep, inputCount, frameCount, written, scale: 1 / 32768) { Float($0) }
        case .int32:
            capture(Int32.self, abl, strideStep, inputCount, frameCount, written, scale: 1 / 2147483648) { Float($0) }
        }
        written += frameCount
        let index = published.load(ordering: .relaxed)
        blocks[index & mask] = Block(end: written, hostEnd: endHostSec, cumulativeDrops: droppedFrames.load(ordering: .relaxed))
        published.store(index + 1, ordering: .releasing)
    }

    @inline(__always)
    private func capture<T>(_ type: T.Type, _ abl: UnsafePointer<AudioBuffer>, _ stride: Int,
                            _ channels: Int, _ frames: Int, _ written: Int, scale: Float, convert: (T) -> Float) {
        func source(_ channel: Int) -> UnsafeMutablePointer<T> {
            abl[stride == 1 ? channel : 0].mData.unsafelyUnwrapped.assumingMemoryBound(to: T.self)
                + (stride == 1 ? 0 : channel)
        }
        activeChannel = min(activeChannel, channels - 1)
        if let selectedChannel, (0..<channels).contains(selectedChannel) {
            activeChannel = selectedChannel
        } else if channels > 1 {
            var currentPeak: Float = 0, bestPeak: Float = 0
            var best = activeChannel
            for c in 0..<channels {
                let src = source(c)
                var peak: Float = 0
                for i in 0..<frames { peak = max(peak, abs(convert(src[i * stride]))) }
                if c == activeChannel { currentPeak = peak }
                if peak > bestPeak { bestPeak = peak; best = c }
            }
            if bestPeak > currentPeak * 1.5 && bestPeak * scale > 0.002 {
                // Two live inputs (a stereo interface, a room mic beside a DI) trade the louder peak from
                // buffer to buffer. Hold the chosen one for ~1.5 s so the take does not flap between them —
                // but move at once on the first pick, or when the held channel has gone silent.
                let currentSilent = currentPeak * scale <= 0.002
                if currentSilent || framesSinceChannelSwitch >= channelHoldFrames {
                    activeChannel = best
                    framesSinceChannelSwitch = 0
                }
            }
            framesSinceChannelSwitch = min(framesSinceChannelSwitch + frames, Int.max / 2)
        }
        let src = source(activeChannel)
        if T.self == Float.self && stride == 1 {
            let start = written & mask
            let first = min(frames, capacity - start)
            memcpy(storage + start, src, first * MemoryLayout<Float>.stride)
            memcpy(storage, src + first, (frames - first) * MemoryLayout<Float>.stride)
        } else {
            for i in 0..<frames { storage[(written + i) & mask] = convert(src[i * stride]) * scale }
        }
    }

    /// Consumer on `sessionQueue`: moves up to `out.count` of the oldest buffered samples into `out` and returns
    /// the host timestamp, count and whether this run begins after dropped frames. Never blocks, never allocates. Hand it a buffer of `capacity` samples to take
    /// everything in one call.
    func drain(into out: UnsafeMutableBufferPointer<Float>, sampleRate: Double) -> (startHostSec: Double, count: Int, dropped: Int) {
        let end = published.load(ordering: .acquiring)
        let read = consumed.load(ordering: .relaxed)
        guard nextBlock < end, !out.isEmpty, let dst = out.baseAddress else { return (0, 0, 0) }
        var block = blocks[nextBlock & mask]
        let drops = block.cumulativeDrops - lastDrainedDropCount
        lastDrainedDropCount = block.cumulativeDrops
        while block.end - read <= out.count {
            nextBlock += 1
            if nextBlock == end || block.end - read == out.count { break }
            let next = blocks[nextBlock & mask]
            if next.cumulativeDrops != block.cumulativeDrops { break }
            block = next
        }
        let available = block.end - read
        let n = min(available, out.count)

        let start = read & mask
        let firstPart = min(n, capacity - start)
        dst.update(from: storage + start, count: firstPart)
        (dst + firstPart).update(from: storage, count: n - firstPart)
        consumed.store(read + n, ordering: .releasing)
        return (block.hostEnd - Double(available) / max(1, sampleRate), n, drops)
    }
}

/// The sink node owns this immutable context for the entire lifetime of its native block.
final class MicSinkState {
    let ring: RealtimeMicRingBuffer
    let rate: Double
    let interleaved: Bool
    let channels: Int
    let tick = AudioHostClock.secondsPerTick

    init(ring: RealtimeMicRingBuffer, rate: Double, interleaved: Bool, channels: Int) {
        self.ring = ring
        self.rate = rate
        self.interleaved = interleaved
        self.channels = channels
    }
}

@_cdecl("LJCaptureMic")
func captureMic(_ raw: UnsafeMutableRawPointer, _ timestamp: UnsafePointer<AudioTimeStamp>,
                _ frames: UInt32, _ buffers: UnsafePointer<AudioBufferList>) -> OSStatus {
    Unmanaged<MicSinkState>.fromOpaque(raw)._withUnsafeGuaranteedRef { state in
        let ts = timestamp.pointee
        let host = AudioHostClock.hostSeconds(flags: ts.mFlags, hostTime: ts.mHostTime, secondsPerTick: state.tick)
        let end = host.map { $0 + Double(frames) / state.rate } ?? (Double(mach_absolute_time()) * state.tick)
        state.ring.push(audioBufferList: buffers, frameCount: Int(frames), endHostSec: end,
                        isInterleaved: state.interleaved, channelCount: state.channels,
                        sampleTime: ts.mSampleTime, sampleTimeValid: ts.mFlags.contains(.sampleTimeValid),
                        sampleRate: state.rate)
        return 0
    }
}

/// Replaces NaN / ±Inf samples (a misbehaving driver or plug-in) with silence so they can never poison the
/// analysis filters or the recording. Returns how many samples were replaced.
@discardableResult
func sanitizeNonFiniteSamples(_ samples: UnsafeMutableBufferPointer<Float>) -> Int {
    var replaced = 0
    for i in samples.indices where !samples[i].isFinite {
        samples[i] = 0
        replaced += 1
    }
    return replaced
}

/// One capture gap on the tracker's timeline: the silence inserted into the take by this gap and every one
/// before it, and the tracker time (delivered samples, gap-free) the gap fell at.
struct GapShift: Equatable, Sendable {
    let trackerTimeSec: Double
    let cumulativeSilenceSec: Double
}

/// Puts tracker times on the take's timeline — the one `mic_dry.wav` is written on.
///
/// The tracker counts the samples it was fed, so its clock has no gaps; the WAV is padded with silence across
/// every capture gap. A tracker time therefore moves by the silence inserted AT OR BEFORE it, and only that:
/// a note the tracker confirms just after a gap, but dates (its `onsetSec`) just before it, stays before the
/// silence instead of being pushed into it.
struct TakeTimelineMap: Equatable, Sendable {
    /// Where tracker time 0 (the first analysed sample) sits on the take.
    let streamOffsetSec: Double
    /// Silence from gaps too old to be listed any more.
    var floorSilenceSec = 0.0
    /// In time order; `cumulativeSilenceSec` never decreases.
    var gaps: [GapShift] = []

    func silenceInserted(atOrBefore trackerSec: Double) -> Double {
        var silence = floorSilenceSec
        for gap in gaps {
            guard gap.trackerTimeSec <= trackerSec else { break }
            silence = gap.cumulativeSilenceSec
        }
        return silence
    }

    func takeSeconds(_ trackerSec: Double) -> Double {
        trackerSec + streamOffsetSec + silenceInserted(atOrBefore: trackerSec)
    }
}

/// The hop clock advances only by delivered samples and explicit capture discontinuities.
struct HopTimeline {
    private var runStartSec: Double?
    private var runFrames: Int64 = 0
    private(set) var nextHopStartSec: Double?
    // Tracker time counts every delivered sample, including the partial hop discarded by the ear at a gap.
    private(set) var streamStartSec: Double?
    private(set) var resyncCount = 0
    /// The host time of the first analysed sample. Unlike `streamStartSec`, a gap never moves it.
    private(set) var originStartSec: Double?
    /// Every sample handed to the analysis since the origin: the tracker's own clock.
    private(set) var deliveredFrames: Int64 = 0
    private(set) var gapShifts: [GapShift] = []
    private var retiredSilenceSec = 0.0
    private var totalSilenceSec = 0.0
    /// A tracker dates a note at most a fraction of a second back, so only recent gaps can matter to it.
    static let maxGapShifts = 64

    mutating func reset() {
        self = HopTimeline()
    }

    /// Call once per captured buffer, before splitting it into hops. `pendingSamples` is how much of the
    /// current hop is already accumulated. Returns the discontinuity in seconds when the clock was
    /// re-anchored — the caller must then discard its partial hop — or nil when the buffer is contiguous.
    mutating func align(bufStartSec: Double, pendingSamples: Int, sampleRate: Double, discontinuity: Bool = false, droppedFrames: Int? = nil) -> Double? {
        guard let next = nextHopStartSec else {
            runStartSec = bufStartSec
            nextHopStartSec = bufStartSec
            streamStartSec = bufStartSec
            originStartSec = bufStartSec
            return nil
        }
        guard discontinuity else { return nil }
        let expected = next + Double(pendingSamples) / max(1, sampleRate)
        let drift = droppedFrames.map { Double($0) / sampleRate } ?? (bufStartSec - expected)
        runStartSec = expected + drift
        runFrames = 0
        nextHopStartSec = runStartSec
        streamStartSec = (streamStartSec ?? next) + drift
        resyncCount += 1
        if drift.isFinite, drift > 0 {
            totalSilenceSec += drift
            if gapShifts.count == Self.maxGapShifts {
                retiredSilenceSec = gapShifts.removeFirst().cumulativeSilenceSec
            }
            gapShifts.append(GapShift(trackerTimeSec: Double(deliveredFrames) / max(1, sampleRate),
                                      cumulativeSilenceSec: totalSilenceSec))
        }
        return drift
    }

    /// Call once per captured buffer, after `align`: these samples are now on the tracker's clock.
    mutating func deliver(frames: Int) {
        deliveredFrames += Int64(max(0, frames))
    }

    /// The take-timeline map for everything delivered so far; nil before the first buffer. The opening offset
    /// is bounded the way the writer bounds its opening silence, so the two files stay in step.
    func takeTimeline(takeStartHostSec: Double) -> TakeTimelineMap? {
        guard let origin = originStartSec else { return nil }
        return TakeTimelineMap(streamOffsetSec: min(origin - takeStartHostSec, MonoRecordingWriter.maxGapSec),
                               floorSilenceSec: retiredSilenceSec, gaps: gapShifts)
    }

    /// Consumes one hop and returns its end time.
    mutating func advance(hopSamples: Int, sampleRate: Double) -> Double {
        runFrames += Int64(hopSamples)
        let end = (runStartSec ?? 0) + Double(runFrames) / max(1, sampleRate)
        nextHopStartSec = end
        return end
    }
}

/// The exact route a latency calibration was measured on. UIDs, not names: two interfaces can share a name,
/// and the offset belongs to the output AND the microphone — down to the input channel — it was measured
/// through. (`inputChannel == nil` is automatic channel selection, a route of its own.)
struct CalibrationRoute: Equatable, Sendable {
    let outputUID: String
    let inputUID: String
    let inputChannel: Int?

    init?(outputUID: String?, inputUID: String?, inputChannel: Int?) {
        guard let outputUID, let inputUID else { return nil }
        self.outputUID = outputUID
        self.inputUID = inputUID
        self.inputChannel = inputChannel
    }

    init?(engine: LiveJamEngine) {
        self.init(outputUID: engine.boundOutputUID, inputUID: engine.boundInputUID, inputChannel: engine.micRing.selectedChannel)
    }

    /// True when `inputUID` / `inputChannel` is the microphone path this route was measured through.
    func isInput(uid: String?, channel: Int?) -> Bool {
        inputUID == uid && inputChannel == channel
    }
}

// MARK: - Shared 5-Bus Studio Band Graph (one builder for the live engine AND the offline renderer)

struct StudioBandNodes {
    let drumSource: AVAudioNode
    let bass: AVAudioUnitSampler
    let keys: AVAudioUnitSampler
    let keysEQ: AVAudioUnitEQ
    let horns: AVAudioUnitSampler
    let winds: AVAudioUnitSampler
    let mixer: AVAudioMixerNode
    let masterEQ: AVAudioUnitEQ
    let reverb: AVAudioUnitReverb
    let glueComp: AVAudioUnitEffect
    let limiter: AVAudioUnitEffect
}

/// AVAudioEngine refuses a graph mutation — a format the device changed under setup, a node that is no longer
/// attached — by raising an NSException, which would take the whole app down. Runs `body` behind the ObjC
/// `@try` barrier and turns that into a Swift error. Setup-time only; `body` should do nothing but the calls.
func withObjCExceptionBarrier(while activity: String, _ body: () -> Void) throws {
    var caught: NSError?
    guard !LJTryObjC(body, &caught) else { return }
    let reason = caught?.localizedDescription ?? "unknown exception"
    var info: [String: Any] = [NSLocalizedDescriptionKey: "The audio setup changed while \(activity) (\(reason)). Start again."]
    if let caught { info[NSUnderlyingErrorKey] = caught }
    throw NSError(domain: "LiveJam", code: audioGraphExceptionErrorCode, userInfo: info)
}
let audioGraphExceptionErrorCode = 20

/// drums/bass/keys(+EQ)/horns/winds -> mixer -> Master EQ -> Reverb -> Glue Compressor -> Peak Limiter -> main mixer.
func buildStudioBandGraph(on engine: AVAudioEngine, nodes: StudioBandNodes, format: AVAudioFormat, style: JamStyle) throws {
    let all: [AVAudioNode] = [nodes.drumSource, nodes.bass, nodes.keys, nodes.keysEQ, nodes.horns, nodes.winds,
                              nodes.mixer, nodes.masterEQ, nodes.reverb, nodes.glueComp, nodes.limiter]
    try withObjCExceptionBarrier(while: "attaching the band") {
        for node in all { engine.attach(node) }
    }

    if style == .orchestra {
        nodes.reverb.loadFactoryPreset(.largeHall)
        nodes.reverb.wetDryMix = 26.0
    } else {
        nodes.reverb.loadFactoryPreset(.smallRoom)
        nodes.reverb.wetDryMix = 14.0
    }

    try withObjCExceptionBarrier(while: "connecting the band") {
        engine.connect(nodes.drumSource, to: nodes.mixer, fromBus: 0, toBus: 0, format: format)
        engine.connect(nodes.bass, to: nodes.mixer, fromBus: 0, toBus: 1, format: format)
        engine.connect(nodes.keys, to: nodes.keysEQ, format: format)
        engine.connect(nodes.keysEQ, to: nodes.mixer, fromBus: 0, toBus: 2, format: format)
        engine.connect(nodes.horns, to: nodes.mixer, fromBus: 0, toBus: 3, format: format)
        engine.connect(nodes.winds, to: nodes.mixer, fromBus: 0, toBus: 4, format: format)
        engine.connect(nodes.mixer, to: nodes.masterEQ, format: format)
        engine.connect(nodes.masterEQ, to: nodes.reverb, format: format)
        engine.connect(nodes.reverb, to: nodes.glueComp, format: format)
        engine.connect(nodes.glueComp, to: nodes.limiter, format: format)
        engine.connect(nodes.limiter, to: engine.mainMixerNode, format: format)
    }
}

/// Per-bus sampler levels for a style.
struct StudioBandLevels {
    /// The Apple GM bass is quieter than the Logic EXS basses, so it runs hotter.
    static let gmBassFallback: Float = 0.72
    let gmDrums: Float
    let studioDrums: Float
    let bass: Float
    let keys: Float
    let horns: Float
    let winds: Float

    func makeDrumRack(sampleRate: Double) -> StudioDrumRack {
        let rack = StudioDrumRack(sampleRate: sampleRate)
        rack.volume = studioDrums
        return rack
    }

    init(style: JamStyle) {
        let orchestra = style == .orchestra
        gmDrums = orchestra ? 0.65 : 0.80
        studioDrums = orchestra ? 0.62 : 0.88
        bass = orchestra ? 0.56 : 0.48
        keys = orchestra ? 1.15 : 0.48
        horns = orchestra ? 0.82 : 0.62
        winds = 0.72
    }
}

/// What the drum bus says it is playing. Each label names the source that actually loaded.
enum DrumSourceLabel {
    static let builtInAcoustic = "Studio Kit (Built-in Acoustic)"
    static let appleGM = "Apple GM Percussion"

    /// An external WAV kit, named after its folder: `kit_socal` reads `Studio Kit (SoCal)`.
    static func externalKit(_ directory: URL) -> String {
        let folder = directory.lastPathComponent
        let name = folder.hasPrefix("kit_") ? String(folder.dropFirst(4)) : folder
        return "Studio Kit (\(name.lowercased() == "socal" ? "SoCal" : name))"
    }
}

extension StudioDrumRack {
    /// Loads the best studio kit there is, in priority order, and returns its label:
    ///   1. `externalKit`, a folder of WAV one-shots on this Mac (local development, or a kit the user installed);
    ///   2. the built-in acoustic kit, synthesised in memory — what every redistributable build plays.
    /// Nil means neither loaded, and the caller falls back to Apple GM percussion.
    func loadBestKit(externalKit: URL?) -> String? {
        if let externalKit, loadKit(directory: externalKit) { return DrumSourceLabel.externalKit(externalKit) }
        if loadBuiltInAcousticKit() { return DrumSourceLabel.builtInAcoustic }
        return nil
    }
}

struct StudioBandInstrumentLabels {
    var bass = "Apple GM DLS"
    var keys = "Rhodes EP"
    var horns = "Apple GM Brass"
    var winds = "Standby"
    var bassIsGM = true
}

/// Loads every sampler: the Logic EXS instrument when it is installed and loads cleanly, otherwise the Apple GM
/// program that plays the same role. (Orchestra strings fall back to GM String Ensemble — program 48 — never to
/// the Rhodes.) Pass `gmDrums` only when no studio kit could be loaded.
func loadStudioBandInstruments(
    style: JamStyle,
    gmDrums: AVAudioUnitSampler?,
    bass: AVAudioUnitSampler,
    keys: AVAudioUnitSampler,
    horns: AVAudioUnitSampler,
    winds: AVAudioUnitSampler
) throws -> StudioBandInstrumentLabels {
    let bankURL = URL(fileURLWithPath: "/System/Library/Components/CoreAudio.component/Contents/Resources/gs_instruments.dls")
    let melodicMSB = UInt8(kAUSampler_DefaultMelodicBankMSB)
    let bankLSB = UInt8(kAUSampler_DefaultBankLSB)

    /// Returns true when the EXS instrument is the one now loaded.
    func load(_ unit: AVAudioUnitSampler, exs: URL?, gmProgram: UInt8) throws -> Bool {
        if let exs = exs, (try? unit.loadInstrument(at: exs)) != nil { return true }
        try unit.loadSoundBankInstrument(at: bankURL, program: gmProgram, bankMSB: melodicMSB, bankLSB: bankLSB)
        return false
    }

    var labels = StudioBandInstrumentLabels()
    if let gmDrums = gmDrums {
        try gmDrums.loadSoundBankInstrument(at: bankURL, program: 0, bankMSB: UInt8(kAUSampler_DefaultPercussionBankMSB), bankLSB: bankLSB)
    }

    let bassURL = LiveJamEngine.resolveStudioBassURL(style: style)
    if try load(bass, exs: bassURL, gmProgram: 33), let url = bassURL {
        labels.bass = url.deletingPathExtension().lastPathComponent + " (Logic EXS)"
        labels.bassIsGM = false
    }

    if style == .orchestra {
        let usedEXS = try load(keys, exs: LiveJamEngine.resolveStudioKeysURL(style: style), gmProgram: 48)
        labels.keys = usedEXS ? "String Ensemble (Logic EXS)" : "Apple GM Strings"
    } else {
        _ = try load(keys, exs: nil, gmProgram: 4)
    }

    let hornsURL = LiveJamEngine.resolveStudioHornsURL(style: style)
    if try load(horns, exs: hornsURL, gmProgram: style == .orchestra ? 60 : 61), let url = hornsURL {
        labels.horns = url.deletingPathExtension().lastPathComponent + " (Logic EXS)"
    }

    let usedFluteEXS = try load(winds, exs: style == .orchestra ? LiveJamEngine.resolveStudioWindsURL() : nil, gmProgram: 73)
    if style == .orchestra {
        labels.winds = usedFluteEXS ? "Flute Solo Legato (Logic EXS)" : "Apple GM Flute"
    }
    return labels
}

// MARK: - Live CoreAudio Jam Engine (Explicit SessionLifecycleFSM + MidiVoiceLedger + Peak Limiter)

struct RecordingResult: Sendable {
    let framesWritten: Int64
    let failedError: String?
    /// Captured audio that never reached the WAV: capture-ring overruns and disk-backlog skips, mid-take
    /// (padded with silence so the file stays on the session timeline) and at the very end of the take.
    let droppedFrames: Int64
    /// How many separate holes those frames were lost in.
    let gapCount: Int
    let sampleRate: Double

    init(framesWritten: Int64, failedError: String?, droppedFrames: Int64 = 0, gapCount: Int = 0, sampleRate: Double = 0) {
        self.framesWritten = framesWritten
        self.failedError = failedError
        self.droppedFrames = droppedFrames
        self.gapCount = gapCount
        self.sampleRate = sampleRate
    }

    var savedAudio: Bool { framesWritten > 0 && failedError == nil }

    /// Lost audio in whole milliseconds (never rounds a real dropout down to 0).
    var dropoutMs: Int {
        guard droppedFrames > 0, sampleRate > 0 else { return 0 }
        return max(1, Int((Double(droppedFrames) / sampleRate * 1000).rounded()))
    }

    /// "Saved session", or "Saved session (12 ms audio dropout)" when the take has a hole in it: a recording
    /// with missing audio is still kept, but it is never reported as an unqualified success.
    func savedStatus(_ label: String) -> String {
        droppedFrames > 0 ? "\(label) (\(dropoutMs) ms audio dropout)" : label
    }

    /// Every take warning survives a restart and names its own files. Only clean saves are generation-scoped.
    func saveWarning(failedJSON: [String]) -> String? {
        var issues = failedJSON.map { "Couldn’t save " + $0 + "." }
        if let failedError { issues.append(failedError) }
        else if !savedAudio { issues.append("No audio frames were saved.") }
        if droppedFrames > 0 { issues.append("\(dropoutMs) ms audio dropout.") }
        return issues.isEmpty ? nil : issues.joined(separator: " ")
    }

    func saveMessage(for name: String, currentGeneration: Bool, failedJSON: [String], success: String) -> (text: String, warning: Bool)? {
        if let issue = saveWarning(failedJSON: failedJSON) { return ("\(name): \(issue)", true) }
        return currentGeneration ? (success, false) : nil
    }

    /// What a repeat `stop()` gets when it cannot wait for the first one (see `finishStop`).
    static let stopInProgress = RecordingResult(framesWritten: 0, failedError: nil)

    /// The take's missing audio for its event log; nil (the key is simply absent) for a clean take.
    var dropoutInfo: AudioDropoutInfo? {
        guard droppedFrames > 0 else { return nil }
        return AudioDropoutInfo(droppedFrames: droppedFrames, gapCount: gapCount,
                                droppedMs: sampleRate > 0 ? Double(droppedFrames) / sampleRate * 1000 : 0)
    }
}

/// Written into `session_events.json` (key `audioDropout`) when `mic_dry.wav` has holes in it.
struct AudioDropoutInfo: Codable, Equatable {
    let droppedFrames: Int64
    let gapCount: Int
    let droppedMs: Double
}

/// A session that ended before bar 1 — cancelled during setup, calibration or the count-in — is not a take:
/// it captured no audio, finished no bar and logged no event. Nothing is saved for it and nothing is reported
/// as "incomplete". (A jam whose recording could not be opened still has bars and events, so it is a take.)
func sessionEndedBeforeBarOne(framesWritten: Int64, barsCompleted: Int, eventsLogged: Int) -> Bool {
    framesWritten == 0 && barsCompleted == 0 && eventsLogged == 0
}

/// Puts a tracker event on the take's timeline. The tracker counts samples from its own stream anchor, and the
/// engine moves that anchor when a capture gap is skipped; the recording's timeline starts at the jam clock and
/// is padded across the same gap. Adding the distance between the two anchors keeps every logged timestamp —
/// before and after a gap — lined up with `mic_dry.wav`.
func takeRelativeSeconds(_ streamSec: Double, streamStartHostSec: Double, takeStartHostSec: Double) -> Double {
    streamSec + (streamStartHostSec - takeStartHostSec)
}

/// Thread-safe, append-only log of one take's events. The engine's session queue appends as the events are
/// produced; the owner drains it once, AFTER `engine.stop()` has run that queue dry — so nothing still hopping
/// between threads at the moment Stop was pressed is missing from the saved file.
final class TakeEventLog<Event>: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [Event] = []

    func append(contentsOf newEvents: [Event]) {
        guard !newEvents.isEmpty else { return }
        lock.lock()
        events.append(contentsOf: newEvents)
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return events.count
    }

    /// Takes everything logged so far, leaving the log empty.
    func drain() -> [Event] {
        lock.lock()
        defer { lock.unlock() }
        let taken = events
        events = []
        return taken
    }
}

/// Cookie -> callback table for C listener APIs that hand back an opaque context pointer (the HAL's
/// `AudioObjectAddPropertyListener`). A cookie is never reused, so a call the system had already queued when
/// its listener was removed looks up nothing and does nothing.
///
/// `retire` ALWAYS drops the callback — the closure and everything it captured are released even when the
/// system refuses to remove the listener. A failed removal is remembered and retried by later `retire` /
/// `sweepOrphans` calls, a bounded number of times, so neither the closure nor the bookkeeping can pile up.
final class ListenerCookieRegistry<Key: Hashable>: @unchecked Sendable {
    private struct Orphan {
        let cookie: Int
        let key: Key
        var attemptsLeft: Int
    }
    private let lock = NSLock()
    private var nextCookie = 1
    private var callbacks: [Int: @Sendable () -> Void] = [:]
    private var orphans: [Orphan] = []
    private let maxRemovalAttempts: Int

    init(maxRemovalAttempts: Int = 4) {
        self.maxRemovalAttempts = max(1, maxRemovalAttempts)
    }

    func register(_ callback: @escaping @Sendable () -> Void) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let cookie = nextCookie
        nextCookie += 1
        callbacks[cookie] = callback
        return cookie
    }

    /// The callback for a cookie, retained for the duration of the caller's use; nil once retired.
    func callback(for cookie: Int) -> (@Sendable () -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        return callbacks[cookie]
    }

    var liveCount: Int { lock.lock(); defer { lock.unlock() }; return callbacks.count }
    var orphanCount: Int { lock.lock(); defer { lock.unlock() }; return orphans.count }

    /// Retires `cookie`: its callback is dropped at once, then `removeListener(cookie, key)` (true = removed)
    /// runs for each key. Removals that fail are queued for retry. Also retries older failures.
    func retire(cookie: Int, keys: [Key], removeListener: (Int, Key) -> Bool) {
        lock.lock()
        callbacks[cookie] = nil
        orphans.append(contentsOf: keys.map { Orphan(cookie: cookie, key: $0, attemptsLeft: maxRemovalAttempts) })
        lock.unlock()
        sweepOrphans(removeListener: removeListener)
    }

    /// Retries every remembered removal once. An entry leaves the list when its removal succeeds or its
    /// attempts run out (the listener is then inert for good: its cookie resolves to nothing).
    func sweepOrphans(removeListener: (Int, Key) -> Bool) {
        lock.lock()
        let pending = orphans
        orphans.removeAll()
        lock.unlock()
        var failed: [Orphan] = []
        for var orphan in pending where !removeListener(orphan.cookie, orphan.key) {
            orphan.attemptsLeft -= 1
            if orphan.attemptsLeft > 0 { failed.append(orphan) }
        }
        guard !failed.isEmpty else { return }
        lock.lock()
        orphans.append(contentsOf: failed)
        lock.unlock()
    }
}

// Canonical mono PCM16 WAV. Positioned writes keep the sample cursor independent of header checkpoints.
private enum PCM16Wav {
    static func ioError() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }

    static func write(_ fd: Int32, bytes: UnsafeRawBufferPointer, at offset: Int64) throws {
        var done = 0
        while done < bytes.count {
            let n = pwrite(fd, bytes.baseAddress! + done, bytes.count - done, offset + Int64(done))
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw ioError() }
            done += n
        }
    }

    static func header(rate: UInt32, dataBytes: UInt32) -> Data {
        var data = Data()
        func tag(_ s: String) { data.append(contentsOf: s.utf8) }
        func field<T: FixedWidthInteger>(_ x: T) {
            withUnsafeBytes(of: x.littleEndian) { data.append(contentsOf: $0) }
        }
        tag("RIFF"); field(36 + dataBytes); tag("WAVE"); tag("fmt "); field(UInt32(16))
        field(UInt16(1)); field(UInt16(1)); field(rate); field(rate * 2); field(UInt16(2)); field(UInt16(16))
        tag("data"); field(dataBytes)
        return data
    }

    static func checkpoint(_ fd: Int32, dataBytes: UInt32, dataStart: Int64 = 44) throws {
        let riffBytes = UInt32(dataStart - 8) + dataBytes
        try withUnsafeBytes(of: dataBytes.littleEndian) { try write(fd, bytes: $0, at: dataStart - 4) }
        try withUnsafeBytes(of: riffBytes.littleEndian) { try write(fd, bytes: $0, at: 4) }
        // On macOS fsync alone may leave bytes in the device write cache. Request a drive flush
        // on local filesystems and use the supported durability operation on other volumes.
        if fcntl(fd, F_FULLFSYNC) < 0 {
            guard errno == ENOTSUP || errno == ENOTTY || errno == EINVAL else { throw ioError() }
            guard fsync(fd) == 0 else { throw ioError() }
        }
    }
}

/// Recover a crashed mono PCM16 take, including the padded audio files written by AVAudioFile.
/// A live writer holds an exclusive lock until its final checkpoint is complete.
@discardableResult
func repairOrphanedWavHeaderIfNeeded(at url: URL) throws -> Bool {
    let fd = Darwin.open(url.path, O_RDWR | O_EXLOCK | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else {
        if errno == EWOULDBLOCK || errno == ENOENT { return false }
        throw PCM16Wav.ioError()
    }
    defer { _ = Darwin.close(fd) }
    var st = stat()
    guard fstat(fd, &st) == 0 else { throw PCM16Wav.ioError() }
    guard st.st_mode & S_IFMT == S_IFREG, st.st_size > 44, st.st_size - 8 <= Int64(UInt32.max) else { return false }
    func read(_ count: Int, at offset: Int64) throws -> Data {
        var data = Data(count: count)
        let n = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress!, count, offset) }
        guard n >= 0 else { throw PCM16Wav.ioError() }
        return data.prefix(n)
    }
    func word(_ data: Data, at offset: Int) -> UInt32 {
        data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    }
    let riff = try read(12, at: 0)
    guard riff.count == 12, riff.prefix(4).elementsEqual("RIFF".utf8), riff.suffix(4).elementsEqual("WAVE".utf8) else { return false }
    var pcm = false
    var offset: Int64 = 12
    // AVAudioFile may place JUNK/FLLR chunks before the PCM. Skip by their declared sizes, without reading their bodies.
    while offset + 8 <= st.st_size {
        let header = try read(8, at: offset)
        guard header.count == 8 else { return false }
        let size = Int64(word(header, at: 4))
        let start = offset + 8
        if header.prefix(4).elementsEqual("data".utf8) {
            guard pcm else { return false }
            let actual = (st.st_size - start) & ~1
            guard actual > 0, word(riff, at: 4) != UInt32(start - 8 + actual) || size != actual else { return false }
            // A complete RIFF can have valid LIST, cue or other chunks following its data.
            // Validate their boundaries before interpreting trailing bytes as an uncheckpointed take.
            var next = start + size + (size & 1)
            while next + 8 <= st.st_size {
                let chunk = try read(8, at: next)
                guard chunk.count == 8, chunk.prefix(4).allSatisfy({ (32...126).contains($0) }) else { break }
                let bytes = Int64(word(chunk, at: 4))
                next += 8 + bytes + (bytes & 1)
            }
            if size < actual && next == st.st_size { return false }
            try PCM16Wav.checkpoint(fd, dataBytes: UInt32(actual), dataStart: start)
            return true
        }
        if header.prefix(4).elementsEqual("fmt ".utf8) {
            guard size >= 16 else { return false }
            let format = try read(16, at: start)
            pcm = format.count == 16 && word(format, at: 0) == 0x0001_0001
                && word(format, at: 12) == 0x0010_0002
        }
        offset = start + size + (size & 1)
    }
    return false
}

func recoverSessionRecordings(in parent: URL) {
    let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
    guard let dirs = try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: Array(keys),
                                                                  options: .skipsHiddenFiles) else { return }
    for dir in dirs {
        guard let info = try? dir.resourceValues(forKeys: keys), info.isDirectory == true, info.isSymbolicLink != true else { continue }
        do { try repairOrphanedWavHeaderIfNeeded(at: dir.appendingPathComponent("mic_dry.wav")) }
        catch { NSLog("Could not repair WAV in %@: %@", dir.path, error.localizedDescription) }
    }
}

/// Used exclusively on recordQueue. One writer owns one take, including its final error and frame count.
///
/// The WAV is a gap-free copy of what the device delivered. Host timestamps place the FIRST buffer on the
/// session timeline and measure a hole the capture path has positively reported (`discontinuity`); they are
/// never used to second-guess contiguous audio. A USB interface's clock runs tens of ppm off the host clock,
/// so over a long take the two timelines slide apart by design — "correcting" that would splice silence into
/// (or cut samples out of) a perfectly continuous recording.
final class MonoRecordingWriter {
    private var fd: Int32 = -1
    private var outputURL: URL?
    private var pcm = [Int16](repeating: 0, count: chunkFrames)
    private var checkpointFrame: Int64 = 0

    // An abandoned writer leaves its latest durable header and unlocks the file for recovery.
    deinit { if fd >= 0 { _ = Darwin.close(fd) } }
    private var framesWritten: Int64 = 0
    private var failedError: String?
    private var sampleRate: Double = 0
    /// How far the host timeline runs ahead of the file, in frames (host frame of a buffer minus the frames
    /// written before it). It follows the device clock's drift with a 0.5 s time constant, so timestamp jitter
    /// averages out and hours of drift never accumulate into the size of a reported hole. Nil until anchored.
    private var timelineLeadFrames: Double?
    private static let baselineTimeConstantSec = 0.5
    private var droppedFrames: Int64 = 0
    private var gapCount = 0
    private static let chunkFrames = 4096
    /// Bound silence for a measured device gap. Reject larger jumps inferred only from host time.
    static let maxGapSec = 30.0

    static func paddingFrames(for missing: Int, sampleRate: Double) -> Int {
        min(missing, Int(maxGapSec * sampleRate))
    }

    func open(in directory: URL, sampleRate: Double) throws {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            guard sampleRate.isFinite, (1...Double(UInt32.max / 2)).contains(sampleRate) else {
                throw NSError(domain: "LiveJam", code: 16, userInfo: [NSLocalizedDescriptionKey: "Unsupported WAV sample rate."])
            }
            let url = directory.appendingPathComponent("mic_dry.wav")
            fd = Darwin.open(url.path, O_CREAT | O_TRUNC | O_WRONLY | O_EXLOCK | O_NONBLOCK | O_CLOEXEC, 0o644)
            guard fd >= 0 else { throw PCM16Wav.ioError() }
            outputURL = url
            try PCM16Wav.header(rate: UInt32(sampleRate.rounded()), dataBytes: 0).withUnsafeBytes {
                try PCM16Wav.write(fd, bytes: $0, at: 0)
            }
            self.sampleRate = sampleRate
        } catch {
            if fd >= 0 { _ = Darwin.close(fd); fd = -1 }
            failedError = error.localizedDescription
            throw error
        }
    }

    /// Appends one captured buffer that starts `startSec` after the start of the take.
    ///
    /// `discontinuity == false` (the normal case): every sample is appended, back to back — no silence is
    /// inserted and nothing is dropped, however far the device clock has drifted from the host clock.
    /// `discontinuity == true`: audio was lost just before this buffer. The hole is padded with silence (so
    /// what follows stays on the session timeline) and counted in `droppedFrames` / `gapCount`.
    func writeTimestampedMono(_ mono: UnsafeBufferPointer<Float>, startSec: Double, discontinuity: Bool, missingFrames: Int? = nil) throws {
        guard fd >= 0, let src = mono.baseAddress else { return }
        let rate = sampleRate
        let frame = (startSec * rate).rounded()
        do {
            var offset = 0
            var padding: Int64 = 0
            if let lead = timelineLeadFrames {
                if discontinuity {
                    if let missingFrames {
                        padding = Int64(Self.paddingFrames(for: missingFrames, sampleRate: rate))
                    } else {
                        let hole = max(0, (frame - Double(framesWritten) - lead).rounded())
                        guard frame.isFinite, hole <= Self.maxGapSec * rate else { throw Self.clockJumpError }
                        padding = Int64(hole)
                    }
                    // Timestamp jitter can make a real hole measure as zero: it is still a reported loss,
                    // and real samples are never cut to "close" an overlap.
                    droppedFrames += Int64(missingFrames ?? max(1, Int(padding)))
                    gapCount += 1
                } else if frame.isFinite {
                    let measured = frame - Double(framesWritten)
                    let weight = min(1, Double(mono.count) / (rate * Self.baselineTimeConstantSec))
                    timelineLeadFrames = lead + (measured - lead) * weight
                }
            } else {
                guard frame.isFinite else { throw Self.clockJumpError }
                guard frame > -Double(mono.count) else { return } // entirely before the start of the take
                offset = Int(max(0, -frame))                       // count-in audio before bar 1
                // The take's first audio arrives late: silence up to it, and never more. The take holds only
                // the time since bar 1, so that is all of a reported loss that can be padded or counted —
                // the part of the hole that fell in the count-in is not part of this recording.
                let late = max(0, frame)
                let cap = Self.maxGapSec * rate
                padding = Int64(min(late, cap))
                let lost = discontinuity ? min(Double(missingFrames ?? Int(padding)), late) : (late > cap ? late : 0)
                if lost > 0 {
                    droppedFrames += Int64(lost)
                    gapCount += 1
                }
                // An opening hole longer than the cap is bounded like any other gap; what follows is kept.
                timelineLeadFrames = late - Double(padding)
            }
            while padding > 0 {
                let count = Int(min(Int64(Self.chunkFrames), padding))
                for i in 0..<count { pcm[i] = 0 }
                try appendPCM(count)
                padding -= Int64(count)
            }
            while offset < mono.count {
                let count = min(Self.chunkFrames, mono.count - offset)
                for i in 0..<count {
                    let value = src[offset + i]
                    pcm[i] = value.isFinite ? Int16(clamping: Int((max(-1, min(1, value)) * 32768).rounded())) : 0
                }
                try appendPCM(count)
                offset += count
            }
        } catch {
            failedError = error.localizedDescription
            _ = close()
            throw error
        }
    }

    private func appendPCM(_ count: Int) throws {
        let end = framesWritten + Int64(count)
        guard end * 2 + 36 <= Int64(UInt32.max) else { throw Self.sizeLimitError }
        try pcm.withUnsafeBytes {
            try PCM16Wav.write(fd, bytes: UnsafeRawBufferPointer(rebasing: $0.prefix(count * 2)), at: 44 + framesWritten * 2)
        }
        framesWritten = end
        if end - checkpointFrame >= Int64(sampleRate) {
            try PCM16Wav.checkpoint(fd, dataBytes: UInt32(end * 2))
            checkpointFrame = end
        }
    }

    static let sizeLimitErrorCode = 23
    /// A RIFF/WAV header counts bytes in 32 bits. This is the format's ceiling, not a full disk.
    static var sizeLimitError: NSError {
        NSError(domain: "LiveJam", code: sizeLimitErrorCode, userInfo: [
            NSLocalizedDescriptionKey: "the take reached the 4 GB limit of a WAV file. Everything up to this point is saved; start a new take to keep recording."
        ])
    }

    private static var clockJumpError: NSError {
        NSError(domain: "LiveJam", code: 18, userInfo: [NSLocalizedDescriptionKey: "The input clock jumped outside the recording timeline."])
    }

    /// Audio lost at the very end of the take (an overrun still in progress at Stop, or chunks the disk never
    /// caught up on): there is no later buffer to pad in front of, so it is only counted.
    func noteTrailingDropout(frames: Int) {
        guard frames > 0, sampleRate > 0 else { return }
        droppedFrames += Int64(frames)
        gapCount += 1
    }

    func close() -> RecordingResult {
        if fd >= 0 {
            do { try PCM16Wav.checkpoint(fd, dataBytes: UInt32(framesWritten * 2)) }
            catch { failedError = failedError ?? error.localizedDescription }
            if Darwin.close(fd) != 0 { failedError = failedError ?? PCM16Wav.ioError().localizedDescription }
            fd = -1
            if failedError == nil, let url = outputURL, framesWritten > 0 {
                do {
                    let saved = try AVAudioFile(forReading: url)
                    if saved.length != framesWritten { failedError = "The saved WAV has an incomplete frame count." }
                } catch { failedError = error.localizedDescription }
            }
        }
        return RecordingResult(framesWritten: framesWritten, failedError: failedError,
                               droppedFrames: droppedFrames, gapCount: gapCount, sampleRate: sampleRate)
    }
}

/// Decides what an `AVAudioEngineConfigurationChange` means while the engine is being set up.
///
/// Setting up the capture engine changes its own configuration: binding a non-default device
/// (`kAudioOutputUnitProperty_CurrentDevice`), asking the device for a 256-frame I/O buffer, and wiring the
/// sink / tap all make AVAudioEngine post the same notification a pulled cable does. Treating those as a route
/// change failed every start on a non-default input with error 17. So:
///
///  - A capture-engine notification while setup is still mutating that engine (`inputSetupMutating`, until
///    `endInputSetupMutations()` just before `inputEngine.start()`) is expected, and ignored.
///  - A capture-engine notification after the wiring is final cannot be told apart from a late echo of our
///    own bind by its arrival alone — AVAudioEngine posts these asynchronously. It is therefore judged by its
///    EFFECT: `finish` refuses unless the capture engine is still running on the device and format setup bound
///    (AVAudioEngine stops an engine before it reports a real hardware change).
///  - An output-engine notification during setup is never ours: setup fails.
///
/// `finish` checks what setup built whether or not any notification arrived, because one can be missed.
struct SetupRouteGate {
    enum Phase { case starting, routeChangedDuringSetup, running }
    enum Disposition: Equatable {
        case expectedInputSetupMutation   // our own capture-engine setup: ignore
        case verifiedAtFinish             // capture-side, after wiring: `finish` decides from the engine's state
        case abortsSetup                  // a real change during setup: `finish` will refuse
        case liveRouteChange              // setup is over: report it to the session
    }

    private(set) var phase = Phase.starting
    private(set) var inputSetupMutating = true
    /// Capture-engine notifications that arrived after the wiring was final (diagnostics).
    private(set) var captureChangesAfterWiring = 0
    /// Counts every notification, whatever it meant. `finish(observedGeneration:)` compares it with the value
    /// read before the engines were inspected, so a change that lands DURING the inspection is never missed.
    private(set) var changeGeneration: UInt64 = 0

    enum FinishOutcome: Equatable {
        case running   // setup is over; later notifications are live route changes
        case recheck   // a notification arrived while the engines were being inspected: inspect them again
        case refused   // the route changed during setup
    }

    mutating func beginInputSetupMutations() { inputSetupMutating = true }
    mutating func endInputSetupMutations() { inputSetupMutating = false }

    mutating func note(fromInputEngine: Bool) -> Disposition {
        changeGeneration &+= 1
        switch phase {
        case .running:
            return .liveRouteChange
        case .routeChangedDuringSetup:
            return .abortsSetup
        case .starting:
            if fromInputEngine {
                if inputSetupMutating { return .expectedInputSetupMutation }
                captureChangesAfterWiring += 1
                return .verifiedAtFinish
            }
            phase = .routeChangedDuringSetup
            return .abortsSetup
        }
    }

    /// Ends setup. True — and the phase becomes `.running` — only if no output change was noted AND what setup
    /// built is still standing: every engine it started is running, and the capture unit is still bound to
    /// the device, at the format, it was wired for.
    mutating func finish(enginesRunning: Bool, inputDeviceStillBound: Bool, inputFormatUnchanged: Bool = true) -> Bool {
        guard phase == .starting, enginesRunning, inputDeviceStillBound, inputFormatUnchanged else {
            if phase == .starting { phase = .routeChangedDuringSetup }
            return false
        }
        phase = .running
        return true
    }

    /// The atomic form: `observedGeneration` is `changeGeneration` as read BEFORE the engines were inspected.
    /// Call it under the same lock as `note`. If a notification got in between, the inspection is stale —
    /// nothing is decided and the caller inspects again; otherwise the decision and the switch to `.running`
    /// are one step, so no notification can fall between "checked" and "live".
    mutating func finish(observedGeneration: UInt64, enginesRunning: Bool, inputDeviceStillBound: Bool,
                         inputFormatUnchanged: Bool = true) -> FinishOutcome {
        guard phase == .starting else { return .refused }
        guard observedGeneration == changeGeneration else { return .recheck }
        return finish(enginesRunning: enginesRunning, inputDeviceStillBound: inputDeviceStillBound,
                      inputFormatUnchanged: inputFormatUnchanged) ? .running : .refused
    }

    /// The route would not hold still long enough to verify: setup fails.
    mutating func abort() {
        if phase == .starting { phase = .routeChangedDuringSetup }
    }
}

final class LiveJamEngine: @unchecked Sendable {
    let engine: AVAudioEngine
    /// The dedicated capture engine. Internal (not private) only so the self-tests can post its notifications.
    let inputEngine = AVAudioEngine()
    private var micSinkNode: AVAudioSinkNode?
    private static let micRingCapacity = 65536
    let micRing: RealtimeMicRingBuffer
    private var micDrainTimer: DispatchSourceTimer?
    // As large as the ring, so one drain always takes everything buffered and never has to grow.
    private var micDrainScratch = [Float](repeating: 0, count: micRingCapacity)
    private var usingSinkNode: Bool = false
    let drums = AVAudioUnitSampler()
    var studioDrums: StudioDrumRack?
    var studioDrumNode: AVAudioSourceNode?
    /// The external studio kit `setupAudio` tries first. Set it to nil beforehand to play the built-in acoustic kit.
    var externalStudioKitURL: URL? = LiveJamEngine.resolveStudioKitURL()
    let bass = AVAudioUnitSampler()
    let keys = AVAudioUnitSampler()
    let keysEQ = makeRhodesEQ()
    let horns = AVAudioUnitSampler()
    let winds = AVAudioUnitSampler()
    let bandMixer = AVAudioMixerNode()
    let masterEQ = makeMasterStudioEQ()
    let reverb = AVAudioUnitReverb()
    let glueComp = makeBusGlueCompressor()
    let peakLimiter = makeApplePeakLimiter()

    private(set) var drumSourceLabel: String = DrumSourceLabel.appleGM
    private(set) var bassSourceLabel: String = "GM DLS"
    private(set) var keysSourceLabel: String = "GM Rhodes"
    private(set) var hornsSourceLabel: String = "GM Brass"
    private(set) var windsSourceLabel: String = "Off"
    private(set) var boundInputUID: String?
    /// The device the capture unit was bound to during setup; `finishSetup` checks it has not moved.
    private(set) var boundInputDeviceID: AudioDeviceID?
    /// The capture format the sink / tap was wired for; `finishSetup()` checks the device still delivers it.
    private var wiredInputFormat: AVAudioFormat?
    private(set) var boundOutputUID: String?
    private(set) var inputDeviceLabel: String = "Default Mic"
    private(set) var avoidedBluetoothMicName: String? = nil
    private(set) var outputSampleRate: Double = 48000.0
    private var micTapInstalled: Bool = false

    // Strict serial owners
    let sessionQueue = DispatchQueue(label: "livejam.session", qos: .userInteractive)
    private let midiQueue = DispatchQueue(label: "livejam.midi", qos: .userInteractive)
    private let recordQueue = DispatchQueue(label: "livejam.record", qos: .utility)

    // Explicit FSM 1 (owned exclusively by sessionQueue!)
    private(set) var sessionFSM = SessionLifecycleFSM()

    // Explicit FSM 5 (owned exclusively by midiQueue!)
    private var nextNoteId: UInt64 = 1
    private var midiEvents: [QueuedAction] = []
    private var voiceLedger = MidiVoiceLedger()
    private var dispatchTimer: DispatchSourceTimer?
    private var midiJamStartHostSec: Double = 0.0
    private var midiActive: Bool = false
    private var midiDrumsMuted: Bool = false
    private var midiBassMuted: Bool = false
    private var midiKeysMuted: Bool = false
    private var midiHornsMuted: Bool = false
    private var midiWindsMuted: Bool = false
    private var unmutedDrumsVolume: Float = 0.80
    private var unmutedStudioDrumsVolume: Float = 1.0
    private var unmutedBassVolume: Float = 0.48
    private var unmutedKeysVolume: Float = 0.48
    private var unmutedHornsVolume: Float = 0.62
    private var unmutedWindsVolume: Float = 0.72
    private var drumsGainScale: Float = 1.0
    private var bassGainScale: Float = 1.0
    private var keysGainScale: Float = 1.0
    private var hornsGainScale: Float = 1.0
    private var windsGainScale: Float = 1.0
    /// Set exactly once by whichever `stop()` gets there first (any thread, including `deinit`).
    private let stopCondition = NSCondition()
    private var finalRecording: RecordingResult?
    private let stopped = Atomic<Bool>(false)
    private static let midiLeadWindowSec = 0.045

    // Each serial queue is tagged so a call that is ALREADY on it runs inline instead of deadlocking in `sync`.
    private let sessionQueueKey = DispatchSpecificKey<Bool>()
    private let midiQueueKey = DispatchSpecificKey<Bool>()
    private let recordQueueKey = DispatchSpecificKey<Bool>()

    // SessionQueue-owned analysis & calibration state
    private var lookaheadTimer: DispatchSourceTimer?
    private var hopAccumulator: [Float] = []
    private var hopClock = HopTimeline()
    private var endingDispatched: Bool = false
    private var calClickTimes: [Double] = []
    private var calDetectedOnsets: [Double] = []
    private var calNoiseSamples: [Double] = []
    private var calFrozenGate: Double = 0.025
    private var calStartSec: Double = 0.0
    private var calLastPeakSec: Double = -1.0

    private(set) var sampleRate: Double = 48000.0

    // Route / configuration changes. Setup, a notification thread and `stop()` can all touch this state at
    // once, so it lives behind ONE lock; the debounce flags below it belong to sessionQueue.
    private struct RouteState {
        var gate = SetupRouteGate()
        var observers: [NSObjectProtocol] = []
        /// The input device's own I/O buffer size before we asked for 256 frames (restored in `stop()`).
        var savedInputBufferFrames: (device: AudioDeviceID, frames: UInt32, requested: UInt32)?
    }
    private let routeState = OSAllocatedUnfairLock(uncheckedState: RouteState())
    private static let routeChangeDebounceMs = 250
    private var routeChangePending: Bool = false
    private var routeChangeFromOutput: Bool = false
    private var routeChangeDispatched: Bool = false

    // Recording owned exclusively by recordQueue (gated via sessionQueue!)
    private let writer = MonoRecordingWriter()
    private var writerSkippedFrames = 0    // sessionQueue: skipped for the disk since the last chunk it accepted
    private var recordOverflowWarned: Bool = false   // sessionQueue
    private let recordWriterActive = Atomic<Bool>(false)
    private let recordBacklog = Atomic<Int>(0)

    /// True while `mic_dry.wav` is open and accepting audio (any thread).
    var isRecordingActive: Bool { recordWriterActive.load(ordering: .acquiring) }

    // Connected modules and callbacks. Assign them ONLY inside `configureBeforeStart` (nothing is running yet)
    // or inside `wire { ... }` (which holds the queues that read them) — never bare from another thread.
    // `onWarning` can be called from any queue, so it belongs in `configureBeforeStart`.
    var ear: LiveMusicalEar?
    var brain: LiveBandBrain?
    var polyTracker: PolyphonicGuitarTracker?
    var onHudUpdate: ((EarFrame, BandDecision?) -> Void)?
    /// (events timed from the tracker's stream start, that stream start on the host clock). The stream start is
    /// re-based when a capture gap is skipped; see `takeRelativeSeconds` for putting an event on the take's timeline.
    var onGuitarVisualEvents: (([GuitarVisualEvent], Double) -> Void)?
    var onJamClockStarted: ((Double, Double) -> Void)?
    var onTrackActivity: ((String) -> Void)?
    var onRouteChanged: (() -> Void)?
    var onCalibrationStep: ((String, Int, Int) -> Void)?
    var onInputLevel: ((Double) -> Void)?
    var onCountInBeat: ((Int, Int) -> Void)?
    var onEndingComplete: (() -> Void)?
    /// A calm, human-readable heads-up (recording unavailable, a device that would not bind, ...). Never fatal.
    var onWarning: ((String) -> Void)?
    var suppressConsoleLogs: Bool = false
    var couchMode: Bool = false
    /// Polled while setup waits on the first-launch microphone prompt, so a shutdown signal can end the wait
    /// (setup then throws `setupCancelledErrorCode`). Set it before calling setup; any thread may be asked.
    var setupCancelCheck: (() -> Bool)?
    private var isMicOnlyMonitor: Bool = false

    init(selectedChannel: Int? = nil, outputEngine: AVAudioEngine = AVAudioEngine()) {
        engine = outputEngine
        micRing = RealtimeMicRingBuffer(capacity: Self.micRingCapacity, selectedChannel: selectedChannel)
        sessionQueue.setSpecific(key: sessionQueueKey, value: true)
        midiQueue.setSpecific(key: midiQueueKey, value: true)
        recordQueue.setSpecific(key: recordQueueKey, value: true)
    }

    deinit {
        _ = finishStop(reason: "deinit", finalRelease: true)
    }

    private func syncOnSession<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: sessionQueueKey) != nil { return try body() }
        return try sessionQueue.sync(execute: body)
    }

    private func syncOnMidi<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: midiQueueKey) != nil { return try body() }
        return try midiQueue.sync(execute: body)
    }

    private func syncOnRecord<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: recordQueueKey) != nil { return try body() }
        return try recordQueue.sync(execute: body)
    }

    /// Runs `body` while holding BOTH the session and MIDI queues — the only threads that read the connected
    /// modules and callbacks — so they can be (re)assigned on a running engine without a data race.
    func wire(_ body: () -> Void) {
        syncOnSession { syncOnMidi(body) }
    }

    private func emitWarning(_ message: String) {
        if !suppressConsoleLogs { fputs("  [Audio] \(message)\n", stderr) }
        onWarning?(message)
    }

    /// Where a user may install their own studio kit (a folder of WAV one-shots with a `kit_manifest.json`),
    /// for example one extracted from their own Logic Pro library by `jam_bench/extract_studio_kit.py`.
    static var userStudioKitURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("FretPositive/kit_socal")
    }

    /// The external studio kit to play, if one is on this Mac: inside the app bundle or next to the binary
    /// (local development builds only — release builds ship without it), in the working directory, or in the
    /// user's Application Support folder. Nil when there is none; the band then plays the built-in acoustic kit.
    static func resolveStudioKitURL() -> URL? {
        let exeDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        var candidates: [URL] = []
        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appendingPathComponent("kit_socal"))
        }
        candidates.append(contentsOf: [
            exeDir.appendingPathComponent("kit_socal"),
            exeDir.appendingPathComponent("../Resources/kit_socal").standardizedFileURL,
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("live_jam/kit_socal"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("kit_socal"),
        ])
        if let userKit = userStudioKitURL { candidates.append(userKit) }
        for c in candidates where FileManager.default.fileExists(atPath: c.appendingPathComponent("kit_manifest.json").path) {
            return c
        }
        return nil
    }

    static func resolveStudioBassURL(style: JamStyle) -> URL? {
        let path: String
        switch style {
        case .neosoul, .orchestra:
            path = "/Library/Application Support/Logic/Sampler Instruments/02 Bass/01 Acoustic Bass/Upright Jazz Bass.exs"
        case .funk, .blues:
            path = "/Library/Application Support/Logic/Sampler Instruments/02 Bass/02 Electric Bass/Fingerstyle Electric Bass.exs"
        }
        return FileManager.default.fileExists(atPath: path) ? URL(fileURLWithPath: path) : nil
    }

    static func resolveStudioKeysURL(style: JamStyle) -> URL? {
        guard style == .orchestra else { return nil }
        let path = "/Library/Application Support/Logic/Sampler Instruments/09 Orchestral/09 Strings/String Ensemble.exs"
        return FileManager.default.fileExists(atPath: path) ? URL(fileURLWithPath: path) : nil
    }

    static func resolveStudioHornsURL(style: JamStyle) -> URL? {
        let path = (style == .orchestra)
            ? "/Library/Application Support/Logic/Sampler Instruments/09 Orchestral/02 Brass/French Horns Legato.exs"
            : "/Library/Application Support/Logic/Sampler Instruments/09 Orchestral/02 Brass/Full Brass Staccato.exs"
        return FileManager.default.fileExists(atPath: path) ? URL(fileURLWithPath: path) : nil
    }

    static func resolveStudioWindsURL() -> URL? {
        let path = "/Library/Application Support/Logic/Sampler Instruments/09 Orchestral/01 Woodwinds/Flute Solo Legato.exs"
        return FileManager.default.fileExists(atPath: path) ? URL(fileURLWithPath: path) : nil
    }

    /// Builds and starts the band (and, with `attachMicTap`, the dedicated mic engine).
    ///
    /// `configureBeforeStart` runs once the capture sample rate is known and BEFORE the mic engine, its drain
    /// timer or any notification observer can call back: assign `onWarning`, `onRouteChanged`, and every other
    /// callback or module that is ready there. Anything that only exists later (an ear built from calibration
    /// results) goes through `wire { ... }`.
    ///
    /// If setup throws, everything it had built is torn down first — the engine is then stopped for good.
    func setupAudio(
        recordDir: URL?,
        style: JamStyle = .funk,
        attachMicTap: Bool = true,
        preferredInputDeviceID: AudioDeviceID? = nil,
        configureBeforeStart: ((Double) -> Void)? = nil
    ) throws -> Double {
        guard !stopped.load(ordering: .acquiring) else { throw Self.alreadyStoppedError }
        do {
            observeConfigurationChanges()
            try buildAndStartBand(style: style)
            if attachMicTap {
                try setupAndStartInputEngine(recordDir: recordDir, preferredInputDeviceID: preferredInputDeviceID, configureBeforeStart: configureBeforeStart)
            } else {
                sampleRate = outputSampleRate
                wire { configureBeforeStart?(sampleRate) }
            }
            try finishSetup()
            return sampleRate
        } catch {
            stop(reason: "setup_failed")
            throw error
        }
    }

    private static var alreadyStoppedError: NSError {
        NSError(domain: "LiveJam", code: 14, userInfo: [NSLocalizedDescriptionKey: "This audio engine has already been stopped."])
    }

    private func buildAndStartBand(style: JamStyle) throws {
        let outFmt = engine.outputNode.outputFormat(forBus: 0)
        let outRate = outFmt.sampleRate > 0 ? outFmt.sampleRate : 48000.0
        outputSampleRate = outRate
        guard let stereoFmt = AVAudioFormat(standardFormatWithSampleRate: outRate, channels: 2) else {
            throw NSError(domain: "LiveJam", code: 15, userInfo: [NSLocalizedDescriptionKey: "The audio output reports an unusable format (\(outRate) Hz)."])
        }

        let levels = StudioBandLevels(style: style)
        let rack = levels.makeDrumRack(sampleRate: outRate)
        let useStudioDrums: Bool
        if let kitLabel = rack.loadBestKit(externalKit: externalStudioKitURL) {
            studioDrums = rack
            studioDrumNode = rack.makeSourceNode(format: stereoFmt)
            drumSourceLabel = kitLabel
            useStudioDrums = true
        } else {
            drumSourceLabel = DrumSourceLabel.appleGM
            useStudioDrums = false
        }

        // 5-bus studio mix chain -> Master EQ -> Reverb -> Glue Compressor -> Peak Limiter -> Output
        let nodes = StudioBandNodes(
            drumSource: studioDrumNode ?? drums, bass: bass, keys: keys, keysEQ: keysEQ, horns: horns, winds: winds,
            mixer: bandMixer, masterEQ: masterEQ, reverb: reverb, glueComp: glueComp, limiter: peakLimiter
        )
        try buildStudioBandGraph(on: engine, nodes: nodes, format: stereoFmt, style: style)

        let labels = try loadStudioBandInstruments(style: style, gmDrums: useStudioDrums ? nil : drums, bass: bass, keys: keys, horns: horns, winds: winds)
        bassSourceLabel = labels.bass
        keysSourceLabel = labels.keys
        hornsSourceLabel = labels.horns
        windsSourceLabel = labels.winds

        syncOnMidi {
            unmutedDrumsVolume = levels.gmDrums
            unmutedStudioDrumsVolume = levels.studioDrums
            // The GM level must live in `unmutedBassVolume` too, or the first unmute / fader move snaps it back.
            unmutedBassVolume = labels.bassIsGM ? StudioBandLevels.gmBassFallback : levels.bass
            unmutedKeysVolume = levels.keys
            unmutedHornsVolume = levels.horns
            unmutedWindsVolume = levels.winds
            for track in ["drums", "bass", "keys", "horns", "winds"] { applyBusVolumeOnMidiQueue(track) }
        }
        bandMixer.outputVolume = couchMode ? 0.44 : 0.62
        engine.mainMixerNode.outputVolume = 1.0 // `stop()` fades this node; a fresh setup always starts at unity

        try engine.start()
        boundOutputUID = boundDeviceUID(of: engine.outputNode.audioUnit)
    }

    func beginSoloTimeline(at now: Double) {
        syncOnSession {
            isMicOnlyMonitor = true
            hopAccumulator.removeAll(keepingCapacity: true)
            hopAccumulator.reserveCapacity(ear?.hopSize ?? 1024)
            hopClock.reset()
            _ = sessionFSM.send(.beginJamCountIn, atSec: 0)
            _ = sessionFSM.send(.startJam(startHostSec: now), atSec: 0)
        }
    }

    /// Starts ONLY the dedicated microphone capture engine (zero backing audio!) for instant Solo Rousseau Piano visualization!
    /// Pass `recordDir` to save `mic_dry.wav` during Solo Glow for real-guitar analysis & debugging.
    /// `configureBeforeStart` wires `ear`, `polyTracker` and callbacks BEFORE the mic engine starts (zero startup race!).
    func startMicOnlyMonitor(
        recordDir: URL? = nil,
        preferredInputDeviceID: AudioDeviceID? = nil,
        configureBeforeStart: ((Double) -> Void)? = nil
    ) throws -> Double {
        guard !stopped.load(ordering: .acquiring) else { throw Self.alreadyStoppedError }
        observeConfigurationChanges()
        do {
            let sr = try setupAndStartInputEngine(recordDir: recordDir, preferredInputDeviceID: preferredInputDeviceID, configureBeforeStart: configureBeforeStart)
            let now = ProcessInfo.processInfo.systemUptime
            beginSoloTimeline(at: now)
            try finishSetup()
            return sr
        } catch {
            stop(reason: "setup_failed")
            throw error
        }
    }

    /// Dedicated separate `inputEngine` for mic capture!
    /// Never touches `engine.outputNode`, so binding MacBook Pro Microphone while AirPods are active
    /// succeeds cleanly with ZERO CoreAudio aggregate-device error and ZERO AirPods 16 kHz HFP downgrade!
    @discardableResult
    private func setupAndStartInputEngine(recordDir: URL?, preferredInputDeviceID: AudioDeviceID?, configureBeforeStart: ((Double) -> Void)?) throws -> Double {
        guard let authorized = checkMicrophoneAuthorized(cancelCheck: setupCancelCheck) else {
            throw NSError(domain: "LiveJam", code: Self.setupCancelledErrorCode, userInfo: [
                NSLocalizedDescriptionKey: "Cancelled while waiting for microphone permission."
            ])
        }
        guard authorized else {
            let permission = currentMicPermission()
            throw NSError(domain: "LiveJam", code: permission == .restricted ? 13 : 10, userInfo: [
                NSLocalizedDescriptionKey: micPermissionBlockedMessage(permission)
            ])
        }
        var warnings: [String] = []
        let inNode = inputEngine.inputNode
        let devices = listAudioInputDevices()
        let (chosenIn, avoidedBT) = resolvePreferredInputDevice(devices: devices, requestedID: preferredInputDeviceID)
        avoidedBluetoothMicName = avoidedBT
        if let chosen = chosenIn {
            inputDeviceLabel = chosen.name
            let sysDefIn = getDefaultInputDeviceID()
            var boundID = chosen.id
            if chosen.id != sysDefIn {
                var devID = chosen.id
                let bindErr: OSStatus = inNode.audioUnit.map {
                    AudioUnitSetProperty($0, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &devID, UInt32(MemoryLayout<AudioDeviceID>.size))
                } ?? kAudioUnitErr_Uninitialized
                if bindErr != noErr {
                    // The capture engine stays on the system default input: say so, instead of naming (and
                    // claiming to have avoided Bluetooth with) a device we are not actually listening to.
                    boundID = sysDefIn
                    avoidedBluetoothMicName = nil
                    inputDeviceLabel = devices.first(where: { $0.id == sysDefIn })?.name ?? getAudioDeviceName(sysDefIn)
                    warnings.append("Couldn't switch to \(chosen.name) (error \(bindErr)), so the band is listening on \(inputDeviceLabel).")
                }
            }
            let actualID = boundDeviceID(of: inNode.audioUnit) ?? boundID
            boundInputDeviceID = actualID
            boundInputUID = audioDeviceUID(actualID)
            inputDeviceLabel = getAudioDeviceName(actualID)
            requestLowLatencyInputBuffer(deviceID: actualID, sampleRate: inNode.outputFormat(forBus: 0).sampleRate)
        }
        if boundInputDeviceID == nil { boundInputDeviceID = boundDeviceID(of: inNode.audioUnit) }
        if boundInputUID == nil { boundInputUID = boundInputDeviceID.flatMap(audioDeviceUID) }
        let tapInFmt = inNode.outputFormat(forBus: 0)
        if let problem = Self.inputFormatProblem(channels: Int(tapInFmt.channelCount), sampleRate: tapInFmt.sampleRate, device: inputDeviceLabel) {
            throw NSError(domain: "LiveJam", code: 11, userInfo: [NSLocalizedDescriptionKey: problem])
        }
        if let channel = micRing.selectedChannel, !(0..<Int(tapInFmt.channelCount)).contains(channel) {
            throw NSError(domain: "LiveJam", code: 12, userInfo: [
                NSLocalizedDescriptionKey: "\(inputDeviceLabel) has \(tapInFmt.channelCount) input channels. Channel \(channel + 1) is unavailable."
            ])
        }
        let sampleFormat: MicSampleFormat
        switch tapInFmt.commonFormat {
        case .pcmFormatFloat32: sampleFormat = .float32
        case .pcmFormatInt16: sampleFormat = .int16
        case .pcmFormatInt32: sampleFormat = .int32
        default:
            throw NSError(domain: "LiveJam", code: 12, userInfo: [
                NSLocalizedDescriptionKey: "\(inputDeviceLabel) delivers a sample format this app can't read. Try another input device."
            ])
        }
        sampleRate = tapInFmt.sampleRate
        wiredInputFormat = tapInFmt
        let sr = sampleRate

        // Setup notifications only mark the startup invalid. Live callbacks begin after finishSetup().
        wire { configureBeforeStart?(sr) }

        if let dir = recordDir, let warning = openRecordingFile(in: dir) { warnings.append(warning) }
        for warning in warnings { emitWarning(warning) }

        syncOnSession { micRing.reset() }
        micRing.setChannelHold(sampleRate: sr) // nothing is pushing yet
        let isInterleaved = tapInFmt.isInterleaved
        let chCount = Int(tapInFmt.channelCount)
        if sampleFormat == .float32 {
            // Council low-latency capture path: attach AVAudioSinkNode directly to inputEngine.inputNode!
            // Runs at the 256-frame (~5.3ms) hardware I/O quantum instead of installTap's ~100ms chunks!
            let state = MicSinkState(ring: micRing, rate: sr, interleaved: isInterleaved, channels: chCount)
            let sink = LJMicSink(state, Unmanaged.passUnretained(state).toOpaque())
            // The device can change format between the query above and these calls; AVAudioEngine then raises.
            try withObjCExceptionBarrier(while: "connecting the microphone") {
                inputEngine.attach(sink)
                inputEngine.connect(inNode, to: sink, format: tapInFmt)
            }
            micSinkNode = sink
            usingSinkNode = true
        } else {
            try installMicTap(on: inNode, sampleRate: sr, isInterleaved: isInterleaved, channelCount: chCount, format: sampleFormat)
            usingSinkNode = false
        }
        micTapInstalled = true

        // Drain the SPSC ring every 4ms on sessionQueue (zero audio-thread allocations/dispatch!). Both capture
        // paths — sink node and tap fallback — feed the same ring, so there is one consumer and one clock.
        let dTimer = DispatchSource.makeTimerSource(queue: sessionQueue)
        dTimer.schedule(deadline: .now(), repeating: .milliseconds(4), leeway: .microseconds(500))
        dTimer.setEventHandler { [weak self] in self?.drainMicRing(sampleRate: sr) }
        // Published on the queue that owns it. A `stop()` that already ran its final drain will never cancel
        // this timer, so it must never start.
        let timerPublished: Bool = syncOnSession {
            guard !stopped.load(ordering: .acquiring) else { return false }
            micDrainTimer = dTimer
            dTimer.resume()
            return true
        }
        guard timerPublished else {
            dTimer.resume(); dTimer.cancel()
            throw Self.alreadyStoppedError
        }

        // Everything above — the device bind, the 256-frame buffer request, the sink / tap wiring — changed the
        // capture engine's own configuration, and its notifications were ignored as ours. The wiring is final
        // now: from here on `finishSetup()` judges a capture-side change by what it did to the engine.
        routeState.withLockUnchecked { $0.gate.endInputSetupMutations() }
        do {
            try inputEngine.start()
        } catch {
            // If AVAudioSinkNode ever hits an exotic device constraint, fall back seamlessly to installTap!
            guard usingSinkNode else { throw error }
            routeState.withLockUnchecked { $0.gate.beginInputSetupMutations() } // re-wiring is ours again
            if let s = micSinkNode {
                micSinkNode = nil
                try withObjCExceptionBarrier(while: "re-wiring the microphone") {
                    inputEngine.disconnectNodeInput(s)
                    inputEngine.detach(s)
                }
            }
            usingSinkNode = false
            try installMicTap(on: inNode, sampleRate: sr, isInterleaved: isInterleaved, channelCount: chCount, format: sampleFormat)
            routeState.withLockUnchecked { $0.gate.endInputSetupMutations() }
            try inputEngine.start()
        }
        return sampleRate
    }

    /// Tap fallback (non-Float32 devices, or a device the sink node cannot start on). The tap thread only copies
    /// into the lock-free ring: no per-callback array, no `sessionQueue.async` backlog, and the tap's buffer is
    /// never touched outside the callback.
    private func installMicTap(on inNode: AVAudioInputNode, sampleRate sr: Double, isInterleaved: Bool, channelCount: Int, format: MicSampleFormat) throws {
        let ringRef = micRing
        let secondsPerTick = AudioHostClock.secondsPerTick
        let tap: AVAudioNodeTapBlock = { buf, when in
            let fc = Int(buf.frameLength)
            guard fc > 0 else { return }
            let startHost = when.isHostTimeValid && when.hostTime > 0
                ? Double(when.hostTime) * secondsPerTick
                : Double(mach_absolute_time()) * secondsPerTick - Double(fc) / sr
            ringRef.push(audioBufferList: buf.audioBufferList, frameCount: fc, endHostSec: startHost + Double(fc) / sr,
                         isInterleaved: isInterleaved, channelCount: channelCount, format: format,
                         sampleTime: Double(when.sampleTime), sampleTimeValid: when.isSampleTimeValid,
                         sampleRate: sr)
        }
        try withObjCExceptionBarrier(while: "tapping the microphone") {
            inNode.installTap(onBus: 0, bufferSize: 512, format: nil, block: tap)
        }
    }

    /// The slowest capture rate the analysis is built for: below it the tracker's and the ear's windows no
    /// longer cover the guitar's range (a telephony-rate Bluetooth route is 8 kHz or 16 kHz, never less).
    static let minInputSampleRate = 8000.0

    /// Nil when the live input format can be captured; otherwise what to tell the player.
    static func inputFormatProblem(channels: Int, sampleRate: Double, device: String) -> String? {
        guard channels > 0, sampleRate.isFinite, sampleRate > 0 else {
            return "No active audio input device detected (channels=\(channels), rate=\(sampleRate))."
        }
        guard sampleRate >= minInputSampleRate else {
            return "\(device) is running at \(Int(sampleRate.rounded())) Hz, below the \(Int(minInputSampleRate)) Hz this app needs. Raise its sample rate in Audio MIDI Setup, or pick another input."
        }
        return nil
    }

    /// Keep about 5.3 ms per hardware quantum at the common interface rates.
    static func inputBufferFrames(sampleRate: Double) -> UInt32 {
        sampleRate <= 48000 ? 256 : (sampleRate <= 96000 ? 512 : 1024)
    }

    static func originalBufferToRestore(current: UInt32, requested: UInt32, original: UInt32) -> UInt32? {
        current == requested ? original : nil
    }

    private func requestLowLatencyInputBuffer(deviceID: AudioDeviceID, sampleRate: Double) {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var original: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let haveOriginal = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &original) == noErr && original > 0
        var requested = Self.inputBufferFrames(sampleRate: sampleRate)
        guard haveOriginal, original != requested,
              AudioObjectSetPropertyData(deviceID, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &requested) == noErr else { return }
        // A driver may clamp the request to its own range. `stop()` restores the original only while the
        // device still holds the size WE left it at, so remember what was actually applied.
        var readBack: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        let haveReadBack = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &readBack) == noErr
        guard let applied = Self.appliedBufferToRemember(requested: requested, readBack: haveReadBack ? readBack : nil, original: original) else { return }
        routeState.withLockUnchecked { $0.savedInputBufferFrames = (deviceID, original, applied) }
    }

    /// The buffer size the device ended up with after our request (`readBack`, or the request itself when the
    /// device would not say), or nil when the driver left it at `original` and there is nothing to restore.
    static func appliedBufferToRemember(requested: UInt32, readBack: UInt32?, original: UInt32) -> UInt32? {
        let applied = readBack.flatMap { $0 > 0 ? $0 : nil } ?? requested
        return applied == original ? nil : applied
    }

    private func restoreInputBufferFrameSize() {
        // Taken under the lock, so a `stop()` racing setup restores the device exactly once.
        let taken = routeState.withLockUnchecked { state in
            defer { state.savedInputBufferFrames = nil }
            return state.savedInputBufferFrames
        }
        guard let saved = taken else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var current: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(saved.device, &addr, 0, nil, &size, &current) == noErr,
              var frames = Self.originalBufferToRestore(current: current, requested: saved.requested, original: saved.frames) else { return }
        _ = AudioObjectSetPropertyData(saved.device, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &frames)
    }

    /// Opens `mic_dry.wav`. A recording that cannot be created must never cost the player their jam: on failure
    /// this returns a warning to show, and the session simply runs without a recording.
    func openRecordingFile(in dir: URL) -> String? {
        do {
            try syncOnRecord { try writer.open(in: dir, sampleRate: sampleRate) }
            recordWriterActive.store(true, ordering: .releasing)
            return nil
        } catch {
            return "Recording is off for this session: the session file couldn't be created (\(error.localizedDescription))."
        }
    }

    // MARK: - Route / Configuration Changes

    private func boundDeviceID(of unit: AudioUnit?) -> AudioDeviceID? {
        guard let unit else { return nil }
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout.size(ofValue: id))
        guard AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                                   0, &id, &size) == noErr, id != 0 else { return nil }
        return id
    }

    private func boundDeviceUID(of unit: AudioUnit?) -> String? {
        boundDeviceID(of: unit).flatMap(audioDeviceUID)
    }

    static let routeChangedDuringSetupErrorCode = 17
    static let setupCancelledErrorCode = 19

    /// What setup built, as it stands right now.
    struct SetupProbe {
        var enginesRunning: Bool
        var inputDeviceStillBound: Bool
        var inputFormatUnchanged: Bool
    }

    private func probeSetup() -> SetupProbe {
        // A notification is only a hint, and one can be missed. Look at what setup actually built.
        var probe = SetupProbe(
            enginesRunning: (isMicOnlyMonitor || engine.isRunning) && (!micTapInstalled || inputEngine.isRunning),
            inputDeviceStillBound: !micTapInstalled || boundInputDeviceID == nil
                || boundDeviceID(of: inputEngine.inputNode.audioUnit) == boundInputDeviceID,
            inputFormatUnchanged: true)
        if micTapInstalled, let wired = wiredInputFormat {
            let now = inputEngine.inputNode.outputFormat(forBus: 0)
            probe.inputFormatUnchanged = now.sampleRate == wired.sampleRate && now.channelCount == wired.channelCount
        }
        return probe
    }

    static let setupSettleAttempts = 4

    /// Ends setup atomically. The engines are inspected outside the lock (CoreAudio queries can block), so the
    /// gate's generation is read first and re-checked under the lock: a notification that lands while the
    /// engines are being inspected makes the inspection stale, and it is simply repeated. A route that is
    /// still changing after a few rounds fails setup. Internal (and `probe` injectable) for the self-tests.
    func settleSetup(probe: () -> SetupProbe) -> Bool {
        for _ in 0..<Self.setupSettleAttempts {
            let generation = routeState.withLockUnchecked { $0.gate.changeGeneration }
            let seen = probe()
            let outcome = routeState.withLockUnchecked {
                $0.gate.finish(observedGeneration: generation, enginesRunning: seen.enginesRunning,
                               inputDeviceStillBound: seen.inputDeviceStillBound,
                               inputFormatUnchanged: seen.inputFormatUnchanged)
            }
            switch outcome {
            case .running: return true
            case .refused: return false
            case .recheck: continue
            }
        }
        routeState.withLockUnchecked { $0.gate.abort() }
        return false
    }

    /// The setup gate's phase (any thread).
    var setupRoutePhase: SetupRouteGate.Phase { routeState.withLockUnchecked { $0.gate.phase } }

    private func finishSetup() throws {
        guard settleSetup(probe: probeSetup) else {
            throw NSError(domain: "LiveJam", code: Self.routeChangedDuringSetupErrorCode, userInfo: [
                NSLocalizedDescriptionKey: "The audio route changed during setup. Start again on the new route."
            ])
        }
    }

    /// Both engines are observed from the first line of setup — an interface unplug can notify only the capture
    /// engine — and `SetupRouteGate` tells our own capture-setup mutations from a real change.
    private func observeConfigurationChanges() {
        var tokens: [NSObjectProtocol] = []
        for (source, isInput) in [(engine, false), (inputEngine, true)] {
            tokens.append(NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: source,
                queue: nil
            ) { [weak self] _ in
                self?.noteConfigurationChange(fromInputEngine: isInput)
            })
        }
        routeState.withLockUnchecked { $0.observers.append(contentsOf: tokens) }
        // A `stop()` that ran while the tokens were being created has already emptied the list.
        if stopped.load(ordering: .acquiring) { removeConfigurationObservers() }
    }

    private func removeConfigurationObservers() {
        let tokens = routeState.withLockUnchecked { state in
            defer { state.observers.removeAll() }
            return state.observers
        }
        for token in tokens { NotificationCenter.default.removeObserver(token) }
    }

    /// macOS posts a burst of these when AirPods connect or a device re-negotiates its format. They are
    /// coalesced into ONE `onRouteChanged`, delivered on `sessionQueue` after the burst settles.
    /// Internal (not private) only so the self-tests can deliver one at an exact moment.
    func noteConfigurationChange(fromInputEngine: Bool) {
        guard !stopped.load(ordering: .acquiring) else { return }
        let disposition = routeState.withLockUnchecked { $0.gate.note(fromInputEngine: fromInputEngine) }
        guard disposition == .liveRouteChange else { return }
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            if !fromInputEngine { self.routeChangeFromOutput = true }
            guard !self.routeChangePending, !self.routeChangeDispatched else { return }
            self.routeChangePending = true
            self.sessionQueue.asyncAfter(deadline: .now() + .milliseconds(Self.routeChangeDebounceMs)) { [weak self] in
                guard let self = self else { return }
                self.routeChangePending = false
                guard !self.stopped.load(ordering: .acquiring) else { return }
                // AVAudioEngine stops itself before posting a real change. A capture-side notification that
                // leaves the mic engine running is start-up noise from binding the device, not a lost route.
                guard self.routeChangeFromOutput || !self.inputEngine.isRunning else { return }
                self.routeChangeDispatched = true
                self.onRouteChanged?()
            }
        }
    }

    func verifyAudioGraphRouting() -> (ok: Bool, details: String) {
        let drumNode: AVAudioNode = studioDrumNode ?? drums
        let dOut = engine.outputConnectionPoints(for: drumNode, outputBus: 0)
        let bOut = engine.outputConnectionPoints(for: bass, outputBus: 0)
        let kOut = engine.outputConnectionPoints(for: keysEQ, outputBus: 0)
        let hOut = engine.outputConnectionPoints(for: horns, outputBus: 0)
        let wOut = engine.outputConnectionPoints(for: winds, outputBus: 0)
        let mOut = engine.outputConnectionPoints(for: bandMixer, outputBus: 0)
        let eqOut = engine.outputConnectionPoints(for: masterEQ, outputBus: 0)
        let rOut = engine.outputConnectionPoints(for: reverb, outputBus: 0)
        let cOut = engine.outputConnectionPoints(for: glueComp, outputBus: 0)
        let lOut = engine.outputConnectionPoints(for: peakLimiter, outputBus: 0)
        let hasSampleMidi = (bass.auAudioUnit.scheduleMIDIEventBlock != nil &&
                             keys.auAudioUnit.scheduleMIDIEventBlock != nil &&
                             horns.auAudioUnit.scheduleMIDIEventBlock != nil &&
                             winds.auAudioUnit.scheduleMIDIEventBlock != nil)
        let ok = (dOut.first?.node === bandMixer && bOut.first?.node === bandMixer &&
                  kOut.first?.node === bandMixer && hOut.first?.node === bandMixer &&
                  wOut.first?.node === bandMixer &&
                  mOut.first?.node === masterEQ && eqOut.first?.node === reverb &&
                  rOut.first?.node === glueComp && cOut.first?.node === peakLimiter &&
                  lOut.first?.node === engine.mainMixerNode && hasSampleMidi)
        let desc = "5-bus(drums/bass/keysEQ/horns/winds)->mixer->EQ->reverb->glueComp->limiter->main | sampleMIDI=\(hasSampleMidi)"
        return (ok, desc)
    }

    /// sessionQueue: takes everything the capture ring holds and hands it to calibration / analysis / the writer.
    @discardableResult
    func drainMicRing(sampleRate sr: Double, final: Bool = false) -> Bool {
        let drained = micDrainScratch.withUnsafeMutableBufferPointer { scratch in
            let drained = micRing.drain(into: scratch, sampleRate: sr)
            sanitizeNonFiniteSamples(UnsafeMutableBufferPointer(rebasing: scratch.prefix(drained.count)))
            return drained
        }
        guard drained.count > 0 else { return false }
        micDrainScratch.withUnsafeBufferPointer { scratch in
            handleCapturedMonoOnSessionQueue(mono: UnsafeBufferPointer(rebasing: scratch.prefix(drained.count)),
                                             bufStartSec: drained.startHostSec, sr: sr, dropped: drained.dropped, final: final)
        }
        return true
    }

    private func handleCapturedMonoOnSessionQueue(mono: UnsafeBufferPointer<Float>, bufStartSec: Double, sr: Double, dropped: Int, final: Bool = false) {
        if sessionFSM.state == .countingIn, let onInputLevel, !mono.isEmpty {
            var power: Float = 0
            vDSP_measqv(mono.baseAddress!, 1, &power, vDSP_Length(mono.count))
            onInputLevel(min(1, max(0, (10 * log10(max(Double(power), 1e-12)) + 54) / 44)))
        }
        if sessionFSM.isCalibratingNoise || sessionFSM.isCalibratingTaps {
            if !final { processCalibrationBuffer(mono: mono, bufStartSec: bufStartSec, sr: sr) }
            return
        }
        guard sessionFSM.isAnalysisAllowed, let startHost = sessionFSM.jamStartHostSec else { return }

        enqueueRecording(mono: mono, bufStartSec: bufStartSec, jamStart: startHost, dropped: dropped, synchronously: final)
        // The audio still queued at Stop is part of the take, so the ear hears it too (its onsets and bar
        // summaries go into the session log) — but a stopping band must not answer it.
        processLiveBuffer(mono: mono, bufStartSec: bufStartSec, jamStart: startHost, sr: sr, dropped: dropped,
                          analysisOnly: final && !isMicOnlyMonitor)
    }

    /// sessionQueue: hands one captured chunk to the writer queue. The backlog is bounded: if the disk stalls,
    /// chunks are skipped rather than piling up in memory, and the writer pads the hole with silence so the
    /// WAV stays aligned with the session timeline.
    private func enqueueRecording(mono: UnsafeBufferPointer<Float>, bufStartSec: Double, jamStart: Double, dropped: Int, synchronously: Bool) {
        guard recordWriterActive.load(ordering: .acquiring) else { return }
        let missing = dropped + writerSkippedFrames
        if synchronously {
            writerSkippedFrames = 0 // the writer pads and counts the hole in front of this chunk
            syncOnRecord { writeTimestampedMono(mono: mono, bufStartSec: bufStartSec, jamStart: jamStart, dropped: missing) }
            return
        }
        guard recordBacklog.add(mono.count, ordering: .acquiringAndReleasing).newValue <= Int(sampleRate * 4) else {
            writerSkippedFrames += mono.count + dropped
            recordBacklog.subtract(mono.count, ordering: .acquiringAndReleasing)
            if !recordOverflowWarned {
                recordOverflowWarned = true
                emitWarning("The disk fell behind, so the recording has a short silent gap. The jam is unaffected.")
            }
            return
        }
        writerSkippedFrames = 0
        let recording = Array(mono) // The writer outlives the drain buffer.
        recordQueue.async { [self] in
            recording.withUnsafeBufferPointer {
                self.writeTimestampedMono(mono: $0, bufStartSec: bufStartSec, jamStart: jamStart, dropped: missing)
            }
            self.recordBacklog.subtract(recording.count, ordering: .acquiringAndReleasing)
        }
    }

    private func writeTimestampedMono(mono: UnsafeBufferPointer<Float>, bufStartSec: Double, jamStart: Double, dropped: Int) {
        do {
            try writer.writeTimestampedMono(mono, startSec: bufStartSec - jamStart, discontinuity: dropped > 0, missingFrames: dropped)
        } catch {
            recordWriterActive.store(false, ordering: .releasing)
            emitWarning("Recording stopped: \(error.localizedDescription)")
        }
    }

    // MARK: - Interactive 4-Click Calibration (Driven by SessionLifecycleFSM)

    /// Sleeps in <=25ms slices so Stop / Escape lands within a frame or two instead of after the whole wait.
    /// Deadline-based, so the slices never add up to a longer beat. Returns false if cancelled.
    private func sleepCancellable(_ seconds: Double, cancelCheck: (() -> Bool)?) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        while true {
            if cancelCheck?() == true { return false }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 { return true }
            Thread.sleep(forTimeInterval: min(0.025, remaining))
        }
    }

    /// Pairs each click with the first onset in its window that no earlier click has claimed, so one strum can
    /// never be counted for two clicks (the windows overlap at fast tempos).
    static func matchCalibrationOffsets(clicks: [Double], onsets: [Double]) -> [Double] {
        var claimed = Set<Int>()
        var offsets: [Double] = []
        for c in clicks {
            if let idx = onsets.indices.first(where: { !claimed.contains($0) && onsets[$0] >= c - 0.02 && onsets[$0] <= c + 0.35 }) {
                claimed.insert(idx)
                offsets.append(onsets[idx] - c)
            }
        }
        return offsets
    }

    func runInteractiveCalibration(bpm: Double, routeFallbackOffsetSec: Double, cancelCheck: (() -> Bool)? = nil) -> (noiseThresh: Double, offsetSec: Double, matched: Int) {
        let beatSec = 60.0 / min(300.0, max(30.0, bpm.isFinite ? bpm : 120.0))
        syncOnSession {
            _ = sessionFSM.send(.beginNoiseCalibration, atSec: 0)
            calClickTimes.removeAll()
            calDetectedOnsets.removeAll()
            calNoiseSamples.removeAll()
            calLastPeakSec = -1.0
            calStartSec = ProcessInfo.processInfo.systemUptime
        }

        onCalibrationStep?("noise", 0, 4)
        if !suppressConsoleLogs {
            fputs("  [Calibrating] Hold quiet for 1 second (measuring room noise floor)...\n", stdout)
            fflush(stdout)
        }
        guard sleepCancellable(0.95, cancelCheck: cancelCheck) else { return (0.008, routeFallbackOffsetSec, 0) }

        let adaptedThresh: Double = syncOnSession {
            _ = sessionFSM.send(.freezeNoiseBeginCountIn, atSec: 0.95)
            let sorted = calNoiseSamples.sorted()
            let p85 = sorted.isEmpty ? 0.004 : sorted[Int(Double(sorted.count) * 0.85)]
            let p95 = sorted.isEmpty ? 0.006 : sorted[Int(Double(sorted.count) * 0.95)]
            calFrozenGate = max(0.025, p95 * 3.2)
            return max(0.008, min(0.045, p85 * 2.8))
        }

        if !suppressConsoleLogs {
            fputs("  [Calibrating] Strum muted strings (or clap) on the 4 HIGH clicks after count-in:\n", stdout)
            fflush(stdout)
        }
        for i in 1...4 {
            if cancelCheck?() == true { return (adaptedThresh, routeFallbackOffsetSec, 0) }
            midiQueue.async { [weak self] in self?.triggerDrumImmediate(note: GMDrum.pedalHat, velocity: 90) }
            onCalibrationStep?("count_in", i, 4)
            if !suppressConsoleLogs {
                fputs("    Count-in \(i)...\r", stdout)
                fflush(stdout)
            }
            guard sleepCancellable(beatSec, cancelCheck: cancelCheck) else { return (adaptedThresh, routeFallbackOffsetSec, 0) }
        }

        syncOnSession {
            calDetectedOnsets.removeAll()
            calLastPeakSec = -1.0
            _ = sessionFSM.send(.beginTapCapture, atSec: 0.95 + 4 * beatSec)
        }
        for i in 1...4 {
            if cancelCheck?() == true { return (adaptedThresh, routeFallbackOffsetSec, 0) }
            syncOnSession { calClickTimes.append(ProcessInfo.processInfo.systemUptime - calStartSec) }
            midiQueue.async { [weak self] in self?.triggerDrumImmediate(note: GMDrum.rim, velocity: 118) }
            onCalibrationStep?("tap", i, 4)
            if !suppressConsoleLogs {
                fputs("    STRUM / CLAP \(i) of 4!   \r", stdout)
                fflush(stdout)
            }
            guard sleepCancellable(beatSec, cancelCheck: cancelCheck) else { return (adaptedThresh, routeFallbackOffsetSec, 0) }
        }
        guard sleepCancellable(0.30, cancelCheck: cancelCheck) else { return (adaptedThresh, routeFallbackOffsetSec, 0) }
        if !suppressConsoleLogs { fputs("\n", stdout) }

        let (clicks, onsets): ([Double], [Double]) = syncOnSession {
            _ = sessionFSM.send(.finishCalibration, atSec: 0.95 + 8 * beatSec)
            return (calClickTimes, calDetectedOnsets)
        }
        onCalibrationStep?("done", 4, 4)

        var offsets = Self.matchCalibrationOffsets(clicks: clicks, onsets: onsets)
        offsets.sort()
        if offsets.count >= 2 {
            return (adaptedThresh, max(0.0, offsets[offsets.count / 2]), offsets.count)
        }
        return (adaptedThresh, routeFallbackOffsetSec, offsets.count)
    }

    private func processCalibrationBuffer(mono: UnsafeBufferPointer<Float>, bufStartSec: Double, sr: Double) {
        let step = 256
        var pos = 0
        while pos < mono.count {
            let end = min(mono.count, pos + step)
            var sumSq: Double = 0
            for i in pos..<end { let v = Double(mono[i]); sumSq += v * v }
            let rms = sqrt(sumSq / Double(max(1, end - pos)))
            let t = (bufStartSec + Double(pos) / sr) - calStartSec
            if sessionFSM.isCalibratingNoise {
                calNoiseSamples.append(rms)
            } else if sessionFSM.isCalibratingTaps {
                if rms > calFrozenGate && (t - calLastPeakSec) > 0.22 {
                    calLastPeakSec = t
                    calDetectedOnsets.append(t)
                }
            }
            pos += step
        }
    }

    // MARK: - Live Jam Lifecycle

    func setKeysMuted(_ muted: Bool) {
        syncOnSession { brain?.keysMuted = muted }
        setTrackMuted("keys", muted)
    }

    func setHornsMuted(_ muted: Bool) {
        syncOnSession { brain?.hornsMuted = muted }
        setTrackMuted("horns", muted)
    }

    func setWindsMuted(_ muted: Bool) {
        syncOnSession { brain?.windsMuted = muted }
        setTrackMuted("winds", muted)
    }

    func setDrumsMuted(_ muted: Bool) {
        setTrackMuted("drums", muted)
    }

    func setBassMuted(_ muted: Bool) {
        setTrackMuted("bass", muted)
    }

    private func setTrackMuted(_ track: String, _ muted: Bool) {
        midiQueue.async { [weak self] in
            guard let self = self else { return }
            switch track {
            case "drums": self.midiDrumsMuted = muted
            case "bass":  self.midiBassMuted = muted
            case "keys":  self.midiKeysMuted = muted
            case "horns": self.midiHornsMuted = muted
            case "winds": self.midiWindsMuted = muted
            default: return
            }
            self.applyBusVolumeOnMidiQueue(track)
            if muted { self.silenceTrackOnMidiQueue(track) }
        }
    }

    /// midiQueue: the one place a bus level is computed — mute flag x style level x the player's fader.
    private func applyBusVolumeOnMidiQueue(_ track: String) {
        switch track {
        case "drums":
            drums.volume = midiDrumsMuted ? 0.0 : unmutedDrumsVolume * drumsGainScale
            studioDrums?.volume = midiDrumsMuted ? 0.0 : unmutedStudioDrumsVolume * drumsGainScale
        case "bass":  bass.volume = midiBassMuted ? 0.0 : unmutedBassVolume * bassGainScale
        case "keys":  keys.volume = midiKeysMuted ? 0.0 : unmutedKeysVolume * keysGainScale
        case "horns": horns.volume = midiHornsMuted ? 0.0 : unmutedHornsVolume * hornsGainScale
        case "winds": winds.volume = midiWindsMuted ? 0.0 : unmutedWindsVolume * windsGainScale
        default: break
        }
    }

    /// midiQueue: a muted track must be silent AND leave nothing behind — no queued events, no ledger entries,
    /// no note held inside the sampler waiting to drone on when the track is unmuted.
    private func silenceTrackOnMidiQueue(_ track: String) {
        midiEvents.removeAll { $0.track == track }
        let sounding = voiceLedger.drainAllActive(forTrack: track)
        if track == "drums", let rack = studioDrums {
            rack.resetAllVoices()   // 4ms fade, never a hard cut
            return
        }
        guard let unit = sampler(for: track) else { return }
        // Note-ons already handed to the sampler inside the lead window have not started yet, so an immediate
        // note-off alone would miss them: also schedule one just past the window.
        let afterLeadWindowHost = ProcessInfo.processInfo.systemUptime + Self.midiLeadWindowSec + 0.005
        for (_, pitch) in sounding {
            unit.stopNote(pitch, onChannel: 0)
            scheduleSampleAccurateMIDI(unit: unit, status: 0x80, data1: pitch, data2: 0, targetHostSec: afterLeadWindowHost)
        }
        unit.sendController(123, withValue: 0, onChannel: 0)
        if track == "drums" {
            unit.sendController(120, withValue: 0, onChannel: 0)   // GM kit one-shots ignore note-off
        }
    }

    func setBusGainScale(track: String, scale: Float) {
        let clamped = max(0.0, min(1.5, scale.isFinite ? scale : 1.0))
        midiQueue.async { [weak self] in
            guard let self = self else { return }
            switch track {
            case "drums": self.drumsGainScale = clamped
            case "bass":  self.bassGainScale = clamped
            case "keys":  self.keysGainScale = clamped
            case "horns": self.hornsGainScale = clamped
            case "winds": self.windsGainScale = clamped
            default: return
            }
            self.applyBusVolumeOnMidiQueue(track)
        }
    }

    /// Safe to call from any thread, including `sessionQueue` itself.
    func currentJamTimeSec() -> Double {
        return syncOnSession { currentJamTimeSecLocked() }
    }

    /// Call ONLY when ALREADY executing on `sessionQueue`.
    func currentJamTimeSecLocked() -> Double {
        guard let start = sessionFSM.jamStartHostSec else { return 0.0 }
        return max(0.0, ProcessInfo.processInfo.systemUptime - start)
    }

    func midiStatsSnapshot() -> MidiVoiceStats {
        return syncOnMidi { voiceLedger.stats }
    }

    /// Bar 1: the session clock starts at `startNow` and the band's opening bar is scheduled. `startLiveJam`
    /// calls this after the count-in; it is separate so the self-tests can start a jam's timeline directly.
    func beginJamTimeline(at startNow: Double) {
        syncOnSession {
            hopAccumulator.removeAll(keepingCapacity: true)
            hopAccumulator.reserveCapacity(ear?.hopSize ?? 1024)
            hopClock.reset()
            endingDispatched = false
            _ = sessionFSM.send(.startJam(startHostSec: startNow), atSec: 0)
            brain?.scheduleOpeningBar()
        }
    }

    /// Where the tracker's clock sits on the take's timeline right now (nil before the first analysed buffer).
    /// Inside `onGuitarVisualEvents` it already includes any gap in front of the buffer those events came from.
    func takeTimelineMap() -> TakeTimelineMap? {
        syncOnSession {
            sessionFSM.jamStartHostSec.flatMap { hopClock.takeTimeline(takeStartHostSec: $0) }
        }
    }

    func startLiveJam(cancelCheck: (() -> Bool)? = nil) {
        guard !stopped.load(ordering: .acquiring) else { return }
        guard let beatSec: Double = syncOnSession({ () -> Double? in
            guard let brain else { return nil }
            _ = sessionFSM.send(.beginJamCountIn, atSec: 0)
            brain.onEmitEvents = { [weak self] events in
                self?.enqueueEvents(events)
            }
            brain.onCancelBarSlice = { [weak self] barIdx, fromSlot in self?.cancelBarSlice(barIdx: barIdx, fromSlot: fromSlot) }
            brain.onCancelEventsAfterTime = { [weak self] cutoff in self?.cancelEventsAfterTime(cutoff) }
            return brain.beatSec
        }) else { return }

        for i in 1...4 {
            if cancelCheck?() == true { return }
            midiQueue.async { [weak self] in
                self?.triggerDrumImmediate(note: i == 1 ? GMDrum.rim : GMDrum.closedHat, velocity: i == 1 ? 115 : 88)
            }
            onCountInBeat?(i, 4)
            if !suppressConsoleLogs {
                fputs("  Count-in: \(i) / 4   \r", stdout)
                fflush(stdout)
            }
            guard sleepCancellable(beatSec, cancelCheck: cancelCheck) else { return }
        }
        if cancelCheck?() == true || stopped.load(ordering: .acquiring) { return }
        if !suppressConsoleLogs {
            fputs("  JAMMING! (SPACE=Nod | B=Breakdown | E=Ending | M=Keys/Strings | H=Horns | W=Flute | R=Reset | Q=Quit)\n\n", stdout)
            fflush(stdout)
        }

        let startNow = ProcessInfo.processInfo.systemUptime
        syncOnMidi {
            midiEvents.removeAll(keepingCapacity: true)
            voiceLedger = MidiVoiceLedger()
            midiJamStartHostSec = startNow
            midiActive = true
        }
        beginJamTimeline(at: startNow)
        // Compute exact audible output delay so on-screen chords & beats flip at the EXACT moment audio hits your ears!
        let hwLatency = engine.outputNode.presentationLatency
        let outInfo = inspectDefaultOutputDevice()
        let audibleDelay: Double
        if outInfo.isBluetooth {
            audibleDelay = max(hwLatency, ear?.latencyOffsetSec ?? outInfo.defaultOffsetSec)
        } else {
            audibleDelay = min(0.06, max(0.008, hwLatency))
        }
        onJamClockStarted?(startNow, audibleDelay)

        let barTimer = DispatchSource.makeTimerSource(queue: sessionQueue)
        barTimer.schedule(deadline: .now(), repeating: .milliseconds(25), leeway: .milliseconds(4))
        barTimer.setEventHandler { [weak self] in
            guard let self = self, let start = self.sessionFSM.jamStartHostSec else { return }
            let now = ProcessInfo.processInfo.systemUptime - start
            self.brain?.ensureBarScheduledAhead(forNowJamSec: now, lookaheadSec: 0.16)
            if let stopAt = self.brain?.endingStopTimeSec {
                if self.sessionFSM.endingStopAtJamSec == nil {
                    _ = self.sessionFSM.send(.scheduleEnding(stopAtJamSec: stopAt), atSec: now)
                }
                // One-shot: this timer keeps ticking every 25ms until the owner has torn the session down.
                if now >= stopAt && !self.endingDispatched {
                    self.endingDispatched = true
                    self.onEndingComplete?()
                }
            }
        }
        let mTimer = DispatchSource.makeTimerSource(queue: midiQueue)
        mTimer.schedule(deadline: .now(), repeating: .milliseconds(2), leeway: .microseconds(400))
        mTimer.setEventHandler { [weak self] in self?.pumpMidiQueue() }

        // Publish the timers under their owning queues; if a stop() won the race, never start them.
        let startTimers: Bool = syncOnSession {
            guard !stopped.load(ordering: .acquiring) else { return false }
            lookaheadTimer = barTimer
            return true
        }
        guard startTimers else {
            barTimer.resume(); barTimer.cancel()
            mTimer.resume(); mTimer.cancel()
            return
        }
        barTimer.resume()
        let startMidi: Bool = syncOnMidi {
            guard midiActive else { return false }
            dispatchTimer = mTimer
            return true
        }
        mTimer.resume()
        if !startMidi { mTimer.cancel() }
    }

    /// Stops the session. `onRecordingFinalized` runs on the calling thread once the last captured audio has
    /// been analysed and `mic_dry.wav` is closed and verified, and BEFORE either audio engine is stopped:
    /// CoreAudio teardown can stall on a device that is going away, and the take's logs must not wait behind
    /// it. Only the call that actually performs the stop runs the hook; a repeat caller gets the result alone.
    @discardableResult
    func stop(reason: String = "user_quit", onRecordingFinalized: ((RecordingResult) -> Void)? = nil) -> RecordingResult {
        finishStop(reason: reason, finalRelease: false, onRecordingFinalized: onRecordingFinalized)
    }

    /// The post-everything output ramp used by `stop()`: a short run of falling gains that ends at exactly 0.
    static func finalOutputFadeGains(from gain: Float, steps: Int = 6) -> [Float] {
        let n = max(1, steps)
        return (1...n).map { max(0, gain) * Float(n - $0) / Float(n) }
    }

    /// True once any `stop()` has begun (any thread).
    var isStopped: Bool { stopped.load(ordering: .acquiring) }

    private func finishStop(reason: String, finalRelease: Bool, onRecordingFinalized: ((RecordingResult) -> Void)? = nil) -> RecordingResult {
        stopCondition.lock()
        if stopped.exchange(true, ordering: .acquiringAndReleasing) {
            // A repeat caller waits for the first stop's result — unless it is ON one of the serial queues the
            // first stop still has to `sync` onto (a callback stopping the engine from `sessionQueue`). Waiting
            // there would hold that queue forever, so such a caller returns at once with what is known so far.
            let onOwnedQueue = DispatchQueue.getSpecific(key: sessionQueueKey) != nil
                || DispatchQueue.getSpecific(key: midiQueueKey) != nil
                || DispatchQueue.getSpecific(key: recordQueueKey) != nil
            while finalRecording == nil && !onOwnedQueue { stopCondition.wait() }
            let result = finalRecording ?? .stopInProgress
            stopCondition.unlock()
            return result
        }
        stopCondition.unlock()
        let captureRate = sampleRate
        var trailingDropout = 0
        func finishCapture() {
            micDrainTimer?.cancel()
            micDrainTimer = nil
            micRing.finishProducing()
            while drainMicRing(sampleRate: captureRate, final: true) { /* drain every run through the cutoff */ }
            // Audio lost after the last chunk the writer saw has no later buffer to show up in front of: an
            // overrun still in progress when capture stopped, or chunks skipped for a disk that never caught up.
            if sessionFSM.isAnalysisAllowed && sessionFSM.jamStartHostSec != nil {
                trailingDropout = micRing.unreportedDroppedFrames + writerSkippedFrames
            }
            writerSkippedFrames = 0
            let now = sessionFSM.jamStartHostSec.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0.0
            _ = sessionFSM.send(.stop(reason: reason), atSec: now)
            lookaheadTimer?.cancel()
            lookaheadTimer = nil
        }

        // At final release no queue can acquire self again. In particular, never wait upstream
        // from MIDI or the writer for a session queue that could be waiting for this queue.
        if finalRelease && (DispatchQueue.getSpecific(key: midiQueueKey) != nil || DispatchQueue.getSpecific(key: recordQueueKey) != nil) {
            finishCapture()
        } else {
            syncOnSession(finishCapture)
        }
        let result: RecordingResult = syncOnRecord {
            writer.noteTrailingDropout(frames: trailingDropout)
            return writer.close()
        }
        recordWriterActive.store(false, ordering: .releasing)
        syncOnMidi {
            midiActive = false
            dispatchTimer?.cancel()
            dispatchTimer = nil
            midiEvents.removeAll()
            studioDrums?.resetAllVoices()
            for (track, pitch) in voiceLedger.drainAllActive() {
                sampler(for: track)?.stopNote(pitch, onChannel: 0)
            }
        }

        removeConfigurationObservers()
        // The take is complete on disk and the band is silent; nothing below can change the result.
        onRecordingFinalized?(result)
        // Fade the FINAL output, not the band bus: the reverb, glue compressor and limiter sit after
        // `bandMixer`, so ramping only that leaves a wet tail for `engine.stop()` to cut into a click.
        let outputMixer = engine.isRunning ? engine.mainMixerNode : nil
        let outputGain = outputMixer?.outputVolume ?? 0
        if let outputMixer {
            for gain in Self.finalOutputFadeGains(from: outputGain) {
                outputMixer.outputVolume = gain
                Thread.sleep(forTimeInterval: 0.003)
            }
        }
        if micTapInstalled {
            if !usingSinkNode {
                try? withObjCExceptionBarrier(while: "removeTap") { inputEngine.inputNode.removeTap(onBus: 0) }
            }
            inputEngine.stop()
            if let s = micSinkNode {
                try? withObjCExceptionBarrier(while: "detachMicSink") {
                    inputEngine.disconnectNodeInput(s)
                    inputEngine.detach(s)
                }
                micSinkNode = nil
            }
            usingSinkNode = false
            micTapInstalled = false
        }
        restoreInputBufferFrameSize()

        engine.stop()
        if let node = studioDrumNode, node.engine === engine {
            try? withObjCExceptionBarrier(while: "detachStudioDrums") { engine.detach(node) }
            studioDrumNode = nil
        }
        // Nothing is rendering any more: put the fader back so the node is never left parked at zero.
        outputMixer?.outputVolume = outputGain
        stopCondition.lock()
        finalRecording = result
        stopCondition.broadcast()
        stopCondition.unlock()
        return result
    }

    // MARK: - MIDI Note Lifecycle Queue (Owned by midiQueue)

    private func triggerDrumImmediate(note: UInt8, velocity: UInt8) {
        guard !stopped.load(ordering: .acquiring) else { return }
        if let rack = studioDrums {
            rack.trigger(note: note, velocity: velocity)
        } else {
            drums.startNote(note, withVelocity: velocity, onChannel: 0)
        }
    }

    private func sampler(for track: String) -> AVAudioUnitSampler? {
        switch track {
        case "drums": return drums
        case "bass":  return bass
        case "keys":  return keys
        case "horns": return horns
        case "winds": return winds
        default:      return nil
        }
    }

    /// Sample-accurate CoreAudio MIDI delivery via `AUScheduleMIDIEventBlock` on the running render sample clock.
    /// Uses `AUEventSampleTimeImmediate` if target falls before the already-rendered timestamp so notes are never dropped!
    /// `sampleBias` nudges a scheduled (never an immediate) event by whole samples: -1 puts a retrigger's
    /// note-off strictly before the note-on that follows it.
    private func scheduleSampleAccurateMIDI(unit: AVAudioUnitSampler, status: UInt8, data1: UInt8, data2: UInt8, targetHostSec: Double, sampleBias: Int64 = 0) {
        if let block = unit.auAudioUnit.scheduleMIDIEventBlock {
            var eventSample: AUEventSampleTime = AUEventSampleTimeImmediate
            if let lastRender = engine.outputNode.lastRenderTime,
               lastRender.isSampleTimeValid && lastRender.isHostTimeValid && lastRender.hostTime > 0 {
                let lastHostSec = AVAudioTime.seconds(forHostTime: lastRender.hostTime)
                let deltaSamples = Int64(((targetHostSec - lastHostSec) * outputSampleRate).rounded())
                if deltaSamples > 0 {
                    eventSample = lastRender.sampleTime + deltaSamples
                    if eventSample > 0 { eventSample += sampleBias }
                }
            }
            var bytes: (UInt8, UInt8, UInt8) = (status, data1, data2)
            withUnsafePointer(to: &bytes) { ptr in
                ptr.withMemoryRebound(to: UInt8.self, capacity: 3) { raw in
                    block(eventSample, 0, 3, raw)
                }
            }
            return
        }
        if (status & 0xF0) == 0x90 {
            unit.startNote(data1, withVelocity: data2, onChannel: 0)
        } else {
            unit.stopNote(data1, onChannel: 0)
        }
    }

    /// midiQueue: time order, and at equal times note-offs before note-ons.
    private func sortMidiEventsOnMidiQueue() {
        midiEvents.sort { a, b in
            if a.timeSec != b.timeSec { return a.timeSec < b.timeSec }
            return !a.isNoteOn && b.isNoteOn
        }
    }

    private func enqueueEvents(_ events: [ScheduledMIDIEvent]) {
        midiQueue.async { [weak self] in
            guard let self = self, self.midiActive, !self.stopped.load(ordering: .acquiring) else { return }
            for ev in events {
                let nid = self.nextNoteId
                self.nextNoteId += 1
                self.voiceLedger.recordScheduled()
                self.midiEvents.append(QueuedAction(noteId: nid, barIdx: ev.barIdx, logicalSlot: ev.logicalSlot, timeSec: ev.timeSec, track: ev.track, isNoteOn: true, note: ev.note, vel: ev.vel))
                self.midiEvents.append(QueuedAction(noteId: nid, barIdx: ev.barIdx, logicalSlot: ev.logicalSlot, timeSec: ev.timeSec + ev.durSec, track: ev.track, isNoteOn: false, note: ev.note, vel: 0))
            }
            self.sortMidiEventsOnMidiQueue()
        }
    }

    /// Logical bar+slot cancellation across BOTH midiEvents AND StudioDrumRack's pending render queue!
    /// Both happen on midiQueue, in that order, so a drum hit can never be handed to the rack AFTER the rack
    /// was told to cancel its slice.
    private func cancelBarSlice(barIdx: Int, fromSlot: Int) {
        midiQueue.async { [weak self] in
            guard let self = self else { return }
            var canceledIds = Set<UInt64>()
            for ev in self.midiEvents where ev.isNoteOn && ev.barIdx == barIdx && ev.logicalSlot >= fromSlot {
                canceledIds.insert(ev.noteId)
            }
            self.voiceLedger.recordCanceled(count: canceledIds.count)
            self.midiEvents.removeAll { canceledIds.contains($0.noteId) }
            self.studioDrums?.cancelBarSlice(barIdx: barIdx, fromSlot: fromSlot)
        }
    }

    private func cancelEventsAfterTime(_ cutoffSec: Double) {
        midiQueue.async { [weak self] in
            guard let self = self else { return }
            var canceledIds = Set<UInt64>()
            for ev in self.midiEvents where ev.isNoteOn && ev.timeSec >= cutoffSec {
                canceledIds.insert(ev.noteId)
            }
            self.voiceLedger.recordCanceled(count: canceledIds.count)
            self.midiEvents.removeAll { canceledIds.contains($0.noteId) }
            // Harmonic notes that are sounding (or about to start) must not ring on through what replaces them:
            // pull every surviving note-off that lies beyond the cutoff back to the cutoff.
            var pulledBack = false
            for i in self.midiEvents.indices where !self.midiEvents[i].isNoteOn
                && self.midiEvents[i].track != "drums" && self.midiEvents[i].timeSec > cutoffSec {
                self.midiEvents[i].timeSec = cutoffSec
                pulledBack = true
            }
            if pulledBack { self.sortMidiEventsOnMidiQueue() }
            self.studioDrums?.cancelAfterHostSec(self.midiJamStartHostSec + cutoffSec)
        }
    }

    private func pumpMidiQueue() {
        guard midiActive, !stopped.load(ordering: .acquiring) else { return }
        let now = ProcessInfo.processInfo.systemUptime - midiJamStartHostSec
        // 45ms lead window stays well ahead of CoreAudio's ~21ms output render buffer!
        let leadWindow = Self.midiLeadWindowSec
        while let ev = midiEvents.first, ev.timeSec <= now + leadWindow {
            midiEvents.removeFirst()
            let targetHost = midiJamStartHostSec + ev.timeSec

            if ev.track == "drums", let rack = studioDrums {
                if ev.isNoteOn {
                    if midiDrumsMuted { continue }
                    if (now - ev.timeSec) > 0.035 {
                        voiceLedger.recordDroppedLate()
                        continue
                    }
                    rack.scheduleTrigger(note: ev.note, velocity: ev.vel, atHostSec: targetHost, barIdx: ev.barIdx, logicalSlot: ev.logicalSlot)
                    // Rack one-shots own their own decay: counted, but never entered as a held voice (nothing
                    // would ever release it).
                    voiceLedger.recordSounded()
                    onTrackActivity?("drums")
                }
                continue
            }

            guard let unit = sampler(for: ev.track) else { continue }
            if ev.isNoteOn {
                // Respect live mute flags on midiQueue so muted tracks NEVER emit new note-ons!
                if (ev.track == "drums" && midiDrumsMuted) || (ev.track == "bass" && midiBassMuted) || (ev.track == "keys" && midiKeysMuted) || (ev.track == "horns" && midiHornsMuted) || (ev.track == "winds" && midiWindsMuted) {
                    continue
                }
                if (now - ev.timeSec) > 0.035 {
                    voiceLedger.recordDroppedLate()
                    continue
                }
                if voiceLedger.beginSounding(track: ev.track, pitch: ev.note, noteId: ev.noteId) {
                    scheduleSampleAccurateMIDI(unit: unit, status: 0x80, data1: ev.note, data2: 0, targetHostSec: targetHost, sampleBias: -1)
                }
                scheduleSampleAccurateMIDI(unit: unit, status: 0x90, data1: ev.note, data2: ev.vel, targetHostSec: targetHost)
                onTrackActivity?(ev.track)
            } else {
                if voiceLedger.releaseIfOwner(track: ev.track, pitch: ev.note, noteId: ev.noteId) {
                    scheduleSampleAccurateMIDI(unit: unit, status: 0x80, data1: ev.note, data2: 0, targetHostSec: targetHost)
                }
            }
        }
    }

    // MARK: - Live Buffer Analysis (Owned by sessionQueue; zero front-shift O(n) copy per hop!)

    /// `analysisOnly` (a jam's final drain at Stop): the ear analyses the audio, and nothing else happens — no
    /// bar is handed to the band, nothing is scheduled, and no visual or HUD callback fires.
    private func processLiveBuffer(mono: UnsafeBufferPointer<Float>, bufStartSec: Double, jamStart: Double, sr: Double, dropped: Int, analysisOnly: Bool = false) {
        guard let ear = self.ear else { return }
        let hopN = ear.hopSize
        let nowJam = ProcessInfo.processInfo.systemUptime - jamStart

        // Discard a partial hop across a measured gap and advance by the silence inserted into the WAV.
        if hopClock.align(bufStartSec: bufStartSec, pendingSamples: hopAccumulator.count, sampleRate: sr, discontinuity: dropped > 0,
                          droppedFrames: MonoRecordingWriter.paddingFrames(for: dropped, sampleRate: sr)) != nil {
            hopAccumulator.removeAll(keepingCapacity: true)
        }
        hopClock.deliver(frames: mono.count)

        // Feed the Council v2 PolyphonicGuitarTracker directly at its native 5.33ms (256-sample) hop!
        // Anchor exact Mach host time on the first analyzed sample so backdated ribbons have sub-ms accuracy!
        if !analysisOnly, let pt = polyTracker, let visCb = onGuitarVisualEvents {
            let evs = pt.processSamples(mono)
            if !evs.isEmpty {
                visCb(evs, hopClock.streamStartSec ?? jamStart)
            }
        }

        var latestFrame: EarFrame? = nil
        func processHop(_ slice: UnsafeBufferPointer<Float>) {
            let hopEndJam = hopClock.advance(hopSamples: hopN, sampleRate: sr) - jamStart
            guard hopEndJam >= 0 else { return }
            let (ef, completedBars) = ear.processHop(slice, rawTimeSec: hopEndJam)
            if !isMicOnlyMonitor, !analysisOnly, let b = brain {
                for bar in completedBars { b.onBarComplete(bar) }
                b.ensureBarScheduledAhead(forNowJamSec: nowJam, lookaheadSec: 0.16)
                b.onFrame(ef, nowJamSec: nowJam)
                if let stopAt = b.endingStopTimeSec, sessionFSM.endingStopAtJamSec == nil {
                    _ = sessionFSM.send(.scheduleEnding(stopAtJamSec: stopAt), atSec: nowJam)
                }
            }
            latestFrame = ef
        }
        var offset = 0
        let need = hopN - hopAccumulator.count
        if need <= 0 {
            hopAccumulator.removeAll(keepingCapacity: true)
        } else if !hopAccumulator.isEmpty {
            let count = min(need, mono.count)
            hopAccumulator.append(contentsOf: mono.prefix(count))
            offset += count
            if hopAccumulator.count == hopN {
                hopAccumulator.withUnsafeBufferPointer(processHop)
                hopAccumulator.removeAll(keepingCapacity: true)
            }
        }
        while offset + hopN <= mono.count {
            processHop(UnsafeBufferPointer(rebasing: mono[offset..<(offset + hopN)]))
            offset += hopN
        }
        if offset < mono.count {
            hopAccumulator.append(contentsOf: mono[offset...])
        }
        if !analysisOnly, let ef = latestFrame {
            onHudUpdate?(ef, isMicOnlyMonitor ? nil : brain?.decisions.last)
        }
    }
}

// MARK: - Session Folders

/// Atomically claim a take directory, including when another app or CLI starts in the same second.
func uniqueSessionDirectoryURL(parent: URL, prefix: String, date: Date = Date()) throws -> URL {
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    let df = DateFormatter()
    df.locale = Locale(identifier: "en_US_POSIX")
    df.dateFormat = "yyyyMMdd_HHmmss"
    let stem = "\(prefix)_\(df.string(from: date))"
    var suffix = 1
    while true {
        let dir = parent.appendingPathComponent(suffix == 1 ? stem : "\(stem)_\(suffix)", isDirectory: true)
        if mkdir(dir.path, 0o700) == 0 { return dir }
        let code = errno
        guard code == EEXIST else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
        suffix += 1
    }
}

/// Removes a take directory that captured nothing — a session cancelled during setup or the count-in, before
/// bar 1. Deliberately narrow: the directory goes only if all it holds is an audio-less `mic_dry.wav` (and
/// Finder's `.DS_Store`). Anything else — real audio, an event log, a file the player put there — keeps it.
/// Returns true when the directory was removed.
@discardableResult
func discardEmptyTakeDirectory(_ dir: URL) -> Bool {
    let fm = FileManager.default
    guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return false }
    for name in names where name != ".DS_Store" {
        guard name == "mic_dry.wav" else { return false }
        let wav = dir.appendingPathComponent(name)
        do { try repairOrphanedWavHeaderIfNeeded(at: wav) } catch { return false }
        if let audio = try? AVAudioFile(forReading: wav) {
            guard audio.length == 0 else { return false }
        } else {
            // Not readable as audio: only a bare header (a writer that was opened and never fed) is "empty".
            let bytes = (try? fm.attributesOfItem(atPath: wav.path)[.size] as? NSNumber)?.intValue ?? Int.max
            guard bytes <= 44 else { return false }
        }
    }
    return (try? fm.removeItem(at: dir)) != nil
}

/// Runs `action` exactly once: when `fulfill()` is called, or `timeoutSec` after creation if it never is.
/// Used for replies that MUST be sent once and only once even if the work they wait on never returns —
/// `NSApp.reply(toApplicationShouldTerminate:)` while CoreAudio is stuck tearing a device down.
final class DeadlineOneShot: @unchecked Sendable {
    private let fired = Atomic<Bool>(false)
    private let queue: DispatchQueue
    private let action: () -> Void

    /// `action` always runs on `queue`.
    init(timeoutSec: Double, queue: DispatchQueue = .main, onTimeout: @escaping @Sendable () -> Void = {}, action: @escaping () -> Void) {
        self.queue = queue
        self.action = action
        queue.asyncAfter(deadline: .now() + timeoutSec) { [self] in fire(onTimeout) }
    }

    /// True once the outcome is settled: the action ran, is committed to run, or was cancelled.
    var hasFired: Bool { fired.load(ordering: .acquiring) }

    /// The awaited work finished: run the action now (a no-op if the deadline already did). Any thread.
    func fulfill() {
        queue.async { [self] in fire() }
    }

    /// The action turned out not to be needed: neither `fulfill()` nor the deadline will run it. Any thread.
    func cancel() {
        fired.store(true, ordering: .releasing)
    }

    private func fire(_ onTimeout: (() -> Void)? = nil) {
        guard !fired.exchange(true, ordering: .acquiringAndReleasing) else { return }
        onTimeout?()
        action()
    }
}

// MARK: - Bounded, Validated Audio File Decode (shared by the GUI importer and the CLI)

enum AudioImportLimits {
    /// Chord learning needs a couple of passes through the progression, not the whole album side.
    static let chordDetectMaxSec = 180.0
    /// Offline replay keeps every sample in memory: one hour of mono 48 kHz Float32 is ~690 MB.
    static let replayMaxSec = 3600.0
}

struct BoundedMonoAudio {
    let samples: [Float]
    let sampleRate: Double
    /// True when the file was longer than `maxDurationSec` and only its beginning was decoded.
    let truncated: Bool
}

enum AudioDecodeError: LocalizedError {
    case notFound(String)
    case unreadable(String)
    case unsupportedFormat
    case empty

    var errorDescription: String? {
        switch self {
        case .notFound(let path): return "There's no audio file at \(path)."
        case .unreadable(let why): return "That file couldn't be read as audio (\(why))."
        case .unsupportedFormat: return "That file's audio format isn't supported."
        case .empty: return "That file has no audio in it."
        }
    }
}

/// Why an audio file would not open or decode, in words. CoreAudio reports these as bare four-character
/// OSStatus codes ("The operation couldn’t be completed. (com.apple.coreaudio.avfaudio error 2003334207.)"),
/// which tell a player nothing.
func describeAudioFileError(_ error: Error) -> String {
    let nsError = error as NSError
    switch OSStatus(truncatingIfNeeded: nsError.code) {
    case kAudioFileUnsupportedFileTypeError: return "it isn't a kind of audio file macOS recognises"
    case kAudioFileUnsupportedDataFormatError: return "its audio encoding isn't supported"
    case kAudioFileInvalidFileError, kAudioFileInvalidChunkError, kAudioFileBadPropertySizeError:
        return "the file is damaged or incomplete"
    case kAudioFilePermissionsError, OSStatus(EACCES), OSStatus(EPERM): return "permission to read it was denied"
    case kAudioFileFileNotFoundError, OSStatus(ENOENT): return "the file doesn't exist"
    case kAudioFileEndOfFileError, kAudioFilePositionError: return "unexpected end of audio data"
    case kAudioFileNotOpenError, kAudioFileUnspecifiedError: return "macOS couldn't open it"
    default:
        let text = nsError.localizedDescription
        // Keep a real sentence; replace Foundation's "couldn’t be completed. (domain error N.)" boilerplate.
        return text.contains(" error ") && text.hasSuffix(".)") ? "macOS couldn't decode it (code \(nsError.code))" : text
    }
}

/// THE safe decoder for audio files a user hands the app: validates the format, reads in 65,536-frame chunks
/// (trusting only the frame count each read actually returned, never the header's length), downmixes to mono,
/// replaces non-finite samples with silence, and stops at `maxDurationSec` so a multi-hour file cannot exhaust
/// memory. Never traps: every failure is a thrown `AudioDecodeError` with a message a player can read.
func loadMonoAudioBounded(url: URL, maxDurationSec: Double? = nil, cancelCheck: () -> Bool = { false }) throws -> BoundedMonoAudio {
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
        throw AudioDecodeError.notFound(url.path)
    }
    guard !isDirectory.boolValue else { throw AudioDecodeError.unreadable("it is a folder, not a file") }
    guard FileManager.default.isReadableFile(atPath: url.path) else {
        throw AudioDecodeError.unreadable("permission to read it was denied")
    }
    let file: AVAudioFile
    do {
        file = try AVAudioFile(forReading: url)
    } catch {
        throw AudioDecodeError.unreadable(describeAudioFileError(error))
    }
    // Only linear PCM declares an exact frame count. A compressed file's length is an estimate (VBR MP3, AAC
    // priming / remainder frames), so "the decoder stopped before the header said it would" is normal there.
    let lengthIsExact = file.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM
    let fmt = file.processingFormat
    let sr = fmt.sampleRate
    let channels = Int(fmt.channelCount)
    guard sr.isFinite, sr > 0, channels > 0 else { throw AudioDecodeError.unsupportedFormat }

    let chunkFrames: AVAudioFrameCount = 65_536
    guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: chunkFrames) else { throw AudioDecodeError.unsupportedFormat }
    var maxFrames = Int.max
    if let limit = maxDurationSec {
        guard limit.isFinite, limit > 0 else { throw AudioDecodeError.unreadable("invalid duration limit") }
        let frames = (limit * sr).rounded()
        if frames < Double(Int.max) { maxFrames = Int(frames) }
    }

    var samples: [Float] = []
    let declaredLength = file.length
    samples.reserveCapacity(min(Int(chunkFrames) * 4, maxFrames, Int(max(0, declaredLength))))
    var truncated = false
    while true {
        if cancelCheck() { throw CancellationError() }
        if samples.count >= maxFrames {
            truncated = file.framePosition < declaredLength
            break
        }
        // AVAudioFile.read can throw Foundation.nilError for a read initiated exactly at EOF.
        // Stop before that read; every error while decoding actual frames is a failure.
        if declaredLength > 0 && file.framePosition == declaredLength { break }
        do {
            try file.read(into: buf, frameCount: chunkFrames)
        } catch {
            throw AudioDecodeError.unreadable(describeAudioFileError(error))
        }
        let got = Int(buf.frameLength)
        guard got > 0 else {
            if lengthIsExact && file.framePosition < declaredLength {
                throw AudioDecodeError.unreadable("unexpected end of audio data")
            }
            break
        }
        guard let chans = buf.floatChannelData else { throw AudioDecodeError.unsupportedFormat }
        let take = min(got, maxFrames - samples.count)
        if channels == 1 {
            samples.append(contentsOf: UnsafeBufferPointer(start: chans[0], count: take))
        } else {
            let norm = 1.0 / Float(channels)
            for i in 0..<take {
                var acc: Float = 0
                for c in 0..<channels { acc += chans[c][i] }
                samples.append(acc * norm)
            }
        }
        samples.withUnsafeMutableBufferPointer { buffer in
            _ = sanitizeNonFiniteSamples(UnsafeMutableBufferPointer(rebasing: buffer.suffix(take)))
        }
        if take < got {
            truncated = true
            break
        }
    }
    guard !samples.isEmpty else { throw AudioDecodeError.empty }
    return BoundedMonoAudio(samples: samples, sampleRate: sr, truncated: truncated)
}

// MARK: - Offline Studio Mix Renderer (Exact Live Graph Parity: StudioDrumRack -> bandMixer -> Reverb -> PeakLimiter!)

/// Offline mixing must have 48 kHz PCM or fail the export.
func resampleMonoTo48k(_ samples: [Float], fromRate: Double,
                       convert: (AVAudioPCMBuffer, AVAudioFormat, (AVAudioPCMBuffer) -> Void) -> Bool = convertWholeBuffer) throws -> [Float] {
    let targetRate = 48000.0
    guard !samples.isEmpty, fromRate != targetRate else { return samples }
    let failure = NSError(domain: "StudioMix", code: 8, userInfo: [
        NSLocalizedDescriptionKey: "Could not convert the guitar recording from \(fromRate) Hz to 48000 Hz."
    ])
    guard fromRate.isFinite, fromRate > 0, samples.count <= Int(UInt32.max / 2),
          Double(samples.count) * targetRate / fromRate < Double(UInt32.max / 2) else { throw failure }
    guard let srcFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: fromRate, channels: 1, interleaved: false),
          let dstFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: targetRate, channels: 1, interleaved: false),
          let srcBuf = AVAudioPCMBuffer(pcmFormat: srcFmt, frameCapacity: AVAudioFrameCount(samples.count)),
          let srcPtr = srcBuf.floatChannelData?[0] else {
        throw failure
    }
    srcBuf.frameLength = AVAudioFrameCount(samples.count)
    samples.withUnsafeBufferPointer { s in
        if let base = s.baseAddress { srcPtr.update(from: base, count: samples.count) }
    }
    var out: [Float] = []
    out.reserveCapacity(Int(Double(samples.count) * (targetRate / fromRate)) + 128)
    // Converts until the converter reports end-of-stream, so the resampler's tail is never cut off.
    let ok = convert(srcBuf, dstFmt) { chunk in
        if let p = chunk.floatChannelData?[0] {
            out.append(contentsOf: UnsafeBufferPointer(start: p, count: Int(chunk.frameLength)))
        }
    }
    guard ok, !out.isEmpty else { throw failure }
    return out
}

/// What an offline render played and how loud the band got.
struct OfflineStudioMix {
    /// Max raw peak of the band before the guitar is mixed in (the headroom self-test reads this).
    let bandPeak: Float
    /// The drum source that loaded: one of the `DrumSourceLabel` values.
    let drumSource: String
}

/// Renders the exact live audio graph offline. `externalKitURL` is the studio kit tried first; pass nil to
/// render with the built-in acoustic kit.
@discardableResult
func renderOfflineStudioMix(
    guitarSamples: [Float],
    guitarSampleRate: Double,
    events: [ScheduledMIDIEvent],
    style: JamStyle,
    durationSec: Double,
    outURL: URL?,
    externalKitURL: URL? = LiveJamEngine.resolveStudioKitURL()
) throws -> OfflineStudioMix {
    let sr = 48000.0
    let lastEventEnd = events.map { $0.timeSec + $0.durSec }.max() ?? durationSec
    let totalDur = max(durationSec + 1.6, lastEventEnd + 2.75)
    guard totalDur.isFinite, totalDur > 0, totalDur < 4 * 3600 else {
        throw NSError(domain: "StudioMix", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid render duration (\(totalDur) s)."])
    }
    let totalSamples = Int64((totalDur * sr).rounded())

    let engine = AVAudioEngine()
    guard let fmt = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2) else {
        throw NSError(domain: "StudioMix", code: 3, userInfo: [NSLocalizedDescriptionKey: "Could not create the 48 kHz stereo render format."])
    }
    let bass = AVAudioUnitSampler()
    let keys = AVAudioUnitSampler()
    let horns = AVAudioUnitSampler()
    let winds = AVAudioUnitSampler()
    let mixer = AVAudioMixerNode()
    let fallbackDrums = AVAudioUnitSampler()

    let levels = StudioBandLevels(style: style)
    let rack = levels.makeDrumRack(sampleRate: sr)
    let studioKitLabel = rack.loadBestKit(externalKit: externalKitURL)
    let useStudioDrums = studioKitLabel != nil
    let drumSource = studioKitLabel ?? DrumSourceLabel.appleGM
    let studioDrumNode: AVAudioSourceNode? = useStudioDrums ? rack.makeSourceNode(format: fmt) : nil

    // Exact same 5-bus studio mix chain as LiveJamEngine: both call the one shared builder.
    let nodes = StudioBandNodes(
        drumSource: studioDrumNode ?? fallbackDrums, bass: bass, keys: keys, keysEQ: makeRhodesEQ(), horns: horns, winds: winds,
        mixer: mixer, masterEQ: makeMasterStudioEQ(), reverb: AVAudioUnitReverb(), glueComp: makeBusGlueCompressor(), limiter: makeApplePeakLimiter()
    )
    try buildStudioBandGraph(on: engine, nodes: nodes, format: fmt, style: style)

    fallbackDrums.volume = levels.gmDrums
    bass.volume = levels.bass
    keys.volume = levels.keys
    horns.volume = levels.horns
    winds.volume = levels.winds
    mixer.outputVolume = 0.62

    let maxChunk: AVAudioFrameCount = 512
    try engine.enableManualRenderingMode(.offline, format: fmt, maximumFrameCount: maxChunk)
    try engine.start()
    defer {
        engine.stop()
        if let studioDrumNode { engine.detach(studioDrumNode) }
    }

    let labels = try loadStudioBandInstruments(style: style, gmDrums: useStudioDrums ? nil : fallbackDrums, bass: bass, keys: keys, horns: horns, winds: winds)
    if labels.bassIsGM { bass.volume = StudioBandLevels.gmBassFallback }

    struct OfflineAct {
        let noteId: UInt64
        let sample: Int64
        let track: String
        let isNoteOn: Bool
        let note: UInt8
        let vel: UInt8
    }
    var actions: [OfflineAct] = []
    actions.reserveCapacity(events.count * 2)
    var nextId: UInt64 = 1
    for ev in events {
        let sOn = max(Int64(0), Int64((ev.timeSec * sr).rounded()))
        let sOff = min(totalSamples, max(sOn + 64, Int64(((ev.timeSec + ev.durSec) * sr).rounded())))
        if sOn < totalSamples {
            let nid = nextId; nextId += 1
            actions.append(OfflineAct(noteId: nid, sample: sOn, track: ev.track, isNoteOn: true, note: ev.note, vel: ev.vel))
            actions.append(OfflineAct(noteId: nid, sample: sOff, track: ev.track, isNoteOn: false, note: ev.note, vel: 0))
        }
    }
    actions.sort { a, b in
        if a.sample != b.sample { return a.sample < b.sample }
        return !a.isNoteOn && b.isNoteOn
    }

    var mixL = [Float](repeating: 0, count: Int(totalSamples))
    var mixR = [Float](repeating: 0, count: Int(totalSamples))
    guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: maxChunk) else {
        throw NSError(domain: "StudioMix", code: 4, userInfo: [NSLocalizedDescriptionKey: "Could not allocate the render buffer."])
    }
    var ledger = MidiVoiceLedger()

    func dispatch(_ act: OfflineAct) {
        if act.track == "drums" && useStudioDrums {
            if act.isNoteOn { rack.trigger(note: act.note, velocity: act.vel) }
            return
        }
        let unit: AVAudioUnitSampler
        switch act.track {
        case "drums": unit = fallbackDrums
        case "bass":  unit = bass
        case "keys":  unit = keys
        case "horns": unit = horns
        case "winds": unit = winds
        default: return
        }
        if act.isNoteOn {
            if ledger.beginSounding(track: act.track, pitch: act.note, noteId: act.noteId) {
                unit.stopNote(act.note, onChannel: 0)
            }
            unit.startNote(act.note, withVelocity: act.vel, onChannel: 0)
        } else if ledger.releaseIfOwner(track: act.track, pitch: act.note, noteId: act.noteId) {
            unit.stopNote(act.note, onChannel: 0)
        }
    }

    var cur: Int64 = 0
    var idx = 0
    var retries = 0
    var bandPeak: Float = 0.0
    while cur < totalSamples {
        while idx < actions.count && actions[idx].sample <= cur {
            dispatch(actions[idx])
            idx += 1
        }
        var nextBound = min(totalSamples, cur + Int64(maxChunk))
        if idx < actions.count && actions[idx].sample < nextBound {
            nextBound = actions[idx].sample
        }
        let frames = AVAudioFrameCount(max(Int64(1), nextBound - cur))
        let status = try engine.renderOffline(frames, to: buf)
        if status == .success && buf.frameLength > 0 {
            let n = Int(buf.frameLength)
            if let ch = buf.floatChannelData {
                let base = Int(cur)
                for i in 0..<n {
                    let l = ch[0][i]
                    let r = ch[1][i]
                    bandPeak = max(bandPeak, max(abs(l), abs(r)))
                    mixL[base + i] = l
                    mixR[base + i] = r
                }
            }
            cur += Int64(n)
            retries = 0
        } else {
            retries += 1
            if retries > 16 || status == .error {
                throw NSError(domain: "StudioMix", code: 2, userInfo: [NSLocalizedDescriptionKey: "renderOffline failed (\(status.rawValue))"])
            }
        }
    }
    guard let outURL = outURL else { return OfflineStudioMix(bandPeak: bandPeak, drumSource: drumSource) }

    // Properly resample guitar via AVAudioConverter (zero aliasing!) and mix into stereo stage
    let guitar48 = try resampleMonoTo48k(guitarSamples, fromRate: guitarSampleRate)
    let gCount = min(Int(totalSamples), guitar48.count)
    for i in 0..<gCount {
        let g = guitar48[i]
        mixL[i] += g * 0.56
        mixR[i] += g * 0.64
    }

    var peak: Float = 1e-6
    for i in 0..<Int(totalSamples) { peak = max(peak, max(abs(mixL[i]), abs(mixR[i]))) }
    let norm: Float = peak > 0.94 ? (0.94 / peak) : 1.0

    let outSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: sr,
        AVNumberOfChannelsKey: 2,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false,
    ]
    let temporary = outURL.deletingLastPathComponent()
        .appendingPathComponent(".\(UUID().uuidString)-\(outURL.lastPathComponent)")
    defer { try? FileManager.default.removeItem(at: temporary) }
    let outFile = try AVAudioFile(forWriting: temporary, settings: outSettings, commonFormat: .pcmFormatFloat32, interleaved: false)
    let writeChunk = 4096
    guard let wBuf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(writeChunk)) else {
        throw NSError(domain: "StudioMix", code: 4, userInfo: [NSLocalizedDescriptionKey: "Could not allocate the write buffer."])
    }
    var wPos = 0
    while wPos < Int(totalSamples) {
        let n = min(writeChunk, Int(totalSamples) - wPos)
        wBuf.frameLength = AVAudioFrameCount(n)
        if let ch = wBuf.floatChannelData {
            for i in 0..<n {
                ch[0][i] = mixL[wPos + i] * norm
                ch[1][i] = mixR[wPos + i] * norm
            }
        }
        try outFile.write(from: wBuf)
        wPos += n
    }
    outFile.close()
    guard rename(temporary.path, outURL.path) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    let bandDesc = ([drumSource, labels.bass, labels.keys, labels.horns]
        + (style == .orchestra ? [labels.winds] : [])).joined(separator: " + ")
    print(String(format: "Rendered Studio Mix (%@, livePeak=%.2f) -> %@",
                 bandDesc, bandPeak, outURL.path))
    return OfflineStudioMix(bandPeak: bandPeak, drumSource: drumSource)
}
