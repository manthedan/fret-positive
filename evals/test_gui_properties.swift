// Headless GUI property tests: the REAL `GuitarFingeringMapper` and `JamStudioViewModel`, driven by seeded random sequences.
// No window, no audio engine, no microphone. `scripts/verify.sh` builds and runs this in a temp dir:
//
//   swiftc -O -parse-as-library -I live_jam/RealtimeAudio -DACCELERATE_NEW_LAPACK -Xcc -DACCELERATE_NEW_LAPACK \
//     live_jam/{StateMachines,ChordChart,StudioDrumRack,LiveMusicalEar,JITMPECore,PolyphonicGuitarTracker,LiveBandBrain,AudioEngine}.swift \
//     live_jam/gui/{StageSignal,StageTheme,ChordShapes,RousseauStageView,FretboardGlowView,StageViews,ChartViews,DeckViews,JamStudioViewModel,JamStudioView}.swift \
//     evals/test_gui_properties.swift -o <tmp>/fretpositive_gui_property_tests
//   CFFIXED_USER_HOME=<tmp>/home <tmp>/fretpositive_gui_property_tests [seed] [sequences]
//
// A failure prints the seed, the sequence and the last operations, so it replays exactly.

import AppKit
import SwiftUI

struct PropertyRNG {
    private var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E3779B97F4A7C15 }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func int(_ n: Int) -> Int { n <= 1 ? 0 : Int(next() % UInt64(n)) }
    mutating func int(_ range: ClosedRange<Int>) -> Int { range.lowerBound + int(range.count) }
    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
    mutating func double(_ lo: Double, _ hi: Double) -> Double { lo + (hi - lo) * unit() }
    mutating func chance(_ p: Double) -> Bool { unit() < p }
    mutating func pick<T>(_ items: [T]) -> T { items[int(items.count)] }
    mutating func shuffle<T>(_ items: inout [T]) {
        guard items.count > 1 else { return }
        for i in stride(from: items.count - 1, to: 0, by: -1) { items.swapAt(i, int(i + 1)) }
    }
}

@MainActor
final class Report {
    private(set) var checks = 0
    private(set) var failed = 0
    private(set) var messages: [String] = []
    private(set) var kinds: [String: Int] = [:]
    var context = ""
    var trace: [String] = []

    func expect(_ ok: Bool, _ message: @autoclosure () -> String) {
        checks += 1
        guard !ok else { return }
        failed += 1
        let text = message()
        kinds[text.filter { !$0.isNumber }, default: 0] += 1
        if messages.count < 6 {
            messages.append("\(context): \(text)\n      last ops: \(trace.suffix(10).joined(separator: " → "))")
        }
    }

    func note(_ op: String) {
        trace.append(op)
        if trace.count > 24 { trace.removeFirst(trace.count - 24) }
    }
}

// MARK: - GuitarFingeringMapper

/// The ribbon stream exactly as `RousseauVisualizerState.ingest` and `prune` build it, on a simulated clock.
@MainActor
struct RibbonStream {
    private(set) var ribbons: [RisingGuitarRibbon] = []
    private(set) var version: UInt64 = 0
    private var nextID: UInt64 = 1

    var openIndices: [Int] { ribbons.indices.filter { ribbons[$0].releaseHostSec == nil } }

    mutating func noteOn(midi: Int, pluckedAt: Double, now: Double, velocity: Double) {
        let m = max(RousseauVisualizerState.minMidi, min(RousseauVisualizerState.maxMidi, midi))
        let onset = min(now, max(now - 0.12, pluckedAt))
        for i in ribbons.indices where ribbons[i].midi == m && ribbons[i].releaseHostSec == nil {
            ribbons[i].releaseHostSec = onset
        }
        ribbons.append(RisingGuitarRibbon(voiceID: nextID, midi: m, onsetHostSec: onset, releaseHostSec: nil, velocity: velocity))
        nextID += 1
        version &+= 1
    }

    mutating func noteOff(index: Int, releasedAt: Double, now: Double) {
        guard ribbons.indices.contains(index), ribbons[index].releaseHostSec == nil else { return }
        ribbons[index].releaseHostSec = min(now, max(now - 0.05, releasedAt))
        version &+= 1
    }

    mutating func prune(now: Double) {
        let before = ribbons.count
        ribbons.removeAll { r in
            if let rel = r.releaseHostSec { return now - rel > 3.2 }
            return now - r.onsetHostSec > 9.0
        }
        if ribbons.count != before { version &+= 1 }
    }
}

struct VoiceSnapshot: Equatable {
    let midi: Int
    let string: Int
    let fret: Int
    let onset: Double
    let release: Double?
    let ownsString: Bool
    let octaveFolded: Bool

    init(_ v: GuitarFingeringMapper.Voice) {
        midi = v.midi; string = v.string; fret = v.fret; onset = v.onset
        release = v.release; ownsString = v.ownsString; octaveFolded = v.octaveFolded
    }

    func rings(at t: Double) -> Bool {
        guard ownsString, onset <= t else { return false }
        if let release { return release > t + 0.004 }
        return true
    }
}

struct MapperStats {
    var sequences = 0, syncs = 0, notes = 0, strums = 0, bursts = 0, lateArrivals = 0
    var capoChanges = 0, folded = 0, handoffs = 0, revoiced = 0, settledChecks = 0, maxRinging = 0
    var capos = Set<Int>()
    var frets = Set<Int>()
    /// FNV-1a over every drawn frame: the same seed must give the same fretboards in every process.
    var fingerprint: UInt64 = 0xcbf29ce484222325
}

@MainActor
final class MapperHarness {
    typealias SyncCall = (ribbons: [RisingGuitarRibbon], version: UInt64?, capo: Int, now: Double)

    let report: Report
    var rng: PropertyRNG
    var stats: MapperStats
    let mapper = GuitarFingeringMapper()
    var stream = RibbonStream()
    var now = 50.0
    var requestedCapo: Int
    var previous: [UInt64: VoiceSnapshot] = [:]
    var calls: [SyncCall] = []

    init(report: Report, rng: PropertyRNG, stats: MapperStats, capo: Int) {
        self.report = report
        self.rng = rng
        self.stats = stats
        self.requestedCapo = capo
    }

    static func snapshot(_ mapper: GuitarFingeringMapper) -> [UInt64: VoiceSnapshot] {
        mapper.voices.mapValues(VoiceSnapshot.init)
    }

    /// One display frame: sync the mapper as `FretboardGlowView` does, then check everything it now shows.
    func frame() {
        let version: UInt64? = rng.chance(0.8) ? stream.version : nil
        let capoBefore = mapper.capo
        mapper.sync(ribbons: stream.ribbons, version: version, capo: requestedCapo, now: now)
        calls.append((stream.ribbons, version, requestedCapo, now))
        stats.syncs += 1
        let expectedCapo = max(0, min(GuitarFingeringMapper.maxFret - GuitarFingeringMapper.handSpan, requestedCapo))
        report.expect(mapper.capo == expectedCapo, "capo \(mapper.capo) is not the request \(requestedCapo) clamped to the neck")
        let capoMoved = capoBefore != mapper.capo
        if capoMoved { stats.capoChanges += 1 }
        check(capoMoved: capoMoved)

        if rng.chance(0.15) {
            let before = Self.snapshot(mapper), hand = mapper.hand.lo
            mapper.sync(ribbons: stream.ribbons, version: nil, capo: requestedCapo, now: now)
            calls.append((stream.ribbons, nil, requestedCapo, now))
            report.expect(Self.snapshot(mapper) == before && mapper.hand.lo == hand, "re-syncing the same ribbons moved a gem")
        }
        previous = Self.snapshot(mapper)
        now += 1.0 / 60.0
    }

    private func check(capoMoved: Bool) {
        let capo = mapper.capo
        let voices = Self.snapshot(mapper)
        let ribbons = stream.ribbons
        stats.capos.insert(capo)

        report.expect(Set(voices.keys) == Set(ribbons.map { $0.voiceID }),
                      "\(voices.count) voices for \(ribbons.count) ribbons: a note has no gem or a gem has no note")

        for r in ribbons {
            guard let v = voices[r.voiceID] else { continue }
            let where_ = "voice \(r.voiceID) midi \(r.midi) → string \(v.string) fret \(v.fret) capo \(capo)"
            report.expect((0..<GuitarFingeringMapper.stringCount).contains(v.string), "\(where_): string off the neck")
            report.expect((0...22).contains(v.fret) && v.fret <= GuitarFingeringMapper.maxFret, "\(where_): fret past the board")
            report.expect(v.fret >= capo, "\(where_): gem behind the capo")
            if (0..<GuitarFingeringMapper.stringCount).contains(v.string) {
                report.expect(GuitarFingeringMapper.openStringMidi[v.string] + v.fret == v.midi, "\(where_): string + fret is not the shown pitch \(v.midi)")
            }
            report.expect((v.midi - r.midi) % 12 == 0 && v.octaveFolded == (v.midi != r.midi), "\(where_): wrong pitch class or fold flag")
            report.expect(v.onset == r.onsetHostSec && v.release == r.releaseHostSec, "\(where_): onset / release drifted from the ribbon")
            report.expect(mapper.position(for: r.voiceID) == FretPosition(string: v.string, fret: v.fret), "\(where_): position(for:) disagrees")
            stats.frets.insert(v.fret)
            if v.octaveFolded { stats.folded += 1 }
        }

        // One note per string in what this frame draws. Between syncs gems only release, so a clean frame stays clean.
        var owner: [Int: UInt64] = [:]
        for (id, v) in voices where v.rings(at: now) {
            if let other = owner[v.string], let a = voices[other] {
                report.expect(false, "string \(v.string) rings two notes: voice \(other) (fret \(a.fret), onset \(a.onset)) and "
                              + "voice \(id) (fret \(v.fret), onset \(v.onset)), now \(now)")
            }
            owner[v.string] = id
        }
        report.expect(owner.count <= GuitarFingeringMapper.stringCount, "more ringing strings than the guitar has")
        stats.maxRinging = max(stats.maxRinging, owner.count)

        // No teleport: a gem moves only while a strum-mate lands inside its strum window (or the capo itself moved).
        if !capoMoved {
            let window = mapper.strumRevoiceWindowSec
            let freshOnsets = ribbons.filter { previous[$0.voiceID] == nil }.map { $0.onsetHostSec }
            for (id, old) in previous {
                guard let new = voices[id] else { continue }
                let moved = new.string != old.string || new.fret != old.fret
                if moved {
                    stats.revoiced += 1
                    report.expect(freshOnsets.contains { abs($0 - old.onset) <= window + 1e-9 },
                                  "voice \(id) teleported \(old.string)/\(old.fret) → \(new.string)/\(new.fret) with no strum-mate within \(window)s of its onset")
                } else if now - old.onset > window + 0.12 {
                    stats.settledChecks += 1
                }
                if old.ownsString && !new.ownsString { stats.handoffs += 1 }
            }
        }

        for r in ribbons {
            guard let v = voices[r.voiceID] else { continue }
            for byte in [UInt64(v.string), UInt64(v.fret), v.ownsString ? 1 : 0] {
                stats.fingerprint = (stats.fingerprint ^ byte) &* 0x100000001b3
            }
        }

        let lo = mapper.hand.lo
        report.expect(lo >= capo + 1 && lo + GuitarFingeringMapper.handSpan - 1 <= GuitarFingeringMapper.maxFret,
                      "hand window \(lo)…\(lo + GuitarFingeringMapper.handSpan - 1) leaves the playable neck (capo \(capo))")

        let ringingNow = voices.values.filter { $0.rings(at: now) }
        let zone = mapper.neckZone(at: now)
        if !ringingNow.isEmpty {
            report.expect(zone?.sounding == true, "notes ring but the neck zone is silent")
            let allOpen = ringingNow.allSatisfy { $0.fret == capo }
            report.expect((zone?.label == "Open Strings") == allOpen, "neck zone '\(zone?.label ?? "nil")' contradicts the ringing frets")
        } else if let zone {
            report.expect(!zone.sounding, "neck zone sounds with nothing ringing")
        }
    }

    /// Notes reach the app frame by frame, each backdated to its pluck: a strum can straddle frames and arrive out of order.
    func deliver(_ notes: [(midi: Int, pluckedAt: Double)]) {
        var latest = -Double.infinity
        for note in notes {
            if rng.chance(0.45) { frame() }
            now = max(now, note.pluckedAt)
            if note.pluckedAt < latest { stats.lateArrivals += 1 }
            latest = max(latest, note.pluckedAt)
            stream.noteOn(midi: note.midi, pluckedAt: note.pluckedAt, now: now, velocity: rng.double(0.2, 1.0))
            stats.notes += 1
        }
        frame()
    }

    func run(steps: Int) {
        let capoPool = [requestedCapo, rng.int(0...7), rng.pick([-3, 0, 12, 25])]
        let capoRestless = rng.chance(0.12)
        for _ in 0..<steps {
            let gap = rng.unit()
            now += gap < 0.35 ? 1.0 / 60.0 : gap < 0.75 ? rng.double(0.03, 0.14) : gap < 0.95 ? rng.double(0.3, 2.5) : rng.double(4.0, 10.0)
            if capoRestless, rng.chance(0.08) { requestedCapo = rng.pick(capoPool) }
            if rng.chance(0.5) { stream.prune(now: now) }

            switch rng.int(100) {
            case 0..<26:
                deliver([(rng.int(36...88), now - rng.double(0, 0.2))])
            case 26..<52:
                stats.strums += 1
                var pitch = rng.int(40...57)
                var t = now
                var notes: [(midi: Int, pluckedAt: Double)] = []
                for _ in 0..<rng.int(3...6) {
                    notes.append((pitch, t))
                    pitch += rng.pick([3, 4, 5, 7])
                    t += rng.double(0.003, 0.03)
                }
                if rng.chance(0.3) { rng.shuffle(&notes) }
                deliver(notes)
            case 52..<64:
                var pitch = rng.int(45...76)
                for _ in 0..<rng.int(3...8) {
                    deliver([(pitch, now - rng.double(0, 0.03))])
                    if let last = stream.openIndices.dropLast().last { stream.noteOff(index: last, releasedAt: now, now: now) }
                    pitch += rng.pick([-2, -1, 1, 2])
                    now += rng.double(0.05, 0.2)
                }
            case 64..<72:
                stats.bursts += 1
                let base = rng.chance(0.5) ? rng.int(40...44) : rng.int(40...80)
                let spread = rng.chance(0.5) ? 1 : rng.int(1...4)
                deliver((0..<rng.int(7...10)).map { (base + $0 * spread, now - rng.double(0, 0.01)) })
            case 72..<80:
                if let i = stream.openIndices.randomElement(using: &rng) {
                    deliver([(stream.ribbons[i].midi, now)])
                } else {
                    frame()
                }
            case 80..<94:
                let open = stream.openIndices
                if rng.chance(0.15) {
                    for i in open { stream.noteOff(index: i, releasedAt: now - rng.double(0, 0.08), now: now) }
                } else if !open.isEmpty {
                    stream.noteOff(index: rng.pick(open), releasedAt: now - rng.double(0, 0.08), now: now)
                }
                frame()
            default:
                frame()
            }
        }

        // The same calls on a fresh mapper give the same fretboard.
        let replay = GuitarFingeringMapper()
        for c in calls { replay.sync(ribbons: c.ribbons, version: c.version, capo: c.capo, now: c.now) }
        report.expect(Self.snapshot(replay) == Self.snapshot(mapper) && replay.hand.lo == mapper.hand.lo,
                      "replaying the same \(calls.count) syncs gave a different fingering")

        mapper.sync(ribbons: [], version: nil, capo: requestedCapo, now: now)
        report.expect(mapper.voices.isEmpty, "gems left on an empty fretboard")
    }
}

extension PropertyRNG: RandomNumberGenerator {}

@MainActor
func runMapperProperties(report: Report, seed: UInt64, sequences: Int) -> MapperStats {
    var stats = MapperStats()
    for capo in -2...15 {
        for midi in 0...127 {
            let c = GuitarFingeringMapper.candidates(forMidi: midi, capo: capo)
            report.context = "mapper candidates midi \(midi) capo \(capo)"
            report.expect(Set(c.map { $0.string }).count == c.count, "a string is offered twice")
            report.expect(c.allSatisfy { $0.fret >= capo && $0.fret <= GuitarFingeringMapper.maxFret && (0..<6).contains($0.string)
                && GuitarFingeringMapper.openStringMidi[$0.string] + $0.fret == midi }, "a candidate is off the neck, behind the capo or off pitch")
        }
    }
    for i in 0..<sequences {
        let s = seed &+ UInt64(i) &* 7919
        var rng = PropertyRNG(seed: s)
        let capo = i % 3 == 0 ? 0 : rng.int(0...7)
        report.context = "mapper sequence \(i) (seed \(s), capo \(capo))"
        report.trace = []
        let harness = MapperHarness(report: report, rng: rng, stats: stats, capo: capo)
        harness.run(steps: rng.int(40...90))
        stats = harness.stats
        stats.sequences += 1
    }
    return stats
}

// MARK: - JamStudioViewModel

struct StudioSnapshot: Equatable {
    var style: JamStyle
    var bpm: Double
    var key: String
    var chords: String
    var record: Bool
    var diagrams: Bool
    var couch: Bool
    var capo: Int
    var lens: StageDisplayMode
    var soloLens: SoloVisualizerMode
    var mutes: [Bool]
    var solos: Set<Int>
    var labels: [String]
    var bars: [ChartBar]
    var valid: Bool
    var bar: Int
    var beat: Int
    var chord: String
    var next: String
    var phase: StudioPhase
    var role: String
    var mode: String
    var tier: Int

    @MainActor
    init(_ vm: JamStudioViewModel) {
        style = vm.style; bpm = vm.bpm; key = vm.keyName; chords = vm.chordsText
        record = vm.recordSession; diagrams = vm.showDiagrams; couch = vm.couchMode; capo = vm.capoFret
        lens = vm.stageDisplayMode; soloLens = vm.soloVisualizer
        mutes = (0..<5).map { vm.isMuted(player: $0) }
        solos = vm.soloedPlayers
        labels = [vm.drumSourceLabel, vm.bassSourceLabel, vm.keysSourceLabel, vm.hornsSourceLabel, vm.windsSourceLabel]
        bars = vm.chartBars; valid = vm.isChordTextValid
        bar = vm.currentBar; beat = vm.currentBeat; chord = vm.currentChord; next = vm.nextChord
        phase = vm.phase; role = vm.playerRole; mode = vm.bandMode; tier = vm.bandTier
    }
}

struct StudioStats {
    var sequences = 0, ops = 0, guardedNoOps = 0, resets = 0, restores = 0
    var transposes = 0, chartEdits = 0, invalidCharts = 0
    var phases = Set<String>()
    var styles = Set<String>()
    var lenses = Set<String>()
    var capos = Set<Int>()
}

enum Studio {
    static let preferenceKeys = ["lj.style", "lj.bpm", "lj.key", "lj.chords", "lj.record", "lj.diagrams", "lj.lens", "lj.sololens", "lj.mix", "lj.capo"]
    static let styles: [JamStyle] = [.orchestra, .funk, .blues, .neosoul]
    static let styleDefaults: [JamStyle: (bpm: Double, key: String, chords: String)] = [
        .orchestra: (126, "D", "D | Am | C | G"), .funk: (115, "Am", "Am7 | D7"),
        .blues: (105, "E", ""), .neosoul: (92, "Em", "Em9 | A9"),
    ]
    static let builtInBars: [JamStyle: Int] = [.orchestra: 4, .blues: 12, .funk: 2, .neosoul: 2]
    static let keys = ["C", "Db", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B",
                       "Cm", "C#m", "Dm", "Ebm", "Em", "Fm", "F#m", "Gm", "Abm", "Am", "Bbm", "Bm"]
    static let roots = ["C", "C#", "Db", "D", "D#", "Eb", "E", "F", "F#", "Gb", "G", "G#", "Ab", "A", "Bb", "B"]
    static let qualities = ["", "", "m", "7", "m7", "maj7", "9", "m9", "sus4", "dim", "m7b5", "6", "add9", "7#9", "b5"]
    static let brokenCharts = ["| |", "H7 | Q", "Am | ?? | C", "/", "C D E F", "(((", "Am7 | | D7 /", "%"]
    static let narrations = ["Whole band back in", "Slam! Whole band back in", "Nod — the horns answered your lick",
                             "Drummer drops to hi-hat", "Bass walks up", "Breakdown — strings hold", "Flute flourish"]

    static func phaseName(_ p: StudioPhase) -> String {
        switch p {
        case .idle: return "idle"
        case .starting: return "starting"
        case .calibrating: return "calibrating"
        case .countingIn: return "countingIn"
        case .jamming: return "jamming"
        case .soloMonitor: return "soloMonitor"
        }
    }

    static func chord(_ rng: inout PropertyRNG) -> String {
        var token = rng.pick(roots) + rng.pick(qualities)
        if rng.chance(0.12) { token += "/" + rng.pick(roots) }
        return ChordSymbol.parse(token) != nil ? token : "C"
    }

    static func chart(_ rng: inout PropertyRNG) -> String {
        var bars: [String] = []
        for i in 0..<rng.int(1...10) {
            if i > 0, rng.chance(0.1) { bars.append("%") }
            else if rng.chance(0.2) { bars.append(chord(&rng) + " " + chord(&rng)) }
            else { bars.append(chord(&rng)) }
        }
        let text = bars.joined(separator: rng.chance(0.8) ? " | " : "|")
        return ChordChart.parse(text) != nil ? text : "C | G"
    }
}

@MainActor
final class StudioHarness {
    let report: Report
    var rng: PropertyRNG
    var stats: StudioStats
    let vm: JamStudioViewModel
    private var builtInCache: [String: [String]] = [:]

    init(report: Report, rng: PropertyRNG, stats: StudioStats) {
        self.report = report
        self.rng = rng
        self.stats = stats
        for k in Studio.preferenceKeys { UserDefaults.standard.removeObject(forKey: k) }
        vm = JamStudioViewModel()
    }

    private func builtInLabels(style: JamStyle, key: String) -> [String] {
        let cacheKey = "\(style.rawValue)|\(key)"
        if let hit = builtInCache[cacheKey] { return hit }
        let (root, resolved, _) = parseKeyName(key)
        let brain = LiveBandBrain(bpm: 120, style: style, rootMidi: root, keyName: resolved)
        let labels = (0..<(Studio.builtInBars[style] ?? 0)).map { brain.activeChordLabel(barIdx: $0) }
        builtInCache[cacheKey] = labels
        return labels
    }

    /// Everything the window shows must agree with itself, in every phase.
    func checkInvariants(_ vm: JamStudioViewModel) {
        let phase = vm.phase
        stats.phases.insert(Studio.phaseName(phase))
        stats.styles.insert(vm.style.rawValue)
        stats.capos.insert(vm.capoFret)

        // Lens vs phase: Solo Glow shows the solo lens, the band stage shows the stage lens, setup shows neither.
        let expectedVisualizer: SoloVisualizerMode?
        switch phase {
        case .soloMonitor: expectedVisualizer = vm.soloVisualizer
        case .starting, .calibrating: expectedVisualizer = nil
        case .idle, .jamming, .countingIn:
            expectedVisualizer = vm.stageDisplayMode == .teleprompter ? nil : (vm.stageDisplayMode == .rousseau ? .piano : .fretboard)
        }
        report.expect(vm.stageVisualizer == expectedVisualizer, "lens \(String(describing: vm.stageVisualizer)) contradicts phase \(Studio.phaseName(phase))")
        stats.lenses.insert(phase == .soloMonitor ? "Solo Glow/\(vm.soloVisualizer.rawValue)" : vm.stageDisplayMode.rawValue)
        report.expect(vm.isLiveOrBusy == (phase != .idle), "isLiveOrBusy contradicts phase \(Studio.phaseName(phase))")
        let levelLive: Bool
        switch phase {
        case .idle, .starting: levelLive = false
        default: levelLive = true
        }
        report.expect(vm.isInputLevelLive == levelLive, "input meter liveness contradicts phase \(Studio.phaseName(phase))")
        report.expect(!vm.isRecordingLive, "REC shows with no engine running")
        report.expect(vm.canChangeCouchMode == (phase == .idle || phase == .soloMonitor), "Couch Mode availability contradicts the phase")
        report.expect((vm.soloRecordingStatus == .off) == !vm.recordSession, "solo recording status contradicts the record switch")
        report.expect(vm.elapsedJamSeconds() >= 0 && (phase == .jamming || vm.elapsedJamSeconds() == 0), "jam clock runs outside a jam")

        // Capo: a reading aid inside 0...7.
        report.expect((0...7).contains(vm.capoFret), "capo \(vm.capoFret) outside 0...7")
        report.expect(vm.capoBadge == (vm.capoFret > 0 ? "CAPO \(vm.capoFret)" : nil), "capo badge '\(vm.capoBadge ?? "nil")' contradicts capo \(vm.capoFret)")
        for label in [vm.currentChord, vm.nextChord] {
            let grip = vm.displayChordForGrip(label)
            if vm.capoFret == 0 {
                report.expect(grip == label && vm.capoShapeCaption(for: label) == nil && vm.capoPlayCaption(for: label) == nil
                              && vm.capoFretCaption(for: label) == nil, "capo captions shown with no capo")
            } else if let concert = ChordSymbol.parse(label) {
                let shape = ChordSymbol.parse(grip)
                report.expect(shape?.quality == concert.quality && shape?.rootPC == ((concert.rootPC - vm.capoFret) % 12 + 12) % 12,
                              "capo \(vm.capoFret): \(label) should be gripped \(vm.capoFret) semitones lower, got \(grip)")
                report.expect(vm.capoShapeCaption(for: label) != nil && vm.capoPlayCaption(for: label) != nil, "capo on but no shape caption for \(label)")
            }
        }

        // Tempo and patch labels follow the style, never a previous one.
        report.expect((60...180).contains(vm.bpm) && vm.bpm == vm.bpm.rounded(), "tempo \(vm.bpm) outside 60...180 or fractional")
        let labels = [vm.drumSourceLabel, vm.bassSourceLabel, vm.keysSourceLabel, vm.hornsSourceLabel, vm.windsSourceLabel]
        let expectedLabels = JamStudioViewModel.patchLabels(for: vm.style)
        report.expect(labels == expectedLabels, "stale patch labels \(labels) for style \(vm.style.rawValue)")
        let active = expectedLabels.indices.filter { expectedLabels[$0] != "Standby" }
        report.expect(vm.activePlayerIndices == active, "active players \(vm.activePlayerIndices) contradict the \(vm.style.rawValue) line-up")

        // Mixer: mute always silences; a live solo silences everyone else; a Standby chair is never soloed.
        let liveSolos = vm.soloedPlayers.intersection(active)
        for i in -1...6 {
            let muted = vm.isMuted(player: i)
            report.expect(vm.isSoloed(player: i) == liveSolos.contains(i), "player \(i) solo light contradicts solos \(vm.soloedPlayers.sorted())")
            report.expect(vm.isSilenced(player: i) == (muted || (!liveSolos.isEmpty && !liveSolos.contains(i))),
                          "player \(i) silenced=\(vm.isSilenced(player: i)) contradicts mute=\(muted) solos=\(liveSolos.sorted())")
        }
        let silenced = active.filter { vm.isSilenced(player: $0) }
        for text in Studio.narrations {
            let said = vm.stemAwareNarration(text)
            report.expect(!said.isEmpty && (!silenced.isEmpty || said == text), "narration '\(text)' rewritten to '\(said)' with nobody silenced")
        }

        // Chart: what is drawn is what the text (or the built-in changes) says.
        let trimmed = vm.chordsText.trimmingCharacters(in: .whitespacesAndNewlines)
        let bars = vm.chartBars
        report.expect(!bars.isEmpty, "the chart has no bars")
        report.expect(vm.usesBuiltInChanges == trimmed.isEmpty, "usesBuiltInChanges contradicts the chart text")
        if trimmed.isEmpty {
            report.expect(vm.isChordTextValid, "empty chart text marked invalid")
            report.expect(bars.map { $0.first } == builtInLabels(style: vm.style, key: vm.keyName) && bars.allSatisfy { $0.second == nil },
                          "built-in changes \(bars.map { $0.label }) are stale for \(vm.style.rawValue) in \(vm.keyName)")
            report.expect(vm.chartMatchesBuiltIn && vm.parsedChart == nil, "built-in chart not recognised as built-in")
        } else if let parsed = ChordChart.parse(trimmed) {
            report.expect(vm.isChordTextValid, "valid chart '\(trimmed)' marked invalid")
            report.expect(bars.count == parsed.bars.count
                          && zip(bars, parsed.bars).allSatisfy { $0.first == $1.first.displayName && $0.second == $1.second?.displayName },
                          "chart bars \(bars.map { $0.label }) do not match the text '\(trimmed)'")
        } else {
            report.expect(!vm.isChordTextValid, "broken chart '\(trimmed)' marked valid")
        }
        report.expect(bars.enumerated().allSatisfy { $0.offset == $0.element.id }, "chart bar ids are not 0..<n")

        if !bars.isEmpty {
            report.expect(vm.currentBar >= 1 && (0...3).contains(vm.currentBeat), "bar \(vm.currentBar) beat \(vm.currentBeat) out of range")
            report.expect(bars.indices.contains(vm.activeBarIndexInChart), "active bar index outside the chart")
            if phase == .jamming {
                let expected = vm.chartChords(barIdx: vm.currentBar - 1, beat: vm.currentBeat)
                report.expect(vm.currentChord == expected?.current && vm.nextChord == expected?.next,
                              "jam chords \(vm.currentChord)→\(vm.nextChord) contradict bar \(vm.currentBar) beat \(vm.currentBeat)")
            } else {
                let next = bars[0].second ?? (bars.count > 1 ? bars[1].first : bars[0].first)
                report.expect(vm.currentChord == bars[0].first && vm.nextChord == next,
                              "preview chords \(vm.currentChord)→\(vm.nextChord) contradict the chart \(bars.prefix(2).map { $0.label })")
            }
            report.expect(vm.loopNumber >= 1 && vm.barsUntilChordChange >= 0 && vm.barsUntilChordChange <= bars.count, "loop / hold counters out of range")
            report.expect(vm.barPositionCaption == "BAR \(vm.activeBarIndexInChart + 1) OF \(bars.count)", "bar caption contradicts the chart")
            let ahead = vm.lookahead
            report.expect(!ahead.title.isEmpty && (ahead.chord != nil || ahead.isHold), "lookahead has neither a chord nor a hold")
            report.expect(!vm.isAnticipatingChange || phase == .jamming, "anticipation glow outside a jam")
        }
        if let home = vm.homeChordRootPC {
            report.expect(ChordSymbol.parse(bars[0].first)?.rootPC == home, "home chord root contradicts bar 1")
            report.expect((0..<12).allSatisfy { !vm.homeRootName($0).isEmpty }, "a transpose key has no name")
        }
        if let preset = vm.activePreset {
            report.expect(preset.style == vm.style && preset.chords == trimmed && Int(preset.bpm) == Int(vm.bpm), "highlighted preset is not what is loaded")
        }
        report.expect(!vm.latencyLabel.isEmpty && !vm.latencyShortLabel.isEmpty && vm.latencyMs >= 0, "latency readout empty")
    }

    private func expectUnchanged(_ before: StudioSnapshot, _ what: String) {
        stats.guardedNoOps += 1
        report.expect(StudioSnapshot(vm) == before, "\(what) changed the studio while it must be a no-op")
    }

    private func enter(_ phase: StudioPhase) {
        vm.phase = phase
        switch phase {
        case .countingIn(let beat, _): vm.currentBeat = beat - 1
        case .jamming: vm.previewJamPosition(bar: 1, beat: 0)
        default: break
        }
    }

    /// The next phase the app itself could reach from here (see docs/STATE_CHARTS.md).
    private func advancePhase() {
        switch vm.phase {
        case .idle:
            enter(rng.pick([.starting, .starting, .calibrating(step: .warmup, beat: 0, total: 4), .soloMonitor]))
        case .starting:
            enter(.countingIn(beat: 1, total: 4))
        case .calibrating(let step, let beat, let total):
            let steps: [CalibrationStep] = [.warmup, .noise, .countIn, .tap, .done]
            if beat < total, rng.chance(0.6) { enter(.calibrating(step: step, beat: beat + 1, total: total)) }
            else if let i = steps.firstIndex(of: step), i + 1 < steps.count { enter(.calibrating(step: steps[i + 1], beat: 1, total: rng.int(4...8))) }
            else { reset() }
        case .countingIn(let beat, let total):
            enter(beat < total ? .countingIn(beat: beat + 1, total: total) : .jamming)
        case .jamming:
            vm.previewJamPosition(bar: rng.int(-2...200), beat: rng.int(-2...6))
        case .soloMonitor:
            reset()
        }
    }

    private func reset() {
        var expected = StudioSnapshot(vm)
        vm.stopJam(reason: rng.pick(["user_quit", "solo_monitor_stop", "ending_complete"]))
        stats.resets += 1
        expected.phase = .idle; expected.role = "READY"; expected.mode = "STANDBY"; expected.tier = 1
        expected.bar = 1; expected.beat = 0
        expected.chord = expected.bars.first?.first ?? expected.key
        expected.next = expected.bars.first?.second ?? (expected.bars.count > 1 ? expected.bars[1].first : expected.chord)
        report.expect(StudioSnapshot(vm) == expected, "Reset left stale stage state or lost a setting")
        report.expect(vm.rousseauVis.ribbons.isEmpty, "Reset left notes on the glow stage")
    }

    private func step() {
        let before = StudioSnapshot(vm)
        let idle = vm.phase == .idle
        let solo = vm.phase == .soloMonitor
        let active = JamStudioViewModel.patchLabels(for: vm.style).enumerated().filter { $0.element != "Standby" }.map { $0.offset }

        switch rng.int(100) {
        case 0..<7:
            let style = rng.pick(Studio.styles)
            report.note("selectStyle(\(style.rawValue))")
            vm.selectStyle(style)
            guard idle else { return expectUnchanged(before, "selectStyle") }
            let d = Studio.styleDefaults[style]
            report.expect(vm.style == style && vm.bpm == d?.bpm && vm.keyName == d?.key && vm.chordsText == d?.chords && vm.isChordTextValid,
                          "selectStyle(\(style.rawValue)) left \(vm.bpm) BPM, key \(vm.keyName), chart '\(vm.chordsText)'")
        case 7..<12:
            let preset = rng.pick(JamPreset.all)
            report.note("applyPreset(\(preset.name))")
            vm.applyPreset(preset)
            guard idle else { return expectUnchanged(before, "applyPreset") }
            report.expect(vm.style == preset.style && vm.bpm == preset.bpm && vm.keyName == preset.keyName && vm.chordsText == preset.chords,
                          "preset '\(preset.name)' not fully loaded")
            report.expect(vm.activePreset?.name == preset.name, "preset '\(preset.name)' loaded but '\(vm.activePreset?.name ?? "none")' is highlighted")
        case 12..<17:
            guard idle else { return advancePhase() }
            let key = rng.pick(Studio.keys)
            report.note("key=\(key)")
            vm.keyName = key
            report.expect(vm.keyName == key && vm.chordsText == before.chords && vm.style == before.style, "picking a key changed more than the key")
        case 17..<25:
            guard idle else { return advancePhase() }
            let text = rng.chance(0.15) ? rng.pick(["", "   "]) : Studio.chart(&rng)
            report.note("chart='\(text)'")
            vm.chordsText = text
            stats.chartEdits += 1
            report.expect(vm.isChordTextValid, "valid chart '\(text)' rejected")
        case 25..<29:
            guard idle else { return advancePhase() }
            let text = rng.pick(Studio.brokenCharts)
            guard ChordChart.parse(text) == nil else { return }
            report.note("chart='\(text)' (broken)")
            vm.chordsText = text
            stats.invalidCharts += 1
            report.expect(!vm.isChordTextValid && vm.chartBars == before.bars, "a broken chart replaced the last good bars")
        case 29..<36:
            let index = rng.int(-1...before.bars.count)
            let good = rng.chance(0.75)
            let tokens = good ? (rng.chance(0.3) ? [Studio.chord(&rng), Studio.chord(&rng)] : [Studio.chord(&rng)]) : [rng.pick(["H", "C D E", "", "Am ??"])]
            let label = tokens.joined(separator: " ")
            report.note("setBar(\(index), '\(label)')")
            vm.setBar(at: index, label: label)
            guard idle, good, before.bars.indices.contains(index) else { return expectUnchanged(before, "setBar") }
            stats.chartEdits += 1
            let bar = vm.chartBars.indices.contains(index) ? vm.chartBars[index] : nil
            let written = [bar?.first, bar?.second].compactMap { $0 }.map { ChordSymbol.parse($0) }
            report.expect(vm.isChordTextValid && vm.chartBars.count == before.bars.count && written == tokens.map { ChordSymbol.parse($0) },
                          "setBar(\(index), '\(label)') wrote '\(vm.chordsText)'")
        case 36..<41:
            let index = rng.int(-2...before.bars.count + 1)
            report.note("insertBar(\(index))")
            vm.insertBar(after: index)
            guard idle, before.bars.count < 64 else { return expectUnchanged(before, "insertBar") }
            stats.chartEdits += 1
            report.expect(vm.isChordTextValid && vm.chartBars.count == before.bars.count + 1, "insertBar(\(index)) wrote '\(vm.chordsText)'")
        case 41..<46:
            let index = rng.int(-1...before.bars.count)
            report.note("removeBar(\(index))")
            vm.removeBar(at: index)
            guard idle, before.bars.count > 1, before.bars.indices.contains(index) else { return expectUnchanged(before, "removeBar") }
            stats.chartEdits += 1
            var kept = before.bars.map { $0.label }
            kept.remove(at: index)
            report.expect(vm.isChordTextValid && vm.chartBars.map { $0.label } == kept, "removeBar(\(index)) wrote '\(vm.chordsText)'")
        case 46..<48:
            report.note("resetToBuiltInChanges")
            vm.resetToBuiltInChanges()
            guard idle else { return expectUnchanged(before, "resetToBuiltInChanges") }
            report.expect(vm.usesBuiltInChanges && vm.isChordTextValid, "built-in changes not restored")
        case 48..<55:
            let pc = rng.int(0...11)
            report.note("transpose(\(pc))")
            let home = vm.homeChordRootPC
            vm.transposeChart(toHomeRootPC: pc)
            guard idle, !before.chords.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, before.valid, let home, home != pc else {
                return expectUnchanged(before, "transposeChart")
            }
            stats.transposes += 1
            let shift = ((pc - home) % 12 + 12) % 12
            func chords(_ bars: [ChartBar]) -> [ChordSymbol?] { bars.flatMap { [$0.first, $0.second].compactMap { $0 } }.map { ChordSymbol.parse($0) } }
            let was = chords(before.bars), now = chords(vm.chartBars)
            report.expect(vm.isChordTextValid && vm.homeChordRootPC == pc && was.count == now.count && vm.chartBars.count == before.bars.count
                          && zip(was, now).allSatisfy { a, b in
                              guard let a, let b else { return false }
                              return b.rootPC == (a.rootPC + shift) % 12 && b.bassPC == (a.bassPC + shift) % 12 && b.quality == a.quality
                          }, "transpose '\(before.chords)' by +\(shift) gave '\(vm.chordsText)'")
            report.expect(vm.bpm == before.bpm && vm.style == before.style && vm.capoFret == before.capo, "transposing changed tempo, style or capo")
        case 55..<60:
            let delta = rng.pick([-50.0, -5, -1, 1, 5, 50])
            report.note("nudgeTempo(\(Int(delta)))")
            vm.nudgeTempo(by: delta)
            guard idle else { return expectUnchanged(before, "nudgeTempo") }
            report.expect(vm.bpm == max(60, min(180, (before.bpm + delta).rounded())), "nudgeTempo(\(delta)) from \(before.bpm) gave \(vm.bpm)")
        case 60..<66:
            report.note("cycleLens")
            vm.cycleLens()
            var expected = before
            if solo {
                expected.soloLens = before.soloLens == .piano ? .fretboard : .piano
            } else if idle || vm.phase == .jamming {
                let all = StageDisplayMode.allCases
                expected.lens = all[((all.firstIndex(of: before.lens) ?? 0) + 1) % all.count]
            }
            report.expect(StudioSnapshot(vm) == expected, "cycleLens in \(Studio.phaseName(vm.phase)) moved the wrong lens")
        case 66..<69:
            let lens = rng.pick(StageDisplayMode.allCases)
            report.note("lens=\(lens.rawValue)")
            vm.stageDisplayMode = lens
            var expected = before
            expected.lens = lens
            report.expect(StudioSnapshot(vm) == expected, "picking a stage lens changed something else")
        case 69..<72:
            let lens = rng.pick(SoloVisualizerMode.allCases)
            report.note("soloLens=\(lens.rawValue)")
            vm.soloVisualizer = lens
            var expected = before
            expected.soloLens = lens
            report.expect(StudioSnapshot(vm) == expected, "picking a solo lens changed something else")
        case 72..<78:
            let fret = rng.int(-3...12)
            report.note("capo=\(fret)")
            vm.capoFret = fret
            var expected = before
            expected.capo = min(7, max(0, fret))
            report.expect(StudioSnapshot(vm) == expected, "capo \(fret) changed the chart, the band or left the 0...7 range")
        case 78..<81:
            report.note("toggleCouchMode")
            vm.toggleCouchMode()
            var expected = before
            if idle || solo { expected.couch.toggle() }
            report.expect(StudioSnapshot(vm) == expected, "Couch Mode toggle contradicts phase \(Studio.phaseName(vm.phase))")
        case 81..<84:
            guard !solo else { return advancePhase() }   // in Solo Glow this restarts the take on real audio hardware
            report.note("toggleRecording")
            vm.toggleRecording()
            var expected = before
            if idle { expected.record.toggle() }
            report.expect(StudioSnapshot(vm) == expected, "Rec toggle contradicts phase \(Studio.phaseName(vm.phase))")
        case 84..<89:
            let player = rng.int(-1...6)
            report.note("toggleMute(\(player))")
            vm.toggleMute(player: player)
            var expected = before
            if active.contains(player) { expected.mutes[player].toggle() }
            report.expect(StudioSnapshot(vm) == expected, "mute on player \(player) (line-up \(active)) changed the wrong chair")
        case 89..<94:
            let player = rng.int(-1...6)
            report.note("toggleSolo(\(player))")
            vm.toggleSolo(player: player)
            var expected = before
            if active.contains(player) { expected.solos.formSymmetricDifference([player]) }
            report.expect(StudioSnapshot(vm) == expected, "solo on player \(player) (line-up \(active)) changed the wrong chair")
        case 94..<95:
            report.note("showDiagrams.toggle")
            vm.showDiagrams.toggle()
        case 95..<98:
            report.note("advancePhase from \(Studio.phaseName(vm.phase))")
            advancePhase()
        default:
            report.note("Reset from \(Studio.phaseName(vm.phase))")
            reset()
        }
    }

    func run(ops: Int) {
        checkInvariants(vm)
        for _ in 0..<ops {
            step()
            stats.ops += 1
            checkInvariants(vm)
        }
        report.note("Reset (end of sequence)")
        reset()
        checkInvariants(vm)

        // Quit and relaunch: every saved setting comes back, and the relaunched studio is just as coherent.
        let saved = StudioSnapshot(vm)
        let relaunched = JamStudioViewModel()
        let restored = StudioSnapshot(relaunched)
        stats.restores += 1
        report.note("relaunch")
        report.expect(restored.style == saved.style && restored.bpm == saved.bpm && restored.key == saved.key && restored.chords == saved.chords
                      && restored.record == saved.record && restored.diagrams == saved.diagrams && restored.capo == saved.capo
                      && restored.lens == saved.lens && restored.soloLens == saved.soloLens,
                      "relaunch lost a setting: saved \(saved.style.rawValue)/\(saved.bpm)/\(saved.key)/'\(saved.chords)'/capo \(saved.capo), got \(restored.style.rawValue)/\(restored.bpm)/\(restored.key)/'\(restored.chords)'/capo \(restored.capo)")
        report.expect(restored.phase == .idle && restored.mutes == [false, false, false, false, false] && restored.solos.isEmpty,
                      "relaunch did not start idle with a clean mixer")
        checkInvariants(relaunched)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.001))
    }
}

@MainActor
func runStudioProperties(report: Report, seed: UInt64, sequences: Int) -> StudioStats {
    var stats = StudioStats()
    for i in 0..<sequences {
        let s = seed &+ 0x51ED &+ UInt64(i) &* 104_729
        var rng = PropertyRNG(seed: s)
        report.context = "studio sequence \(i) (seed \(s))"
        report.trace = []
        let harness = StudioHarness(report: report, rng: rng, stats: stats)
        harness.run(ops: rng.int(40...80))
        stats = harness.stats
        stats.sequences += 1
    }
    return stats
}

@main
struct GUIPropertyTests {
    @MainActor
    static func main() {
        let args = CommandLine.arguments
        let seed = args.count > 1 ? UInt64(args[1]) ?? 20_260_601 : 20_260_601
        let sequences = args.count > 2 ? max(1, Int(args[2]) ?? 320) : 320
        guard ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] != nil else {
            print("refusing to run in the real home folder: the view model scans ~/Documents/FretPositiveSessions on launch.")
            print("run it through ./scripts/verify.sh, or set CFFIXED_USER_HOME to an empty temp dir.")
            exit(2)
        }
        _ = NSApplication.shared
        let started = Date()
        let report = Report()

        let m = runMapperProperties(report: report, seed: seed, sequences: sequences)
        let mapperFailed = report.failed
        print("[\(mapperFailed == 0 ? "PASS" : "FAIL")] G1. GuitarFingeringMapper: one note per string, frets inside capo...\(GuitarFingeringMapper.maxFret) (⊂ 0...22), no teleport after the strum window")
        print("        \(m.sequences) seeded sequences, \(m.syncs) frames, \(m.notes) notes (\(m.strums) strums, \(m.bursts) unplayable bursts, \(m.lateArrivals) late arrivals), "
              + "capos \(m.capos.sorted()), frets \(m.frets.min() ?? 0)...\(m.frets.max() ?? 0), up to \(m.maxRinging) strings ringing")
        print("        \(m.revoiced) in-window re-voicings, \(m.settledChecks) settled-gem checks with no move, \(m.handoffs) string hand-offs, \(m.folded) octave-folded gems, \(m.capoChanges) capo moves, fingerprint \(String(m.fingerprint, radix: 16))")

        let s = runStudioProperties(report: report, seed: seed, sequences: sequences)
        print("[\(report.failed == mapperFailed ? "PASS" : "FAIL")] G2. JamStudioViewModel: no contradictory UI state across Idle/Style/Lens/Capo/Couch/Rec/Mute/Solo/Chart/Reset")
        print("        \(s.sequences) seeded sequences, \(s.ops) operations, \(s.guardedNoOps) guarded no-ops, \(s.resets) resets, \(s.restores) relaunches, "
              + "\(s.chartEdits) chart edits, \(s.transposes) transposes, \(s.invalidCharts) broken charts")
        print("        phases \(s.phases.sorted()), styles \(s.styles.sorted()), lenses \(s.lenses.sorted()), capos \(s.capos.sorted())")

        for k in Studio.preferenceKeys { UserDefaults.standard.removeObject(forKey: k) }
        UserDefaults.standard.removePersistentDomain(forName: ProcessInfo.processInfo.processName)
        UserDefaults.standard.synchronize()

        for message in report.messages { print("  ✗ \(message)") }
        for (kind, count) in report.kinds.sorted(by: { $0.value > $1.value }).prefix(8) { print("  \(count) × \(kind)") }
        let elapsed = String(format: "%.1f", Date().timeIntervalSince(started))
        if report.failed == 0 {
            print("GUI property tests: ALL PASSED (\(report.checks) checks, seed \(seed), \(elapsed) s)")
            exit(0)
        }
        print("GUI property tests: \(report.failed) of \(report.checks) checks FAILED (seed \(seed), \(elapsed) s)")
        exit(1)
    }
}
