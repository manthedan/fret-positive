import Foundation
import AVFoundation
import CoreAudio
import AudioToolbox
import os
import Synchronization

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
}

private func getAudioDeviceName(_ deviceID: AudioDeviceID) -> String {
    var nameRef: CFString? = nil
    var nameSize = UInt32(MemoryLayout<CFString?>.size)
    var nameAddr = AudioObjectPropertyAddress(
        mSelector: kAudioObjectPropertyName,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    let status = withUnsafeMutablePointer(to: &nameRef) { ptr in
        AudioObjectGetPropertyData(deviceID, &nameAddr, 0, nil, &nameSize, ptr)
    }
    if status == noErr, let cf = nameRef { return cf as String }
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
        guard getAudioDeviceInputChannelCount(devID) > 0 else { continue }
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
            isSystemDefault: devID == defaultIn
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

func checkMicrophoneAuthorized() -> Bool {
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized:
        return true
    case .notDetermined:
        let sem = DispatchSemaphore(value: 0)
        var granted = false
        AVCaptureDevice.requestAccess(for: .audio) { ok in
            granted = ok
            sem.signal()
        }
        sem.wait()
        return granted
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
    let timeSec: Double
    let track: String
    let isNoteOn: Bool
    let note: UInt8
    let vel: UInt8
}

// MARK: - Real-Time Lock-Free SPSC Audio Capture Ring Buffer (Zero Allocations on Audio I/O Thread!)

/// Single-producer / single-consumer ring of mono Float32 samples.
///
/// The audio I/O thread (`push`) and the session queue (`drain`) never block each other: there is no lock, only
/// two monotonically increasing sample counters, each written by exactly one side.
///   - `published` — how many samples the producer has written, paired with the host time at the end of the
///     newest one. Both travel in ONE double-word atomic, so the consumer can never see a count from one push
///     with the timestamp of another.
///   - `consumed` — how many samples the consumer has taken.
/// A counter's low bits are the position in `storage` (the capacity is a power of two), so a push or a drain is
/// at most two block copies.
///
/// If the consumer stalls until the ring is full, the producer drops whole pushes — and keeps dropping until the
/// ring has been drained empty — so the samples in the ring are always one gap-free run ending at the published
/// host time. (A producer must never touch unread samples: the consumer may be copying them.)
private final class RealtimeMicRingBuffer: @unchecked Sendable {
    let capacity: Int
    private let mask: Int
    private let storage: UnsafeMutablePointer<Float>
    private let published = Atomic<WordPair>(WordPair(first: 0, second: 0))   // (samples written, end host time bits)
    private let consumed = Atomic<Int>(0)
    private var dropping = false   // producer-only: the ring overflowed and has not been drained empty since

    init(capacity: Int = 65536) {
        precondition(capacity > 0 && capacity & (capacity - 1) == 0, "RealtimeMicRingBuffer capacity must be a power of two")
        self.capacity = capacity
        self.mask = capacity - 1
        self.storage = .allocate(capacity: capacity)
        self.storage.initialize(repeating: 0, count: capacity)
    }

    deinit {
        storage.deallocate()
    }

    /// Discards everything buffered. Consumer-only. The caller must serialize reset with drain on the session queue.
    func reset() {
        consumed.store(Int(published.load(ordering: .acquiring).first), ordering: .releasing)
    }

    /// Real-time audio I/O thread producer: lock-free SPSC, ZERO allocations, ZERO Objective-C/Dispatch calls!
    func push(audioBufferList: UnsafePointer<AudioBufferList>, frameCount: Int, endHostSec: Double, isInterleaved: Bool, channelCount: Int) {
        guard frameCount > 0 else { return }
        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: audioBufferList))
        guard let firstBuf = abl.first, let mData = firstBuf.mData else { return }
        let strideStep = isInterleaved ? max(1, channelCount) : 1

        // Divide the available bytes first so malformed counts cannot overflow a byte-size product.
        guard frameCount <= Int(firstBuf.mDataByteSize) / MemoryLayout<Float>.size / strideStep else { return }
        let floats = mData.assumingMemoryBound(to: Float.self)

        let written = Int(published.load(ordering: .relaxed).first)   // only this thread stores it
        let used = written - consumed.load(ordering: .acquiring)
        if dropping {
            guard used == 0 else { return }
            dropping = false
        }
        guard frameCount <= capacity - used else {
            dropping = true
            return
        }

        let start = written & mask
        let firstPart = min(frameCount, capacity - start)
        if strideStep == 1 {
            (storage + start).update(from: floats, count: firstPart)
            storage.update(from: floats + firstPart, count: frameCount - firstPart)
        } else {
            // Interleaved input: keep channel 0.
            for i in 0..<firstPart { storage[start + i] = floats[i * strideStep] }
            for i in firstPart..<frameCount { storage[i - firstPart] = floats[i * strideStep] }
        }
        published.store(WordPair(first: UInt(written + frameCount), second: UInt(endHostSec.bitPattern)), ordering: .releasing)
    }

    /// Consumer on `sessionQueue`: moves up to `out.count` of the oldest buffered samples into `out` and returns
    /// `(startHostSec, sampleCount)`. Never blocks, never allocates. Hand it a buffer of `capacity` samples to take
    /// everything in one call.
    func drain(into out: UnsafeMutableBufferPointer<Float>, sampleRate: Double) -> (startHostSec: Double, count: Int) {
        let snapshot = published.load(ordering: .acquiring)
        let read = consumed.load(ordering: .relaxed)
        let available = Int(snapshot.first) - read
        let n = min(available, out.count)
        guard n > 0, let dst = out.baseAddress else { return (0.0, 0) }

        let start = read & mask
        let firstPart = min(n, capacity - start)
        dst.update(from: storage + start, count: firstPart)
        (dst + firstPart).update(from: storage, count: n - firstPart)
        consumed.store(read + n, ordering: .releasing)

        let endHostSec = Double(bitPattern: UInt64(snapshot.second))
        return (endHostSec - Double(available) / max(1.0, sampleRate), n)
    }
}

// MARK: - Live CoreAudio Jam Engine (Explicit SessionLifecycleFSM + MidiVoiceLedger + Peak Limiter)

final class LiveJamEngine: @unchecked Sendable {
    let engine = AVAudioEngine()
    private let inputEngine = AVAudioEngine()
    private var micSinkNode: AVAudioSinkNode?
    private static let micRingCapacity = 65536
    private let micRing = RealtimeMicRingBuffer(capacity: micRingCapacity)
    private var micDrainTimer: DispatchSourceTimer?
    // As large as the ring, so one drain always takes everything buffered and never has to grow.
    private var micDrainScratch = [Float](repeating: 0, count: micRingCapacity)
    private var usingSinkNode: Bool = false
    let drums = AVAudioUnitSampler()
    var studioDrums: StudioDrumRack?
    var studioDrumNode: AVAudioSourceNode?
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

    private(set) var drumSourceLabel: String = "GM DLS"
    private(set) var bassSourceLabel: String = "GM DLS"
    private(set) var keysSourceLabel: String = "GM Rhodes"
    private(set) var hornsSourceLabel: String = "GM Brass"
    private(set) var windsSourceLabel: String = "Off"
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
    private var isStopped: Bool = false

    // SessionQueue-owned analysis & calibration state
    private var lookaheadTimer: DispatchSourceTimer?
    private var hopAccumulator: [Float] = []

    private var nextHopStartSec: Double? = nil
    private var polyStreamStartHostSec: Double? = nil
    private var calClickTimes: [Double] = []
    private var calDetectedOnsets: [Double] = []
    private var calNoiseSamples: [Double] = []
    private var calFrozenGate: Double = 0.025
    private var calStartSec: Double = 0.0
    private var calLastPeakSec: Double = -1.0

    private(set) var sampleRate: Double = 48000.0
    private var configChangeObserver: NSObjectProtocol?

    // Recording owned exclusively by recordQueue (gated via sessionQueue!)
    private var recordFile: AVAudioFile?
    private var recordFormat: AVAudioFormat?
    private var recordFramesWritten: Int64 = 0
    private(set) var recordedFileURL: URL?

    // Connected modules (owned by sessionQueue)
    var ear: LiveMusicalEar!
    var brain: LiveBandBrain!
    var polyTracker: PolyphonicGuitarTracker?
    var onHudUpdate: ((EarFrame, BandDecision?) -> Void)?
    var onGuitarVisualEvents: (([GuitarVisualEvent], Double) -> Void)? // (events in jam-relative sec, jamStartHostSec)
    var onJamClockStarted: ((Double, Double) -> Void)?
    var onTrackActivity: ((String) -> Void)?
    var onRouteChanged: (() -> Void)?
    var onCalibrationStep: ((String, Int, Int) -> Void)?
    var onCountInBeat: ((Int, Int) -> Void)?
    var onEndingComplete: (() -> Void)?
    var suppressConsoleLogs: Bool = false
    var couchMode: Bool = false
    private var isMicOnlyMonitor: Bool = false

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

    func setupAudio(recordDir: URL?, style: JamStyle = .funk, attachMicTap: Bool = true, preferredInputDeviceID: AudioDeviceID? = nil) throws -> Double {
        let outFmt = engine.outputNode.outputFormat(forBus: 0)
        let outRate = outFmt.sampleRate > 0 ? outFmt.sampleRate : 48000.0
        outputSampleRate = outRate
        let stereoFmt = AVAudioFormat(standardFormatWithSampleRate: outRate, channels: 2)!

        let rack = StudioDrumRack(sampleRate: outRate)
        let useStudioDrums: Bool
        if let kitURL = LiveJamEngine.resolveStudioKitURL(), rack.loadKit(directory: kitURL) {
            studioDrums = rack
            studioDrumNode = rack.makeSourceNode(format: stereoFmt)
            drumSourceLabel = "Studio SoCal Kit (round-robin + hat choke)"
            useStudioDrums = true
        } else {
            drumSourceLabel = "Apple GM DLS"
            useStudioDrums = false
        }

        if let sNode = studioDrumNode { engine.attach(sNode) } else { engine.attach(drums) }
        engine.attach(bass)
        engine.attach(keys)
        engine.attach(keysEQ)
        engine.attach(horns)
        engine.attach(winds)
        engine.attach(bandMixer)
        engine.attach(masterEQ)
        engine.attach(reverb)
        engine.attach(glueComp)
        engine.attach(peakLimiter)

        if style == .orchestra {
            reverb.loadFactoryPreset(.largeHall)
            reverb.wetDryMix = 26.0
        } else {
            reverb.loadFactoryPreset(.smallRoom)
            reverb.wetDryMix = 14.0
        }

        // 5-bus studio mix chain -> Master EQ -> Reverb -> Glue Compressor -> Peak Limiter -> Output
        if let sNode = studioDrumNode {
            engine.connect(sNode, to: bandMixer, fromBus: 0, toBus: 0, format: stereoFmt)
        } else {
            engine.connect(drums, to: bandMixer, fromBus: 0, toBus: 0, format: stereoFmt)
        }
        engine.connect(bass, to: bandMixer, fromBus: 0, toBus: 1, format: stereoFmt)
        engine.connect(keys, to: keysEQ, format: stereoFmt)
        engine.connect(keysEQ, to: bandMixer, fromBus: 0, toBus: 2, format: stereoFmt)
        engine.connect(horns, to: bandMixer, fromBus: 0, toBus: 3, format: stereoFmt)
        engine.connect(winds, to: bandMixer, fromBus: 0, toBus: 4, format: stereoFmt)
        engine.connect(bandMixer, to: masterEQ, format: stereoFmt)
        engine.connect(masterEQ, to: reverb, format: stereoFmt)
        engine.connect(reverb, to: glueComp, format: stereoFmt)
        engine.connect(glueComp, to: peakLimiter, format: stereoFmt)
        engine.connect(peakLimiter, to: engine.mainMixerNode, format: stereoFmt)

        unmutedDrumsVolume = style == .orchestra ? 0.65 : 0.80
        unmutedStudioDrumsVolume = style == .orchestra ? 0.62 : 0.88
        unmutedBassVolume = style == .orchestra ? 0.56 : 0.48
        unmutedKeysVolume = style == .orchestra ? 1.15 : 0.48
        unmutedHornsVolume = style == .orchestra ? 0.82 : 0.62
        unmutedWindsVolume = 0.72
        drums.volume = unmutedDrumsVolume * drumsGainScale
        studioDrums?.volume = unmutedStudioDrumsVolume * drumsGainScale
        bass.volume = unmutedBassVolume * bassGainScale
        keys.volume = unmutedKeysVolume * keysGainScale
        horns.volume = unmutedHornsVolume * hornsGainScale
        winds.volume = unmutedWindsVolume * windsGainScale
        bandMixer.outputVolume = couchMode ? 0.44 : 0.62

        let bankURL = URL(fileURLWithPath: "/System/Library/Components/CoreAudio.component/Contents/Resources/gs_instruments.dls")
        if !useStudioDrums {
            try drums.loadSoundBankInstrument(at: bankURL, program: 0, bankMSB: UInt8(kAUSampler_DefaultPercussionBankMSB), bankLSB: UInt8(kAUSampler_DefaultBankLSB))
        }
        if let bassURL = LiveJamEngine.resolveStudioBassURL(style: style) {
            do {
                try bass.loadInstrument(at: bassURL)
                bassSourceLabel = bassURL.deletingPathExtension().lastPathComponent + " (Logic EXS)"
            } catch {
                bass.volume = 0.72
                try bass.loadSoundBankInstrument(at: bankURL, program: 33, bankMSB: UInt8(kAUSampler_DefaultMelodicBankMSB), bankLSB: UInt8(kAUSampler_DefaultBankLSB))
                bassSourceLabel = "Apple GM DLS"
            }
        } else {
            bass.volume = 0.72
            try bass.loadSoundBankInstrument(at: bankURL, program: 33, bankMSB: UInt8(kAUSampler_DefaultMelodicBankMSB), bankLSB: UInt8(kAUSampler_DefaultBankLSB))
            bassSourceLabel = "Apple GM DLS"
        }

        if let keysURL = LiveJamEngine.resolveStudioKeysURL(style: style) {
            do {
                try keys.loadInstrument(at: keysURL)
                keysSourceLabel = "String Ensemble (Logic EXS)"
            } catch {
                try keys.loadSoundBankInstrument(at: bankURL, program: 48, bankMSB: UInt8(kAUSampler_DefaultMelodicBankMSB), bankLSB: UInt8(kAUSampler_DefaultBankLSB))
                keysSourceLabel = "Apple GM Strings"
            }
        } else {
            try keys.loadSoundBankInstrument(at: bankURL, program: 4, bankMSB: UInt8(kAUSampler_DefaultMelodicBankMSB), bankLSB: UInt8(kAUSampler_DefaultBankLSB))
            keysSourceLabel = "Rhodes EP"
        }

        if let hornsURL = LiveJamEngine.resolveStudioHornsURL(style: style) {
            do {
                try horns.loadInstrument(at: hornsURL)
                hornsSourceLabel = hornsURL.deletingPathExtension().lastPathComponent + " (Logic EXS)"
            } catch {
                try horns.loadSoundBankInstrument(at: bankURL, program: style == .orchestra ? 60 : 61, bankMSB: UInt8(kAUSampler_DefaultMelodicBankMSB), bankLSB: UInt8(kAUSampler_DefaultBankLSB))
                hornsSourceLabel = "Apple GM Brass"
            }
        } else {
            try horns.loadSoundBankInstrument(at: bankURL, program: style == .orchestra ? 60 : 61, bankMSB: UInt8(kAUSampler_DefaultMelodicBankMSB), bankLSB: UInt8(kAUSampler_DefaultBankLSB))
            hornsSourceLabel = "Apple GM Brass"
        }

        if style == .orchestra, let windsURL = LiveJamEngine.resolveStudioWindsURL() {
            do {
                try winds.loadInstrument(at: windsURL)
                windsSourceLabel = "Flute Solo Legato (Logic EXS)"
            } catch {
                try winds.loadSoundBankInstrument(at: bankURL, program: 73, bankMSB: UInt8(kAUSampler_DefaultMelodicBankMSB), bankLSB: UInt8(kAUSampler_DefaultBankLSB))
                windsSourceLabel = "Apple GM Flute"
            }
        } else {
            try winds.loadSoundBankInstrument(at: bankURL, program: 73, bankMSB: UInt8(kAUSampler_DefaultMelodicBankMSB), bankLSB: UInt8(kAUSampler_DefaultBankLSB))
            windsSourceLabel = style == .orchestra ? "Apple GM Flute" : "Standby"
        }

        try engine.start()

        if attachMicTap {
            try setupAndStartInputEngine(recordDir: recordDir, preferredInputDeviceID: preferredInputDeviceID)
        } else {
            sampleRate = outRate
        }
        return sampleRate
    }

    /// Starts ONLY the dedicated microphone capture engine (zero backing audio!) for instant Solo Rousseau Piano visualization!
    /// Pass `recordDir` to save `mic_dry.wav` during Solo Glow for real-guitar analysis & debugging.
    /// Call `configureBeforeStart` to wire `ear`, `polyTracker`, and callbacks BEFORE analysis is enabled (zero startup race!).
    func startMicOnlyMonitor(
        recordDir: URL? = nil,
        preferredInputDeviceID: AudioDeviceID? = nil,
        configureBeforeStart: ((Double) -> Void)? = nil
    ) throws -> Double {
        isMicOnlyMonitor = true
        let sr = try setupAndStartInputEngine(recordDir: recordDir, preferredInputDeviceID: preferredInputDeviceID)
        let now = ProcessInfo.processInfo.systemUptime
        sessionQueue.sync {
            configureBeforeStart?(sr)
            hopAccumulator.removeAll(keepingCapacity: true)
            hopAccumulator.reserveCapacity(ear?.hopSize ?? 1024)
            nextHopStartSec = nil
            polyStreamStartHostSec = nil
            _ = sessionFSM.send(.beginJamCountIn, atSec: 0)
            _ = sessionFSM.send(.startJam(startHostSec: now), atSec: 0)
        }
        return sr
    }

    /// Dedicated separate `inputEngine` for mic capture!
    /// Never touches `engine.outputNode`, so binding MacBook Pro Microphone while AirPods are active
    /// succeeds cleanly with ZERO CoreAudio aggregate-device error and ZERO AirPods 16 kHz HFP downgrade!
    @discardableResult
    private func setupAndStartInputEngine(recordDir: URL?, preferredInputDeviceID: AudioDeviceID?) throws -> Double {
        guard checkMicrophoneAuthorized() else {
            throw NSError(domain: "LiveJam", code: 10, userInfo: [
                NSLocalizedDescriptionKey: "Microphone access denied. Enable it in System Settings -> Privacy & Security -> Microphone."
            ])
        }
        let inNode = inputEngine.inputNode
        let (chosenIn, avoidedBT) = resolvePreferredInputDevice(requestedID: preferredInputDeviceID)
        avoidedBluetoothMicName = avoidedBT
        if let chosen = chosenIn {
            inputDeviceLabel = chosen.name
            let sysDefIn = getDefaultInputDeviceID()
            if chosen.id != sysDefIn, let au = inNode.audioUnit {
                var devID = chosen.id
                let bindErr = AudioUnitSetProperty(
                    au,
                    kAudioOutputUnitProperty_CurrentDevice,
                    kAudioUnitScope_Global,
                    0,
                    &devID,
                    UInt32(MemoryLayout<AudioDeviceID>.size)
                )
                if bindErr != noErr && !suppressConsoleLogs {
                    fputs("  [Audio] Warning: could not bind input device '\(chosen.name)' (OSStatus \(bindErr)); using system default.\n", stderr)
                }
            }
            // Request low-latency 256-frame hardware I/O quantum (~5.33ms @ 48kHz) on input device (Astra + Fable recommendation!)
            var reqFrames: UInt32 = 256
            var bufAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyBufferFrameSize,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectSetPropertyData(chosen.id, &bufAddr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &reqFrames)
        }
        let tapInFmt = inNode.outputFormat(forBus: 0)
        guard tapInFmt.channelCount > 0 && tapInFmt.sampleRate > 0 else {
            throw NSError(domain: "LiveJam", code: 11, userInfo: [
                NSLocalizedDescriptionKey: "No active audio input device detected (channels=\(tapInFmt.channelCount), rate=\(tapInFmt.sampleRate))."
            ])
        }
        sampleRate = tapInFmt.sampleRate

        if let dir = recordDir {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let wavURL = dir.appendingPathComponent("mic_dry.wav")
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
            ]
            let fmtMono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)
            let rf = try AVAudioFile(forWriting: wavURL, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            recordQueue.sync {
                self.recordFormat = fmtMono
                self.recordFile = rf
                self.recordFramesWritten = 0
            }
            recordedFileURL = wavURL
        }

        // Council low-latency capture path: attach AVAudioSinkNode directly to inputEngine.inputNode!
        // Runs at the 256-frame (~5.3ms) hardware I/O quantum instead of installTap's ~100ms chunks!
        sessionQueue.sync { micRing.reset() }
        let ringRef = micRing
        let sr = sampleRate
        let isInterleaved = tapInFmt.isInterleaved
        let chCount = Int(tapInFmt.channelCount)
        if tapInFmt.commonFormat == .pcmFormatFloat32 {
            let hostTicksToSec = AudioHostClock.secondsPerTick
            let sink = AVAudioSinkNode { timestamp, frameCount, audioBufferList in
                let fc = Int(frameCount)
                let startHost: Double
                if (timestamp.pointee.mFlags.rawValue & AudioTimeStampFlags.hostTimeValid.rawValue) != 0 {
                    startHost = Double(timestamp.pointee.mHostTime) * hostTicksToSec
                } else {
                    startHost = Double(mach_absolute_time()) * hostTicksToSec - (Double(fc) / sr)
                }
                let endHost = startHost + (Double(fc) / sr)
                ringRef.push(audioBufferList: audioBufferList, frameCount: fc, endHostSec: endHost, isInterleaved: isInterleaved, channelCount: chCount)
                return noErr
            }
            inputEngine.attach(sink)
            inputEngine.connect(inNode, to: sink, format: tapInFmt)
            micSinkNode = sink
            usingSinkNode = true

            // Drain SPSC ring buffer every 4ms on sessionQueue (zero audio-thread allocations/dispatch!)
            let dTimer = DispatchSource.makeTimerSource(queue: sessionQueue)
            dTimer.schedule(deadline: .now(), repeating: .milliseconds(4), leeway: .microseconds(500))
            dTimer.setEventHandler { [weak self] in
                guard let self = self else { return }
                let (bufStartSec, n) = self.micDrainScratch.withUnsafeMutableBufferPointer {
                    self.micRing.drain(into: $0, sampleRate: sr)
                }
                guard n > 0 else { return }
                self.micDrainScratch.withUnsafeBufferPointer { scratch in
                    let mono = UnsafeBufferPointer(rebasing: scratch.prefix(n))
                    self.handleCapturedMonoOnSessionQueue(mono: mono, bufStartSec: bufStartSec, sr: sr)
                }
            }
            micDrainTimer = dTimer
            dTimer.resume()
        } else {
            // Safe fallback for non-float32 formats
            inNode.installTap(onBus: 0, bufferSize: 512, format: nil) { [weak self] buf, when in
                self?.onAudioTapCallback(buf: buf, when: when)
            }
            usingSinkNode = false
        }
        micTapInstalled = true

        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            self?.onRouteChanged?()
        }

        do {
            try inputEngine.start()
        } catch {
            // If AVAudioSinkNode ever hits an exotic device constraint, fall back seamlessly to installTap!
            if usingSinkNode {
                micDrainTimer?.cancel()
                micDrainTimer = nil
                if let s = micSinkNode {
                    inputEngine.disconnectNodeInput(s)
                    inputEngine.detach(s)
                    micSinkNode = nil
                }
                usingSinkNode = false
                inNode.installTap(onBus: 0, bufferSize: 512, format: nil) { [weak self] buf, when in
                    self?.onAudioTapCallback(buf: buf, when: when)
                }
                try inputEngine.start()
            } else {
                throw error
            }
        }
        return sampleRate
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

    /// Non-blocking audio tap: extracts mono float + exact AVAudioTime host timestamp and dispatches
    /// exclusively to `sessionQueue` (single owner of SessionLifecycleFSM, analysis, and recording eligibility!).
    private func onAudioTapCallback(buf: AVAudioPCMBuffer, when: AVAudioTime) {
        let frameCount = Int(buf.frameLength)
        guard frameCount > 0 else { return }

        var mono = [Float](repeating: 0, count: frameCount)
        let fmt = buf.format
        if fmt.commonFormat == .pcmFormatFloat32 {
            if fmt.isInterleaved {
                let chCount = Int(fmt.channelCount)
                if let ptr = buf.audioBufferList.pointee.mBuffers.mData?.assumingMemoryBound(to: Float.self), chCount > 0 {
                    for i in 0..<frameCount { mono[i] = ptr[i * chCount] }
                }
            } else if let ch0 = buf.floatChannelData?[0] {
                memcpy(&mono, ch0, frameCount * MemoryLayout<Float>.size)
            }
        } else if fmt.commonFormat == .pcmFormatInt16, let ch0 = buf.int16ChannelData?[0] {
            let scale: Float = 1.0 / 32768.0
            for i in 0..<frameCount { mono[i] = Float(ch0[i]) * scale }
        } else {
            return
        }

        let bufStartSec: Double
        if when.isHostTimeValid {
            bufStartSec = AVAudioTime.seconds(forHostTime: when.hostTime)
        } else {
            bufStartSec = ProcessInfo.processInfo.systemUptime - (Double(frameCount) / sampleRate)
        }

        let sr = sampleRate
        sessionQueue.async { [weak self] in
            mono.withUnsafeBufferPointer { samples in
                self?.handleCapturedMonoOnSessionQueue(mono: samples, bufStartSec: bufStartSec, sr: sr, owned: mono)
            }
        }
    }

    private func handleCapturedMonoOnSessionQueue(mono: UnsafeBufferPointer<Float>, bufStartSec: Double, sr: Double, owned: [Float]? = nil) {
        if sessionFSM.isCalibratingNoise || sessionFSM.isCalibratingTaps {
            processCalibrationBuffer(mono: mono, bufStartSec: bufStartSec, sr: sr)
            return
        }
        guard sessionFSM.isAnalysisAllowed, let startHost = sessionFSM.jamStartHostSec else { return }

        if recordedFileURL != nil {
            let recording = owned ?? Array(mono) // The writer outlives the drain buffer.
            recordQueue.async { [weak self] in
                self?.writeTimestampedMono(mono: recording, bufStartSec: bufStartSec, jamStart: startHost)
            }
        }
        processLiveBuffer(mono: mono, bufStartSec: bufStartSec, jamStart: startHost, sr: sr)
    }

    /// Writes mono audio aligned to an exact timestamped frame cursor (trims early frames & pads gaps with silence!).
    private func writeTimestampedMono(mono: [Float], bufStartSec: Double, jamStart: Double) {
        guard let rf = recordFile, let rFmt = recordFormat else { return }
        let bufEndSec = bufStartSec + Double(mono.count) / sampleRate
        if bufEndSec <= jamStart { return }

        var srcOffset = 0
        var targetFrame: Int64 = Int64(((bufStartSec - jamStart) * sampleRate).rounded())
        if targetFrame < 0 {
            srcOffset = min(mono.count, Int(-targetFrame))
            targetFrame = 0
        }

        // Pad any dropped-callback gap (>4ms) with silence so WAV sample index matches event timeline!
        let gapFrames = targetFrame - recordFramesWritten
        if gapFrames > Int64(sampleRate * 0.004) && gapFrames < Int64(sampleRate * 5.0) {
            let padN = Int(gapFrames)
            if let silBuf = AVAudioPCMBuffer(pcmFormat: rFmt, frameCapacity: AVAudioFrameCount(padN)) {
                silBuf.frameLength = AVAudioFrameCount(padN)
                if let dst = silBuf.floatChannelData?[0] {
                    memset(dst, 0, padN * MemoryLayout<Float>.size)
                    try? rf.write(from: silBuf)
                    recordFramesWritten += gapFrames
                }
            }
        }

        let count = mono.count - srcOffset
        guard count > 0, let pcm = AVAudioPCMBuffer(pcmFormat: rFmt, frameCapacity: AVAudioFrameCount(count)) else { return }
        pcm.frameLength = AVAudioFrameCount(count)
        if let dst = pcm.floatChannelData?[0] {
            mono.withUnsafeBufferPointer { src in
                _ = memcpy(dst, src.baseAddress! + srcOffset, count * MemoryLayout<Float>.size)
            }
            try? rf.write(from: pcm)
            recordFramesWritten += Int64(count)
        }
    }

    // MARK: - Interactive 4-Click Calibration (Driven by SessionLifecycleFSM)

    func runInteractiveCalibration(bpm: Double, routeFallbackOffsetSec: Double, cancelCheck: (() -> Bool)? = nil) -> (noiseThresh: Double, offsetSec: Double, matched: Int) {
        let beatSec = 60.0 / bpm
        sessionQueue.sync {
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
        Thread.sleep(forTimeInterval: 0.95)
        if cancelCheck?() == true { return (0.008, routeFallbackOffsetSec, 0) }

        let adaptedThresh: Double = sessionQueue.sync {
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
            Thread.sleep(forTimeInterval: beatSec)
        }

        sessionQueue.sync {
            calDetectedOnsets.removeAll()
            calLastPeakSec = -1.0
            _ = sessionFSM.send(.beginTapCapture, atSec: 0.95 + 4 * beatSec)
        }
        for i in 1...4 {
            if cancelCheck?() == true { return (adaptedThresh, routeFallbackOffsetSec, 0) }
            let clickTime = ProcessInfo.processInfo.systemUptime - calStartSec
            sessionQueue.sync { calClickTimes.append(clickTime) }
            midiQueue.async { [weak self] in self?.triggerDrumImmediate(note: GMDrum.rim, velocity: 118) }
            onCalibrationStep?("tap", i, 4)
            if !suppressConsoleLogs {
                fputs("    STRUM / CLAP \(i) of 4!   \r", stdout)
                fflush(stdout)
            }
            Thread.sleep(forTimeInterval: beatSec)
        }
        Thread.sleep(forTimeInterval: 0.30)
        if !suppressConsoleLogs { fputs("\n", stdout) }

        let (clicks, onsets): ([Double], [Double]) = sessionQueue.sync {
            _ = sessionFSM.send(.finishCalibration, atSec: 0.95 + 8 * beatSec)
            return (calClickTimes, calDetectedOnsets)
        }
        onCalibrationStep?("done", 4, 4)

        var offsets: [Double] = []
        for c in clicks {
            let cands = onsets.filter { $0 >= c - 0.02 && $0 <= c + 0.35 }
            if let first = cands.first { offsets.append(first - c) }
        }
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
        sessionQueue.async { [weak self] in self?.brain?.keysMuted = muted }
        midiQueue.async { [weak self] in
            guard let self = self else { return }
            self.midiKeysMuted = muted
            self.keys.volume = muted ? 0.0 : (self.unmutedKeysVolume * self.keysGainScale)
            if muted {
                self.keys.sendController(123, withValue: 0, onChannel: 0)
                var canceledIds = Set<UInt64>()
                for ev in self.midiEvents where ev.isNoteOn && ev.track == "keys" { canceledIds.insert(ev.noteId) }
                self.midiEvents.removeAll { canceledIds.contains($0.noteId) }
            }
        }
    }

    func setHornsMuted(_ muted: Bool) {
        sessionQueue.async { [weak self] in self?.brain?.hornsMuted = muted }
        midiQueue.async { [weak self] in
            guard let self = self else { return }
            self.midiHornsMuted = muted
            self.horns.volume = muted ? 0.0 : (self.unmutedHornsVolume * self.hornsGainScale)
            if muted {
                self.horns.sendController(123, withValue: 0, onChannel: 0)
                var canceledIds = Set<UInt64>()
                for ev in self.midiEvents where ev.isNoteOn && ev.track == "horns" { canceledIds.insert(ev.noteId) }
                self.midiEvents.removeAll { canceledIds.contains($0.noteId) }
            }
        }
    }

    func setWindsMuted(_ muted: Bool) {
        sessionQueue.async { [weak self] in self?.brain?.windsMuted = muted }
        midiQueue.async { [weak self] in
            guard let self = self else { return }
            self.midiWindsMuted = muted
            self.winds.volume = muted ? 0.0 : (self.unmutedWindsVolume * self.windsGainScale)
            if muted {
                self.winds.sendController(123, withValue: 0, onChannel: 0)
                var canceledIds = Set<UInt64>()
                for ev in self.midiEvents where ev.isNoteOn && ev.track == "winds" { canceledIds.insert(ev.noteId) }
                self.midiEvents.removeAll { canceledIds.contains($0.noteId) }
            }
        }
    }

    func setDrumsMuted(_ muted: Bool) {
        midiQueue.async { [weak self] in
            guard let self = self else { return }
            self.midiDrumsMuted = muted
            self.drums.volume = muted ? 0.0 : (self.unmutedDrumsVolume * self.drumsGainScale)
            self.studioDrums?.volume = muted ? 0.0 : (self.unmutedStudioDrumsVolume * self.drumsGainScale)
            if muted {
                self.studioDrums?.resetAllVoices()
            }
        }
    }

    func setBassMuted(_ muted: Bool) {
        midiQueue.async { [weak self] in
            guard let self = self else { return }
            self.midiBassMuted = muted
            self.bass.volume = muted ? 0.0 : (self.unmutedBassVolume * self.bassGainScale)
            if muted {
                self.bass.sendController(123, withValue: 0, onChannel: 0)
                var canceledIds = Set<UInt64>()
                for ev in self.midiEvents where ev.isNoteOn && ev.track == "bass" { canceledIds.insert(ev.noteId) }
                self.midiEvents.removeAll { canceledIds.contains($0.noteId) }
            }
        }
    }

    func setBusGainScale(track: String, scale: Float) {
        let clamped = max(0.0, min(1.5, scale))
        midiQueue.async { [weak self] in
            guard let self = self else { return }
            switch track {
            case "drums":
                self.drumsGainScale = clamped
                if !self.midiDrumsMuted {
                    self.drums.volume = self.unmutedDrumsVolume * clamped
                    self.studioDrums?.volume = self.unmutedStudioDrumsVolume * clamped
                }
            case "bass":
                self.bassGainScale = clamped
                if !self.midiBassMuted { self.bass.volume = self.unmutedBassVolume * clamped }
            case "keys":
                self.keysGainScale = clamped
                if !self.midiKeysMuted { self.keys.volume = self.unmutedKeysVolume * clamped }
            case "horns":
                self.hornsGainScale = clamped
                if !self.midiHornsMuted { self.horns.volume = self.unmutedHornsVolume * clamped }
            case "winds":
                self.windsGainScale = clamped
                if !self.midiWindsMuted { self.winds.volume = self.unmutedWindsVolume * clamped }
            default: break
            }
        }
    }

    /// Safe to call from OUTSIDE `sessionQueue`.
    func currentJamTimeSec() -> Double {
        return sessionQueue.sync { currentJamTimeSecLocked() }
    }

    /// Call ONLY when ALREADY executing on `sessionQueue` (prevents libdispatch self-dispatch deadlock!).
    func currentJamTimeSecLocked() -> Double {
        guard let start = sessionFSM.jamStartHostSec else { return 0.0 }
        return max(0.0, ProcessInfo.processInfo.systemUptime - start)
    }

    func midiStatsSnapshot() -> MidiVoiceStats {
        return midiQueue.sync { voiceLedger.stats }
    }

    func startLiveJam(cancelCheck: (() -> Bool)? = nil) {
        sessionQueue.sync {
            _ = sessionFSM.send(.beginJamCountIn, atSec: 0)
            brain.onEmitEvents = { [weak self] events in
                self?.enqueueEvents(events)
            }
            brain.onCancelBarSlice = { [weak self] barIdx, fromSlot in self?.cancelBarSlice(barIdx: barIdx, fromSlot: fromSlot) }
            brain.onCancelEventsAfterTime = { [weak self] cutoff in self?.cancelEventsAfterTime(cutoff) }
        }

        let beatSec = brain.beatSec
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
            Thread.sleep(forTimeInterval: beatSec)
        }
        if cancelCheck?() == true { return }
        if !suppressConsoleLogs {
            fputs("  JAMMING! (SPACE=Nod | B=Breakdown | E=Ending | M=Keys/Strings | H=Horns | W=Flute | R=Reset | Q=Quit)\n\n", stdout)
            fflush(stdout)
        }

        let startNow = ProcessInfo.processInfo.systemUptime
        midiQueue.sync {
            midiEvents.removeAll(keepingCapacity: true)
            voiceLedger = MidiVoiceLedger()
            midiJamStartHostSec = startNow
            midiActive = true
        }
        sessionQueue.sync {
            hopAccumulator.removeAll(keepingCapacity: true)
            hopAccumulator.reserveCapacity(ear?.hopSize ?? 1024)
            nextHopStartSec = nil
            _ = sessionFSM.send(.startJam(startHostSec: startNow), atSec: 0)
            brain.scheduleOpeningBar()
        }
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
            self.brain.ensureBarScheduledAhead(forNowJamSec: now, lookaheadSec: 0.16)
            if let stopAt = self.brain.endingStopTimeSec {
                if self.sessionFSM.endingStopAtJamSec == nil {
                    _ = self.sessionFSM.send(.scheduleEnding(stopAtJamSec: stopAt), atSec: now)
                }
                if now >= stopAt {
                    self.onEndingComplete?()
                }
            }
        }
        lookaheadTimer = barTimer
        barTimer.resume()

        let mTimer = DispatchSource.makeTimerSource(queue: midiQueue)
        mTimer.schedule(deadline: .now(), repeating: .milliseconds(2), leeway: .microseconds(400))
        mTimer.setEventHandler { [weak self] in self?.pumpMidiQueue() }
        dispatchTimer = mTimer
        mTimer.resume()
    }

    func stop(reason: String = "user_quit") {
        if isStopped { return }
        isStopped = true
        if let obs = configChangeObserver {
            NotificationCenter.default.removeObserver(obs)
            configChangeObserver = nil
        }
        if micTapInstalled {
            if usingSinkNode {
                inputEngine.stop()
                if let s = micSinkNode {
                    inputEngine.disconnectNodeInput(s)
                    inputEngine.detach(s)
                    micSinkNode = nil
                }
                usingSinkNode = false
            } else {
                inputEngine.inputNode.removeTap(onBus: 0)
                inputEngine.stop()
            }
            micTapInstalled = false
        }

        sessionQueue.sync {
            let now = sessionFSM.jamStartHostSec.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0.0
            _ = sessionFSM.send(.stop(reason: reason), atSec: now)
            micDrainTimer?.cancel()
            micDrainTimer = nil
            lookaheadTimer?.cancel()
            lookaheadTimer = nil
        }

        midiQueue.sync {
            midiActive = false
            dispatchTimer?.cancel()
            dispatchTimer = nil
            midiEvents.removeAll()
            studioDrums?.resetAllVoices()
            for (track, pitch) in voiceLedger.drainAllActive() {
                if track == "drums" && studioDrums != nil { continue }
                sampler(for: track)?.stopNote(pitch, onChannel: 0)
            }
        }

        recordQueue.sync {
            recordFile = nil
        }

        engine.stop()
    }

    // MARK: - MIDI Note Lifecycle Queue (Owned by midiQueue)

    private func triggerDrumImmediate(note: UInt8, velocity: UInt8) {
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
    private func scheduleSampleAccurateMIDI(unit: AVAudioUnitSampler, status: UInt8, data1: UInt8, data2: UInt8, targetHostSec: Double) {
        if let block = unit.auAudioUnit.scheduleMIDIEventBlock {
            var eventSample: AUEventSampleTime = AUEventSampleTimeImmediate
            if let lastRender = engine.outputNode.lastRenderTime,
               lastRender.isSampleTimeValid && lastRender.isHostTimeValid {
                let lastHostSec = AVAudioTime.seconds(forHostTime: lastRender.hostTime)
                let deltaSamples = Int64(((targetHostSec - lastHostSec) * outputSampleRate).rounded())
                if deltaSamples > 0 {
                    eventSample = lastRender.sampleTime + deltaSamples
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

    private func enqueueEvents(_ events: [ScheduledMIDIEvent]) {
        midiQueue.async { [weak self] in
            guard let self = self, self.midiActive else { return }
            for ev in events {
                let nid = self.nextNoteId
                self.nextNoteId += 1
                self.voiceLedger.recordScheduled()
                self.midiEvents.append(QueuedAction(noteId: nid, barIdx: ev.barIdx, logicalSlot: ev.logicalSlot, timeSec: ev.timeSec, track: ev.track, isNoteOn: true, note: ev.note, vel: ev.vel))
                self.midiEvents.append(QueuedAction(noteId: nid, barIdx: ev.barIdx, logicalSlot: ev.logicalSlot, timeSec: ev.timeSec + ev.durSec, track: ev.track, isNoteOn: false, note: ev.note, vel: 0))
            }
            self.midiEvents.sort { a, b in
                if a.timeSec != b.timeSec { return a.timeSec < b.timeSec }
                return !a.isNoteOn && b.isNoteOn
            }
        }
    }

    /// Logical bar+slot cancellation across BOTH midiEvents AND StudioDrumRack's pending render queue!
    private func cancelBarSlice(barIdx: Int, fromSlot: Int) {
        studioDrums?.cancelBarSlice(barIdx: barIdx, fromSlot: fromSlot)
        midiQueue.async { [weak self] in
            guard let self = self else { return }
            var canceledIds = Set<UInt64>()
            for ev in self.midiEvents where ev.isNoteOn && ev.barIdx == barIdx && ev.logicalSlot >= fromSlot {
                canceledIds.insert(ev.noteId)
            }
            self.voiceLedger.recordCanceled(count: canceledIds.count)
            self.midiEvents.removeAll { canceledIds.contains($0.noteId) }
        }
    }

    private func cancelEventsAfterTime(_ cutoffSec: Double) {
        midiQueue.async { [weak self] in
            guard let self = self else { return }
            self.studioDrums?.cancelAfterHostSec(self.midiJamStartHostSec + cutoffSec)
            var canceledIds = Set<UInt64>()
            for ev in self.midiEvents where ev.isNoteOn && ev.timeSec >= cutoffSec {
                canceledIds.insert(ev.noteId)
            }
            self.voiceLedger.recordCanceled(count: canceledIds.count)
            self.midiEvents.removeAll { canceledIds.contains($0.noteId) }
        }
    }

    private func pumpMidiQueue() {
        guard midiActive else { return }
        let now = ProcessInfo.processInfo.systemUptime - midiJamStartHostSec
        // 45ms lead window stays well ahead of CoreAudio's ~21ms output render buffer!
        let leadWindow = 0.045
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
                    _ = voiceLedger.beginSounding(track: "drums", pitch: ev.note, noteId: ev.noteId)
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
                    scheduleSampleAccurateMIDI(unit: unit, status: 0x80, data1: ev.note, data2: 0, targetHostSec: targetHost)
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

    private func processLiveBuffer(mono: UnsafeBufferPointer<Float>, bufStartSec: Double, jamStart: Double, sr: Double) {
        guard let ear = self.ear else { return }
        let hopN = ear.hopSize
        if nextHopStartSec == nil { nextHopStartSec = bufStartSec }
        let nowJam = ProcessInfo.processInfo.systemUptime - jamStart

        // Feed the Council v2 PolyphonicGuitarTracker directly at its native 5.33ms (256-sample) hop!
        // Anchor exact Mach host time on the first analyzed sample so backdated ribbons have sub-ms accuracy!
        if let pt = polyTracker, let visCb = onGuitarVisualEvents {
            if polyStreamStartHostSec == nil { polyStreamStartHostSec = bufStartSec }
            let evs = pt.processSamples(mono)
            if !evs.isEmpty {
                visCb(evs, polyStreamStartHostSec ?? jamStart)
            }
        }

        var latestFrame: EarFrame? = nil
        func processHop(_ slice: UnsafeBufferPointer<Float>) {
            let hopEndAbs = (nextHopStartSec ?? bufStartSec) + Double(hopN) / sr
            nextHopStartSec = hopEndAbs
            let hopEndJam = hopEndAbs - jamStart
            guard hopEndJam >= 0 else { return }
            let (ef, completedBars) = ear.processHop(slice, rawTimeSec: hopEndJam)
            if !isMicOnlyMonitor, let b = brain {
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
        if let ef = latestFrame {
            onHudUpdate?(ef, isMicOnlyMonitor ? nil : brain?.decisions.last)
        }
    }
}

// MARK: - Offline Studio Mix Renderer (Exact Live Graph Parity: StudioDrumRack -> bandMixer -> Reverb -> PeakLimiter!)

func resampleMonoTo48k(_ samples: [Float], fromRate: Double) -> [Float] {
    let targetRate = 48000.0
    if abs(fromRate - targetRate) < 1.0 { return samples }
    let srcFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: fromRate, channels: 1, interleaved: false)!
    let dstFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: targetRate, channels: 1, interleaved: false)!
    guard let conv = AVAudioConverter(from: srcFmt, to: dstFmt),
          let srcBuf = AVAudioPCMBuffer(pcmFormat: srcFmt, frameCapacity: AVAudioFrameCount(samples.count)) else {
        return samples
    }
    srcBuf.frameLength = AVAudioFrameCount(samples.count)
    if let p = srcBuf.floatChannelData?[0] {
        samples.withUnsafeBufferPointer { s in _ = memcpy(p, s.baseAddress!, samples.count * MemoryLayout<Float>.size) }
    }
    let outCap = AVAudioFrameCount(Double(samples.count) * (targetRate / fromRate) + 128)
    guard let dstBuf = AVAudioPCMBuffer(pcmFormat: dstFmt, frameCapacity: outCap) else { return samples }
    var done = false
    var err: NSError? = nil
    conv.convert(to: dstBuf, error: &err) { _, outStatus in
        if done { outStatus.pointee = .endOfStream; return nil }
        done = true
        outStatus.pointee = .haveData
        return srcBuf
    }
    if err != nil || dstBuf.frameLength == 0 { return samples }
    return Array(UnsafeBufferPointer(start: dstBuf.floatChannelData![0], count: Int(dstBuf.frameLength)))
}

/// Renders the exact live audio graph offline (returns max raw peak before mixing guitar, useful for headroom self-test!).
@discardableResult
func renderOfflineStudioMix(
    guitarSamples: [Float],
    guitarSampleRate: Double,
    events: [ScheduledMIDIEvent],
    style: JamStyle,
    durationSec: Double,
    outURL: URL?
) throws -> Float {
    let sr = 48000.0
    let lastEventEnd = events.map { $0.timeSec + $0.durSec }.max() ?? durationSec
    let totalDur = max(durationSec + 1.6, lastEventEnd + 2.75)
    let totalSamples = Int64((totalDur * sr).rounded())

    let engine = AVAudioEngine()
    let fmt = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2)!
    let bass = AVAudioUnitSampler()
    let keys = AVAudioUnitSampler()
    let keysEQ = makeRhodesEQ()
    let horns = AVAudioUnitSampler()
    let winds = AVAudioUnitSampler()
    let mixer = AVAudioMixerNode()
    let masterEQ = makeMasterStudioEQ()
    let reverb = AVAudioUnitReverb()
    let glueComp = makeBusGlueCompressor()
    let limiter = makeApplePeakLimiter()
    let fallbackDrums = AVAudioUnitSampler()

    let rack = StudioDrumRack(sampleRate: sr)
    let useStudioDrums = LiveJamEngine.resolveStudioKitURL().map { rack.loadKit(directory: $0) } ?? false
    if style == .orchestra { rack.volume = 0.62 }
    let studioDrumNode: AVAudioSourceNode? = useStudioDrums ? rack.makeSourceNode(format: fmt) : nil

    if let sNode = studioDrumNode { engine.attach(sNode) } else { engine.attach(fallbackDrums) }
    engine.attach(bass)
    engine.attach(keys)
    engine.attach(keysEQ)
    engine.attach(horns)
    engine.attach(winds)
    engine.attach(mixer)
    engine.attach(masterEQ)
    engine.attach(reverb)
    engine.attach(glueComp)
    engine.attach(limiter)

    if style == .orchestra {
        reverb.loadFactoryPreset(.largeHall)
        reverb.wetDryMix = 26.0
    } else {
        reverb.loadFactoryPreset(.smallRoom)
        reverb.wetDryMix = 14.0
    }

    // Exact same 5-bus studio mix chain as LiveJamEngine!
    if let sNode = studioDrumNode {
        engine.connect(sNode, to: mixer, fromBus: 0, toBus: 0, format: fmt)
    } else {
        engine.connect(fallbackDrums, to: mixer, fromBus: 0, toBus: 0, format: fmt)
    }
    engine.connect(bass, to: mixer, fromBus: 0, toBus: 1, format: fmt)
    engine.connect(keys, to: keysEQ, format: fmt)
    engine.connect(keysEQ, to: mixer, fromBus: 0, toBus: 2, format: fmt)
    engine.connect(horns, to: mixer, fromBus: 0, toBus: 3, format: fmt)
    engine.connect(winds, to: mixer, fromBus: 0, toBus: 4, format: fmt)
    engine.connect(mixer, to: masterEQ, format: fmt)
    engine.connect(masterEQ, to: reverb, format: fmt)
    engine.connect(reverb, to: glueComp, format: fmt)
    engine.connect(glueComp, to: limiter, format: fmt)
    engine.connect(limiter, to: engine.mainMixerNode, format: fmt)

    fallbackDrums.volume = style == .orchestra ? 0.65 : 0.80
    bass.volume = style == .orchestra ? 0.56 : 0.48
    keys.volume = style == .orchestra ? 1.15 : 0.48
    horns.volume = style == .orchestra ? 0.82 : 0.62
    winds.volume = 0.72
    mixer.outputVolume = 0.62

    let maxChunk: AVAudioFrameCount = 512
    try engine.enableManualRenderingMode(.offline, format: fmt, maximumFrameCount: maxChunk)
    try engine.start()

    let bankURL = URL(fileURLWithPath: "/System/Library/Components/CoreAudio.component/Contents/Resources/gs_instruments.dls")
    if !useStudioDrums {
        try fallbackDrums.loadSoundBankInstrument(at: bankURL, program: 0, bankMSB: UInt8(kAUSampler_DefaultPercussionBankMSB), bankLSB: UInt8(kAUSampler_DefaultBankLSB))
    }
    if let bassURL = LiveJamEngine.resolveStudioBassURL(style: style) {
        do { try bass.loadInstrument(at: bassURL) }
        catch {
            bass.volume = 0.72
            try bass.loadSoundBankInstrument(at: bankURL, program: 33, bankMSB: UInt8(kAUSampler_DefaultMelodicBankMSB), bankLSB: UInt8(kAUSampler_DefaultBankLSB))
        }
    } else {
        bass.volume = 0.72
        try bass.loadSoundBankInstrument(at: bankURL, program: 33, bankMSB: UInt8(kAUSampler_DefaultMelodicBankMSB), bankLSB: UInt8(kAUSampler_DefaultBankLSB))
    }
    if let keysURL = LiveJamEngine.resolveStudioKeysURL(style: style) {
        do { try keys.loadInstrument(at: keysURL) }
        catch { try keys.loadSoundBankInstrument(at: bankURL, program: 48, bankMSB: UInt8(kAUSampler_DefaultMelodicBankMSB), bankLSB: UInt8(kAUSampler_DefaultBankLSB)) }
    } else {
        try keys.loadSoundBankInstrument(at: bankURL, program: 4, bankMSB: UInt8(kAUSampler_DefaultMelodicBankMSB), bankLSB: UInt8(kAUSampler_DefaultBankLSB))
    }
    if let hornsURL = LiveJamEngine.resolveStudioHornsURL(style: style) {
        do { try horns.loadInstrument(at: hornsURL) }
        catch { try horns.loadSoundBankInstrument(at: bankURL, program: style == .orchestra ? 60 : 61, bankMSB: UInt8(kAUSampler_DefaultMelodicBankMSB), bankLSB: UInt8(kAUSampler_DefaultBankLSB)) }
    } else {
        try horns.loadSoundBankInstrument(at: bankURL, program: style == .orchestra ? 60 : 61, bankMSB: UInt8(kAUSampler_DefaultMelodicBankMSB), bankLSB: UInt8(kAUSampler_DefaultBankLSB))
    }
    if style == .orchestra, let windsURL = LiveJamEngine.resolveStudioWindsURL() {
        do { try winds.loadInstrument(at: windsURL) }
        catch { try winds.loadSoundBankInstrument(at: bankURL, program: 73, bankMSB: UInt8(kAUSampler_DefaultMelodicBankMSB), bankLSB: UInt8(kAUSampler_DefaultBankLSB)) }
    } else {
        try winds.loadSoundBankInstrument(at: bankURL, program: 73, bankMSB: UInt8(kAUSampler_DefaultMelodicBankMSB), bankLSB: UInt8(kAUSampler_DefaultBankLSB))
    }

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
    let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: maxChunk)!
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
    engine.stop()

    guard let outURL = outURL else { return bandPeak }

    // Properly resample guitar via AVAudioConverter (zero aliasing!) and mix into stereo stage
    let guitar48 = resampleMonoTo48k(guitarSamples, fromRate: guitarSampleRate)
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
    let outFile = try AVAudioFile(forWriting: outURL, settings: outSettings, commonFormat: .pcmFormatFloat32, interleaved: false)
    let writeChunk = 4096
    let wBuf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(writeChunk))!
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
    let bandDesc = (style == .orchestra)
        ? "Full Orchestra (\(useStudioDrums ? "SoCal Kit" : "GM") + Upright Bass + String Ensemble + French Horns + Solo Flute)"
        : "\(useStudioDrums ? "SoCal Kit" : "GM") + \(style.rawValue) EXS Bass + Rhodes + Horns"
    print(String(format: "Rendered Studio Mix (%@, livePeak=%.2f) -> %@",
                 bandDesc, bandPeak, outURL.path))
    return bandPeak
}
