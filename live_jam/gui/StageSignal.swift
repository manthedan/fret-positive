import Foundation
import os

// MARK: - Realtime Stage Signal
//
// High-rate telemetry (mic envelope, pick attacks, band note-ons, the beat clock) lives here instead of in
// `@Published` properties. Engine queues write under a tiny lock; views sample one `Frame` per rendered
// frame inside `TimelineView`, so 100 Hz audio data never invalidates the SwiftUI view tree.

final class StageSignal: @unchecked Sendable {
    enum ClockKind: Equatable {
        case idle       // free-running visual metronome at the chosen tempo
        case frozen     // loading instruments / measuring the room
        case steps      // quantized count-in or calibration beats
        case live       // locked to the jam's bar-1 downbeat
        case solo       // Solo Glow: guitar only, no band and no beat grid
    }

    enum Moment: Int {
        case none, answer, slam, breakdown, finale, lift, nod
    }

    /// Arrangement colour for the room lighting.
    enum BandMood: Int {
        case groove, answer, breakdown, slam, ending
    }

    struct Ripple {
        var age: Double = 0
        var strength: Double = 0
    }

    /// The five band-lane pulse levels (drums, bass, keys, horns, winds) stored inline, so a `Frame` is a
    /// plain value: sampling one per rendered frame never touches the heap.
    struct InlinePulses: ExpressibleByArrayLiteral, Equatable {
        static let count = 5
        private var storage: (Double, Double, Double, Double, Double) = (0, 0, 0, 0, 0)

        init() {}

        /// Missing elements stay 0; extras are ignored.
        init(arrayLiteral elements: Double...) {
            for (i, v) in elements.prefix(Self.count).enumerated() { self[i] = v }
        }

        var count: Int { Self.count }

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

        static func == (a: InlinePulses, b: InlinePulses) -> Bool {
            a.storage.0 == b.storage.0 && a.storage.1 == b.storage.1 && a.storage.2 == b.storage.2
                && a.storage.3 == b.storage.3 && a.storage.4 == b.storage.4
        }
    }

    /// The live pick-attack ripples (at most `capacity`, the same cap the writer keeps), stored inline.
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

        /// Appends while there is room; a ninth ripple is dropped (the writer never keeps more than eight).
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
        var beatPulse: Double = 0          // 1 on each beat, fast decay
        var isDownbeat: Bool = true
        var stepIndex: Int = 0             // count-in / calibration beat (0-based)
        var jamSeconds: Double = 0
        var mic: Double = 0                // 0..1 smoothed guitar level
        var lead: Double = 0               // 0..1 eased "you are soloing" amount
        var role: Int = 0                  // 0 space, 1 comping, 2 lead
        var pitchMidi: Int? = nil
        var ripples = InlineRipples()
        var pulses: InlinePulses = [0, 0, 0, 0, 0]   // drums, bass, keys, horns, winds
        var energy: Double = 0.5           // eased room brightness 0..1
        var moment: Moment = .none
        var momentAge: Double = 99
        var mood: BandMood = .groove

        var barProgress: Double { min(1.0, max(0.0, beatInBar / 4.0)) }
        var beatIndex: Int { min(3, max(0, Int(beatInBar))) }
    }

    static let trackNames = ["drums", "bass", "keys", "horns", "winds"]
    private static let pulseDecay: [Double] = [0.11, 0.24, 0.48, 0.34, 0.44]

    /// Unfair lock (no priority-inversion-prone pthread mutex, no ObjC send): writers are the engine queues,
    /// the reader is the 120 Hz render tick, and every critical section is a few arithmetic ops.
    private let lock = OSAllocatedUnfairLock()

    // Clock
    private var clock: ClockKind = .idle
    private var beatSec: Double = 60.0 / 126.0
    private var anchorUptime: Double = ProcessInfo.processInfo.systemUptime
    private var stepIndex: Int = 0
    private var visualLatencySec: Double = 0.0

    // Guitar (written from the session queue at hop rate)
    private var micEnv: Double = 0
    private var micEnvAt: Double = 0
    private var role: Int = 0
    private var pitchMidi: Int? = nil
    private var pitchAt: Double = 0
    private var ripples: [(at: Double, strength: Double)] = []

    // Band (written from the MIDI queue)
    private var hits: [[(at: Double, level: Double)]] = Array(repeating: [], count: 5)

    // Arrangement (written from the main actor)
    private var tier: Int = 1
    private var mood: BandMood = .groove
    private var moment: Moment = .none
    private var momentAt: Double = 0

    // Render-side easing state
    private var energyEased: Double = 0.5
    private var leadEased: Double = 0
    private var lastFrameAt: Double = 0

    /// Design-time override (snapshot tooling / previews): when set, `frame()` returns it verbatim.
    private var previewFrame: Frame? = nil

    init() {
        // The writers cap these at 8 ripples / 16 hits per lane (trimmed after the append), so one spare slot
        // each means the engine queues never grow a buffer while holding the lock.
        ripples.reserveCapacity(InlineRipples.capacity + 1)
        for i in 0..<hits.count { hits[i].reserveCapacity(17) }
    }

    func setPreviewFrame(_ f: Frame?, bpm: Double? = nil) {
        lock.lock(); defer { lock.unlock() }
        previewFrame = f
        if let b = bpm { beatSec = sanitizedBeatSec(60.0 / max(30.0, b)) }
    }

    private static func now() -> Double { ProcessInfo.processInfo.systemUptime }

    // MARK: Clock control

    func setIdle(bpm: Double) {
        let t = Self.now()
        lock.lock(); defer { lock.unlock() }
        let newBeat = sanitizedBeatSec(60.0 / max(30.0, bpm))
        if clock == .idle {
            // Keep the visual metronome's phase while the tempo is being dragged.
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
        for i in 0..<hits.count { hits[i].removeAll(keepingCapacity: true) }
    }

    /// Lands the idle metronome's nearest beat exactly "now" (Tap Tempo feedback).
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

    /// Solo Glow: the mic envelope keeps flowing, but there is no beat grid and no band.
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
        for i in 0..<hits.count { hits[i].removeAll(keepingCapacity: true) }
    }

    /// Count-in / calibration beat `index` (0-based) sounded right now.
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
        for i in 0..<hits.count { hits[i].removeAll(keepingCapacity: true) }
        tier = 1
        mood = .groove
    }

    // MARK: Writers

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

    /// A physical pick attack from the SuperFlux onset detector (~15 ms after the string is struck).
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

    // MARK: Reader (once per rendered frame)

    func frame() -> Frame {
        let t = Self.now()
        lock.lock(); defer { lock.unlock() }
        if var pf = previewFrame {
            // A design-time frame that only sets the bar still reports an honest elapsed time.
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

        // Eased room energy + "spotlight on the soloist"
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
