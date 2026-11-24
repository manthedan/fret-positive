import SwiftUI
import AppKit

// Preview harness for FretboardGlowView.
//
// Builds against ONLY: PolyphonicGuitarTracker.swift, JITMPECore.swift, RousseauStageView.swift,
// FretboardGlowView.swift. RousseauStageView / FretboardGlowView reference `JamStudioViewModel`, whose real
// definition pulls in the whole audio engine, so this file supplies the minimal stand-in below (same member
// names and types as live_jam/gui/JamStudioViewModel.swift). In the app the real class is used unchanged.

enum StudioPhase: Equatable {
    case idle
    case jamming
    case soloMonitor
}

@MainActor
final class JamStudioViewModel: ObservableObject {
    let rousseauVis = RousseauVisualizerState()
    @Published var phase: StudioPhase = .idle
    @Published var micLevel: Double = 0.0
    @Published var currentChord: String = "D"
    @Published var nextChord: String = "Am"
}

@MainActor
@main
struct RenderFretboard {
    static let names = GuitarFingeringMapper.openStringMidi.indices.map { FretboardPalette.stringNames[$0] }

    static func savePNG<V: View>(_ view: V, to path: String, width: CGFloat, height: CGFloat) -> Bool {
        let rect = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(
            contentRect: NSRect(x: -5000, y: -5000, width: width, height: height),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(red: 8.0 / 255.0, green: 9.0 / 255.0, blue: 14.0 / 255.0, alpha: 1.0)
        let hosting = NSHostingView(rootView: view.frame(width: width, height: height).preferredColorScheme(.dark))
        hosting.frame = rect
        window.contentView = hosting
        window.orderBack(nil)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.30))
        hosting.layoutSubtreeIfNeeded()

        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
            fputs("ERROR: bitmapImageRepForCachingDisplay failed for \(path)\n", stderr)
            window.close()
            return false
        }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        window.close()
        guard let png = rep.representation(using: .png, properties: [:]) else {
            fputs("ERROR: PNG encoding failed for \(path)\n", stderr)
            return false
        }
        do {
            try png.write(to: URL(fileURLWithPath: path))
            print("Saved \(path) (\(rep.pixelsWide)x\(rep.pixelsHigh))")
            return true
        } catch {
            fputs("ERROR writing \(path): \(error)\n", stderr)
            return false
        }
    }

    /// (voiceID, midi, onset offset from `now`, release offset from `now` or nil, velocity)
    typealias Note = (UInt64, Int, Double, Double?, Double)

    static func load(_ notes: [Note], into vis: RousseauVisualizerState, now: Double) {
        for (vid, midi, on, off, vel) in notes {
            vis.ribbons.append(RisingGuitarRibbon(
                voiceID: vid, midi: midi, onsetHostSec: now + on, releaseHostSec: off.map { now + $0 }, velocity: vel
            ))
            if off == nil { vis.keyState[midi] = (onsetHost: now + on, releaseHost: nil, velocity: vel) }
        }
    }

    static func describe(_ p: FretPosition?) -> String {
        guard let p = p else { return "—" }
        return "\(names[p.string])-\(p.fret)"
    }

    /// Runs the mapper over a scene exactly as the view would and checks the fingering.
    static func check(_ title: String, _ notes: [Note], expect: [UInt64: (Int, Int)]) -> Bool {
        let mapper = GuitarFingeringMapper()
        let ribbons = notes.map {
            RisingGuitarRibbon(voiceID: $0.0, midi: $0.1, onsetHostSec: 100 + $0.2, releaseHostSec: $0.3.map { 100 + $0 }, velocity: $0.4)
        }
        mapper.sync(ribbons: ribbons, now: 100)
        var ok = true
        var parts: [String] = []
        for n in notes.sorted(by: { $0.0 < $1.0 }) {
            let got = mapper.position(for: n.0)
            var mark = ""
            if let e = expect[n.0] {
                if got != FretPosition(string: e.0, fret: e.1) { ok = false; mark = " ✗(want \(names[e.0])-\(e.1))" }
            }
            parts.append("\(RousseauVisualizerState.midiNoteName(n.1))→\(describe(got))\(mark)")
        }
        print("\(ok ? "PASS" : "FAIL")  \(title): \(parts.joined(separator: "  "))  | hand \(mapper.hand.lo)–\(mapper.hand.lo + 3)")
        return ok
    }

    /// The same live path the app uses: one sync per frame as notes arrive one at a time.
    static func checkLive(_ title: String, _ notes: [Note], expect: [UInt64: (Int, Int)]) -> Bool {
        let mapper = GuitarFingeringMapper()
        var shown: [RisingGuitarRibbon] = []
        var history: [UInt64: FretPosition] = [:]
        var teleports = 0
        var t = 100 + (notes.map { $0.2 }.min() ?? 0)
        while t <= 100.0 {
            for n in notes where 100 + n.2 <= t && !shown.contains(where: { $0.voiceID == n.0 }) {
                shown.append(RisingGuitarRibbon(voiceID: n.0, midi: n.1, onsetHostSec: 100 + n.2, releaseHostSec: nil, velocity: n.4))
            }
            for i in shown.indices {
                if let n = notes.first(where: { $0.0 == shown[i].voiceID }), let off = n.3, 100 + off <= t {
                    shown[i].releaseHostSec = 100 + off
                }
            }
            mapper.sync(ribbons: shown, now: t)
            for r in shown {
                guard let p = mapper.position(for: r.voiceID) else { continue }
                // A note may only be re-voiced inside the strum window right after its own pluck.
                if let old = history[r.voiceID], old != p, t - r.onsetHostSec > mapper.strumClusterMaxSec + 0.01 { teleports += 1 }
                history[r.voiceID] = p
            }
            t += 1.0 / 120.0
        }
        var ok = teleports == 0
        for (id, e) in expect where mapper.position(for: id) != FretPosition(string: e.0, fret: e.1) { ok = false }
        print("\(ok ? "PASS" : "FAIL")  \(title) [live 120 Hz, \(teleports) mid-sustain teleports]")
        return ok
    }

    // MARK: Scenes

    /// Fingerpicked D major, three passes of D3 → A3 → D4 → F#4 in 134 ms sixteenths; strings ring until re-plucked.
    static func dArpeggio() -> [Note] {
        let pitches = [50, 57, 62, 66]
        let vels = [0.80, 0.72, 0.86, 0.92]
        let step = 0.134
        var notes: [Note] = []
        var id: UInt64 = 1
        for pass in 0..<3 {
            for (i, midi) in pitches.enumerated() {
                let onset = -1.50 + Double(pass * 4 + i) * step
                let next = onset + 4 * step
                let release: Double? = pass < 2 ? next - 0.008 : nil
                notes.append((id, midi, onset, release, vels[i] - (pass == 0 ? 0.08 : 0)))
                id += 1
            }
        }
        return notes
    }

    /// Descending lead E5 → D5 → C5 down the high E string (frets 12 → 10 → 8), landing on a strummed
    /// 5th-position Am7 barre (5-7-5-5-5-5) that is ringing now.
    static func barreLead() -> [Note] {
        var notes: [Note] = [
            (1, 76, -1.42, -1.17, 0.84),   // E5
            (2, 74, -1.16, -0.91, 0.80),   // D5
            (3, 72, -0.90, -0.64, 0.88)    // C5
        ]
        let chord = [45, 52, 55, 60, 64, 69]   // A2 E3 G3 C4 E4 A4
        for (i, midi) in chord.enumerated() {
            notes.append((UInt64(10 + i), midi, -0.60 + Double(i) * 0.011, nil, 0.80 + Double(i) * 0.025))
        }
        return notes
    }

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "."
        try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

        // 1) Fingering-mapper checks (string index 0 = low E … 5 = high e).
        var ok = true
        let arp = dArpeggio()
        ok = check("D arpeggio", arp, expect: [9: (2, 0), 10: (3, 2), 11: (4, 3), 12: (5, 2)]) && ok
        ok = checkLive("D arpeggio", arp, expect: [9: (2, 0), 10: (3, 2), 11: (4, 3), 12: (5, 2)]) && ok
        let lead = barreLead()
        let leadExpect: [UInt64: (Int, Int)] = [
            1: (5, 12), 2: (5, 10), 3: (5, 8),
            10: (0, 5), 11: (1, 7), 12: (2, 5), 13: (3, 5), 14: (4, 5), 15: (5, 5)
        ]
        ok = check("Lead → Am7 barre", lead, expect: leadExpect) && ok
        ok = checkLive("Lead → Am7 barre", lead, expect: leadExpect) && ok
        func strum(_ midis: [Int]) -> [Note] {
            midis.enumerated().map { (UInt64($0.offset + 1), $0.element, -0.5 + Double($0.offset) * 0.012, nil, 0.8) }
        }
        ok = check("Open C strum", strum([48, 52, 55, 60, 64]), expect: [1: (1, 3), 2: (2, 2), 3: (3, 0), 4: (4, 1), 5: (5, 0)]) && ok
        ok = check("Open G strum", strum([43, 47, 50, 55, 59, 67]), expect: [1: (0, 3), 2: (1, 2), 3: (2, 0), 4: (3, 0), 5: (4, 0), 6: (5, 3)]) && ok
        ok = check("Open Em strum", strum([40, 47, 52, 55, 59, 64]), expect: [1: (0, 0), 2: (1, 2), 3: (2, 2), 4: (3, 0), 5: (4, 0), 6: (5, 0)]) && ok
        ok = check("Open A strum", strum([45, 52, 57, 61, 64]), expect: [1: (1, 0), 2: (2, 2), 3: (3, 2), 4: (4, 2), 5: (5, 0)]) && ok
        ok = check("F barre strum", strum([41, 48, 53, 57, 60, 65]), expect: [1: (0, 1), 2: (1, 3), 3: (2, 3), 4: (3, 2), 5: (4, 1), 6: (5, 1)]) && ok
        // Legato melody whose notes overlap by 40 ms on one string: the newer note takes the string over.
        let legato: [Note] = [(1, 76, -0.9, -0.56, 0.8), (2, 74, -0.6, -0.26, 0.8), (3, 72, -0.3, nil, 0.8)]
        ok = check("Overlapping legato", legato, expect: [1: (5, 12), 2: (5, 10), 3: (5, 8)]) && ok
        // Seven simultaneous voices: more than a guitar has strings — must degrade without crashing.
        ok = check("7-voice overflow", strum([40, 45, 50, 55, 59, 64, 67]), expect: [:]) && ok

        // 2) Retina stage frames (1200 × 600 pt @2x = 2400 × 1200 px).
        let now = ProcessInfo.processInfo.systemUptime

        let vmArp = JamStudioViewModel()
        vmArp.phase = .soloMonitor
        vmArp.micLevel = 0.58
        load(arp, into: vmArp.rousseauVis, now: now)
        vmArp.rousseauVis.lastHorizonPulseHost = now - 0.035
        vmArp.rousseauVis.lastHorizonPulseStrength = 0.90
        vmArp.rousseauVis.detectedReadout = "D"
        vmArp.rousseauVis.detectedSubLabel = "D3 • A3 • D4 • F#4"
        ok = savePNG(FretboardGlowView(vm: vmArp, vis: vmArp.rousseauVis, frozenHostTime: now),
                     to: "\(outDir)/fretboard_d_arpeggio.png", width: 1200, height: 600) && ok

        let vmLead = JamStudioViewModel()
        vmLead.phase = .soloMonitor
        vmLead.micLevel = 0.71
        load(lead, into: vmLead.rousseauVis, now: now)
        vmLead.rousseauVis.lastHorizonPulseHost = now - 0.09
        vmLead.rousseauVis.lastHorizonPulseStrength = 0.95
        vmLead.rousseauVis.detectedReadout = "Am7"
        vmLead.rousseauVis.detectedSubLabel = "A2 • E3 • G3 • C4 • E4 • A4"
        ok = savePNG(FretboardGlowView(vm: vmLead, vis: vmLead.rousseauVis, frozenHostTime: now),
                     to: "\(outDir)/fretboard_barre_lead.png", width: 1200, height: 600) && ok

        // Optional third argument: also render the compact in-app strip (RousseauStageView's 224 pt height).
        if CommandLine.arguments.count > 2 {
            ok = savePNG(FretboardGlowView(vm: vmArp, vis: vmArp.rousseauVis, height: 224, frozenHostTime: now),
                         to: "\(CommandLine.arguments[2])/fretboard_compact_224.png", width: 1100, height: 224) && ok
        }

        if !ok {
            fputs("render_fretboard: FAILED\n", stderr)
            exit(1)
        }
        print("render_fretboard: all checks passed")
    }
}
