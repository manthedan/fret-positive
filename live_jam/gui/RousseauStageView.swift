import SwiftUI

// MARK: - Rousseau-Grade Guitar → Piano Glow
//
// The guitar's notes (hybrid JIT-MPE + SuperFlux tracker) light a concert keyboard and rise as luminous
// ribbons. Event-driven and backdated to the physical pluck, sampled by a 120 Hz Canvas — nothing here
// is published at audio rate. Used as the `Piano Glow` lens while jamming and as the whole stage in Solo Glow.

struct RisingGuitarRibbon {
    let voiceID: UInt64
    let midi: Int
    let onsetHostSec: Double     // Backdated exact acoustic pluck timestamp (preserves 134 ms 16th-note rhythm!)
    var releaseHostSec: Double?  // nil while the string is actively ringing
    let velocity: Double
}

struct GlowParticle {
    let midi: Int
    let xJitter: Double          // in white-key widths
    let vx: Double
    let vy: Double
    let radius: Double
    let bornAt: Double
    let lifetime: Double
}

@MainActor
final class RousseauVisualizerState: ObservableObject {
    // Sampled by the Canvas every frame (deliberately NOT @Published).
    var ribbons: [RisingGuitarRibbon] = []
    var particles: [GlowParticle] = []
    /// Per-key envelope state, evaluated continuously from elapsed time (zero 10 Hz pulsing).
    var keyState: [Int: (onsetHost: Double, releaseHost: Double?, velocity: Double)] = [:]
    var lastHorizonPulseHost: Double = -10.0
    var lastHorizonPulseStrength: Double = 0.0

    /// What the guitar is playing right now: a chord name when two or more notes ring, else the note.
    @Published private(set) var heroLabel: String? = nil
    /// MIDI notes currently ringing (sorted low → high).
    @Published private(set) var voicing: [Int] = []
    /// The most recent non-empty voicing, shown dimmed after the strings stop.
    @Published private(set) var lastVoicing: [Int] = []

    private var activeVoicePitches: [UInt64: Int] = [:]
    private var activeChordLabel: String? = nil

    /// Guitar range the tracker reports (E2 ... C6).
    static let minMidi = 40
    static let maxMidi = 84
    /// Keyboard drawn on screen (C2 ... C7) — proper piano proportions, edge to edge.
    static let visMinMidi = 36
    static let visMaxMidi = 96

    func reset() {
        ribbons.removeAll()
        particles.removeAll()
        keyState.removeAll()
        activeVoicePitches.removeAll()
        activeChordLabel = nil
        lastHorizonPulseHost = -10.0
        lastHorizonPulseStrength = 0.0
        if heroLabel != nil { heroLabel = nil }
        if !voicing.isEmpty { voicing = [] }
        if !lastVoicing.isEmpty { lastVoicing = [] }
    }

    /// Consumes exact timestamped `GuitarVisualEvent`s from `PolyphonicGuitarTracker`.
    func ingest(events: [GuitarVisualEvent], jamStartHostSec: Double) {
        let now = ProcessInfo.processInfo.systemUptime
        var readoutDirty = false

        for ev in events {
            switch ev.kind {
            case .onsetPulse(let strength):
                // Immediate ~15 ms tactile LED horizon pulse (never flashes a wrong provisional key!)
                lastHorizonPulseHost = now
                lastHorizonPulseStrength = max(lastHorizonPulseStrength * 0.5, strength)

            case .noteOn(let voiceID, let midi, let onsetSec, let velocity, _):
                let m = max(Self.minMidi, min(Self.maxMidi, midi))
                // Backdate the ribbon head to the exact physical pluck time (clamped to avoid stale jumps)
                let estOnsetHost = min(now, max(now - 0.12, jamStartHostSec + onsetSec))

                // Close any earlier open ribbon on this exact key at the exact pluck boundary
                for i in ribbons.indices where ribbons[i].midi == m && ribbons[i].releaseHostSec == nil {
                    ribbons[i].releaseHostSec = estOnsetHost
                }
                ribbons.append(RisingGuitarRibbon(voiceID: voiceID, midi: m, onsetHostSec: estOnsetHost, releaseHostSec: nil, velocity: velocity))
                keyState[m] = (onsetHost: estOnsetHost, releaseHost: nil, velocity: velocity)
                activeVoicePitches[voiceID] = m
                spawnSparks(forMidi: m, count: Int(3 + velocity * 5), now: now)
                readoutDirty = true

            case .noteOff(let voiceID, let midi):
                let m = max(Self.minMidi, min(Self.maxMidi, midi))
                let relHost = min(now, max(now - 0.05, jamStartHostSec + ev.commitTimeSec))
                for i in ribbons.indices where ribbons[i].voiceID == voiceID && ribbons[i].releaseHostSec == nil {
                    ribbons[i].releaseHostSec = relHost
                }
                activeVoicePitches.removeValue(forKey: voiceID)
                // Only release the key glow if no newer voice owns this exact key
                if !activeVoicePitches.values.contains(m), let ks = keyState[m], ks.releaseHost == nil {
                    keyState[m] = (onsetHost: ks.onsetHost, releaseHost: relHost, velocity: ks.velocity)
                }
                readoutDirty = true

            case .chordUpdate(let label):
                activeChordLabel = label
                readoutDirty = true
            }
        }

        if readoutDirty {
            let notes = Array(Set(activeVoicePitches.values)).sorted()
            if voicing != notes { voicing = notes }
            if !notes.isEmpty {
                if lastVoicing != notes { lastVoicing = notes }
                let hero: String?
                if let ch = activeChordLabel, notes.count >= 2 {
                    hero = ch
                } else if let latest = ribbons.last?.midi {
                    hero = Self.midiNoteName(latest)
                } else {
                    hero = heroLabel
                }
                if heroLabel != hero { heroLabel = hero }
            }
        }
    }

    func prune(now: Double) {
        ribbons.removeAll { r in
            if let rel = r.releaseHostSec { return (now - rel) > 3.2 }
            return (now - r.onsetHostSec) > 9.0
        }
        particles.removeAll { (now - $0.bornAt) > $0.lifetime }
        for (m, ks) in keyState {
            if let rel = ks.releaseHost, (now - rel) > 0.65 {
                keyState.removeValue(forKey: m)
            }
        }
    }

    private func spawnSparks(forMidi midi: Int, count: Int, now: Double) {
        for _ in 0..<count {
            particles.append(GlowParticle(
                midi: midi,
                xJitter: Double.random(in: -0.30...0.30),
                vx: Double.random(in: -14...14),
                vy: Double.random(in: 46...120),
                radius: Double.random(in: 1.0...2.2),
                bornAt: now,
                lifetime: Double.random(in: 0.40...0.90)
            ))
        }
        if particles.count > 200 {
            particles.removeFirst(particles.count - 160)
        }
    }

    // MARK: Keyboard geometry & names

    /// ASCII note name ("F#4") — also the spelling written to `solo_events.json`.
    static func midiNoteName(_ midi: Int) -> String {
        let names = ["C", "C#", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B"]
        let pc = ((midi % 12) + 12) % 12
        let oct = (midi / 12) - 1
        return "\(names[pc])\(oct)"
    }

    /// Display spelling with real accidentals ("F♯4").
    static func prettyNoteName(_ midi: Int) -> String {
        midiNoteName(midi).replacingOccurrences(of: "#", with: "♯").replacingOccurrences(of: "b", with: "♭")
    }

    static func isBlackKey(_ midi: Int) -> Bool {
        let pc = ((midi % 12) + 12) % 12
        return pc == 1 || pc == 3 || pc == 6 || pc == 8 || pc == 10
    }

    static let whiteKeys: [Int] = (visMinMidi...visMaxMidi).filter { !isBlackKey($0) }
    static let blackKeys: [Int] = (visMinMidi...visMaxMidi).filter { isBlackKey($0) }
    private static let whiteIndex: [Int: Int] = Dictionary(uniqueKeysWithValues: whiteKeys.enumerated().map { ($1, $0) })

    /// Key centre as a fraction of the keyboard width. Black keys sit slightly off the seam, like a real piano.
    static func keyCenterNorm(midi: Int) -> Double {
        let total = Double(whiteKeys.count)
        let m = max(visMinMidi, min(visMaxMidi, midi))
        if let idx = whiteIndex[m] {
            return (Double(idx) + 0.5) / total
        }
        guard let leftIdx = whiteIndex[m - 1] else { return 0.5 }
        let nudge: Double
        switch ((m % 12) + 12) % 12 {
        case 1:  nudge = -0.07
        case 3:  nudge = 0.07
        case 6:  nudge = -0.09
        case 10: nudge = 0.09
        default: nudge = 0.0
        }
        return (Double(leftIdx) + 1.0 + nudge) / total
    }
}

// MARK: - 120 Hz Canvas (obsidian stage · rising ribbons · LED horizon · 3D keys)

struct RousseauCanvas: View {
    let vis: RousseauVisualizerState
    let theme: StageTheme

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 120.0)) { timeline in
            Canvas { ctx, size in
                let _ = timeline.date
                RousseauCanvas.draw(&ctx, size: size, vis: vis, theme: theme, now: ProcessInfo.processInfo.systemUptime)
            }
        }
        .accessibilityHidden(true)
    }

    static let obsidian = Color(red: 0.031, green: 0.035, blue: 0.055)   // #08090E

    private static func roundedBottom(_ rect: CGRect, _ radius: CGFloat) -> Path {
        Path(roundedRect: rect,
             cornerRadii: RectangleCornerRadii(topLeading: 0, bottomLeading: radius, bottomTrailing: radius, topTrailing: 0),
             style: .continuous)
    }

    static func draw(_ ctx: inout GraphicsContext, size: CGSize, vis: RousseauVisualizerState, theme: StageTheme, now: Double) {
        let W = size.width
        let H = size.height
        guard W > 40, H > 80 else { return }

        let kbH = min(136, max(76, H * 0.175))
        let railH: CGFloat = 6
        let ledH: CGFloat = 3
        let stageH = H - kbH - railH          // the horizon: where notes are born
        let keysY = stageH + railH
        let whites = RousseauVisualizerState.whiteKeys
        let whiteW = W / CGFloat(max(1, whites.count))
        let blackW = whiteW * 0.58
        let blackH = kbH * 0.635

        func keyX(_ midi: Int) -> CGFloat { CGFloat(RousseauVisualizerState.keyCenterNorm(midi: midi)) * W }

        var light = ctx
        light.blendMode = .plusLighter

        // 1) Deep obsidian canvas
        ctx.fill(Path(CGRect(x: 0, y: 0, width: W, height: stageH)), with: .linearGradient(
            Gradient(colors: [obsidian, Color(red: 0.040, green: 0.044, blue: 0.068)]),
            startPoint: .zero, endPoint: CGPoint(x: 0, y: stageH)))

        // Octave lanes (a C line per octave, a fainter F line) so the eye can follow a ribbon to its key
        for (idx, m) in whites.enumerated() {
            let pc = m % 12
            guard pc == 0 || pc == 5, idx > 0 else { continue }
            var p = Path()
            let x = CGFloat(idx) * whiteW
            p.move(to: CGPoint(x: x, y: 0))
            p.addLine(to: CGPoint(x: x, y: stageH))
            ctx.stroke(p, with: .color(Color.white.opacity(pc == 0 ? 0.050 : 0.024)), lineWidth: 1)
        }

        // 2) Luminous rising ribbons (soft additive bloom, no outlines, crisp rounded caps)
        let risePerSec = Double(stageH) / 2.7
        for r in vis.ribbons {
            let ageStart = max(0.0, now - r.onsetHostSec)
            let ageEnd = r.releaseHostSec.map { max(0.0, now - $0) } ?? 0.0
            let yBottom = stageH - CGFloat(ageEnd * risePerSec)
            guard yBottom > -8 else { continue }
            let held = r.releaseHostSec == nil
            let h = max(7, CGFloat((ageStart - ageEnd) * risePerSec))
            let isBlack = RousseauVisualizerState.isBlackKey(r.midi)
            let w = isBlack ? blackW * 0.84 : whiteW * 0.60
            let cx = keyX(r.midi)
            let rect = CGRect(x: cx - w / 2, y: yBottom - h, width: w, height: h)
            let rgb = theme.ribbon(midi: r.midi)
            let vel = 0.60 + 0.40 * min(1.0, max(0.0, r.velocity))
            let rad = min(w / 2, 6.5)

            light.fill(Path(roundedRect: rect.insetBy(dx: -10, dy: -7), cornerRadius: rad + 10), with: .color(rgb.color.opacity(0.050 * vel)))
            light.fill(Path(roundedRect: rect.insetBy(dx: -5.5, dy: -4), cornerRadius: rad + 5.5), with: .color(rgb.color.opacity(0.085 * vel)))
            light.fill(Path(roundedRect: rect.insetBy(dx: -2.5, dy: -1.5), cornerRadius: rad + 2.5), with: .color(rgb.color.opacity(0.15 * vel)))

            let body = held
                ? Path(roundedRect: rect, cornerRadii: RectangleCornerRadii(topLeading: rad, bottomLeading: 1.5, bottomTrailing: 1.5, topTrailing: rad), style: .continuous)
                : Path(roundedRect: rect, cornerRadius: rad, style: .continuous)
            ctx.fill(body, with: .linearGradient(
                Gradient(stops: [
                    .init(color: rgb.mix(.white, 0.42).color.opacity(0.98), location: 0.0),
                    .init(color: rgb.color.opacity(0.94 * vel + 0.04), location: min(0.5, 26.0 / Double(h))),
                    .init(color: rgb.mix(RGB(0.10, 0.08, 0.10), 0.16).color.opacity(0.90 * vel), location: 1.0),
                ]),
                startPoint: CGPoint(x: cx, y: rect.minY), endPoint: CGPoint(x: cx, y: rect.maxY)))
            // Bright inner core down the middle
            if h > 12 {
                let core = rect.insetBy(dx: w * 0.34, dy: 3)
                ctx.fill(Path(roundedRect: core, cornerRadius: core.width / 2), with: .color(Color.white.opacity(0.26 * vel)))
            }
            // Crisp attack cap on the leading edge (separates fast same-string re-plucks)
            let capH = min(4.5, h * 0.5)
            let cap = CGRect(x: rect.minX + 1.5, y: rect.minY + 1, width: max(2, rect.width - 3), height: capH)
            ctx.fill(Path(roundedRect: cap, cornerRadius: capH / 2), with: .color(Color.white.opacity(0.86)))
        }

        // 3) Subtle velocity sparks
        for p in vis.particles {
            let age = now - p.bornAt
            let frac = max(0.0, min(1.0, age / p.lifetime))
            let alpha = (1.0 - frac) * (1.0 - frac)
            let px = keyX(p.midi) + CGFloat(p.xJitter) * whiteW + CGFloat(p.vx * age)
            let py = stageH - CGFloat(2.0 + p.vy * age)
            guard py >= 0, py <= stageH else { continue }
            let rad = CGFloat(p.radius * (1.0 - frac * 0.4))
            let rgb = theme.ribbon(midi: p.midi).mix(.white, 0.35)
            light.fill(Path(ellipseIn: CGRect(x: px - rad, y: py - rad, width: rad * 2, height: rad * 2)), with: .color(rgb.color.opacity(alpha * 0.85)))
        }

        // 4) Top scrim (ribbons dissolve into the dark, the musical overlay keeps ≥ 12:1) + venue-tinted bloom
        let scrimSolid = min(stageH * 0.31, 112)
        let scrimH = min(stageH * 0.50, scrimSolid + 84)
        ctx.fill(Path(CGRect(x: 0, y: 0, width: W, height: scrimH)), with: .linearGradient(
            Gradient(stops: [
                .init(color: obsidian.opacity(0.98), location: 0.0),
                .init(color: obsidian.opacity(0.95), location: Double(scrimSolid / scrimH)),
                .init(color: obsidian.opacity(0.0), location: 1.0),
            ]),
            startPoint: .zero, endPoint: CGPoint(x: 0, y: scrimH)))
        // A soft circular bloom from above the stage: fades to nothing well inside its own edge.
        let bloomR = max(W * 0.50, stageH * 0.9)
        let bloomC = CGPoint(x: W * 0.58, y: -bloomR * 0.42)
        light.fill(Path(ellipseIn: CGRect(x: bloomC.x - bloomR, y: bloomC.y - bloomR, width: bloomR * 2, height: bloomR * 2)), with: .radialGradient(
            Gradient(stops: [
                .init(color: theme.glowA.opacity(0.115), location: 0.0),
                .init(color: theme.glowA.opacity(0.075), location: 0.42),
                .init(color: theme.glowA.opacity(0.022), location: 0.74),
                .init(color: theme.glowA.opacity(0.0), location: 1.0),
            ]), center: bloomC, startRadius: 0, endRadius: bloomR))

        // Continuous time-based key glow (attack flash → sustain → release)
        let keyStates = vis.keyState
        func keyGlow(_ midi: Int) -> Double {
            guard let ks = keyStates[midi] else { return 0.0 }
            if let rel = ks.releaseHost {
                let dt = max(0.0, now - rel)
                return ks.velocity * 0.72 * exp(-dt / 0.14)
            }
            let age = max(0.0, now - ks.onsetHost)
            let attackFlash = 0.35 * exp(-age / 0.08)
            let sustainLevel = ks.velocity * (0.58 + 0.24 * exp(-age / 1.4))
            return min(1.0, sustainLevel + attackFlash)
        }

        // 5) LED horizon bar: breathes with every physical SuperFlux pluck (~15 ms)
        let pulseAge = now - vis.lastHorizonPulseHost
        let pulse = (pulseAge >= 0 && pulseAge < 0.7) ? exp(-pulseAge / 0.12) * min(1.0, vis.lastHorizonPulseStrength) : 0.0
        if pulse > 0.01 {
            let washH: CGFloat = 54
            light.fill(Path(CGRect(x: 0, y: stageH - washH, width: W, height: washH)), with: .linearGradient(
                Gradient(colors: [theme.accent.opacity(0.0), theme.accent.opacity(0.26 * pulse)]),
                startPoint: CGPoint(x: 0, y: stageH - washH), endPoint: CGPoint(x: 0, y: stageH)))
        }
        // Light spilling up from every sounding key
        for (m, _) in keyStates {
            let g = keyGlow(m)
            guard g > 0.03 else { continue }
            let c = CGPoint(x: keyX(m), y: stageH)
            let gr = whiteW * 1.9
            light.fill(Path(ellipseIn: CGRect(x: c.x - gr, y: c.y - gr, width: gr * 2, height: gr * 2)), with: .radialGradient(
                Gradient(colors: [theme.ribbon(midi: m).color.opacity(0.42 * g), theme.ribbon(midi: m).color.opacity(0.0)]),
                center: c, startRadius: 0, endRadius: gr))
        }
        // Fallboard rail under the LED
        ctx.fill(Path(CGRect(x: 0, y: stageH, width: W, height: railH)), with: .linearGradient(
            Gradient(colors: [Color(white: 0.085), Color(white: 0.015)]),
            startPoint: CGPoint(x: 0, y: stageH), endPoint: CGPoint(x: 0, y: keysY)))
        ctx.fill(Path(CGRect(x: 0, y: keysY - 1.5, width: W, height: 1.5)), with: .color(theme.glowB.opacity(0.50)))
        let led = CGRect(x: 0, y: stageH - ledH, width: W, height: ledH)
        ctx.fill(Path(led), with: .color(theme.accent.opacity(0.34 + 0.66 * pulse)))
        ctx.fill(Path(CGRect(x: 0, y: stageH - ledH, width: W, height: 1)), with: .color(Color.white.opacity(0.10 + 0.55 * pulse)))
        if pulse > 0.01 {
            light.fill(Path(CGRect(x: 0, y: stageH - ledH - 9, width: W, height: 12)), with: .linearGradient(
                Gradient(colors: [theme.accent.opacity(0.0), theme.accent.opacity(0.50 * pulse)]),
                startPoint: CGPoint(x: 0, y: stageH - ledH - 9), endPoint: CGPoint(x: 0, y: stageH)))
        }

        // 6) White keys: ivory gradient, crisp seams, bevelled edges
        ctx.fill(Path(CGRect(x: 0, y: keysY, width: W, height: kbH)), with: .color(Color(white: 0.035)))
        let ivory = Gradient(stops: [
            .init(color: Color(red: 0.800, green: 0.792, blue: 0.770), location: 0.0),
            .init(color: Color(red: 0.948, green: 0.942, blue: 0.922), location: 0.10),
            .init(color: Color(red: 0.984, green: 0.980, blue: 0.964), location: 0.80),
            .init(color: Color(red: 0.930, green: 0.924, blue: 0.904), location: 0.925),
            .init(color: Color(red: 0.760, green: 0.752, blue: 0.730), location: 1.0),
        ])
        let labelSize = min(10.5, whiteW * 0.30)
        for (idx, m) in whites.enumerated() {
            let x = CGFloat(idx) * whiteW
            let keyRect = CGRect(x: x + 0.6, y: keysY, width: max(2, whiteW - 1.2), height: kbH - 1)
            let keyPath = roundedBottom(keyRect, 3.5)
            let top = CGPoint(x: x, y: keysY)
            let bottom = CGPoint(x: x, y: keysY + kbH)
            ctx.fill(keyPath, with: .linearGradient(ivory, startPoint: top, endPoint: bottom))
            // Bevel: lit left edge, shaded right edge
            ctx.fill(Path(CGRect(x: keyRect.minX, y: keysY + 2, width: 1, height: kbH - 8)), with: .color(Color.white.opacity(0.55)))
            ctx.fill(Path(CGRect(x: keyRect.maxX - 1, y: keysY + 2, width: 1, height: kbH - 8)), with: .color(Color.black.opacity(0.10)))

            let g = keyGlow(m)
            if g > 0.03 {
                let rgb = theme.ribbon(midi: m)
                ctx.fill(keyPath, with: .linearGradient(
                    Gradient(stops: [
                        .init(color: rgb.color.opacity(min(1.0, 1.12 * g)), location: 0.0),
                        .init(color: rgb.mix(.white, 0.22).color.opacity(min(1.0, 0.84 * g)), location: 0.55),
                        .init(color: rgb.mix(.white, 0.50).color.opacity(0.46 * g), location: 1.0),
                    ]), startPoint: top, endPoint: bottom))
                ctx.fill(Path(CGRect(x: keyRect.minX, y: keysY, width: keyRect.width, height: 2)), with: .color(Color.white.opacity(0.75 * g)))
            }
            if m % 12 == 0, whiteW >= 20 {
                ctx.draw(
                    Text("C\(m / 12 - 1)")
                        .font(.system(size: labelSize, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color.black.opacity(0.46)),
                    at: CGPoint(x: x + whiteW / 2, y: keysY + kbH - labelSize - 3))
            }
        }
        // Shadow the fallboard casts on the key tops
        ctx.fill(Path(CGRect(x: 0, y: keysY, width: W, height: 10)), with: .linearGradient(
            Gradient(colors: [Color.black.opacity(0.42), Color.black.opacity(0.0)]),
            startPoint: CGPoint(x: 0, y: keysY), endPoint: CGPoint(x: 0, y: keysY + 10)))

        // 7) Raised glossy black keys — lit state stays ebony with a luminous core + rim (never a flat pale slab)
        for m in RousseauVisualizerState.blackKeys {
            let cx = keyX(m)
            let rect = CGRect(x: cx - blackW / 2, y: keysY, width: blackW, height: blackH)
            let top = CGPoint(x: cx, y: keysY)
            let bottom = CGPoint(x: cx, y: keysY + blackH)
            // Cast shadow on the ivory
            ctx.fill(roundedBottom(rect.offsetBy(dx: 1.8, dy: 2.4).insetBy(dx: -0.8, dy: 0), 3.5), with: .color(Color.black.opacity(0.36)))
            let bodyPath = roundedBottom(rect, 3)
            ctx.fill(bodyPath, with: .linearGradient(
                Gradient(colors: [Color(red: 0.115, green: 0.115, blue: 0.130), Color(red: 0.022, green: 0.022, blue: 0.028)]),
                startPoint: top, endPoint: bottom))
            // Raised top face with a front bevel
            let lip = max(5, blackH * 0.11)
            let face = CGRect(x: rect.minX + blackW * 0.13, y: keysY, width: blackW * 0.74, height: blackH - lip)
            ctx.fill(roundedBottom(face, 2), with: .linearGradient(
                Gradient(colors: [Color(red: 0.250, green: 0.250, blue: 0.275), Color(red: 0.085, green: 0.085, blue: 0.098)]),
                startPoint: top, endPoint: CGPoint(x: cx, y: face.maxY)))
            ctx.fill(Path(CGRect(x: face.minX + 1, y: face.maxY - 1, width: face.width - 2, height: 1)), with: .color(Color.white.opacity(0.16)))
            // Gloss streak
            ctx.fill(Path(CGRect(x: face.minX + 1.2, y: keysY + 3, width: 1.4, height: face.height * 0.62)), with: .linearGradient(
                Gradient(colors: [Color.white.opacity(0.26), Color.white.opacity(0.0)]),
                startPoint: CGPoint(x: 0, y: keysY + 3), endPoint: CGPoint(x: 0, y: keysY + 3 + face.height * 0.62)))

            let g = keyGlow(m)
            if g > 0.03 {
                let rgb = theme.ribbon(midi: m)
                let core = CGRect(x: cx - blackW * 0.19, y: keysY + 4, width: blackW * 0.38, height: face.height - 9)
                let corePath = Path(roundedRect: core, cornerRadius: core.width / 2, style: .continuous)
                light.fill(Path(roundedRect: core.insetBy(dx: -3, dy: -2), cornerRadius: core.width / 2 + 3), with: .color(rgb.color.opacity(0.30 * g)))
                ctx.fill(corePath, with: .linearGradient(
                    Gradient(colors: [rgb.mix(.white, 0.35).color.opacity(min(1.0, 1.05 * g)), rgb.color.opacity(0.62 * g)]),
                    startPoint: top, endPoint: CGPoint(x: cx, y: core.maxY)))
                ctx.stroke(roundedBottom(rect.insetBy(dx: 0.6, dy: 0.6), 3), with: .color(rgb.color.opacity(min(1.0, 0.95 * g))), lineWidth: 1.3)
            }
        }
    }
}

// MARK: - Four countable beat pips  ● ○ ○ ○

struct BeatPips: View {
    let signal: StageSignal
    let theme: StageTheme
    var radius: CGFloat = 5
    var spacing: CGFloat = 16
    var lively: Bool = true

    var body: some View {
        TimelineView(.animation(minimumInterval: lively ? 1.0 / 60.0 : 1.0 / 30.0)) { _ in
            Canvas { ctx, size in
                BeatPips.draw(&ctx, center: CGPoint(x: size.width / 2, y: size.height / 2), radius: radius, spacing: spacing,
                              theme: theme, f: signal.frame())
            }
        }
        .frame(width: spacing * 3 + radius * 4 + 8, height: radius * 4 + 6)
        .accessibilityHidden(true)
    }

    /// The current beat is a solid dot (downbeat a touch larger); the other three are open rings.
    static func draw(_ ctx: inout GraphicsContext, center: CGPoint, radius: CGFloat, spacing: CGFloat, theme: StageTheme, f: StageSignal.Frame) {
        let locked = f.clock == .live || f.clock == .steps
        let running = locked || f.clock == .idle
        let current = f.clock == .steps ? (f.stepIndex % 4) : f.beatIndex
        var light = ctx
        light.blendMode = .plusLighter
        for i in 0..<4 {
            let r = radius * (i == 0 ? 1.18 : 1.0)
            let c = CGPoint(x: center.x + (CGFloat(i) - 1.5) * spacing, y: center.y)
            let dot = Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
            if running, i == current {
                if locked {
                    let gr = r * (2.0 + 0.9 * CGFloat(f.beatPulse))
                    light.fill(Path(ellipseIn: CGRect(x: c.x - gr, y: c.y - gr, width: gr * 2, height: gr * 2)), with: .radialGradient(
                        Gradient(colors: [theme.accent.opacity(0.55 * (0.35 + 0.65 * f.beatPulse)), theme.accent.opacity(0.0)]),
                        center: c, startRadius: r * 0.6, endRadius: gr))
                }
                ctx.fill(dot, with: .color(locked ? theme.accent : theme.ink.opacity(0.74)))
            } else {
                let ring = Path(ellipseIn: CGRect(x: c.x - r + 0.9, y: c.y - r + 0.9, width: r * 2 - 1.8, height: r * 2 - 1.8))
                ctx.stroke(ring, with: .color(theme.ink.opacity(locked ? 0.74 : 0.60)), lineWidth: max(1.6, r * 0.30))
            }
        }
    }
}

// MARK: - Piano Glow stage (canvas + one centred musical header)
//
// Everything you read while playing sits in a single strip at the top centre, sized for a music stand
// three metres away:   BAR 6 · 2 OF 2            NEXT →
//                                 D7   ● ○ ○ ○   Am7
// Now on the left, the countable beat in the middle, what is coming on the right — one glance, no corners.

struct RousseauStageView: View {
    @ObservedObject var vm: JamStudioViewModel
    @ObservedObject var vis: RousseauVisualizerState

    private static let heroSize: CGFloat = 58
    private static let nextSize: CGFloat = 34
    private static let cellWidth: CGFloat = 300
    private static let gap: CGFloat = 26

    var body: some View {
        let theme = vm.theme
        ZStack(alignment: .top) {
            RousseauCanvas(vis: vis, theme: theme)
            VStack(spacing: 3) {
                if solo {
                    soloHeader(theme: theme)
                } else {
                    lockup(theme: theme)
                }
                voicingLine(theme: theme)
                    .frame(height: 22)
            }
            .padding(.horizontal, 22)
            .padding(.top, 12)
        }
        .clipShape(RoundedRectangle(cornerRadius: StageTheme.radius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: StageTheme.radius, style: .continuous)
                .strokeBorder(StageTheme.hairline, lineWidth: 1)
        )
    }

    private var solo: Bool { vm.phase == .soloMonitor }

    private var isCountIn: Bool {
        if case .countingIn = vm.phase { return true }
        return false
    }

    private var heroCaption: String {
        switch vm.phase {
        case .jamming:
            let n = max(1, vm.chartBars.count)
            return "BAR \(vm.currentBar)  ·  \(vm.activeBarIndexInChart + 1) OF \(n)"
        case .countingIn: return "COUNT-IN"
        default: return "NOW"
        }
    }

    // MARK: Band lockup: now · beat · next

    private func lockup(theme: StageTheme) -> some View {
        let anticipating = vm.isAnticipatingChange
        let cueColor: Color = anticipating ? theme.accent : theme.ink.opacity(0.84)
        let pips = BeatPips(signal: vm.signal, theme: theme, radius: 6, spacing: 20, lively: vm.phase != .idle)
        return VStack(spacing: 0) {
            // Captions share one line…
            HStack(spacing: RousseauStageView.gap) {
                Text(heroCaption)
                    .stageLabel(vm.phase == .jamming ? theme.accent : theme.ink.opacity(0.84), size: 11)
                    .monospacedDigit()
                    .lineLimit(1)
                    .frame(width: RousseauStageView.cellWidth, alignment: .trailing)
                pips.hidden().frame(height: 1)
                HStack(spacing: 6) {
                    Text(isCountIn ? "FIRST" : "NEXT").stageLabel(cueColor, size: 11)
                    Image(systemName: "arrow.right")
                        .font(.system(size: 10.5, weight: .heavy))
                        .foregroundStyle(cueColor)
                }
                .frame(width: RousseauStageView.cellWidth, alignment: .leading)
            }
            .frame(height: 16)
            // …and the two chords share one baseline, with the beat counted between them.
            HStack(alignment: .firstTextBaseline, spacing: RousseauStageView.gap) {
                Group {
                    if case .countingIn(let beat, _) = vm.phase {
                        Text("\(beat)")
                            .font(.system(size: RousseauStageView.heroSize, weight: theme.heroWeight, design: theme.heroDesign))
                            .monospacedDigit()
                            .foregroundStyle(beat == 1 ? theme.accent : Color.white)
                    } else {
                        ChordGlyph(label: vm.currentChord, size: RousseauStageView.heroSize, design: theme.heroDesign, weight: theme.heroWeight,
                                   color: .white, bassColor: theme.accent, minScale: 0.55)
                            .id(vm.currentChord)
                            .transition(.opacity)
                    }
                }
                .frame(width: RousseauStageView.cellWidth, alignment: .trailing)
                pips
                    .alignmentGuide(.firstTextBaseline) { d in d[VerticalAlignment.center] + RousseauStageView.heroSize * 0.34 }
                ChordGlyph(label: isCountIn ? vm.currentChord : vm.nextChord, size: RousseauStageView.nextSize,
                           design: theme.heroDesign, weight: theme.heroWeight,
                           color: Color.white.opacity(anticipating ? 1.0 : 0.90), bassColor: theme.accent, minScale: 0.55)
                    .id(isCountIn ? vm.currentChord : vm.nextChord)
                    .transition(.opacity)
                    .frame(width: RousseauStageView.cellWidth, alignment: .leading)
            }
            .frame(height: 64)
        }
        .animation(.easeOut(duration: 0.14), value: vm.currentChord)
        .animation(.easeOut(duration: 0.16), value: vm.nextChord)
        .animation(.easeOut(duration: 0.16), value: anticipating)
    }

    // MARK: Solo header: just what your guitar is sounding

    private func soloHeader(theme: StageTheme) -> some View {
        VStack(spacing: 0) {
            Text("YOU'RE PLAYING")
                .stageLabel(theme.ink.opacity(0.84), size: 11)
                .frame(height: 16)
            Group {
                if let hero = vis.heroLabel {
                    ChordGlyph(label: hero, size: RousseauStageView.heroSize, design: theme.heroDesign, weight: theme.heroWeight,
                               color: .white, bassColor: theme.accent, minScale: 0.55)
                } else {
                    Text("Listening…")
                        .font(.system(size: 38, weight: .bold, design: theme.heroDesign))
                        .foregroundStyle(Color.white.opacity(0.92))
                }
            }
            .frame(height: 64)
            .frame(maxWidth: 520)
        }
    }

    @ViewBuilder
    private func voicingLine(theme: StageTheme) -> some View {
        let sounding = vis.voicing
        let shown = sounding.isEmpty ? vis.lastVoicing : sounding
        if !shown.isEmpty, vm.phase == .jamming || solo {
            HStack(spacing: 7) {
                Image(systemName: "guitars.fill")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(theme.accent.opacity(sounding.isEmpty ? 0.70 : 1.0))
                Text(shown.map { RousseauVisualizerState.prettyNoteName($0) }.joined(separator: "  •  "))
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(Color.white.opacity(sounding.isEmpty ? 0.72 : 0.92))
                    .lineLimit(1)
            }
        } else {
            Text(voicingHint)
                .font(.system(size: 13, weight: .medium, design: .rounded))
                .foregroundStyle(theme.ink.opacity(0.80))
                .lineLimit(1)
        }
    }

    private var voicingHint: String {
        switch vm.phase {
        case .soloMonitor: return "Pluck a string or strum a chord — every note lights its key"
        case .jamming:     return "Play along — the notes you sound appear here"
        case .countingIn:  return "Four clicks, then you're in"
        default:           return "Press Space to jam, and your guitar lights up the keys"
        }
    }
}
