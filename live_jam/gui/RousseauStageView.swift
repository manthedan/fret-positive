import SwiftUI

// MARK: - Rousseau-Style Live Light-Up Piano & Note Ribbon Engine (60 FPS Canvas)

struct FallingBandNote: Identifiable {
    let id = UUID()
    let track: String   // "keys" (Strings/Rhodes), "horns", "winds" (Flute), "bass"
    let midi: Int
    let startSec: Double
    let endSec: Double
    let velocity: Int
}

struct RisingGuitarRibbon {
    var midi: Int
    var startUptime: Double
    var endUptime: Double? // nil while actively held!
    var energy: Double
    var isChordTone: Bool
}

struct GlowParticle {
    var xNorm: Double   // 0..1 across keyboard width
    var yOffset: Double // pixels risen above keyboard
    var vx: Double
    var vy: Double
    var radius: Double
    var bornAt: Double
    var lifetime: Double
    var hueColor: Color
}

@MainActor
final class RousseauVisualizerState: ObservableObject {
    // Band MIDI notes scheduled ahead (for true Rousseau falling ribbons!)
    var fallingNotes: [FallingBandNote] = []
    // Guitar live notes rising upward from the keys!
    var risingRibbons: [RisingGuitarRibbon] = []
    var particles: [GlowParticle] = []
    var activeGuitarKeys: [Int: Double] = [:] // midi -> brightness 0..1
    var detectedReadout: String = "Play a note or chord..."
    var detectedSubLabel: String = "Listening on MacBook Mic"

    private var lastSingleMidi: Int? = nil
    private var lastChordName: String? = nil
    private var lastChordNotes: [Int] = []
    private var lastParticleSpawnAt: Double = 0.0

    static let minMidi = 40 // E2 (low E on guitar)
    static let maxMidi = 88 // E6 (high flute / upper guitar harmonics)

    func reset() {
        fallingNotes.removeAll()
        risingRibbons.removeAll()
        particles.removeAll()
        activeGuitarKeys.removeAll()
        lastSingleMidi = nil
        lastChordName = nil
        lastChordNotes.removeAll()
        detectedReadout = "Play a note or chord..."
        detectedSubLabel = "Listening on MacBook Mic"
    }

    func ingestBandEvents(_ events: [ScheduledMIDIEvent]) {
        for ev in events where ev.track != "drums" {
            let m = Int(ev.note)
            guard m >= Self.minMidi - 12 && m <= Self.maxMidi + 12 else { continue }
            let clamped = max(Self.minMidi, min(Self.maxMidi, m))
            fallingNotes.append(FallingBandNote(
                track: ev.track,
                midi: clamped,
                startSec: ev.timeSec,
                endSec: ev.timeSec + ev.durSec,
                velocity: Int(ev.vel)
            ))
        }
        // Keep buffer bounded
        if fallingNotes.count > 900 {
            fallingNotes.removeFirst(fallingNotes.count - 700)
        }
    }

    func ingestGuitarFrame(
        f0Midi: Int?,
        f0Conf: Double,
        chordName: String?,
        chordNotes: [Int],
        isOnset: Bool,
        energy: Double,
        role: String
    ) {
        let now = ProcessInfo.processInfo.systemUptime
        let normEnergy = min(1.0, max(0.0, energy * 10.0))

        if role == "SILENT" || energy < 0.006 {
            // Release all open rising ribbons cleanly
            for i in risingRibbons.indices where risingRibbons[i].endUptime == nil {
                risingRibbons[i].endUptime = now
            }
            lastSingleMidi = nil
            lastChordName = nil
            lastChordNotes.removeAll()
            return
        }

        // Clean single-note / fingerpicking mode (Gymnopédie / melodies!)
        if let m = f0Midi, f0Conf >= 0.74, (role == "LEAD" || chordNotes.isEmpty || f0Conf >= 0.86) {
            let clamped = max(Self.minMidi, min(Self.maxMidi, m))
            detectedReadout = Self.midiNoteName(clamped)
            detectedSubLabel = String(format: "Single Note • %.0f%% pitch lock", f0Conf * 100.0)
            activeGuitarKeys[clamped] = max(activeGuitarKeys[clamped] ?? 0, min(1.0, 0.55 + normEnergy * 0.45))

            if lastSingleMidi != clamped || isOnset {
                // Close previous open ribbons
                for i in risingRibbons.indices where risingRibbons[i].endUptime == nil {
                    risingRibbons[i].endUptime = now
                }
                risingRibbons.append(RisingGuitarRibbon(midi: clamped, startUptime: now, endUptime: nil, energy: normEnergy, isChordTone: false))
                spawnSparks(forMidi: clamped, count: isOnset ? 10 : 5, now: now, color: Color(red: 1.0, green: 0.84, blue: 0.36))
                lastSingleMidi = clamped
            } else if now - lastParticleSpawnAt > 0.07 {
                spawnSparks(forMidi: clamped, count: 2, now: now, color: Color(red: 1.0, green: 0.78, blue: 0.30))
                lastParticleSpawnAt = now
            }
            lastChordName = nil
        } else if let cName = chordName, !chordNotes.isEmpty {
            // Strummed acoustic chord mode — smooth golden chord bloom (zero ghost-harmonic flicker!)
            detectedReadout = cName
            detectedSubLabel = "Acoustic Chord • Live Harmonic Bloom"
            let clampedNotes = chordNotes.map { max(Self.minMidi, min(Self.maxMidi, $0)) }
            for n in clampedNotes {
                activeGuitarKeys[n] = max(activeGuitarKeys[n] ?? 0, min(1.0, 0.48 + normEnergy * 0.50))
            }
            if cName != lastChordName || isOnset {
                for i in risingRibbons.indices where risingRibbons[i].endUptime == nil {
                    risingRibbons[i].endUptime = now
                }
                for n in clampedNotes {
                    risingRibbons.append(RisingGuitarRibbon(midi: n, startUptime: now, endUptime: nil, energy: normEnergy * 0.85, isChordTone: true))
                    spawnSparks(forMidi: n, count: 4, now: now, color: Color(red: 1.0, green: 0.72, blue: 0.28))
                }
                lastChordName = cName
                lastChordNotes = clampedNotes
                lastSingleMidi = nil
            }
        }
    }

    func pruneAndDecay(now: Double, audibleJamSec: Double?) {
        // Decay active guitar key glow smoothly
        for (k, v) in activeGuitarKeys {
            let next = v * 0.88
            if next < 0.03 { activeGuitarKeys.removeValue(forKey: k) }
            else { activeGuitarKeys[k] = next }
        }
        // Prune old rising ribbons (> 3.2s old)
        risingRibbons.removeAll { r in
            if let end = r.endUptime { return (now - end) > 3.0 }
            return (now - r.startUptime) > 6.0
        }
        // Update & prune floating ember particles
        particles.removeAll { (now - $0.bornAt) > $0.lifetime }
        // Prune finished falling notes
        if let jamT = audibleJamSec {
            fallingNotes.removeAll { $0.endSec < jamT - 0.5 }
        }
    }

    private func spawnSparks(forMidi midi: Int, count: Int, now: Double, color: Color) {
        let xN = Self.keyCenterNorm(midi: midi)
        for _ in 0..<count {
            particles.append(GlowParticle(
                xNorm: xN + Double.random(in: -0.012...0.012),
                yOffset: Double.random(in: 0...8),
                vx: Double.random(in: -22...22),
                vy: Double.random(in: 38...115),
                radius: Double.random(in: 1.4...3.6),
                bornAt: now,
                lifetime: Double.random(in: 0.45...1.15),
                hueColor: color
            ))
        }
        if particles.count > 220 {
            particles.removeFirst(particles.count - 180)
        }
    }

    static func midiNoteName(_ midi: Int) -> String {
        let names = ["C", "C#", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B"]
        let pc = ((midi % 12) + 12) % 12
        let oct = (midi / 12) - 1
        return "\(names[pc])\(oct)"
    }

    static func isBlackKey(_ midi: Int) -> Bool {
        let pc = ((midi % 12) + 12) % 12
        return pc == 1 || pc == 3 || pc == 6 || pc == 8 || pc == 10
    }

    static let whiteKeys: [Int] = (minMidi...maxMidi).filter { !isBlackKey($0) }

    static func keyCenterNorm(midi: Int) -> Double {
        let totalWhite = Double(whiteKeys.count)
        guard totalWhite > 0 else { return 0.5 }
        if !isBlackKey(midi), let idx = whiteKeys.firstIndex(of: midi) {
            return (Double(idx) + 0.5) / totalWhite
        }
        // Black key sits cleanly between its left & right white neighbors
        if let leftIdx = whiteKeys.firstIndex(of: midi - 1) {
            return (Double(leftIdx) + 1.0) / totalWhite
        }
        return 0.5
    }

    static func trackColor(_ track: String) -> Color {
        switch track {
        case "keys":  return Color(red: 0.24, green: 0.84, blue: 0.96) // Strings / Rhodes (Ice Cyan)
        case "horns": return Color(red: 0.98, green: 0.62, blue: 0.24) // French Horns (Warm Amber)
        case "winds": return Color(red: 0.76, green: 0.56, blue: 1.00) // Solo Flute (Luminous Violet)
        case "bass":  return Color(red: 0.22, green: 0.84, blue: 0.58) // Contrabass (Deep Emerald)
        default:      return Color(red: 1.00, green: 0.82, blue: 0.34) // Live Acoustic Guitar (Molten Gold)
        }
    }
}

// MARK: - Rousseau Light-Up Piano Stage View

struct RousseauStageView: View {
    @ObservedObject var vm: JamStudioViewModel
    @ObservedObject var vis: RousseauVisualizerState

    var body: some View {
        ZStack(alignment: .top) {
            TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { _ in
                Canvas { ctx, size in
                    let now = ProcessInfo.processInfo.systemUptime
                    let jamSec: Double? = (vm.phase == .jamming) ? vm.currentAudibleJamSec() : nil
                    let kbHeight: CGFloat = 68
                    let stageH = max(40, size.height - kbHeight)
                    let whiteCount = RousseauVisualizerState.whiteKeys.count
                    let whiteW = size.width / CGFloat(max(1, whiteCount))
                    let blackW = whiteW * 0.62
                    let blackH = kbHeight * 0.62

                    // 1) Deep concert-hall nocturnal backdrop gradient
                    let bgRect = CGRect(origin: .zero, size: CGSize(width: size.width, height: stageH))
                    ctx.fill(
                        Path(bgRect),
                        with: .linearGradient(
                            Gradient(colors: [
                                Color(red: 0.04, green: 0.045, blue: 0.075),
                                Color(red: 0.07, green: 0.08, blue: 0.125),
                                Color(red: 0.09, green: 0.095, blue: 0.14)
                            ]),
                            startPoint: .zero,
                            endPoint: CGPoint(x: 0, y: stageH)
                        )
                    )

                    // Subtle octave guide lines
                    for (idx, m) in RousseauVisualizerState.whiteKeys.enumerated() where m % 12 == 0 {
                        let x = CGFloat(idx) * whiteW
                        var p = Path()
                        p.move(to: CGPoint(x: x, y: 0))
                        p.addLine(to: CGPoint(x: x, y: stageH))
                        ctx.stroke(p, with: .color(Color.white.opacity(0.05)), lineWidth: 1)
                    }

                    // Track which keys are lit by the orchestra right now
                    var bandLitKeys: [Int: Color] = [:]

                    // 2) FALLING ORCHESTRA / BAND RIBBONS (Rousseau style: 2.2s lookahead falling onto the keys!)
                    if let curT = jamSec {
                        let lookaheadSec = 2.2
                        let pxPerSec = Double(stageH) / lookaheadSec
                        for note in vis.fallingNotes {
                            let dtStart = note.startSec - curT
                            let dtEnd = note.endSec - curT
                            if dtEnd < 0 || dtStart > lookaheadSec { continue }

                            let yBottom = stageH - CGFloat(max(0.0, dtStart) * pxPerSec)
                            let yTop = max(0, stageH - CGFloat(min(lookaheadSec, dtEnd) * pxPerSec))
                            let h = max(5, yBottom - yTop)
                            let isBlack = RousseauVisualizerState.isBlackKey(note.midi)
                            let w = isBlack ? blackW * 0.88 : whiteW * 0.78
                            let cx = CGFloat(RousseauVisualizerState.keyCenterNorm(midi: note.midi)) * size.width
                            let rect = CGRect(x: cx - w * 0.5, y: yTop, width: w, height: h)
                            let c = RousseauVisualizerState.trackColor(note.track)

                            // Soft outer glow + crisp inner neon ribbon
                            ctx.fill(Path(roundedRect: rect.insetBy(dx: -2, dy: -1), cornerRadius: 5), with: .color(c.opacity(0.24)))
                            ctx.fill(Path(roundedRect: rect, cornerRadius: 4), with: .color(c.opacity(0.86)))
                            ctx.fill(Path(roundedRect: rect.insetBy(dx: w * 0.25, dy: 1), cornerRadius: 2), with: .color(Color.white.opacity(0.45)))

                            if dtStart <= 0.03 && dtEnd >= 0 {
                                bandLitKeys[note.midi] = c
                            }
                        }
                    }

                    // 3) RISING LIVE ACOUSTIC GUITAR RIBBONS (blooming UP from your fingers in molten gold!)
                    let risePxPerSec: Double = Double(stageH) / 2.0
                    for r in vis.risingRibbons {
                        let ageStart = now - r.startUptime
                        let ageEnd = r.endUptime.map { now - $0 } ?? 0.0
                        let yTop = max(0, stageH - CGFloat(ageStart * risePxPerSec))
                        let yBottom = stageH - CGFloat(max(0.0, ageEnd) * risePxPerSec)
                        if yBottom <= 0 { continue }
                        let h = max(6, yBottom - yTop)
                        let isBlack = RousseauVisualizerState.isBlackKey(r.midi)
                        let w = isBlack ? blackW * 0.92 : whiteW * 0.82
                        let cx = CGFloat(RousseauVisualizerState.keyCenterNorm(midi: r.midi)) * size.width
                        let rect = CGRect(x: cx - w * 0.5, y: yTop, width: w, height: h)
                        let fade = max(0.0, min(1.0, 1.0 - ageEnd / 2.2))
                        let gold = r.isChordTone
                            ? Color(red: 1.0, green: 0.70, blue: 0.24)
                            : Color(red: 1.0, green: 0.86, blue: 0.36)

                        ctx.fill(Path(roundedRect: rect.insetBy(dx: -3.5, dy: -2), cornerRadius: 6), with: .color(gold.opacity(0.28 * fade)))
                        ctx.fill(Path(roundedRect: rect, cornerRadius: 4), with: .color(gold.opacity(0.92 * fade)))
                        ctx.fill(Path(roundedRect: rect.insetBy(dx: w * 0.26, dy: 1), cornerRadius: 2), with: .color(Color.white.opacity(0.60 * fade)))
                    }

                    // 4) RISING EMBER SPARK PARTICLES
                    for p in vis.particles {
                        let age = now - p.bornAt
                        let frac = max(0.0, min(1.0, age / p.lifetime))
                        let alpha = (1.0 - frac) * (1.0 - frac)
                        let px = CGFloat(p.xNorm) * size.width + CGFloat(p.vx * age)
                        let py = stageH - CGFloat(p.yOffset + p.vy * age)
                        guard py >= 0 && py <= stageH else { continue }
                        let rad = CGFloat(p.radius * (1.0 - frac * 0.45))
                        let dot = CGRect(x: px - rad, y: py - rad, width: rad * 2, height: rad * 2)
                        ctx.fill(Path(ellipseIn: dot), with: .color(p.hueColor.opacity(alpha * 0.9)))
                    }

                    // 5) LUMINOUS ROUSSEAU LED HORIZON BAR RIGHT ABOVE THE KEYS
                    let ledRect = CGRect(x: 0, y: stageH - 3, width: size.width, height: 3)
                    ctx.fill(Path(ledRect), with: .color(Color.white.opacity(0.16)))

                    // 6) WHITE PIANO KEYS (with real-time Guitar Gold + Orchestra Neon illumination!)
                    for (idx, m) in RousseauVisualizerState.whiteKeys.enumerated() {
                        let x = CGFloat(idx) * whiteW
                        let keyRect = CGRect(x: x + 0.5, y: stageH, width: max(2, whiteW - 1), height: kbHeight)
                        let gGlow = vis.activeGuitarKeys[m] ?? 0
                        let bColor = bandLitKeys[m]

                        if gGlow > 0.05 {
                            let gold = Color(red: 1.0, green: 0.80, blue: 0.30)
                            ctx.fill(Path(roundedRect: keyRect, cornerRadius: 3), with: .linearGradient(
                                Gradient(colors: [Color.white, gold.opacity(0.55 + gGlow * 0.45)]),
                                startPoint: CGPoint(x: x, y: stageH),
                                endPoint: CGPoint(x: x, y: stageH + kbHeight)
                            ))
                            let halo = CGRect(x: x - 2, y: stageH - 12, width: whiteW + 4, height: 18)
                            ctx.fill(Path(ellipseIn: halo), with: .color(gold.opacity(0.55 * gGlow)))
                        } else if let bc = bColor {
                            ctx.fill(Path(roundedRect: keyRect, cornerRadius: 3), with: .linearGradient(
                                Gradient(colors: [Color.white, bc.opacity(0.85)]),
                                startPoint: CGPoint(x: x, y: stageH),
                                endPoint: CGPoint(x: x, y: stageH + kbHeight)
                            ))
                            let halo = CGRect(x: x - 2, y: stageH - 10, width: whiteW + 4, height: 14)
                            ctx.fill(Path(ellipseIn: halo), with: .color(bc.opacity(0.45)))
                        } else {
                            ctx.fill(Path(roundedRect: keyRect, cornerRadius: 3), with: .linearGradient(
                                Gradient(colors: [Color(white: 0.90), Color(white: 0.78)]),
                                startPoint: CGPoint(x: x, y: stageH),
                                endPoint: CGPoint(x: x, y: stageH + kbHeight)
                            ))
                        }
                    }

                    // 7) BLACK PIANO KEYS
                    for m in RousseauVisualizerState.minMidi...RousseauVisualizerState.maxMidi where RousseauVisualizerState.isBlackKey(m) {
                        let cx = CGFloat(RousseauVisualizerState.keyCenterNorm(midi: m)) * size.width
                        let keyRect = CGRect(x: cx - blackW * 0.5, y: stageH, width: blackW, height: blackH)
                        let gGlow = vis.activeGuitarKeys[m] ?? 0
                        let bColor = bandLitKeys[m]

                        if gGlow > 0.05 {
                            let gold = Color(red: 1.0, green: 0.76, blue: 0.25)
                            ctx.fill(Path(roundedRect: keyRect, cornerRadius: 2.5), with: .color(gold))
                            let halo = CGRect(x: cx - blackW, y: stageH - 12, width: blackW * 2, height: 16)
                            ctx.fill(Path(ellipseIn: halo), with: .color(gold.opacity(0.6 * gGlow)))
                        } else if let bc = bColor {
                            ctx.fill(Path(roundedRect: keyRect, cornerRadius: 2.5), with: .color(bc))
                        } else {
                            ctx.fill(Path(roundedRect: keyRect, cornerRadius: 2.5), with: .linearGradient(
                                Gradient(colors: [Color(white: 0.16), Color(white: 0.06)]),
                                startPoint: CGPoint(x: cx, y: stageH),
                                endPoint: CGPoint(x: cx, y: stageH + blackH)
                            ))
                        }
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))

            // Top translucent HUD overlay (Guitar Note/Chord Readout + Color Legend)
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(vis.detectedReadout)
                        .font(.system(size: 20, weight: .black, design: .rounded))
                        .foregroundColor(Color(red: 1.0, green: 0.85, blue: 0.42))
                    Text(vis.detectedSubLabel)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(.white.opacity(0.6))
                }
                Spacer()
                if vm.phase == .jamming {
                    Text("NOW: \(vm.currentChord)  →  \(vm.nextChord)")
                        .font(.system(size: 13, weight: .heavy, design: .rounded))
                        .foregroundColor(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.45))
                        .clipShape(Capsule())
                }
                HStack(spacing: 8) {
                    legendDot("Guitar", Color(red: 1.0, green: 0.82, blue: 0.34))
                    if vm.phase == .jamming {
                        legendDot(vm.style == .orchestra ? "Strings" : "Keys", RousseauVisualizerState.trackColor("keys"))
                        legendDot("Horns", RousseauVisualizerState.trackColor("horns"))
                        if vm.style == .orchestra {
                            legendDot("Flute", RousseauVisualizerState.trackColor("winds"))
                        }
                        legendDot("Bass", RousseauVisualizerState.trackColor("bass"))
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.black.opacity(0.42))
                .clipShape(Capsule())
            }
            .padding(10)
        }
        .frame(height: 224)
    }

    private func legendDot(_ label: String, _ color: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(label)
                .font(.system(size: 9, weight: .semibold))
                .foregroundColor(.white.opacity(0.8))
        }
    }
}
