import Foundation
import Synchronization
import Accelerate
import AVFoundation
#if !JITMPE_PROFILE
import SwiftUI
import AppKit
#endif

// MARK: - Hot-Path Microbenchmark & Numerical Parity Harness (Performance Hillclimb)
//
// Measures median / p95 / p99 latency AND steady-state heap allocations for every real-time hot path,
// against the anchors in research/hillclimb_benchmarks/perf_external_benchmarks.md:
//
//   1. JITMPECore.stepAudioFrame(960)            neural 20 ms frame (+ per-stage breakdown, + golden parity)
//   2. PolyphonicGuitarTracker.processSamples    5.33 ms hop (256 samples)
//   3. StudioDrumRack.renderInto(256)            ~8 concurrent stereo voices incl. hi-hat choke
//   4. LiveMusicalEar.processHop + LiveBandBrain per-hop / per-bar scheduling
//   5. 120 Hz Canvas frames                      RousseauCanvas.draw and FretboardScene.draw @ 1320×860 @2x
//
// Build + run through `evals/run_bench_hotpaths.sh` (run from the repo root so fixtures/weights resolve):
//
//   evals/run_bench_hotpaths.sh --dump-golden     # BEFORE optimising: writes .hillclimb_artifacts/*golden*
//   evals/run_bench_hotpaths.sh --check-golden    # AFTER optimising: parity vs. the golden (exit 1 on fail)
//
// Allocation accounting reports two numbers per call:
//   - `allocs` / `bytes`: every malloc/calloc/realloc made on the measuring thread (libmalloc's
//     `malloc_logger` hook), so a transient alloc+free pair is still counted;
//   - `net heap Δ`: `malloc_zone_statistics(nil, …)` delta (blocks / bytes still in use afterwards).
// The per-stage JIT-MPE breakdown comes from a second build with `-DJITMPE_PROFILE` (stage timers compiled
// into JITMPECore only in that build, so the timed binary carries zero instrumentation).

// MARK: Clock & statistics

@inline(__always) func tickNs() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

struct Latency {
    let count: Int
    let median: Double, p95: Double, p99: Double, mean: Double, minimum: Double, maximum: Double   // ns

    init(_ samples: [UInt64]) {
        let s = samples.sorted()
        count = s.count
        func rank(_ p: Double) -> Double {
            guard !s.isEmpty else { return 0 }
            return Double(s[min(s.count - 1, max(0, Int((Double(s.count) * p).rounded(.up)) - 1))])
        }
        median = rank(0.50); p95 = rank(0.95); p99 = rank(0.99)
        mean = s.isEmpty ? 0 : Double(s.reduce(0, +)) / Double(s.count)
        minimum = Double(s.first ?? 0); maximum = Double(s.last ?? 0)
    }

    func line(ms: Bool) -> String {
        let k = ms ? 1e-6 : 1e-3
        let unit = ms ? "ms" : "µs"
        return String(format: "median %8.4f %@ | p95 %8.4f %@ | p99 %8.4f %@ | mean %8.4f | min %8.4f | max %8.4f  (n=%d)",
                      median * k, unit, p95 * k, unit, p99 * k, unit, mean * k, minimum * k, maximum * k, count)
    }
}

// MARK: Allocation probe (malloc_logger hook + malloc_zone_statistics)

private typealias MallocLoggerFn = @convention(c) (UInt32, UInt, UInt, UInt, UInt, UInt32) -> Void
private let probeCounting = Atomic<Bool>(false)
nonisolated(unsafe) private var probeAllocs = 0
nonisolated(unsafe) private var probeBytes = 0

/// libmalloc calls this for every heap event. type bit 1 (2) = allocate, bit 2 (4) = deallocate, both = realloc
/// (new size in arg3; plain allocations carry their size in arg2). Must never allocate itself.
private let probeHook: MallocLoggerFn = { type, _, arg2, arg3, _, _ in
    guard type & 2 != 0, probeCounting.load(ordering: .relaxed), pthread_main_np() != 0 else { return }
    probeAllocs += 1
    probeBytes += Int((type & 4) != 0 ? arg3 : arg2)
}

struct AllocTally {
    var calls = 0
    var allocs = 0
    var bytes = 0
    var netBlocks = 0
    var netBytes = 0

    var summary: String {
        let n = Double(max(1, calls))
        return String(format: "allocs/call %.3f | bytes/call %.1f | net heap Δ/call %+.2f bytes, %+.4f blocks  (%d allocs, %d bytes over %d calls)",
                      Double(allocs) / n, Double(bytes) / n, Double(netBytes) / n, Double(netBlocks) / n, allocs, bytes, calls)
    }
}

enum AllocProbe {
    private static var slot: UnsafeMutablePointer<MallocLoggerFn?>? {
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), "malloc_logger")?.assumingMemoryBound(to: MallocLoggerFn?.self)
    }

    /// Installs the hook for the duration of `body`; `tally` windows inside it do the counting.
    static func session(_ body: () -> Void) {
        guard let slot = slot else {
            print("  [alloc probe] malloc_logger unavailable — hook counts will read 0")
            body(); return
        }
        precondition(pthread_main_np() != 0, "Allocation windows must run on the measuring (main) thread")
        slot.pointee = probeHook
        body()
        slot.pointee = nil
    }

    /// Counts the heap traffic of one call of `body` into `tally`.
    @inline(__always)
    static func tally(_ tally: inout AllocTally, _ body: () -> Void) {
        let before = begin()
        body()
        end(&tally, since: before)
    }

    /// Open-coded form of `tally` for call sites that cannot wrap their work in a closure.
    @inline(__always)
    static func begin() -> malloc_statistics_t {
        var before = malloc_statistics_t()
        malloc_zone_statistics(nil, &before)
        probeAllocs = 0; probeBytes = 0
        probeCounting.store(true, ordering: .relaxed)
        return before
    }

    @inline(__always)
    static func end(_ tally: inout AllocTally, since before: malloc_statistics_t) {
        probeCounting.store(false, ordering: .relaxed)
        var after = malloc_statistics_t()
        malloc_zone_statistics(nil, &after)
        tally.calls += 1
        tally.allocs += probeAllocs
        tally.bytes += probeBytes
        tally.netBlocks += Int(after.blocks_in_use) - Int(before.blocks_in_use)
        tally.netBytes += Int(after.size_in_use) - Int(before.size_in_use)
    }
}

// MARK: Shared helpers

/// FNV-1a behaviour digest: identical before/after means the hot path's observable output did not move.
struct Digest {
    private(set) var value: UInt64 = 0xcbf29ce484222325
    mutating func add(_ v: Int) {
        var x = UInt64(bitPattern: Int64(v))
        for _ in 0..<8 { value = (value ^ (x & 0xff)) &* 0x100000001b3; x >>= 8 }
    }
    mutating func add(_ d: Double, quantum: Double) { add(Int((d / quantum).rounded())) }
    mutating func add(_ s: String) { for b in s.utf8 { add(Int(b)) } }
    var hex: String { String(format: "%016llx", value) }
}

func loadMonoAudio(_ path: String) -> (samples: [Float], sampleRate: Double)? {
    guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) else { return nil }
    let fmt = file.processingFormat
    guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(file.length)) else { return nil }
    do { try file.read(into: buf) } catch { return nil }
    let n = Int(buf.frameLength)
    guard n > 0, let ch = buf.floatChannelData else { return nil }
    return (Array(UnsafeBufferPointer(start: ch[0], count: n)), fmt.sampleRate)
}

func writeFloats(_ floats: [Float], header: [UInt32], to path: String) {
    var data = Data()
    header.withUnsafeBufferPointer { data.append(UnsafeBufferPointer(start: UnsafeRawPointer($0.baseAddress!).assumingMemoryBound(to: UInt8.self), count: $0.count * 4)) }
    floats.withUnsafeBufferPointer { data.append(UnsafeBufferPointer(start: UnsafeRawPointer($0.baseAddress!).assumingMemoryBound(to: UInt8.self), count: $0.count * 4)) }
    do { try data.write(to: URL(fileURLWithPath: path)) } catch { print("  FAILED to write \(path): \(error)") }
}

func readFloats(_ path: String, headerWords: Int) -> (header: [UInt32], floats: [Float])? {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)), data.count >= headerWords * 4 else { return nil }
    return data.withUnsafeBytes { raw in
        let header = Array(UnsafeBufferPointer(start: raw.baseAddress!.assumingMemoryBound(to: UInt32.self), count: headerWords))
        let n = (data.count - headerWords * 4) / 4
        let floats = Array(UnsafeBufferPointer(start: (raw.baseAddress! + headerWords * 4).assumingMemoryBound(to: Float.self), count: n))
        return (header, floats)
    }
}

func maxAbsDiff(_ a: [Float], _ b: [Float]) -> (diff: Float, index: Int) {
    var worst: Float = 0
    var at = -1
    for i in 0..<min(a.count, b.count) {
        let d = abs(a[i] - b[i])
        if d > worst || d.isNaN { worst = d.isNaN ? .infinity : d; at = i }
    }
    return (worst, at)
}

struct BenchOptions {
    var dumpGolden = false
    var checkGolden = false
    var only: Set<String> = []
    var artifacts = ".hillclimb_artifacts"
    /// `--dump-frames=<dir>`: also write this build's two parity frames per lens as PNGs (for eyeballing against the goldens).
    var dumpFrames: String? = nil
    var guitarWav = "fixtures/real_guitar/solo_mic_dry.wav"

    init(_ args: [String]) {
        for a in args.dropFirst() {
            if a == "--dump-golden" { dumpGolden = true }
            else if a == "--check-golden" { checkGolden = true }
            else if a.hasPrefix("--only=") { only = Set(a.dropFirst(7).split(separator: ",").map(String.init)) }
            else if a.hasPrefix("--artifacts=") { artifacts = String(a.dropFirst(12)) }
            else if a.hasPrefix("--dump-frames=") { dumpFrames = String(a.dropFirst(14)) }
        }
    }
    func wants(_ section: String) -> Bool { only.isEmpty || only.contains(section) }
    func path(_ name: String) -> String { artifacts + "/" + name }
}

/// Parity bookkeeping across sections (drives the process exit code under --check-golden).
nonisolated(unsafe) var parityFailures: [String] = []

func checkDigest(_ name: String, _ digest: String, _ opts: BenchOptions) {
    let path = opts.path("hotpaths_digest_\(name).txt")
    if opts.dumpGolden {
        try? digest.write(toFile: path, atomically: true, encoding: .utf8)
        print("  behaviour digest \(digest)  -> golden saved")
    } else if opts.checkGolden {
        let golden = (try? String(contentsOfFile: path, encoding: .utf8)) ?? "<missing>"
        let ok = golden == digest
        print("  behaviour digest \(digest)  vs golden \(golden)  => \(ok ? "IDENTICAL" : "DIFFERENT")")
        if !ok { parityFailures.append("\(name) digest") }
    } else {
        print("  behaviour digest \(digest)")
    }
}

// MARK: - 1. JITMPECore

let jitFloatsPerFrame = JITMPECore.numNotes * (JITMPECore.numDelays + JITMPECore.numOnsetDelays)

/// Resets the core and returns `[presenceLogits ‖ onsetProbs]` for `frames` consecutive 20 ms frames.
func jitTrace(_ core: JITMPECore, _ samples: [Float], startSample: Int, frames: Int) -> [Float] {
    core.reset()
    let hop = core.hopSize
    var out: [Float] = []
    out.reserveCapacity(frames * jitFloatsPerFrame)
    samples.withUnsafeBufferPointer { bp in
        for f in 0..<frames {
            let off = startSample + f * hop
            guard off + hop <= bp.count else { break }
            core.stepAudioFrame(UnsafeBufferPointer(start: bp.baseAddress! + off, count: hop))
            out.append(contentsOf: core.presenceLogits)
            out.append(contentsOf: core.onsetProbs)
        }
    }
    return out
}

func jitParity(_ name: String, file: String, trace: [Float], opts: BenchOptions) {
    let path = opts.path(file)
    let frames = trace.count / jitFloatsPerFrame
    if opts.dumpGolden {
        writeFloats(trace, header: [0x444C474A /* "JGLD" */, UInt32(frames), UInt32(jitFloatsPerFrame)], to: path)
        print("  \(name): dumped \(frames) frames (\(trace.count) floats) -> \(path)")
        return
    }
    guard opts.checkGolden else { return }
    guard let golden = readFloats(path, headerWords: 3), golden.header[0] == 0x444C474A,
          golden.floats.count == trace.count else {
        print("  \(name): GOLDEN MISSING OR SHAPE MISMATCH at \(path)")
        parityFailures.append(name)
        return
    }
    let presN = JITMPECore.numNotes * JITMPECore.numDelays
    var pres: Float = 0, onset: Float = 0
    var presAt = 0, onsetAt = 0
    for i in 0..<trace.count {
        let d = abs(trace[i] - golden.floats[i])
        let dd = d.isNaN ? Float.infinity : d
        if i % jitFloatsPerFrame < presN { if dd > pres { pres = dd; presAt = i / jitFloatsPerFrame } }
        else if dd > onset { onset = dd; onsetAt = i / jitFloatsPerFrame }
    }
    let worst = max(pres, onset)
    let ok = worst < 1e-4
    print(String(format: "  %@: %d frames | presenceLogits maxAbsDiff = %.3e (frame %d) | onsetProbs maxAbsDiff = %.3e (frame %d)",
                 name, frames, pres, presAt, onset, onsetAt))
    print(String(format: "  %@: maxAbsDiff = %.3e  (limit 1e-4)  => %@", name, worst, ok ? "PASS" : "FAIL"))
    if !ok { parityFailures.append(name) }
}

func benchJIT(_ samples: [Float], _ sr: Double, _ opts: BenchOptions) {
    print("\n=== 1. JITMPECore.stepAudioFrame (20 ms neural frame) ===")
    for rate in [16000, 44100, 96000] {
        guard let core = JITMPECore(sampleRate: Double(rate)) else {
            print("  JIT-MPE initialization failed at \(rate) Hz")
            parityFailures.append("JIT-MPE \(rate) Hz")
            continue
        }
        let frame = (0..<core.hopSize).map { Float(sin(2 * .pi * 440 * Double($0) / Double(rate))) }
        frame.withUnsafeBufferPointer(core.stepAudioFrame)
        let finite = core.presenceLogits.allSatisfy(\.isFinite) && core.onsetProbs.allSatisfy(\.isFinite)
        print("  JIT-MPE \(rate) Hz, one \(core.hopSize)-sample frame: \(finite ? "PASS" : "FAIL")")
        if !finite { parityFailures.append("JIT-MPE \(rate) Hz outputs") }
    }
    guard let core = JITMPECore(sampleRate: sr) else { print("  JIT-MPE weights not found — skipped"); return }
    let hop = core.hopSize
    let totalFrames = samples.count / hop
    print("  hop \(hop) samples @ \(Int(sr)) Hz | fixture frames available: \(totalFrames)")

    // Numerical parity: 150 frames from 10.0 s (dense fingerpicking), plus the whole recording.
    let start = min(Int(10.0 * sr), max(0, samples.count - 150 * hop))
    jitParity("parity[150 frames @10.0s]", file: "jitmpe_golden.bin",
              trace: jitTrace(core, samples, startSample: start, frames: 150), opts: opts)
    jitParity("parity[full recording]", file: "jitmpe_golden_full.bin",
              trace: jitTrace(core, samples, startSample: 0, frames: totalFrames), opts: opts)

    // Latency: 1500 timed frames looping over the recording after a 100-frame warm-up.
    core.reset()
    let warm = 100, timed = 1500
    var ns = [UInt64](repeating: 0, count: timed)
    samples.withUnsafeBufferPointer { bp in
        for f in 0..<(warm + timed) {
            let frame = UnsafeBufferPointer(start: bp.baseAddress! + (f % totalFrames) * hop, count: hop)
            let t0 = tickNs()
            core.stepAudioFrame(frame)
            let t1 = tickNs()
            if f >= warm { ns[f - warm] = t1 - t0 }
        }
    }
    let lat = Latency(ns)
    let frameMs = 1000.0 * Double(hop) / sr
    print("  latency : " + lat.line(ms: true))
    print(String(format: "  real-time multiplier: %.1fx  (%.1f ms frame / %.4f ms median) | p99 multiplier %.1fx",
                 frameMs / (lat.median * 1e-6), frameMs, lat.median * 1e-6, frameMs / (lat.p99 * 1e-6)))

    var tally = AllocTally()
    AllocProbe.session {
        samples.withUnsafeBufferPointer { bp in
            for f in 0..<500 {
                let frame = UnsafeBufferPointer(start: bp.baseAddress! + (f % totalFrames) * hop, count: hop)
                AllocProbe.tally(&tally) { core.stepAudioFrame(frame) }
            }
        }
    }
    print("  allocs  : " + tally.summary)
}

#if JITMPE_PROFILE
func benchJITStages(_ samples: [Float], _ sr: Double) {
    print("\n=== 1b. JITMPECore per-stage breakdown (-DJITMPE_PROFILE build; mean over 1000 frames) ===")
    guard let core = JITMPECore(sampleRate: sr) else { print("  JIT-MPE weights not found — skipped"); return }
    let hop = core.hopSize
    let totalFrames = samples.count / hop
    samples.withUnsafeBufferPointer { bp in
        for f in 0..<100 { core.stepAudioFrame(UnsafeBufferPointer(start: bp.baseAddress! + (f % totalFrames) * hop, count: hop)) }
        for i in 0..<core.stageNanos.count { core.stageNanos[i] = 0 }
        for f in 100..<1100 { core.stepAudioFrame(UnsafeBufferPointer(start: bp.baseAddress! + (f % totalFrames) * hop, count: hop)) }
    }
    let total = Double(core.stageNanos.reduce(0, +))
    for (i, name) in JITMPECore.stageNames.enumerated() {
        let v = Double(core.stageNanos[i])
        print(String(format: "  %@ %9.2f µs  %5.1f%%", name.padding(toLength: 30, withPad: " ", startingAt: 0), v / 1000.0 / 1000.0, 100.0 * v / max(1, total)))
    }
    print(String(format: "  %@ %9.2f µs  (sum of stages, instrumented build)", "TOTAL".padding(toLength: 30, withPad: " ", startingAt: 0), total / 1000.0 / 1000.0))
}
#endif

#if !JITMPE_PROFILE

// MARK: - 2. PolyphonicGuitarTracker (+ Anchor C combined front-end hop)

/// One tracker event flattened for parity checks: kind (1 pulse, 2 noteOn, 3 noteOff, 4 chord), times, and values.
struct TrackedEvent {
    var kind = 0, midi = 0
    var commit = 0.0, onset = 0.0, velocity = 0.0, confidence = 0.0
    var label = "-"

    var line: String { String(format: "%d\t%d\t%.9f\t%.9f\t%.9f\t%.9f\t%@", kind, midi, commit, onset, velocity, confidence, label) }

    init(_ ev: GuitarVisualEvent) {
        commit = ev.commitTimeSec
        switch ev.kind {
        case .onsetPulse(let strength): kind = 1; velocity = Double(strength)
        case .noteOn(_, let m, let on, let vel, let conf): kind = 2; midi = m; onset = on; velocity = Double(vel); confidence = Double(conf)
        case .noteOff(_, let m): kind = 3; midi = m
        case .chordUpdate(let chord): kind = 4; label = chord ?? "-"
        }
    }

    init?(line: Substring) {
        let f = line.split(separator: "\t", omittingEmptySubsequences: false)
        guard f.count == 7, let k = Int(f[0]), let m = Int(f[1]), let c = Double(f[2]), let o = Double(f[3]),
              let v = Double(f[4]), let q = Double(f[5]) else { return nil }
        kind = k; midi = m; commit = c; onset = o; velocity = v; confidence = q; label = String(f[6])
    }
}

/// Every event the tracker emits for the whole recording, fed in 256-sample hops exactly like the app.
func trackerEvents(_ samples: [Float], _ sr: Double) -> [TrackedEvent] {
    let tracker = PolyphonicGuitarTracker(sampleRate: sr, noiseFloorRMS: 0.008)
    var out: [TrackedEvent] = []
    samples.withUnsafeBufferPointer { bp in
        var off = 0
        while off + 256 <= bp.count {
            for ev in tracker.processSamples(UnsafeBufferPointer(start: bp.baseAddress! + off, count: 256)) { out.append(TrackedEvent(ev)) }
            off += 256
        }
    }
    return out
}

/// Event-level parity: the same events in the same order (kind, pitch, chord label, timing to 1 µs) with
/// velocity / confidence / pulse strength within 2e-3. Tolerant by design, so float rounding in the neural core
/// cannot masquerade as a behaviour change, while any real change (a note gained, lost or moved) fails.
func checkTrackerEvents(_ events: [TrackedEvent], _ opts: BenchOptions) {
    let path = opts.path("tracker_golden_events.tsv")
    let text = events.map(\.line).joined(separator: "\n")
    if opts.dumpGolden {
        try? text.write(toFile: path, atomically: true, encoding: .utf8)
        print("  event parity: dumped \(events.count) events -> \(path)")
        return
    }
    guard opts.checkGolden else { return }
    guard let goldenText = try? String(contentsOfFile: path, encoding: .utf8) else {
        print("  event parity: GOLDEN MISSING at \(path)")
        parityFailures.append("tracker events")
        return
    }
    let golden = goldenText.split(separator: "\n").compactMap { TrackedEvent(line: $0) }
    var structural = golden.count == events.count ? 0 : 1
    var worstTime = 0.0, worstValue = 0.0
    for (g, e) in zip(golden, events) {
        if g.kind != e.kind || g.midi != e.midi || g.label != e.label { structural += 1 }
        worstTime = max(worstTime, abs(g.commit - e.commit), abs(g.onset - e.onset))
        worstValue = max(worstValue, abs(g.velocity - e.velocity), abs(g.confidence - e.confidence))
    }
    let ok = structural == 0 && worstTime <= 1e-6 && worstValue <= 2e-3
    print(String(format: "  event parity: %d events vs %d golden | structural mismatches %d | max |Δtime| %.2e s | max |Δvelocity/confidence| %.2e | bit-identical: %@ => %@",
                 events.count, golden.count, structural, worstTime, worstValue, text == goldenText ? "yes" : "no", ok ? "PASS" : "FAIL"))
    if !ok { parityFailures.append("tracker events") }
}

func benchTracker(_ samples: [Float], _ sr: Double, _ opts: BenchOptions) {
    print("\n=== 2. PolyphonicGuitarTracker.processSamples(256)  (5.33 ms hop, hybrid neural) ===")
    let hop = 256
    let tracker = PolyphonicGuitarTracker(sampleRate: sr, noiseFloorRMS: 0.008)
    guard tracker.isHybridNeuralActive else { print("  JIT-MPE weights not found — skipped"); return }
    let warmStart = Int(8.0 * sr), timedStart = Int(10.0 * sr)
    let timed = 500
    var ns = [UInt64](repeating: 0, count: timed)
    var tally = AllocTally()
    samples.withUnsafeBufferPointer { bp in
        var off = warmStart
        while off < timedStart { _ = tracker.processSamples(UnsafeBufferPointer(start: bp.baseAddress! + off, count: hop)); off += hop }
        for i in 0..<timed {
            let chunk = UnsafeBufferPointer(start: bp.baseAddress! + off, count: hop)
            let t0 = tickNs()
            _ = tracker.processSamples(chunk)
            ns[i] = tickNs() - t0
            off += hop
        }
        AllocProbe.session {
            for _ in 0..<timed where off + hop <= bp.count {
                let chunk = UnsafeBufferPointer(start: bp.baseAddress! + off, count: hop)
                AllocProbe.tally(&tally) { _ = tracker.processSamples(chunk) }
                off += hop
            }
        }
    }
    let lat = Latency(ns)
    print("  latency : " + lat.line(ms: true))
    print(String(format: "  hop budget use: median %.2f%% | p99 %.2f%% of the 5.333 ms hop", lat.median / 5.3333e4, lat.p99 / 5.3333e4))
    print("  allocs  : " + tally.summary)
    let events = trackerEvents(samples, sr)
    print("  full-recording events: \(events.filter { $0.kind == 2 }.count) noteOn, \(events.filter { $0.kind == 3 }.count) noteOff, \(events.filter { $0.kind == 1 }.count) onsetPulse, \(events.filter { $0.kind == 4 }.count) chordUpdate")
    checkTrackerEvents(events, opts)
}

func benchFrontEndCombined(_ samples: [Float], _ sr: Double) {
    print("\n=== 2b. Anchor C: PolyphonicGuitarTracker(256) + LiveMusicalEar hop, per 5.33 ms of audio ===")
    let tracker = PolyphonicGuitarTracker(sampleRate: sr, noiseFloorRMS: 0.008)
    let ear = LiveMusicalEar(bpm: 110, style: .funk, sampleRate: sr)
    let hop = 256
    let earHop = ear.hopSize
    let start = Int(8.0 * sr), warm = 375, timed = 1000
    var ns = [UInt64](repeating: 0, count: timed)
    samples.withUnsafeBufferPointer { bp in
        var off = start
        var earCursor = start
        for i in 0..<(warm + timed) where off + hop <= bp.count {
            let chunk = UnsafeBufferPointer(start: bp.baseAddress! + off, count: hop)
            let t0 = tickNs()
            _ = tracker.processSamples(chunk)
            off += hop
            while off - earCursor >= earHop {
                _ = ear.processHop(UnsafeBufferPointer(start: bp.baseAddress! + earCursor, count: earHop), rawTimeSec: Double(earCursor + earHop - start) / sr)
                earCursor += earHop
            }
            let t1 = tickNs()
            if i >= warm { ns[i - warm] = t1 - t0 }
        }
    }
    print("  latency : " + Latency(ns).line(ms: true))
    print("  (ear hop is \(earHop) samples, so it runs on every \(earHop / hop)nd tracker hop; the 20 ms neural frame lands on ~1 hop in 3.75)")
}

// MARK: - 3. StudioDrumRack

func benchDrums(_ opts: BenchOptions) {
    print("\n=== 3. StudioDrumRack.renderInto(256)  (stereo, kit_socal, 2,000 consecutive renders) ===")
    let sr = 48000.0
    let rack = StudioDrumRack(sampleRate: sr)
    guard rack.loadKit(directory: URL(fileURLWithPath: "live_jam/kit_socal")) else { print("  kit_socal not found — skipped"); return }
    let frames = 256, renders = 2000
    let quantum = Double(frames) / sr
    // Approximate one-shot lengths (s) to estimate how many voices are sounding on each render.
    let ringSec: [UInt8: Double] = [GMDrum.kick: 0.54, GMDrum.snare: 0.64, GMDrum.closedHat: 0.39, GMDrum.openHat: 1.60,
                                    GMDrum.ride: 1.53, GMDrum.crash: 2.59, GMDrum.lowTom: 1.01, GMDrum.midTom: 1.01, GMDrum.hiTom: 1.01]

    /// One deterministic pass: a 16th-note groove (step = 24 renders = 128 ms) holding ~8–9 voices, with
    /// immediate + host-clock-scheduled triggers, open-hat → closed-hat chokes and periodic bar-slice cancels.
    func pass(_ body: (_ render: Int, _ call: () -> Void) -> Void) -> (audio: [Float], meanVoices: Double, minVoices: Int, maxVoices: Int) {
        rack.resetAllVoices()
        var left = [Float](repeating: 0, count: frames), right = [Float](repeating: 0, count: frames)
        var audio = [Float](repeating: 0, count: renders * frames * 2)
        var expiries: [Double] = []
        var openHatExpiry = -1.0
        var voiceSum = 0, voiceMin = Int.max, voiceMax = 0
        let host0 = 1000.0
        for r in 0..<renders {
            let qStart = host0 + Double(r) * quantum
            let at = qStart + 100.0 / sr
            func hit(_ note: UInt8, _ vel: UInt8, scheduled: Bool = true) {
                if scheduled { rack.scheduleTrigger(note: note, velocity: vel, atHostSec: at, barIdx: r / 384, logicalSlot: (r / 24) % 16) }
                else { rack.trigger(note: note, velocity: vel) }
                let end = qStart + (ringSec[note] ?? 0.5)
                if note == GMDrum.openHat { openHatExpiry = end } else { expiries.append(end) }
                if note == GMDrum.closedHat, openHatExpiry > qStart { openHatExpiry = qStart + 0.06 }
            }
            if r % 24 == 0 {
                let step = r / 24
                if step % 4 == 0 { hit(GMDrum.kick, 112, scheduled: false) }
                if step % 4 == 0 { hit(GMDrum.ride, 84) }
                if step % 8 == 4 { hit(GMDrum.snare, 104) }
                if step % 8 == 2 { hit(GMDrum.openHat, 92) } else if step % 2 == 0 { hit(GMDrum.closedHat, 80) }
                if step % 16 == 0 { hit(GMDrum.crash, 96) }
                if step % 16 == 13 { hit(GMDrum.hiTom, 100) }
                if step % 16 == 14 { hit(GMDrum.midTom, 100) }
                if step % 16 == 15 { hit(GMDrum.lowTom, 104) }
            }
            if r % 100 == 50 {
                // Far-future hits that are cancelled on the next render (exercises the pending-queue compaction).
                for k in 0..<4 { rack.scheduleTrigger(note: GMDrum.rim, velocity: 70, atHostSec: qStart + 30.0, barIdx: 9000 + r, logicalSlot: 4 + k) }
            }
            if r % 100 == 51 { rack.cancelBarSlice(barIdx: 9000 + r - 1, fromSlot: 6) }
            if r % 100 == 52 { rack.cancelAfterHostSec(qStart + 20.0) }

            left.withUnsafeMutableBufferPointer { lp in
                right.withUnsafeMutableBufferPointer { rp in
                    body(r) { rack.renderInto(left: lp.baseAddress!, right: rp.baseAddress!, frames: frames, quantumStartHostSec: qStart) }
                    for i in 0..<frames {
                        audio[(r * frames + i) * 2] = lp[i]
                        audio[(r * frames + i) * 2 + 1] = rp[i]
                    }
                }
            }
            expiries.removeAll { $0 <= qStart }
            let active = expiries.count + (openHatExpiry > qStart ? 1 : 0)
            voiceSum += active; voiceMin = min(voiceMin, active); voiceMax = max(voiceMax, active)
        }
        return (audio, Double(voiceSum) / Double(renders), voiceMin, voiceMax)
    }

    _ = pass { _, call in call() }                                   // warm-up (page in the samples)
    var ns = [UInt64](repeating: 0, count: renders)
    let timedPass = pass { r, call in let t0 = tickNs(); call(); ns[r] = tickNs() - t0 }
    var tally = AllocTally()
    AllocProbe.session { _ = pass { _, call in AllocProbe.tally(&tally, call) } }

    let lat = Latency(ns)
    print(String(format: "  est. sounding voices per render: mean %.1f (min %d, max %d)", timedPass.meanVoices, timedPass.minVoices, timedPass.maxVoices))
    print("  latency : " + lat.line(ms: false))
    print(String(format: "  quantum budget use: median %.3f%% | p99 %.3f%% of the 5.333 ms I/O quantum", lat.median / 5.3333e4, lat.p99 / 5.3333e4))
    print("  allocs  : " + tally.summary)

    var peak: Float = 0
    vDSP_maxmgv(timedPass.audio, 1, &peak, vDSP_Length(timedPass.audio.count))
    let path = opts.path("drums_golden.bin")
    if opts.dumpGolden {
        writeFloats(timedPass.audio, header: [0x444C4744 /* "DGLD" */, UInt32(renders), UInt32(frames)], to: path)
        print(String(format: "  rendered audio: peak %.4f | dumped %d stereo frames -> %@", peak, renders * frames, path))
    } else if opts.checkGolden {
        if let golden = readFloats(path, headerWords: 3), golden.floats.count == timedPass.audio.count {
            let (d, at) = maxAbsDiff(timedPass.audio, golden.floats)
            let ok = d < 1e-5
            print(String(format: "  rendered audio parity: maxAbsDiff = %.3e (sample %d, peak %.4f, limit 1e-5) => %@", d, at, peak, ok ? "PASS" : "FAIL"))
            if !ok { parityFailures.append("drum audio") }
        } else {
            print("  rendered audio parity: GOLDEN MISSING at \(path)")
            parityFailures.append("drum audio")
        }
    }

    // Host-time conversion paid once per render callback: ObjC class method vs. a precomputed mach timebase scale.
    var tb = mach_timebase_info_data_t()
    mach_timebase_info(&tb)
    let scale = Double(tb.numer) / Double(tb.denom) * 1e-9
    let host = mach_absolute_time()
    let n = 200_000
    var sink = 0.0
    var t0 = tickNs()
    for i in 0..<n { sink += AVAudioTime.seconds(forHostTime: host &+ UInt64(i)) }
    let objcNs = Double(tickNs() - t0) / Double(n)
    t0 = tickNs()
    for i in 0..<n { sink += Double(host &+ UInt64(i)) * scale }
    let scaleNs = Double(tickNs() - t0) / Double(n)
    let agree = abs(AVAudioTime.seconds(forHostTime: host) - Double(host) * scale)
    print(String(format: "  host-time conversion: AVAudioTime.seconds(forHostTime:) %.1f ns/call (ObjC send) vs mach timebase scale %.2f ns/call | agreement %.3e s  [%g]",
                 objcNs, scaleNs, agree, sink > 0 ? 1.0 : 0.0))
}

// MARK: - 4. LiveMusicalEar + LiveBandBrain

func benchEarAndBrain(_ samples: [Float], _ sr: Double, _ opts: BenchOptions) {
    print("\n=== 4. LiveMusicalEar.processHop + LiveBandBrain (per hop / per scheduled bar) ===")

    for style in [JamStyle.blues, .neosoul] {
        let brain = LiveBandBrain(bpm: 110, style: style, rootMidi: 45, keyName: "A")
        var bars = Set<Int>()
        brain.onEmitEvents = { batch in
            for event in batch { bars.insert(event.barIdx) }
        }
        brain.scheduleOpeningBar()
        brain.ensureBarScheduledAhead(forNowJamSec: brain.barSec)
        let ok = brain.highestScheduledBar == 1 && bars == [0, 1]
        print("  .\(style) scheduled opening and following bar: \(ok ? "PASS" : "FAIL")")
        if !ok { parityFailures.append("\(style) scheduling") }
    }

    /// Replays the recording `loops` times through ear → brain exactly as `LiveJamEngine.processLiveBuffer` does.
    /// `cues` additionally fires the player's Nod / Breakdown cues on a fixed bar schedule, which is the only
    /// way to reach the quote/answer paths deterministically (cue hops are reported as kind 3).
    func pass(loops: Int, style: JamStyle = .funk, cues: Bool = false,
              _ body: (_ kind: Int, _ call: () -> Void) -> Void) -> (earDigest: String, brainDigest: String, hops: Int, bars: Int, events: Int) {
        let ear = LiveMusicalEar(bpm: 110, style: style, sampleRate: sr)
        let brain = style == .orchestra
            ? LiveBandBrain(bpm: 110, style: .orchestra, rootMidi: 50, keyName: "D")
            : LiveBandBrain(bpm: 110, style: style, rootMidi: 45, keyName: "A")
        var lastCueBar = -1
        var earDigest = Digest(), brainDigest = Digest()
        var events = 0, bars = 0, hops = 0
        brain.onEmitEvents = { batch in
            events += batch.count
            for ev in batch {
                brainDigest.add(ev.track); brainDigest.add(ev.barIdx); brainDigest.add(ev.logicalSlot)
                brainDigest.add(Int(ev.note)); brainDigest.add(Int(ev.vel)); brainDigest.add(ev.timeSec, quantum: 1e-5)
            }
        }
        brain.onCancelBarSlice = { bar, slot in brainDigest.add(-1); brainDigest.add(bar); brainDigest.add(slot) }
        brain.onCancelEventsAfterTime = { t in brainDigest.add(-2); brainDigest.add(t, quantum: 1e-5) }
        brain.scheduleOpeningBar()
        let hop = ear.hopSize
        let perLoop = samples.count / hop
        samples.withUnsafeBufferPointer { bp in
            for i in 0..<(perLoop * loops) {
                let slice = UnsafeBufferPointer(start: bp.baseAddress! + (i % perLoop) * hop, count: hop)
                let now = Double((i + 1) * hop) / sr
                var result: (EarFrame, [BarSummary])? = nil
                body(0) { result = ear.processHop(slice, rawTimeSec: now) }
                guard let (ef, completed) = result else { continue }
                hops += 1
                earDigest.add(ef.barIdx); earDigest.add(ef.slot16); earDigest.add(ef.onset ? 1 : 0); earDigest.add(ef.role)
                earDigest.add(ef.f0Midi ?? -1); earDigest.add(ef.rmsDb, quantum: 1e-3); earDigest.add(ef.onsetStrength, quantum: 1e-4)
                earDigest.add(ef.brightness, quantum: 1e-4); earDigest.add(ef.f0Conf, quantum: 1e-4)
                let scheduledBefore = brain.highestScheduledBar
                var scheduledBar = false
                // Kind 1 = a hop that only reacts; kind 2 = a hop that also schedules the next bar.
                let lookahead = Int(floor((now + 0.16) / brain.barSec))
                var kind = lookahead > scheduledBefore ? 2 : 1
                // Cue schedule: an early-bar Nod (answers inside the current bar), a late-bar Nod (locks the
                // answer onto the next scheduled bar) and a Breakdown, each on its own bar cadence.
                var cue = 0
                if cues, ef.barIdx > 0, ef.barIdx != lastCueBar {
                    if ef.barIdx % 5 == 2 && ef.beatInBar < 0.5 { cue = 1 }
                    else if ef.barIdx % 9 == 6 && ef.beatInBar >= 2.0 { cue = 2 }
                    else if ef.barIdx % 7 == 4 && ef.beatInBar >= 1.0 { cue = 3 }
                    if cue != 0 { lastCueBar = ef.barIdx; kind = 3 }
                }
                body(kind) {
                    if cue == 1 || cue == 2 { brainDigest.add(brain.requestNodAnswer(nowJamSec: now)) }
                    else if cue == 3 { brainDigest.add(brain.requestBreakdown(nowJamSec: now)) }
                    for bar in completed { brain.onBarComplete(bar) }
                    brain.ensureBarScheduledAhead(forNowJamSec: now, lookaheadSec: 0.16)
                    brain.onFrame(ef, nowJamSec: now)
                }
                scheduledBar = brain.highestScheduledBar > scheduledBefore
                if scheduledBar { bars += 1 }
            }
        }
        return (earDigest.hex, brainDigest.hex, hops, bars, events)
    }

    _ = pass(loops: 1) { _, call in call() }
    var earNs: [UInt64] = [], hopNs: [UInt64] = [], barNs: [UInt64] = []
    let timed = pass(loops: 3) { kind, call in
        let t0 = tickNs(); call(); let dt = tickNs() - t0
        if kind == 0 { earNs.append(dt) } else if kind == 1 { hopNs.append(dt) } else { barNs.append(dt) }
    }
    var earTally = AllocTally(), hopTally = AllocTally(), barTally = AllocTally()
    AllocProbe.session {
        _ = pass(loops: 3) { kind, call in
            if kind == 0 { AllocProbe.tally(&earTally, call) } else if kind == 1 { AllocProbe.tally(&hopTally, call) } else { AllocProbe.tally(&barTally, call) }
        }
    }
    print("  replay: \(timed.hops) ear hops, \(timed.bars) scheduled bars, \(timed.events) band MIDI events")
    print("  LiveMusicalEar.processHop (512-sample hop @ 48 kHz):")
    print("    latency : " + Latency(earNs).line(ms: false))
    print("    allocs  : " + earTally.summary)
    print("  LiveBandBrain per hop (onBarComplete + ensureBarScheduledAhead + onFrame, no bar scheduled):")
    print("    latency : " + Latency(hopNs).line(ms: false))
    print("    allocs  : " + hopTally.summary)
    print("  LiveBandBrain per scheduled bar (hop that schedules the next bar's groove):")
    print("    latency : " + Latency(barNs).line(ms: false))
    print("    allocs  : " + barTally.summary)
    checkDigest("ear", timed.earDigest, opts)
    checkDigest("brain", timed.brainDigest, opts)

    // Full-orchestra arrangement: same replay, the five-section symphonic scheduler instead of the pattern tables.
    _ = pass(loops: 1, style: .orchestra) { _, call in call() }
    var orchHopNs: [UInt64] = [], orchBarNs: [UInt64] = []
    let orch = pass(loops: 3, style: .orchestra) { kind, call in
        let t0 = tickNs(); call(); let dt = tickNs() - t0
        if kind == 1 { orchHopNs.append(dt) } else if kind == 2 { orchBarNs.append(dt) }
    }
    var orchHopTally = AllocTally(), orchBarTally = AllocTally()
    AllocProbe.session {
        _ = pass(loops: 3, style: .orchestra) { kind, call in
            if kind == 1 { AllocProbe.tally(&orchHopTally, call) } else if kind == 2 { AllocProbe.tally(&orchBarTally, call) } else { call() }
        }
    }
    print("  .orchestra replay: \(orch.hops) ear hops, \(orch.bars) scheduled bars, \(orch.events) band MIDI events")
    print("  LiveBandBrain(.orchestra) per hop (no bar scheduled):")
    print("    latency : " + Latency(orchHopNs).line(ms: false))
    print("    allocs  : " + orchHopTally.summary)
    print("  LiveBandBrain(.orchestra) per scheduled bar:")
    print("    latency : " + Latency(orchBarNs).line(ms: false))
    print("    allocs  : " + orchBarTally.summary)
    checkDigest("brain_orchestra", orch.brainDigest, opts)

    // Quote / answer paths (Nod + Breakdown cues on a fixed bar schedule), both arrangement families.
    for (name, style) in [("funk", JamStyle.funk), ("orchestra", JamStyle.orchestra)] {
        _ = pass(loops: 1, style: style, cues: true) { _, call in call() }
        var cueNs: [UInt64] = [], cueBarNs: [UInt64] = []
        let cued = pass(loops: 3, style: style, cues: true) { kind, call in
            let t0 = tickNs(); call(); let dt = tickNs() - t0
            if kind == 3 { cueNs.append(dt) } else if kind == 2 { cueBarNs.append(dt) }
        }
        var cueTally = AllocTally(), cueBarTally = AllocTally(), cueHopTally = AllocTally()
        AllocProbe.session {
            _ = pass(loops: 3, style: style, cues: true) { kind, call in
                if kind == 3 { AllocProbe.tally(&cueTally, call) } else if kind == 2 { AllocProbe.tally(&cueBarTally, call) }
                else if kind == 1 { AllocProbe.tally(&cueHopTally, call) } else { call() }
            }
        }
        print("  LiveBandBrain(.\(name)) with Nod/Breakdown cues: \(cued.bars) scheduled bars, \(cued.events) band MIDI events")
        print("    cue hop (requestNodAnswer / requestBreakdown + frame)  latency : " + Latency(cueNs).line(ms: false))
        print("    cue hop allocs        : " + cueTally.summary)
        print("    scheduled bar (incl. Nod-answer bars)  latency : " + Latency(cueBarNs).line(ms: false))
        print("    scheduled bar allocs  : " + cueBarTally.summary)
        print("    reacting hop allocs (incl. mid-bar answer overlays) : " + cueHopTally.summary)
        checkDigest("brain_cues_\(name)", cued.brainDigest, opts)
    }
}

// MARK: - 5. 120 Hz Canvas frames (piano lens + fretboard lens)

enum CanvasKind: String { case piano, fretboard }

@MainActor
enum UIBench {
    static var drawNs: [UInt64] = []
    static var drawCalls = 0
    static var tally = AllocTally()
    static var probing = false
    static var displayScaleSeen: CGFloat = 0
}

struct BenchCanvas: View {
    let kind: CanvasKind
    let frame: Int
    let vis: RousseauVisualizerState
    let mapper: GuitarFingeringMapper
    let theme: StageTheme
    let pianoCache: RousseauCanvasCache
    let fretCache: FretboardSceneCache

    var body: some View {
        Canvas { ctx, size in
            let now = vis.hostTime
            UIBench.displayScaleSeen = ctx.environment.displayScale
            let probe = UIBench.probing ? AllocProbe.begin() : nil
            let t0 = tickNs()
            switch kind {
            case .piano:
                RousseauCanvas.draw(&ctx, size: size, vis: vis, theme: theme, now: now, solo: false, cache: pianoCache)
            case .fretboard:
                mapper.sync(ribbons: vis.ribbons, version: vis.ribbonsVersion, now: now)
                var scene = FretboardScene(
                    geo: FretboardGeometry(size: size, solo: false), now: now, ribbons: vis.ribbons,
                    voices: mapper.voices, hand: mapper.hand, pulseHost: vis.lastHorizonPulseHost,
                    pulseStrength: vis.lastHorizonPulseStrength, theme: theme, ghost: nil, capo: 0, cache: fretCache)
                scene.draw(&ctx)
            }
            let elapsed = tickNs() - t0
            if let probe { AllocProbe.end(&UIBench.tally, since: probe) } else { UIBench.drawNs.append(elapsed) }
            UIBench.drawCalls += 1
        }
        .id(frame)
    }
}

/// 12 ribbons — a lead run and three earlier notes already released, and a six-string Am7 barre struck 50 ms
/// before frame 0 and ringing throughout — so every frame carries 6 vibrating strings, 6 gems, 12 ribbons
/// and their sparks. All times hang off a fixed clock, so every run (and every build) draws the same frames.
@MainActor
func seedBenchScene(_ vis: RousseauVisualizerState, base: Double) {
    vis.reset()
    let released: [(Int, Double, Double)] = [(57, 2.30, 1.95), (62, 2.10, 1.75), (67, 1.90, 1.50), (76, 1.42, 1.17), (74, 1.16, 0.91), (72, 0.90, 0.64)]
    for (i, r) in released.enumerated() {
        vis.ribbons.append(RisingGuitarRibbon(voiceID: UInt64(i + 1), midi: r.0, onsetHostSec: base - r.1, releaseHostSec: base - r.2, velocity: 0.82))
        vis.keyState[r.0] = (onsetHost: base - r.1, releaseHost: base - r.2, velocity: 0.82)
    }
    for (i, midi) in [45, 52, 55, 60, 64, 69].enumerated() {   // A2 E3 G3 C4 E4 A4 — 5th-position Am7 barre
        let onset = base - 0.050 - Double(i) * 0.011
        let vel = 0.80 + Double(i) * 0.025
        vis.ribbons.append(RisingGuitarRibbon(voiceID: UInt64(10 + i), midi: midi, onsetHostSec: onset, releaseHostSec: nil, velocity: vel))
        vis.keyState[midi] = (onsetHost: onset, releaseHost: nil, velocity: vel)
    }
    vis.lastHorizonPulseHost = base - 0.035
    vis.lastHorizonPulseStrength = 0.9
    vis.seedPreviewSparks(at: base)
}

@MainActor
func benchCanvas(_ kind: CanvasKind, _ opts: BenchOptions) {
    let w: CGFloat = 1320, h: CGFloat = 860, scale: CGFloat = 2
    let vis = RousseauVisualizerState()
    let mapper = GuitarFingeringMapper()
    let theme = StageTheme.forStyle(.funk)
    // The lens caches live in the destination's colour space; this harness rasterises into sRGB.
    let pianoCache = RousseauCanvasCache(colorSpace: StageBitmap.sRGB)
    let fretCache = FretboardSceneCache(colorSpace: StageBitmap.sRGB)
    let base = 5000.0
    seedBenchScene(vis, base: base)

    guard let cg = CGContext(data: nil, width: Int(w * scale), height: Int(h * scale), bitsPerComponent: 8, bytesPerRow: 0,
                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        parityFailures.append("\(kind.rawValue) offscreen bitmap")
        print("  could not create the offscreen bitmap"); return
    }
    func content(_ frame: Int) -> some View {
        BenchCanvas(kind: kind, frame: frame, vis: vis, mapper: mapper, theme: theme, pianoCache: pianoCache, fretCache: fretCache)
            .frame(width: w, height: h)
            .environment(\.colorScheme, .dark)
    }
    let renderer = ImageRenderer(content: content(-1))
    renderer.scale = scale
    renderer.proposedSize = ProposedViewSize(width: w, height: h)

    /// Renders frame `i` (clock = base + i / 120 s). `raster: false` only builds the display list.
    func renderFrame(_ i: Int, raster: Bool) {
        autoreleasepool {
            vis.previewHostTime = base + Double(i) / 120.0
            renderer.content = content(i)
            renderer.render(rasterizationScale: scale) { _, draw in
                guard raster else { return }
                cg.saveGState()
                cg.scaleBy(x: scale, y: scale)
                draw(cg)
                cg.restoreGState()
            }
        }
    }

    let warm = 12, frames = 120
    UIBench.drawNs.removeAll(); UIBench.drawCalls = 0; UIBench.probing = false
    var fullNs = [UInt64](repeating: 0, count: frames)
    for i in 0..<(warm + frames) {
        let t0 = tickNs()
        renderFrame(i, raster: true)
        if i >= warm { fullNs[i - warm] = tickNs() - t0 }
    }
    let callsPerFrame = Double(UIBench.drawCalls) / Double(warm + frames)
    let drawNs = Array(UIBench.drawNs.suffix(frames))

    UIBench.probing = true
    // The closure finishes while its display list is still alive. Measure retained process heap
    // across whole frames after their pools drain, keeping malloc counts scoped to the draw itself.
    var beforeFrames = malloc_statistics_t(), afterFrames = malloc_statistics_t()
    AllocProbe.session {
        // Prime the display-list-only renderer, then compare the same final frame on both sides.
        for i in warm..<(warm + frames) { renderFrame(i, raster: false) }
        UIBench.tally = AllocTally()
        malloc_zone_statistics(nil, &beforeFrames)
        for i in warm..<(warm + frames) { renderFrame(i, raster: false) }
        malloc_zone_statistics(nil, &afterFrames)
    }
    UIBench.probing = false

    let title = kind == .piano ? "RousseauCanvas.draw (piano lens)" : "FretboardScene.draw (fretboard lens)"
    print("  \(title) — \(Int(w))×\(Int(h)) pt @\(Int(scale))x, 6 ringing strings / 12 ribbons + sparks, 120 frames at 120 Hz:")
    print(String(format: "    Canvas closure runs per frame: %.2f | displayScale seen by the Canvas: %.1f", callsPerFrame, UIBench.displayScaleSeen))
    print("    draw closure (main-thread display-list build, what the 120 Hz tick pays): " + Latency(drawNs).line(ms: true))
    print("    full frame incl. CPU CoreGraphics raster @2x (offscreen proxy; the app rasterises on the GPU): " + Latency(fullNs).line(ms: true))
    let draws = Double(max(1, UIBench.tally.calls))
    print(String(format: "    draw-closure allocs: allocs/call %.3f | bytes/call %.1f", Double(UIBench.tally.allocs) / draws, Double(UIBench.tally.bytes) / draws))
    let netBytes = Int(afterFrames.size_in_use) - Int(beforeFrames.size_in_use)
    let netBlocks = Int(afterFrames.blocks_in_use) - Int(beforeFrames.blocks_in_use)
    print(String(format: "    post-pool process heap Δ: %+ld bytes, %+ld blocks over %d frames (%+.2f bytes/frame)", netBytes, netBlocks, frames, Double(netBytes) / Double(frames)))

    // Pixel parity on two frozen frames (just after the strum, and 0.6 s into the ring).
    for i in [warm + 6, warm + 72] {
        cg.clear(CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        renderFrame(i, raster: true)
        guard let image = cg.makeImage() else {
            parityFailures.append("\(kind.rawValue) frame \(i) image")
            continue
        }
        let path = opts.path("ui_golden_\(kind.rawValue)_f\(i).png")
        if let dir = opts.dumpFrames, let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? png.write(to: URL(fileURLWithPath: dir + "/ui_\(kind.rawValue)_f\(i).png"))
        }
        if opts.dumpGolden {
            if let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: path))
                print("    frame \(i): golden PNG -> \(path)")
            }
        } else if opts.checkGolden {
            guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
                  let golden = CGImageSourceCreateImageAtIndex(src, 0, nil),
                  let a = rgbaBytes(image), let b = rgbaBytes(golden), a.count == b.count else {
                print("    frame \(i): GOLDEN PNG MISSING at \(path)")
                parityFailures.append("\(kind.rawValue) frame \(i)")
                continue
            }
            var worst = 0, differing = 0, over2 = 0
            for k in 0..<a.count {
                let d = abs(Int(a[k]) - Int(b[k]))
                if d > 0 { differing += 1 }
                if d > 2 { over2 += 1 }
                if d > worst { worst = d }
            }
            let pct = 100.0 * Double(differing) / Double(a.count)
            print(String(format: "    frame %d pixel parity: max channel Δ = %d / 255 | %.4f%% of channel samples differ | %d samples differ by > 2", i, worst, pct, over2))
            if worst > (kind == .piano ? 2 : 3) { parityFailures.append("\(kind.rawValue) frame \(i) pixels (max Δ \(worst))") }
        }
    }
}

func rgbaBytes(_ image: CGImage) -> [UInt8]? {
    let w = image.width, h = image.height
    var bytes = [UInt8](repeating: 0, count: w * h * 4)
    let ok: Bool = bytes.withUnsafeMutableBytes { raw in
        guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    return ok ? bytes : nil
}

#endif

// MARK: - Entry point

@main
struct BenchHotpaths {
    @MainActor
    static func main() {
        let opts = BenchOptions(CommandLine.arguments)
        var machine = [CChar](repeating: 0, count: 128)
        var size = machine.count
        sysctlbyname("machdep.cpu.brand_string", &machine, &size, nil, 0)
        print("Hot-path microbenchmarks — \(String(cString: machine)), \(ProcessInfo.processInfo.operatingSystemVersionString)")
        guard let audio = loadMonoAudio(opts.guitarWav) else {
            print("FATAL: could not read \(opts.guitarWav) (run from the repo root)")
            exit(2)
        }
        print(String(format: "fixture: %@ (%.2f s @ %d Hz)", opts.guitarWav, Double(audio.samples.count) / audio.sampleRate, Int(audio.sampleRate)))

        #if JITMPE_PROFILE
        benchJITStages(audio.samples, audio.sampleRate)
        #else
        if opts.dumpGolden || opts.checkGolden { try? FileManager.default.createDirectory(atPath: opts.artifacts, withIntermediateDirectories: true) }
        if opts.wants("jit") { benchJIT(audio.samples, audio.sampleRate, opts) }
        if opts.wants("tracker") {
            benchTracker(audio.samples, audio.sampleRate, opts)
            benchFrontEndCombined(audio.samples, audio.sampleRate)
        }
        if opts.wants("drums") { benchDrums(opts) }
        if opts.wants("ear") { benchEarAndBrain(audio.samples, audio.sampleRate, opts) }
        if opts.wants("ui") {
            print("\n=== 5. 120 Hz Canvas frame cost (target < 1.5 ms per frame) ===")
            benchCanvas(.piano, opts)
            benchCanvas(.fretboard, opts)
        }
        if opts.checkGolden {
            print("\n=== Parity summary ===")
            if parityFailures.isEmpty {
                print("  ALL PARITY CHECKS PASSED")
            } else {
                print("  PARITY FAILURES: " + parityFailures.joined(separator: ", "))
                exit(1)
            }
        }
        #endif
    }
}
