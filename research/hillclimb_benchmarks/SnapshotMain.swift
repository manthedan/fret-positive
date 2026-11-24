import SwiftUI
import AppKit

// Offscreen design-time renderer for the LiveJam stage (no window, no audio, no mic).
// usage: snapshot <outDir> [width height] [verifyDir]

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
    }

    @MainActor
    static func main() {
        let args = CommandLine.arguments
        let outDir = args.count > 1 ? args[1] : "."
        let w: CGFloat = args.count > 3 ? CGFloat(Double(args[2]) ?? 1320) : 1320
        let h: CGFloat = args.count > 3 ? CGFloat(Double(args[3]) ?? 860) : 860
        func freshVM() -> JamStudioViewModel {
            for k in ["lj.style", "lj.bpm", "lj.key", "lj.chords", "lj.record", "lj.diagrams", "lj.lens", "lj.mix"] {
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
        func popover(_ vm: JamStudioViewModel, _ name: String, _ dir: String) {
            let r = ImageRenderer(content: AudioRoutePopover(vm: vm, close: {}).environment(\.colorScheme, .dark))
            r.scale = 2
            if let img = r.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) {
                let url = URL(fileURLWithPath: dir).appendingPathComponent("\(name).png")
                try? png.write(to: url)
                print("wrote \(url.path)")
            }
        }

        // 1) Idle · Orchestra · Stage — AirPods, uncalibrated (~145 ms), Rec armed
        do {
            let vm = freshVM()
            vm.selectStyle(.orchestra)
            route(vm, airpods: true)
            var f = StageSignal.Frame(); f.clock = .idle; f.beatInBar = 0.3; f.beatPulse = 0.3
            vm.signal.setPreviewFrame(f, bpm: vm.bpm)
            render(vm, "01_idle_orchestra_stage", outDir, w, h)
        }
        // 2) Jamming · Orchestra · Stage (bar 5) — AirPods, calibrated 24 ms, recording live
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
        // 3) Jamming · Funk · Piano Glow (bar 6, beat 3) — speakers + Couch, Keys muted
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
        // 4) Solo Glow · Orchestra — AirPods (~145 ms), recording a dry take, ONE mic meter
        do {
            let vm = freshVM()
            vm.selectStyle(.orchestra)
            route(vm, airpods: true)
            vm.phase = .soloMonitor
            var f = StageSignal.Frame(); f.clock = .solo; f.mic = 0.62; f.energy = 0.26
            vm.signal.setPreviewFrame(f, bpm: vm.bpm)
            seedPiano(vm, chord: "D", held: [50, 57, 62, 66], history: [(45, 2.5, 1.9), (52, 2.35, 1.75), (57, 2.2, 1.6), (60, 2.05, 1.5), (64, 1.9, 1.35), (59, 1.3, 0.95), (55, 1.15, 0.85), (62, 1.0, 0.75), (67, 0.9, 0.62), (43, 1.6, 0.7), (70, 0.8, 0.55)])
            render(vm, "04_solo_glow", outDir, w, h)
        }
        // 5) Idle · Blues (12-bar built-in) · Stage
        do {
            let vm = freshVM()
            vm.selectStyle(.blues)
            route(vm, speakers: true)
            var f = StageSignal.Frame(); f.clock = .idle; f.beatInBar = 1.2; f.beatPulse = 0.4
            vm.signal.setPreviewFrame(f, bpm: vm.bpm)
            render(vm, "05_idle_blues_stage", outDir, w, h)
        }
        // 6) Jamming · Neo-Soul · long chords — split bar on beat 4: B7 sounding, NEXT → Em9, Breakdown latched
        do {
            let vm = freshVM()
            vm.selectStyle(.neosoul)
            vm.chordsText = "Cmaj7#11 | F#m7b5 B7 | Em9 | A13"
            route(vm, interface: true)
            vm.phase = .jamming; vm.previewJamPosition(bar: 14, beat: 3)
            vm.bandMode = "BREAKDOWN"; vm.bandTier = 1; vm.bandReason = "Breakdown — the floor is yours"
            vm.signal.setPreviewFrame(jamFrame(bar: 13, beat: 3.4, mic: 0.8, role: 2, energy: 1.0), bpm: vm.bpm)
            render(vm, "06_jam_neosoul_longchord", outDir, w, h)
        }
        // 7) Idle · Funk · Piano lens
        do {
            let vm = freshVM()
            vm.selectStyle(.funk)
            vm.stageDisplayMode = .rousseau
            vm.showDiagrams = false
            route(vm, speakers: true)
            var f = StageSignal.Frame(); f.clock = .idle; f.beatInBar = 2.1; f.beatPulse = 0.5
            vm.signal.setPreviewFrame(f, bpm: vm.bpm)
            render(vm, "07_idle_funk_piano", outDir, w, h)
        }
        // 8) Jamming · Funk · Stage at peak glow (contrast stress), Horns muted, not recording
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
            render(vm, "08_jam_funk_peak", outDir, w, h)
            UserDefaults.standard.removeObject(forKey: "lj.record")
        }

        // 9) Count-in · Stage
        do {
            let vm = freshVM()
            vm.selectStyle(.orchestra)
            route(vm, airpods: true, calibratedMs: 24)
            vm.phase = .countingIn(beat: 3, total: 4); vm.currentBeat = 2
            var f = StageSignal.Frame(); f.clock = .steps; f.stepIndex = 2; f.beatInBar = 2.2; f.beatPulse = 0.6
            vm.signal.setPreviewFrame(f, bpm: vm.bpm)
            render(vm, "09_countin_stage", outDir, w, h)
        }
        // 10) Shortcuts sheet + grips off
        do {
            let vm = freshVM()
            vm.selectStyle(.neosoul)
            route(vm, speakers: true)
            vm.showDiagrams = false
            vm.showShortcuts = true
            render(vm, "10_shortcuts", outDir, w, h)
        }
        // 11) Long custom chart (16 bars) idle, grips off, error banner
        do {
            let vm = freshVM()
            vm.selectStyle(.orchestra)
            route(vm, speakers: true)
            vm.chordsText = "D | A/C# | Bm | G | D | A | G | A | Em | G | D | A | Bm | G | A | D"
            vm.showDiagrams = false
            vm.errorBanner = "Could not detect chords: Unsupported audio channel format."
            render(vm, "11_long_chart_idle", outDir, w, h)
        }
        // 12) Calibrating
        do {
            let vm = freshVM()
            vm.selectStyle(.blues)
            route(vm, airpods: true)
            vm.phase = .calibrating(step: .tap, beat: 2, total: 4)
            var f = StageSignal.Frame(); f.clock = .steps; f.stepIndex = 1; f.beatInBar = 1.3; f.beatPulse = 0.5
            vm.signal.setPreviewFrame(f, bpm: vm.bpm)
            render(vm, "12_calibrating", outDir, w, h)
        }
        // 13) Audio route popover (standalone) — AirPods, uncalibrated: Estimated ~145 ms (Bluetooth)
        do {
            let vm = freshVM()
            route(vm, airpods: true)
            popover(vm, "13_route_popover", outDir)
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
        }
        exit(0)
    }
}
