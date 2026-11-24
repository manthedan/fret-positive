import SwiftUI
import AppKit

// Offscreen design-time renderer for the LiveJam stage (no window, no audio, no mic).
// usage: snapshot <outDir> [width height] [verifyDir]
//
// Build (from the repo root) against the app's own sources — everything build_app.sh compiles except
// LiveJamApp.swift, whose @main this file replaces:
//
//   swiftc -O -parse-as-library -framework SwiftUI -framework AppKit -framework AVFoundation \
//     -framework CoreAudio -framework AudioToolbox -framework Accelerate -framework UniformTypeIdentifiers \
//     live_jam/{StateMachines,ChordChart,StudioDrumRack,LiveMusicalEar,JITMPECore,PolyphonicGuitarTracker,LiveBandBrain,AudioEngine}.swift \
//     live_jam/gui/{StageSignal,StageTheme,ChordShapes,RousseauStageView,FretboardGlowView,StageViews,ChartViews,DeckViews,JamStudioViewModel,JamStudioView}.swift \
//     research/hillclimb_benchmarks/SnapshotMain.swift -o /tmp/livejam_snapshot
//
// Every note scene freezes the glow clock (`RousseauVisualizerState.previewHostTime`), so ribbons, sparks,
// gems and vibrating strings land on exactly the same frame however long the render takes.

@main
struct SnapshotTool {
    @MainActor
    static func render(_ vm: JamStudioViewModel, _ name: String, _ outDir: String, _ w: CGFloat, _ h: CGFloat) {
        let view = JamStudioView(vm: vm)
            .frame(width: w, height: h)
            .environment(\.colorScheme, .dark)
        let r = ImageRenderer(content: view)
        r.scale = 2
        r.proposedSize = ProposedViewSize(width: w, height: h)
        guard let img = r.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            print("FAILED \(name)"); return
        }
        let url = URL(fileURLWithPath: outDir).appendingPathComponent("\(name).png")
        try? png.write(to: url)
        print("wrote \(url.path)")
    }

    /// Renders through a real (never shown) window instead of `ImageRenderer`, which draws AppKit-backed
    /// containers such as `ScrollView` blank. `between` runs after the first layout, so a scene can change
    /// state the way a running jam would (e.g. advance the bar and let the chart scroll to it).
    @MainActor
    static func renderHosted(_ vm: JamStudioViewModel, _ name: String, _ outDir: String, _ w: CGFloat, _ h: CGFloat, between: () -> Void = {}) {
        let host = NSHostingView(rootView: JamStudioView(vm: vm).frame(width: w, height: h).environment(\.colorScheme, .dark))
        host.frame = NSRect(x: 0, y: 0, width: w, height: h)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        between()
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { print("FAILED \(name)"); return }
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { print("FAILED \(name)"); return }
        let url = URL(fileURLWithPath: outDir).appendingPathComponent("\(name).png")
        try? png.write(to: url)
        print("wrote \(url.path)")
    }

    @MainActor
    static func jamFrame(bar: Int, beat: Double, mic: Double = 0.55, role: Int = 1, energy: Double = 0.7) -> StageSignal.Frame {
        var f = StageSignal.Frame()
        f.clock = .live
        f.barIdx = bar
        f.beatInBar = beat
        f.beatPulse = exp(-((beat - floor(beat)) * 0.47) / 0.15)
        f.isDownbeat = Int(beat) == 0
        f.mic = mic
        f.role = role
        f.lead = role == 2 ? 1.0 : 0.0
        f.energy = energy
        f.pulses = [0.9, 0.5, 0.7, 0.2, 0.35]
        f.ripples = [StageSignal.Ripple(age: 0.12, strength: 0.8), StageSignal.Ripple(age: 0.5, strength: 0.6)]
        return f
    }

    @MainActor
    static func seedPiano(_ vm: JamStudioViewModel, chord: String, held: [Int], history: [(Int, Double, Double)]) {
        let vis = vm.rousseauVis
        let now = ProcessInfo.processInfo.systemUptime
        vis.previewHostTime = now
        for (i, h) in history.enumerated() {
            vis.ribbons.append(RisingGuitarRibbon(voiceID: UInt64(1000 + i), midi: h.0, onsetHostSec: now - h.1, releaseHostSec: now - h.2, velocity: 0.8))
        }
        var evs: [GuitarVisualEvent] = []
        for (i, m) in held.enumerated() {
            evs.append(GuitarVisualEvent(commitTimeSec: 10.0, kind: .noteOn(voiceID: UInt64(i + 1), midi: m, onsetTimeSec: 10.0 - 0.35 - Double(i) * 0.02, velocity: 0.85, confidence: 0.9)))
        }
        evs.append(GuitarVisualEvent(commitTimeSec: 10.0, kind: .chordUpdate(label: chord)))
        evs.append(GuitarVisualEvent(commitTimeSec: 10.0, kind: .onsetPulse(strength: 0.9)))
        vis.ingest(events: evs, jamStartHostSec: now - 10.0)
        // backdate held ribbons so they have visible length
        for i in vis.ribbons.indices where vis.ribbons[i].releaseHostSec == nil {
            let r = vis.ribbons[i]
            vis.ribbons[i] = RisingGuitarRibbon(voiceID: r.voiceID, midi: r.midi, onsetHostSec: now - 0.42 - Double(i % 4) * 0.03, releaseHostSec: nil, velocity: r.velocity)
        }
        vis.lastHorizonPulseHost = now - 0.02
        // Velocity sparks: `ingest` throws random embers, a frozen frame wants the same shower every run.
        vis.seedPreviewSparks(at: now)
    }

    /// One plucked note: seconds before "now" it started, seconds before "now" it stopped (nil = ringing).
    typealias Pluck = (id: UInt64, midi: Int, on: Double, off: Double?, vel: Double)

    /// Seeds a guitar performance exactly as the tracker would have delivered it: finished notes as
    /// released ribbons, ringing notes through `ingest` (so the header's hero label and voicing are real),
    /// then pins every onset to the acoustic time asked for and freezes the glow clock on this instant.
    @MainActor
    static func seedGuitar(_ vm: JamStudioViewModel, chord: String?, plucks: [Pluck], pulseAge: Double = 0.035) {
        let vis = vm.rousseauVis
        let now = ProcessInfo.processInfo.systemUptime
        vis.previewHostTime = now
        for p in plucks {
            guard let off = p.off else { continue }
            vis.ribbons.append(RisingGuitarRibbon(voiceID: p.id, midi: p.midi, onsetHostSec: now - p.on, releaseHostSec: now - off, velocity: p.vel))
        }
        let held = plucks.filter { $0.off == nil }
        var evs = held.map {
            GuitarVisualEvent(commitTimeSec: 10.0, kind: .noteOn(voiceID: $0.id, midi: $0.midi, onsetTimeSec: 10.0 - $0.on, velocity: $0.vel, confidence: 0.9))
        }
        if let chord = chord { evs.append(GuitarVisualEvent(commitTimeSec: 10.0, kind: .chordUpdate(label: chord))) }
        evs.append(GuitarVisualEvent(commitTimeSec: 10.0, kind: .onsetPulse(strength: 0.9)))
        vis.ingest(events: evs, jamStartHostSec: now - 10.0)
        for i in vis.ribbons.indices where vis.ribbons[i].releaseHostSec == nil {
            guard let p = held.first(where: { $0.id == vis.ribbons[i].voiceID }) else { continue }
            vis.ribbons[i] = RisingGuitarRibbon(voiceID: p.id, midi: p.midi, onsetHostSec: now - p.on, releaseHostSec: nil, velocity: p.vel)
            vis.keyState[p.midi] = (onsetHost: now - p.on, releaseHost: nil, velocity: p.vel)
        }
        vis.particles.removeAll()   // the piano's embers are random; a frozen frame keeps only what is derived
        vis.lastHorizonPulseHost = now - pulseAge
        vis.lastHorizonPulseStrength = 0.9
    }

    /// Fingerpicked D major: three passes of D3 → A3 → D4 → F♯4 in 134 ms sixteenths. Each string rings
    /// until it is plucked again; the last pass is still sounding.
    static func dArpeggio() -> [Pluck] {
        let pitches = [50, 57, 62, 66]
        let vels = [0.80, 0.72, 0.86, 0.92]
        let step = 0.134
        var out: [Pluck] = []
        for pass in 0..<3 {
            for (i, midi) in pitches.enumerated() {
                let on = 1.50 - Double(pass * 4 + i) * step
                let off: Double? = pass < 2 ? on - 4 * step + 0.008 : nil
                out.append((id: UInt64(out.count + 1), midi: midi, on: on, off: off, vel: vels[i] - (pass == 0 ? 0.08 : 0)))
            }
        }
        return out
    }

    /// A descending lead E5 → D5 → C5 down the high E string (frets 12 → 10 → 8) landing on a strummed
    /// 5th-position Am7 barre (5-7-5-5-5-5) that is ringing now.
    static func leadIntoAm7Barre() -> [Pluck] {
        var out: [Pluck] = [
            (id: 1, midi: 76, on: 1.42, off: 1.17, vel: 0.84),
            (id: 2, midi: 74, on: 1.16, off: 0.91, vel: 0.80),
            (id: 3, midi: 72, on: 0.90, off: 0.64, vel: 0.88),
        ]
        for (i, midi) in [45, 52, 55, 60, 64, 69].enumerated() {   // A2 E3 G3 C4 E4 A4
            out.append((id: UInt64(10 + i), midi: midi, on: 0.60 - Double(i) * 0.011, off: nil, vel: 0.80 + Double(i) * 0.025))
        }
        return out
    }

    /// The fingering the Fretboard lens will draw for the seeded scene (the same mapper, the same replay).
    @MainActor
    static func describeFingering(_ vm: JamStudioViewModel, _ title: String) {
        let vis = vm.rousseauVis
        let mapper = GuitarFingeringMapper()
        mapper.sync(ribbons: vis.ribbons, now: vis.hostTime)
        let names = FretboardPalette.stringNames
        let parts = vis.ribbons.sorted { $0.onsetHostSec < $1.onsetHostSec }.map { r -> String in
            let pos = mapper.position(for: r.voiceID).map { "\(names[$0.string])\($0.fret)" } ?? "—"
            return "\(RousseauVisualizerState.midiNoteName(r.midi))→\(pos)\(r.releaseHostSec == nil ? "*" : "")"
        }
        print("\(title): \(parts.joined(separator: " "))  | zone \(mapper.neckZone(at: vis.hostTime)?.label ?? "—")  (* = ringing)")
    }

    @MainActor
    static func main() {
        let args = CommandLine.arguments
        let outDir = args.count > 1 ? args[1] : "."
        let w: CGFloat = args.count > 3 ? CGFloat(Double(args[2]) ?? 1320) : 1320
        let h: CGFloat = args.count > 3 ? CGFloat(Double(args[3]) ?? 860) : 860
        func freshVM() -> JamStudioViewModel {
            for k in ["lj.style", "lj.bpm", "lj.key", "lj.chords", "lj.record", "lj.diagrams", "lj.lens", "lj.sololens", "lj.mix", "lj.capo"] {
                UserDefaults.standard.removeObject(forKey: k)
            }
            return JamStudioViewModel()
        }

        /// One coherent audio route per scene (never trusts whatever this Mac happens to be plugged into).
        /// Latency is left to the app: uncalibrated routes must show their own estimate (BT ≈ 145 ms).
        func route(_ vm: JamStudioViewModel, airpods: Bool = false, speakers: Bool = false, interface: Bool = false, calibratedMs: Double? = nil) {
            vm.hasCalibrated = false
            if airpods {
                vm.outputDeviceName = "Dan’s AirPods Pro"; vm.isBluetooth = true
                vm.resolvedInputName = "MacBook Pro Microphone"; vm.avoidedBluetoothMicName = "Dan’s AirPods Pro"
            } else if interface {
                vm.outputDeviceName = "Scarlett 2i2 USB"; vm.isBluetooth = false
                vm.resolvedInputName = "Scarlett 2i2 USB"; vm.avoidedBluetoothMicName = nil
            } else {
                vm.outputDeviceName = "MacBook Pro Speakers"; vm.isBluetooth = false
                vm.resolvedInputName = "MacBook Pro Microphone"; vm.avoidedBluetoothMicName = nil
            }
            vm.couchMode = speakers || (!airpods && !interface)
            if let ms = calibratedMs {
                vm.calibratedOffsetSec = ms / 1000.0
                vm.hasCalibrated = true
            } else {
                // Mirrors refreshOutputDevice(): an uncalibrated route carries its own default.
                vm.calibratedOffsetSec = vm.routeDefaultOffsetSec
            }
        }
        /// The stage at rest: parked on beat 1, nothing mid-sweep, only the slow breath.
        func idleFrame() -> StageSignal.Frame {
            var f = StageSignal.Frame(); f.clock = .idle; f.beatInBar = 0; f.beatPulse = 0
            return f
        }
        func popover(_ vm: JamStudioViewModel, _ name: String, _ dir: String) {
            let r = ImageRenderer(content: AudioRoutePopover(vm: vm, close: {}).environment(\.colorScheme, .dark))
            r.scale = 2
            if let img = r.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) {
                let url = URL(fileURLWithPath: dir).appendingPathComponent("\(name).png")
                try? png.write(to: url)
                print("wrote \(url.path)")
            }
        }

        // 1) Idle · Orchestra · Stage — calm on beat 1, AirPods uncalibrated (~145 ms), Rec Armed, no Couch pill
        do {
            let vm = freshVM()
            vm.selectStyle(.orchestra)
            route(vm, airpods: true)
            vm.signal.setPreviewFrame(idleFrame(), bpm: vm.bpm)
            render(vm, "01_idle_orchestra_stage", outDir, w, h)
        }
        // 2) Jamming · Orchestra · Stage (bar 5) — AirPods, calibrated 24 ms, recording live,
        //    five channel strips with M / S keys and live activity meters
        do {
            let vm = freshVM()
            vm.selectStyle(.orchestra)
            route(vm, airpods: true, calibratedMs: 24)
            vm.phase = .jamming; vm.previewJamPosition(bar: 5, beat: 0)
            vm.bandMode = "GROOVE"; vm.bandTier = 2; vm.playerRole = "COMPING"
            vm.bandReason = "Strings & French horns blooming under your strum"
            vm.signal.setPreviewFrame(jamFrame(bar: 4, beat: 0.25), bpm: vm.bpm)
            render(vm, "02_jam_orchestra_stage", outDir, w, h)
        }
        // 3) Jamming · Funk · Piano lens (bar 6, beat 3) — speakers + Couch, Keys muted
        do {
            let vm = freshVM()
            vm.style = .funk   // direct style set must still sync patch labels
            vm.bpm = 115; vm.chordsText = "Am7 | D7"
            vm.stageDisplayMode = .rousseau
            route(vm, speakers: true)
            vm.phase = .jamming; vm.previewJamPosition(bar: 6, beat: 2)
            vm.bandMode = "LICK_ANSWER"; vm.bandTier = 3
            vm.bandReason = "Horns answered your lick"
            vm.keysMuted = true
            vm.signal.setPreviewFrame(jamFrame(bar: 5, beat: 2.2, role: 2), bpm: vm.bpm)
            seedPiano(vm, chord: "D7", held: [50, 57, 60, 66], history: [(45, 2.3, 1.7), (52, 2.2, 1.6), (55, 2.1, 1.5), (60, 1.9, 1.3), (64, 1.4, 1.0), (62, 1.05, 0.8), (61, 0.9, 0.62), (57, 1.5, 1.2)])
            render(vm, "03_jam_funk_piano", outDir, w, h)
        }
        // 4) Jamming · Funk · Fretboard lens (bar 5, beat 2) — a lead run down the high E landing on a
        //    ringing 5th-position Am7 barre: six vibrating strings, six gems, ribbons still rising
        do {
            let vm = freshVM()
            vm.style = .funk
            vm.bpm = 115; vm.chordsText = "Am7 | D7"
            vm.stageDisplayMode = .fretboard
            route(vm, interface: true, calibratedMs: 11)
            vm.phase = .jamming; vm.previewJamPosition(bar: 5, beat: 1)
            vm.bandMode = "GROOVE"; vm.bandTier = 2
            vm.bandReason = "Rhodes and bass locked under your Am7"
            vm.signal.setPreviewFrame(jamFrame(bar: 4, beat: 1.3, mic: 0.7), bpm: vm.bpm)
            seedGuitar(vm, chord: "Am7", plucks: leadIntoAm7Barre(), pulseAge: 0.09)
            describeFingering(vm, "04 fingering")
            render(vm, "04_jam_funk_fretboard", outDir, w, h)
        }
        // 5) Solo Glow · Piano — AirPods (~145 ms), recording a dry take, ONE mic meter (in the footer)
        do {
            let vm = freshVM()
            vm.selectStyle(.orchestra)
            route(vm, airpods: true)
            vm.phase = .soloMonitor
            vm.soloVisualizer = .piano
            var f = StageSignal.Frame(); f.clock = .solo; f.mic = 0.62; f.energy = 0.26
            vm.signal.setPreviewFrame(f, bpm: vm.bpm)
            seedPiano(vm, chord: "D", held: [50, 57, 62, 66], history: [(45, 2.5, 1.9), (52, 2.35, 1.75), (57, 2.2, 1.6), (60, 2.05, 1.5), (64, 1.9, 1.35), (59, 1.3, 0.95), (55, 1.15, 0.85), (62, 1.0, 0.75), (67, 0.9, 0.62), (43, 1.6, 0.7), (70, 0.8, 0.55)])
            // One pass of the loop already heard; the D sounding now is the loop coming round again.
            vm.rousseauVis.seedRecentChords(["D", "A", "Bm", "G"])
            render(vm, "05_solo_piano", outDir, w, h)
        }
        // 6) Solo Glow · Fretboard — a fingerpicked open D still ringing over its own arpeggio ribbons;
        //    the footer holds the single mic meter and the Piano | Fretboard toggle
        do {
            let vm = freshVM()
            vm.selectStyle(.orchestra)
            route(vm, airpods: true)
            vm.phase = .soloMonitor
            vm.soloVisualizer = .fretboard
            var f = StageSignal.Frame(); f.clock = .solo; f.mic = 0.58; f.energy = 0.26
            vm.signal.setPreviewFrame(f, bpm: vm.bpm)
            seedGuitar(vm, chord: "D", plucks: dArpeggio())
            vm.rousseauVis.seedRecentChords(["D", "A", "Bm", "G"])
            describeFingering(vm, "06 fingering")
            render(vm, "06_solo_fretboard", outDir, w, h)
        }
        // 7) Idle · Blues (12-bar built-in) · Stage — three rows of four bars, HOLD · n BARS → the next change
        do {
            let vm = freshVM()
            vm.selectStyle(.blues)
            route(vm, speakers: true)
            vm.signal.setPreviewFrame(idleFrame(), bpm: vm.bpm)
            print("07 blues lookahead: '\(vm.lookahead.title)' → \(vm.lookahead.chord ?? "—") · holds \(vm.barsUntilChordChange) bars · chart \(vm.chartBars.count) bars")
            render(vm, "07_idle_blues_stage", outDir, w, h)
        }
        // 8) Jamming · Neo-Soul · long chords — split bar on beat 4: B7 sounding, NEXT → Em9, Breakdown latched
        do {
            let vm = freshVM()
            vm.selectStyle(.neosoul)
            vm.chordsText = "Cmaj7#11 | F#m7b5 B7 | Em9 | A13"
            route(vm, interface: true)
            vm.phase = .jamming; vm.previewJamPosition(bar: 14, beat: 3)
            vm.bandMode = "BREAKDOWN"; vm.bandTier = 1; vm.bandReason = JamStudioViewModel.breakdownNarration
            vm.signal.setPreviewFrame(jamFrame(bar: 13, beat: 3.4, mic: 0.8, role: 2, energy: 1.0), bpm: vm.bpm)
            render(vm, "08_jam_neosoul_splitbar", outDir, w, h)
        }
        // 9) Idle · Funk · Fretboard lens — the neck at rest with the chart's first chord ghosted on it
        do {
            let vm = freshVM()
            vm.selectStyle(.funk)
            vm.stageDisplayMode = .fretboard
            route(vm, speakers: true)
            vm.signal.setPreviewFrame(idleFrame(), bpm: vm.bpm)
            vm.rousseauVis.previewHostTime = ProcessInfo.processInfo.systemUptime
            render(vm, "09_idle_funk_fretboard", outDir, w, h)
        }
        // 10) Jamming · Funk · Stage at peak glow (contrast stress), Horns muted — the engine still says
        //     "the whole band", the caption only credits who is sounding — and Rec Off
        do {
            let vm = freshVM()
            vm.selectStyle(.funk)
            route(vm, interface: true, calibratedMs: 11)
            vm.recordSession = false
            vm.phase = .jamming; vm.previewJamPosition(bar: 9, beat: 1)
            vm.bandMode = "SLAM_IN"; vm.bandTier = 3; vm.bandReason = "Slam! The whole band is back in"
            vm.hornsMuted = true
            var f = jamFrame(bar: 8, beat: 1.1, mic: 1.0, role: 1, energy: 1.0)
            f.moment = .slam; f.momentAge = 0.05
            vm.signal.setPreviewFrame(f, bpm: vm.bpm)
            print("10 stem-aware caption: '\(vm.bandReason)' → '\(vm.stemAwareNarration(vm.bandReason))'")
            render(vm, "10_jam_funk_peak", outDir, w, h)
            UserDefaults.standard.removeObject(forKey: "lj.record")
        }
        // 11) Count-in · Stage — ENTRY · <first chord> on the left, the next change dimmed on the right
        do {
            let vm = freshVM()
            vm.selectStyle(.orchestra)
            route(vm, airpods: true, calibratedMs: 24)
            vm.phase = .countingIn(beat: 3, total: 4); vm.currentBeat = 2
            var f = StageSignal.Frame(); f.clock = .steps; f.stepIndex = 2; f.beatInBar = 2.2; f.beatPulse = 0.6
            vm.signal.setPreviewFrame(f, bpm: vm.bpm)
            render(vm, "11_countin_stage", outDir, w, h)
        }
        // 12) Shortcuts sheet (one [P] row, deep scrim) over the Stage lens, grips off
        do {
            let vm = freshVM()
            vm.selectStyle(.neosoul)
            route(vm, speakers: true)
            vm.showDiagrams = false
            vm.showShortcuts = true
            render(vm, "12_shortcuts", outDir, w, h)
        }
        // 13) Audio route popover (standalone) — MacBook speakers: Input Level riding a mic test,
        //     Sound Settings ↗ beside SYSTEM OUTPUT, Speaker-Bleed Guard (Couch Mode) on
        do {
            let vm = freshVM()
            route(vm, speakers: true)
            vm.previewMicTest()
            var f = StageSignal.Frame(); f.clock = .idle; f.mic = 0.64
            vm.signal.setPreviewFrame(f, bpm: vm.bpm)
            popover(vm, "13_route_popover", outDir)
        }
        // 14) Idle · Orchestra · Stage with a capo on fret 2 — the band stays in concert D, the grip is
        //     the C shape your hand plays, and CAPO 2 rides the grip flank and the Key tile
        do {
            let vm = freshVM()
            vm.selectStyle(.orchestra)
            route(vm, airpods: true, calibratedMs: 24)
            vm.capoFret = 2
            vm.signal.setPreviewFrame(idleFrame(), bpm: vm.bpm)
            print("14 capo 2: concert \(vm.currentChord) → grip \(vm.displayChordForGrip(vm.currentChord)) · \(vm.capoShapeCaption(for: vm.currentChord) ?? "—") · \(vm.capoBadge ?? "—")")
            render(vm, "14_idle_capo2_stage", outDir, w, h)
            UserDefaults.standard.removeObject(forKey: "lj.capo")
        }

        // Verification-only extras (not part of the council set): `snapshot <outDir> <w> <h> <verifyDir>`
        if args.count > 4 {
            let vdir = args[4]
            // a) The Bluetooth bug itself: ONLY isBluetooth flips, exactly like Round 1's scene did.
            do {
                let vm = freshVM()
                vm.hasCalibrated = false; vm.isBluetooth = false; vm.calibratedOffsetSec = 0.015
                vm.outputDeviceName = "Dan’s AirPods Pro"; vm.isBluetooth = true
                print("BT-only flip → capsule '\(vm.latencyShortLabel)' · popover '\(vm.latencyLabel)' · engine offset \(Int((vm.calibratedOffsetSec * 1000).rounded())) ms")
                vm.calibratedOffsetSec = 0.015   // even a stale stored value can't leak into the read-out
                print("stale 15 ms stored → capsule '\(vm.latencyShortLabel)' · popover '\(vm.latencyLabel)'")
            }
            // b) Popover, calibrated
            do {
                let vm = freshVM()
                route(vm, airpods: true, calibratedMs: 24)
                popover(vm, "v_popover_calibrated", vdir)
            }
            // c) Popover, wired + speakers
            do {
                let vm = freshVM()
                route(vm, speakers: true)
                popover(vm, "v_popover_speakers", vdir)
            }
            // d) Split bar, FIRST half (beat 2): F#m7b5 lit, NEXT → B7 anticipating, Shared Ending latched
            do {
                let vm = freshVM()
                vm.selectStyle(.neosoul)
                vm.chordsText = "Cmaj7#11 | F#m7b5 B7 | Em9 | A13"
                route(vm, interface: true)
                vm.phase = .jamming; vm.previewJamPosition(bar: 14, beat: 1)
                vm.bandMode = "ENDING"; vm.bandTier = 2; vm.bandReason = "Shared ending — land it together"
                vm.signal.setPreviewFrame(jamFrame(bar: 13, beat: 1.3, mic: 0.5, role: 1, energy: 0.6), bpm: vm.bpm)
                print("split first half → hero \(vm.currentChord) · next \(vm.nextChord) · anticipating \(vm.isAnticipatingChange)")
                render(vm, "v_split_first_half", vdir, w, h)
                vm.previewJamPosition(bar: 14, beat: 3)
                print("split second half → hero \(vm.currentChord) · next \(vm.nextChord) · anticipating \(vm.isAnticipatingChange)")
            }
            // e) Piano Glow with a long split-bar chart (lockup stress)
            do {
                let vm = freshVM()
                vm.selectStyle(.neosoul)
                vm.chordsText = "Cmaj7#11 | F#m7b5 B7 | Em9 | D/F#"
                vm.stageDisplayMode = .rousseau
                route(vm, airpods: true, calibratedMs: 24)
                vm.phase = .jamming; vm.previewJamPosition(bar: 2, beat: 1)
                vm.bandMode = "GROOVE"; vm.bandTier = 2; vm.bandReason = "Rhodes laying back behind your comping"
                vm.signal.setPreviewFrame(jamFrame(bar: 1, beat: 1.2), bpm: vm.bpm)
                seedPiano(vm, chord: "F#m7b5", held: [54, 57, 60, 64], history: [(45, 2.3, 1.7), (52, 2.2, 1.6), (60, 1.9, 1.3), (64, 1.4, 1.0)])
                render(vm, "v_piano_long_chords", vdir, w, h)
            }
            // f) Narrowest window (1040 × 700) and a wide one (1560 × 940): centring + capsule step-down
            do {
                let vm = freshVM()
                vm.selectStyle(.funk)
                route(vm, airpods: true)
                render(vm, "v_idle_min_window", vdir, 1040, 700)
                render(vm, "v_idle_wide_window", vdir, 1560, 940)
                vm.phase = .soloMonitor
                var f = StageSignal.Frame(); f.clock = .solo; f.mic = 0.4
                vm.signal.setPreviewFrame(f, bpm: vm.bpm)
                vm.recordSession = false
                render(vm, "v_solo_min_window", vdir, 1040, 700)
                UserDefaults.standard.removeObject(forKey: "lj.record")
            }
            // g) Transposition + Built-in visibility (pure view-model checks)
            do {
                let vm = freshVM()
                vm.selectStyle(.orchestra)
                print("orchestra default chart matches built-in: \(vm.chartMatchesBuiltIn)  [\(vm.chordsText)]")
                vm.chordsText = "D | A/C# | Bm7 | F#m7b5 B7 | % | G"
                print("custom chart matches built-in: \(vm.chartMatchesBuiltIn)")
                vm.transposeChart(toHomeRootPC: 4)
                print("transposed D→E: \(vm.chordsText)")
                vm.transposeChart(toHomeRootPC: 2)
                print("transposed back E→D: \(vm.chordsText)")
                for st in [JamStyle.orchestra, .funk, .blues, .neosoul] {
                    vm.selectStyle(st)
                    print("\(st.rawValue): buses \(vm.activePlayerIndices) · default chart matches built-in \(vm.chartMatchesBuiltIn) [\(vm.chordsText)]")
                }
            }
            // h) Long custom chart (16 bars) idle, grips off, error banner
            do {
                let vm = freshVM()
                vm.selectStyle(.orchestra)
                route(vm, speakers: true)
                vm.chordsText = "D | A/C# | Bm | G | D | A | G | A | Em | G | D | A | Bm | G | A | D"
                vm.showDiagrams = false
                vm.errorBanner = "Could not detect chords: Unsupported audio channel format."
                render(vm, "v_long_chart_idle", vdir, w, h)
            }
            // h2) 16-bar chart jamming on bar 14 (the phrase rows scroll with you), Drums soloed
            do {
                let vm = freshVM()
                vm.selectStyle(.orchestra)
                route(vm, interface: true, calibratedMs: 11)
                vm.chordsText = "D | A/C# | Bm | G | D | A | G | A | Em | G | D | A | Bm | G | A | D"
                vm.phase = .jamming; vm.previewJamPosition(bar: 14, beat: 1)
                vm.bandMode = "GROOVE"; vm.bandTier = 2; vm.bandReason = "Strings & French horns blooming under your strum"
                vm.toggleSolo(player: 0)
                vm.signal.setPreviewFrame(jamFrame(bar: 13, beat: 1.2), bpm: vm.bpm)
                print("h2 solo: silenced \((0..<5).filter { vm.isSilenced(player: $0) }) · caption '\(vm.stemAwareNarration(vm.bandReason))'")
                render(vm, "v_long_chart_jam_solo", vdir, w, h)
                // At 700 pt only two phrase rows fit, so the lane scrolls: bar 3 → bar 14 must bring row 4 into view.
                vm.previewJamPosition(bar: 3, beat: 1)
                renderHosted(vm, "v_long_chart_jam_min_window_scrolled", vdir, 1040, 700) {
                    vm.previewJamPosition(bar: 14, beat: 1)
                }
                vm.toggleSolo(player: 0)
                print("h2 solo released: silenced \((0..<5).filter { vm.isSilenced(player: $0) })")
            }
            // h3) Capo on the idle fretboard and on the piano lens; a vamp (one chord, nothing to look ahead to)
            do {
                let vm = freshVM()
                vm.selectStyle(.orchestra)
                route(vm, airpods: true)
                vm.capoFret = 2
                vm.stageDisplayMode = .fretboard
                vm.signal.setPreviewFrame(idleFrame(), bpm: vm.bpm)
                vm.rousseauVis.previewHostTime = ProcessInfo.processInfo.systemUptime
                render(vm, "v_capo2_idle_fretboard", vdir, w, h)
                vm.capoFret = 0
                vm.stageDisplayMode = .teleprompter
                vm.chordsText = "Em7"
                print("vamp lookahead: '\(vm.lookahead.title)' → \(vm.lookahead.chord ?? "—")")
                render(vm, "v_vamp_idle_stage", vdir, w, h)
                UserDefaults.standard.removeObject(forKey: "lj.capo")
            }
            // h4) Blues jamming on bar 5 (HOLD across the row break) and on bar 12 (NEXT wraps to bar 1)
            do {
                let vm = freshVM()
                vm.selectStyle(.blues)
                route(vm, interface: true, calibratedMs: 11)
                vm.phase = .jamming; vm.previewJamPosition(bar: 5, beat: 1)
                vm.bandMode = "GROOVE"; vm.bandTier = 2; vm.bandReason = "Shuffle locked under your turnaround"
                vm.signal.setPreviewFrame(jamFrame(bar: 4, beat: 1.2), bpm: vm.bpm)
                print("blues bar 5: '\(vm.lookahead.title)' → \(vm.lookahead.chord ?? "—")")
                render(vm, "v_blues_jam_bar5", vdir, w, h)
                vm.previewJamPosition(bar: 12, beat: 2)
                print("blues bar 12: '\(vm.lookahead.title)' → \(vm.lookahead.chord ?? "—")")
            }
            // i) Calibrating
            do {
                let vm = freshVM()
                vm.selectStyle(.blues)
                route(vm, airpods: true)
                vm.phase = .calibrating(step: .tap, beat: 2, total: 4)
                var f = StageSignal.Frame(); f.clock = .steps; f.stepIndex = 1; f.beatInBar = 1.3; f.beatPulse = 0.5
                vm.signal.setPreviewFrame(f, bpm: vm.bpm)
                render(vm, "v_calibrating", vdir, w, h)
            }
            // j) Three lenses: persistence (incl. the pre-R3 "Piano Glow" spelling) and the P key
            do {
                _ = freshVM()
                UserDefaults.standard.set(JamStyle.funk.rawValue, forKey: "lj.style")
                UserDefaults.standard.set("Piano Glow", forKey: "lj.lens")
                let legacy = JamStudioViewModel()
                print("stored lens 'Piano Glow' restores as \(legacy.stageDisplayMode) (label '\(legacy.stageDisplayMode.label)')")
                legacy.stageDisplayMode = .fretboard
                legacy.soloVisualizer = .fretboard
                let reopened = JamStudioViewModel()
                print("reopened → lens \(reopened.stageDisplayMode) · solo \(reopened.soloVisualizer) · stored '\(UserDefaults.standard.string(forKey: "lj.lens") ?? "nil")'")
                let vm = freshVM()
                var seen: [String] = [vm.stageDisplayMode.label]
                for _ in 0..<3 { vm.cycleLens(); seen.append(vm.stageDisplayMode.label) }
                print("P while idle: \(seen.joined(separator: " → "))")
                vm.phase = .soloMonitor
                seen = [vm.soloVisualizer.label]
                for _ in 0..<2 { vm.cycleLens(); seen.append(vm.soloVisualizer.label) }
                print("P in Solo Glow: \(seen.joined(separator: " → ")) · stage lens untouched: \(vm.stageDisplayMode.label)")
                vm.phase = .idle
                _ = freshVM()
            }
            // k) Fretboard at the narrowest window (jam + solo, not recording) and in two more rooms
            do {
                let vm = freshVM()
                vm.selectStyle(.neosoul)
                vm.chordsText = "Am7 | D7"
                vm.stageDisplayMode = .fretboard
                route(vm, airpods: true)
                vm.phase = .jamming; vm.previewJamPosition(bar: 3, beat: 2)
                vm.bandMode = "GROOVE"; vm.bandTier = 2; vm.bandReason = "Rhodes laying back behind your comping"
                vm.signal.setPreviewFrame(jamFrame(bar: 2, beat: 2.2), bpm: vm.bpm)
                seedGuitar(vm, chord: "Am7", plucks: leadIntoAm7Barre(), pulseAge: 0.09)
                render(vm, "v_fretboard_neosoul", vdir, w, h)
                render(vm, "v_fretboard_jam_min_window", vdir, 1040, 700)
            }
            do {
                let vm = freshVM()
                vm.selectStyle(.blues)
                route(vm, speakers: true)
                vm.recordSession = false
                vm.phase = .soloMonitor
                vm.soloVisualizer = .fretboard
                var f = StageSignal.Frame(); f.clock = .solo; f.mic = 0.4
                vm.signal.setPreviewFrame(f, bpm: vm.bpm)
                seedGuitar(vm, chord: "D", plucks: dArpeggio())
                render(vm, "v_fretboard_solo_blues_not_recording", vdir, w, h)
                render(vm, "v_fretboard_solo_min_window", vdir, 1040, 700)
                vm.rousseauVis.reset()
                render(vm, "v_fretboard_solo_listening", vdir, w, h)
                UserDefaults.standard.removeObject(forKey: "lj.record")
            }
        }
        exit(0)
    }
}
