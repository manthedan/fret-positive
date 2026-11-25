import Foundation
import os

// High-rate telemetry lives here, not in `@Published`: engine queues write under a tiny lock and views sample one
// `Frame` per rendered frame, so 100 Hz audio data never invalidates the SwiftUI view tree.

final class StageSignal: @unchecked Sendable {
    enum ClockKind: Equatable {
        case idle
        case frozen
        case steps
        case live
        case solo
    }

    enum Moment: Int {
        case none, answer, slam, breakdown, finale, lift, nod
    }

    enum BandMood: Int {
        case groove, answer, breakdown, slam, ending
    }

    struct Ripple {
        var age: Double = 0
        var strength: Double = 0
    }

    /// Stored inline, so a `Frame` is a plain value: sampling one per rendered frame never touches the heap.
    struct InlinePulses: ExpressibleByArrayLiteral {
        static let count = 5
        private var storage: (Double, Double, Double, Double, Double) = (0, 0, 0, 0, 0)

        init() {}

        init(arrayLiteral elements: Double...) {
            for (i, value) in elements.prefix(Self.count).enumerated() {
                self[i] = value
            }
        }

        subscript(index: Int) -> Double {
            get {
                switch index {
                case 0: return storage.0
                case 1: return storage.1
                case 2: return storage.2
                case 3: return storage.3
                case 4: return storage.4
                default: return 0
                }
            }
            set {
                switch index {
                case 0: storage.0 = newValue
                case 1: storage.1 = newValue
                case 2: storage.2 = newValue
                case 3: storage.3 = newValue
                case 4: storage.4 = newValue
                default: break
                }
            }
        }
    }

    struct InlineRipples: RandomAccessCollection, ExpressibleByArrayLiteral {
        static let capacity = 8
        private var storage: (Ripple, Ripple, Ripple, Ripple, Ripple, Ripple, Ripple, Ripple) =
            (Ripple(), Ripple(), Ripple(), Ripple(), Ripple(), Ripple(), Ripple(), Ripple())
        private(set) var count: Int = 0

        init() {}

        init(arrayLiteral elements: Ripple...) {
            for r in elements { append(r) }
        }

        var startIndex: Int { 0 }
        var endIndex: Int { count }

        subscript(index: Int) -> Ripple {
            precondition(index >= 0 && index < count, "InlineRipples index out of range")
            return withUnsafeBytes(of: storage) { $0.load(fromByteOffset: index * MemoryLayout<Ripple>.stride, as: Ripple.self) }
        }

        mutating func append(_ r: Ripple) {
            guard count < Self.capacity else { return }
            let slot = count
            withUnsafeMutableBytes(of: &storage) { $0.storeBytes(of: r, toByteOffset: slot * MemoryLayout<Ripple>.stride, as: Ripple.self) }
            count += 1
        }
    }

    struct Frame {
        var clock: ClockKind = .idle
        var barIdx: Int = 0
        var beatInBar: Double = 0          // 0..<4, fractional
        var beatPulse: Double = 0
        var isDownbeat: Bool = true
        var stepIndex: Int = 0
        var jamSeconds: Double = 0
        var mic: Double = 0
        var lead: Double = 0
        var role: Int = 0                  // 0 space, 1 comping, 2 lead
        var pitchMidi: Int? = nil
        var ripples = InlineRipples()
        var pulses = InlinePulses()
        var energy: Double = 0.5
        var moment: Moment = .none
        var momentAge: Double = 99
        var mood: BandMood = .groove

        var barProgress: Double { min(1.0, max(0.0, beatInBar / 4.0)) }
        var beatIndex: Int { min(3, max(0, Int(beatInBar))) }
    }

    static let trackNames = ["drums", "bass", "keys", "horns", "winds"]
    private static let pulseDecay: [Double] = [0.11, 0.24, 0.48, 0.34, 0.44]

    private let lock = OSAllocatedUnfairLock()

    private var clock: ClockKind = .idle
    private var beatSec: Double = 60.0 / 126.0
    private var anchorUptime: Double = ProcessInfo.processInfo.systemUptime
    private var stepIndex: Int = 0
    private var visualLatencySec: Double = 0.0

    private var micEnv: Double = 0
    private var micEnvAt: Double = 0
    private var role: Int = 0
    private var pitchMidi: Int? = nil
    private var pitchAt: Double = 0
    private var ripples: [(at: Double, strength: Double)] = []

    private var hits: [[(at: Double, level: Double)]] = Array(repeating: [], count: 5)

    private var tier: Int = 1
    private var mood: BandMood = .groove
    private var moment: Moment = .none
    private var momentAt: Double = 0

    private var energyEased: Double = 0.5
    private var leadEased: Double = 0
    private var lastFrameAt: Double = 0

    private var previewFrame: Frame? = nil

    init() {
        // One spare slot each: the writers trim after the append, so they never grow a buffer while holding the lock.
        ripples.reserveCapacity(InlineRipples.capacity + 1)
        for i in 0..<hits.count { hits[i].reserveCapacity(17) }
    }

    func setPreviewFrame(_ f: Frame?, bpm: Double? = nil) {
        lock.lock(); defer { lock.unlock() }
        previewFrame = f
        if let b = bpm { beatSec = sanitizedBeatSec(60.0 / max(30.0, b)) }
    }

    private static func now() -> Double { ProcessInfo.processInfo.systemUptime }

    func setIdle(bpm: Double) {
        let t = Self.now()
        lock.lock(); defer { lock.unlock() }
        let newBeat = sanitizedBeatSec(60.0 / max(30.0, bpm))
        if clock == .idle {
            let beats = (t - anchorUptime) / beatSec
            anchorUptime = t - beats.truncatingRemainder(dividingBy: 4.0) * newBeat
        } else {
            anchorUptime = t
        }
        beatSec = newBeat
        clock = .idle
        mood = .groove
        tier = 1
        role = 0
        pitchMidi = nil
        clearHits()
    }

    // Caller holds the lock.
    private func clearHits() {
        for i in hits.indices {
            hits[i].removeAll(keepingCapacity: true)
        }
    }

    func kickIdleBeat() {
        let t = Self.now()
        lock.lock(); defer { lock.unlock() }
        guard clock == .idle else { return }
        let beats = (t - anchorUptime) / beatSec
        anchorUptime = t - beats.rounded() * beatSec
    }

    func freeze() {
        lock.lock(); defer { lock.unlock() }
        clock = .frozen
        stepIndex = 0
    }

    func goSolo() {
        let t = Self.now()
        lock.lock(); defer { lock.unlock() }
        clock = .solo
        anchorUptime = t
        stepIndex = 0
        mood = .groove
        tier = 1
        role = 0
        pitchMidi = nil
        ripples.removeAll(keepingCapacity: true)
        clearHits()
    }

    func step(index: Int, beatSec rawBeatSec: Double) {
        // The render loop divides by the beat length every frame: a zero / NaN tempo may never reach it.
        let newBeatSec = sanitizedBeatSec(rawBeatSec)
        let t = Self.now()
        lock.lock(); defer { lock.unlock() }
        clock = .steps
        stepIndex = index
        beatSec = newBeatSec
        anchorUptime = t
    }

    func goLive(jamStartUptime: Double, beatSec rawBeatSec: Double, visualLatencySec latency: Double) {
        let newBeatSec = sanitizedBeatSec(rawBeatSec)
        lock.lock(); defer { lock.unlock() }
        clock = .live
        beatSec = newBeatSec
        visualLatencySec = min(0.35, max(0.0, latency))
        anchorUptime = jamStartUptime + visualLatencySec
        ripples.removeAll(keepingCapacity: true)
        clearHits()
        tier = 1
        mood = .groove
    }

    func ingestEar(level: Double, onset: Bool, onsetStrength: Double, role newRole: Int, pitchMidi newPitch: Int?, pitchConf: Double) {
        let t = Self.now()
        lock.lock(); defer { lock.unlock() }
        let decayed = micEnv * exp(-(t - micEnvAt) / 0.16)
        micEnv = level > decayed ? decayed + (level - decayed) * 0.6 : decayed
        micEnvAt = t
        role = newRole
        if onset {
            ripples.append((t, min(1.0, max(0.2, onsetStrength))))
            if ripples.count > 8 { ripples.removeFirst(ripples.count - 8) }
        }
        if let p = newPitch, pitchConf >= 0.55, newRole == 2 {
            pitchMidi = p
            pitchAt = t
        }
    }

    func pluck(strength: Double) {
        let t = Self.now()
        lock.lock(); defer { lock.unlock() }
        ripples.append((t, min(1.0, max(0.2, strength))))
        if ripples.count > 8 { ripples.removeFirst(ripples.count - 8) }
    }

    func noteOn(track: String, velocity: UInt8, soundUptime: Double) {
        guard let idx = Self.trackNames.firstIndex(of: track) else { return }
        lock.lock(); defer { lock.unlock() }
        hits[idx].append((soundUptime + visualLatencySec, pow(Double(velocity) / 127.0, 0.8)))
        if hits[idx].count > 16 { hits[idx].removeFirst(hits[idx].count - 16) }
    }

    func setArrangement(tier newTier: Int, mood newMood: BandMood) {
        lock.lock(); defer { lock.unlock() }
        tier = newTier
        mood = newMood
    }

    func fire(_ m: Moment) {
        let t = Self.now()
        lock.lock(); defer { lock.unlock() }
        moment = m
        momentAt = t
    }

    func frame() -> Frame {
        let t = Self.now()
        lock.lock(); defer { lock.unlock() }
        if var pf = previewFrame {
            if pf.clock == .live, pf.jamSeconds <= 0 {
                pf.jamSeconds = (Double(pf.barIdx) * 4.0 + pf.beatInBar) * beatSec
            }
            return pf
        }
        var f = Frame()
        f.clock = clock
        f.mood = mood
        f.stepIndex = stepIndex

        switch clock {
        case .idle:
            let beats = max(0.0, (t - anchorUptime) / beatSec)
            f.beatInBar = beats.truncatingRemainder(dividingBy: 4.0)
        case .frozen, .solo:
            f.beatInBar = 0
            if clock == .solo { f.jamSeconds = max(0.0, t - anchorUptime) }
        case .steps:
            let frac = min(0.999, max(0.0, (t - anchorUptime) / beatSec))
            f.beatInBar = Double(stepIndex % 4) + frac
        case .live:
            let beats = max(0.0, (t - anchorUptime) / beatSec)
            let bar = Int(beats / 4.0)
            f.barIdx = bar
            f.beatInBar = beats - Double(bar) * 4.0
            f.jamSeconds = max(0.0, t - anchorUptime)
        }
        let beatFrac = f.beatInBar - floor(f.beatInBar)
        f.isDownbeat = Int(f.beatInBar) == 0
        f.beatPulse = (clock == .frozen || clock == .solo) ? 0.0 : exp(-(beatFrac * beatSec) / 0.15)

        f.mic = micEnv * exp(-(t - micEnvAt) / 0.16)
        if f.mic < 0.004 { f.mic = 0 }
        if let p = pitchMidi, t - pitchAt < 0.45, clock == .live { f.pitchMidi = p }
        for r in ripples {
            let age = t - r.at
            if age >= 0, age < 1.1 { f.ripples.append(Ripple(age: age, strength: r.strength)) }
        }
        for i in 0..<hits.count {
            var best = 0.0
            let tau = Self.pulseDecay[i]
            for h in hits[i] where h.at <= t {
                let v = h.level * exp(-(t - h.at) / tau)
                if v > best { best = v }
            }
            f.pulses[i] = best
        }

        let dt = min(0.25, max(0.0, t - lastFrameAt))
        lastFrameAt = t
        let energyTarget: Double
        switch clock {
        case .idle:   energyTarget = 0.50
        case .frozen: energyTarget = 0.30
        case .solo:   energyTarget = 0.26
        case .steps:  energyTarget = 0.42
        case .live:
            switch mood {
            case .breakdown: energyTarget = 0.20
            case .ending:    energyTarget = 0.95
            case .slam:      energyTarget = 1.0
            case .answer:    energyTarget = 0.80
            case .groove:    energyTarget = 0.42 + 0.17 * Double(min(3, max(1, tier)))
            }
        }
        let kE = 1.0 - exp(-dt / 0.55)
        energyEased += (energyTarget - energyEased) * kE
        let leadTarget = (clock == .live && role == 2) ? 1.0 : 0.0
        let kL = 1.0 - exp(-dt / 0.35)
        leadEased += (leadTarget - leadEased) * kL
        f.energy = energyEased
        f.lead = leadEased
        f.role = clock == .live ? role : 0

        f.moment = moment
        f.momentAge = moment == .none ? 99 : (t - momentAt)
        return f
    }
}
