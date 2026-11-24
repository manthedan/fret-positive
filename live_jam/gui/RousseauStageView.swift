import SwiftUI

// MARK: - Rousseau-Style Guitar-Only Live Light-Up Piano & Note Ribbon Engine (60 FPS Canvas)
// Driven exclusively by PolyphonicGuitarTracker (YOUR acoustic guitar only — zero band clutter!)

struct RisingGuitarRibbon {
    var midi: Int
    var startUptime: Double
    var endUptime: Double? // nil while string is actively ringing!
    var velocity: Double
}

struct GlowParticle {
    var xNorm: Double
    var yOffset: Double
    var vx: Double
    var vy: Double
    var radius: Double
    var bornAt: Double
    var lifetime: Double
    var hueColor: Color
}

@MainActor
final class RousseauVisualizerState: ObservableObject {
    var risingRibbons: [RisingGuitarRibbon] = []
    var particles: [GlowParticle] = []
    var activeGuitarKeys: [Int: Double] = [:] // midi -> luminous brightness 0..1
    var detectedReadout: String = "Play a note or chord..."
    var detectedSubLabel: String = "Guitar-Only Polyphonic Piano Glow"

    static let minMidi = 40 // E2 (low E on acoustic guitar)
    static let maxMidi = 84 // C6 (upper guitar harmonics)

    func reset() {
        risingRibbons.removeAll()
        particles.removeAll()
        activeGuitarKeys.removeAll()
        detectedReadout = "Play a note or chord..."
        detectedSubLabel = "Guitar-Only Polyphonic Piano Glow"
    }

    /// Ingests polyphonic tracked notes from YOUR acoustic guitar (every attack preserved across tap buffers!).
    func ingestPolyphonicGuitar(notes: [TrackedGuitarNote], chordLabel: String?, rms: Double) {
        let now = ProcessInfo.processInfo.systemUptime
        let activeMidiSet = Set(notes.map { max(Self.minMidi, min(Self.maxMidi, $0.midi)) })

        // 1) Release ribbons for any string that stopped ringing
        for i in risingRibbons.indices where risingRibbons[i].endUptime == nil {
            if !activeMidiSet.contains(risingRibbons[i].midi) {
                risingRibbons[i].endUptime = now
            }
        }

        // 2) Update glowing keys, launch crisp fresh ribbons & sparks on every fresh string pluck!
        for n in notes {
            let m = max(Self.minMidi, min(Self.maxMidi, n.midi))
            activeGuitarKeys[m] = max(activeGuitarKeys[m] ?? 0, min(1.0, 0.45 + n.velocity * 0.55))

            let alreadyOpen = risingRibbons.contains { $0.midi == m && $0.endUptime == nil }
            if n.isFreshAttack || !alreadyOpen {
                // Close any previous open ribbon on this exact key (clean re-pluck segmentation!)
                for i in risingRibbons.indices where risingRibbons[i].midi == m && risingRibbons[i].endUptime == nil {
                    risingRibbons[i].endUptime = now - 0.015
                }
                risingRibbons.append(RisingGuitarRibbon(midi: m, startUptime: now, endUptime: nil, velocity: n.velocity))
                let col = Self.registerColor(midi: m)
                spawnSparks(forMidi: m, count: n.isFreshAttack ? 9 : 4, now: now, color: col)
            }
        }

        // 3) Clean, steady musical readout
        if !notes.isEmpty {
            let sorted = notes.sorted { $0.midi < $1.midi }
            let noteNames = sorted.map { Self.midiNoteName($0.midi) }.joined(separator: " • ")
            if let ch = chordLabel, notes.count >= 2 {
                detectedReadout = ch
                detectedSubLabel = noteNames
            } else if let lead = sorted.max(by: { $0.velocity < $1.velocity }) {
                detectedReadout = Self.midiNoteName(lead.midi)
                detectedSubLabel = notes.count > 1 ? noteNames : "Polyphonic Pitch Lock"
            }
        }
    }

    func pruneAndDecay(now: Double) {
        for (k, v) in activeGuitarKeys {
            let next = v * 0.88
            if next < 0.03 { activeGuitarKeys.removeValue(forKey: k) }
            else { activeGuitarKeys[k] = next }
        }
        risingRibbons.removeAll { r in
            if let end = r.endUptime { return (now - end) > 2.8 }
            return (now - r.startUptime) > 8.0
        }
        particles.removeAll { (now - $0.bornAt) > $0.lifetime }
    }

    private func spawnSparks(forMidi midi: Int, count: Int, now: Double, color: Color) {
        let xN = Self.keyCenterNorm(midi: midi)
        for _ in 0..<count {
            particles.append(GlowParticle(
                xNorm: xN + Double.random(in: -0.010...0.010),
                yOffset: Double.random(in: 0...6),
                vx: Double.random(in: -18...18),
                vy: Double.random(in: 36...110),
                radius: Double.random(in: 1.4...3.4),
                bornAt: now,
                lifetime: Double.random(in: 0.45...1.10),
                hueColor: color
            ))
        }
        if particles.count > 220 {
            particles.removeFirst(particles.count - 180)
        }
    }

    /// Subtle Rousseau register gradient: deep warm amber-gold in bass -> radiant ivory-gold in midrange -> celestial ice-gold in treble!
    static func registerColor(midi: Int) -> Color {
        let t = max(0.0, min(1.0, Double(midi - minMidi) / Double(maxMidi - minMidi)))
        if t < 0.45 {
            // Bass strings: warm amber-gold
            return Color(red: 1.0, green: 0.64 + t * 0.35, blue: 0.22 + t * 0.25)
        } else {
            // Mid/Treble melody strings: luminous champagne-cyan-gold shimmer
            let u = (t - 0.45) / 0.55
            return Color(red: 1.0 - u * 0.28, green: 0.82 + u * 0.12, blue: 0.36 + u * 0.60)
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
        if let leftIdx = whiteKeys.firstIndex(of: midi - 1) {
            return (Double(leftIdx) + 1.0) / totalWhite
        }
        return 0.5
    }
}

// MARK: - Rousseau Guitar-Only Light-Up Piano Stage View

struct RousseauStageView: View {
    @ObservedObject var vm: JamStudioViewModel
    @ObservedObject var vis: RousseauVisualizerState

    var body: some View {
        ZStack(alignment: .top) {
            TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { _ in
                Canvas { ctx, size in
                    let now = ProcessInfo.processInfo.systemUptime
                    let kbHeight: CGFloat = 68
                    let stageH = max(40, size.height - kbHeight)
                    let whiteCount = RousseauVisualizerState.whiteKeys.count
                    let whiteW = size.width / CGFloat(max(1, whiteCount))
                    let blackW = whiteW * 0.62
                    let blackH = kbHeight * 0.62

                    // 1) Deep nocturnal concert-hall void
                    let bgRect = CGRect(origin: .zero, size: CGSize(width: size.width, height: stageH))
                    ctx.fill(
                        Path(bgRect),
                        with: .linearGradient(
                            Gradient(colors: [
                                Color(red: 0.035, green: 0.04, blue: 0.068),
                                Color(red: 0.065, green: 0.072, blue: 0.115),
                                Color(red: 0.09, green: 0.092, blue: 0.13)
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

                    // 2) RISING LIVE ACOUSTIC GUITAR RIBBONS ONLY (clean Rousseau Zen aesthetic!)
                    let risePxPerSec: Double = Double(stageH) / 1.9
                    for r in vis.risingRibbons {
                        let ageStart = now - r.startUptime
                        let ageEnd = r.endUptime.map { now - $0 } ?? 0.0
                        let yTop = max(0, stageH - CGFloat(ageStart * risePxPerSec))
                        let yBottom = stageH - CGFloat(max(0.0, ageEnd) * risePxPerSec)
                        if yBottom <= 0 { continue }
                        let h = max(6, yBottom - yTop)
                        let isBlack = RousseauVisualizerState.isBlackKey(r.midi)
                        let w = isBlack ? blackW * 0.90 : whiteW * 0.78
                        let cx = CGFloat(RousseauVisualizerState.keyCenterNorm(midi: r.midi)) * size.width
                        let rect = CGRect(x: cx - w * 0.5, y: yTop, width: w, height: h)
                        let fade = max(0.0, min(1.0, 1.0 - ageEnd / 2.2))
                        let col = RousseauVisualizerState.registerColor(midi: r.midi)

                        // Soft Rousseau bloom halo + crisp luminous ribbon + white-hot core
                        ctx.fill(Path(roundedRect: rect.insetBy(dx: -3.5, dy: -2), cornerRadius: 6), with: .color(col.opacity(0.28 * fade)))
                        ctx.fill(Path(roundedRect: rect, cornerRadius: 4), with: .color(col.opacity(0.92 * fade)))
                        ctx.fill(Path(roundedRect: rect.insetBy(dx: w * 0.28, dy: 1.5), cornerRadius: 2), with: .color(Color.white.opacity(0.58 * fade)))
                    }

                    // 3) RISING EMBER SPARKS
                    for p in vis.particles {
                        let age = now - p.bornAt
                        let frac = max(0.0, min(1.0, age / p.lifetime))
                        let alpha = (1.0 - frac) * (1.0 - frac)
                        let px = CGFloat(p.xNorm) * size.width + CGFloat(p.vx * age)
                        let py = stageH - CGFloat(p.yOffset + p.vy * age)
                        guard py >= 0 && py <= stageH else { continue }
                        let rad = CGFloat(p.radius * (1.0 - frac * 0.45))
                        let dot = CGRect(x: px - rad, y: py - rad, width: rad * 2, height: rad * 2)
                        ctx.fill(Path(ellipseIn: dot), with: .color(p.hueColor.opacity(alpha * 0.92)))
                    }

                    // 4) LUMINOUS LED HORIZON BAR ABOVE THE KEYS
                    let ledRect = CGRect(x: 0, y: stageH - 3, width: size.width, height: 3)
                    ctx.fill(Path(ledRect), with: .color(Color.white.opacity(0.14)))

                    // 5) WHITE PIANO KEYS (lit ONLY by your guitar!)
                    for (idx, m) in RousseauVisualizerState.whiteKeys.enumerated() {
                        let x = CGFloat(idx) * whiteW
                        let keyRect = CGRect(x: x + 0.5, y: stageH, width: max(2, whiteW - 1), height: kbHeight)
                        let gGlow = vis.activeGuitarKeys[m] ?? 0

                        if gGlow > 0.05 {
                            let col = RousseauVisualizerState.registerColor(midi: m)
                            ctx.fill(Path(roundedRect: keyRect, cornerRadius: 3), with: .linearGradient(
                                Gradient(colors: [Color.white, col.opacity(0.55 + gGlow * 0.45)]),
                                startPoint: CGPoint(x: x, y: stageH),
                                endPoint: CGPoint(x: x, y: stageH + kbHeight)
                            ))
                            let halo = CGRect(x: x - 3, y: stageH - 13, width: whiteW + 6, height: 20)
                            ctx.fill(Path(ellipseIn: halo), with: .color(col.opacity(0.58 * gGlow)))
                        } else {
                            ctx.fill(Path(roundedRect: keyRect, cornerRadius: 3), with: .linearGradient(
                                Gradient(colors: [Color(white: 0.90), Color(white: 0.77)]),
                                startPoint: CGPoint(x: x, y: stageH),
                                endPoint: CGPoint(x: x, y: stageH + kbHeight)
                            ))
                        }
                    }

                    // 6) BLACK PIANO KEYS
                    for m in RousseauVisualizerState.minMidi...RousseauVisualizerState.maxMidi where RousseauVisualizerState.isBlackKey(m) {
                        let cx = CGFloat(RousseauVisualizerState.keyCenterNorm(midi: m)) * size.width
                        let keyRect = CGRect(x: cx - blackW * 0.5, y: stageH, width: blackW, height: blackH)
                        let gGlow = vis.activeGuitarKeys[m] ?? 0

                        if gGlow > 0.05 {
                            let col = RousseauVisualizerState.registerColor(midi: m)
                            ctx.fill(Path(roundedRect: keyRect, cornerRadius: 2.5), with: .color(col))
                            let halo = CGRect(x: cx - blackW, y: stageH - 12, width: blackW * 2, height: 16)
                            ctx.fill(Path(ellipseIn: halo), with: .color(col.opacity(0.62 * gGlow)))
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

            // Clean Minimalist Overlay (Detected Guitar Note/Chord + Active Jam Chord Pill when jamming)
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(vis.detectedReadout)
                        .font(.system(size: 20, weight: .black, design: .rounded))
                        .foregroundColor(Color(red: 1.0, green: 0.85, blue: 0.42))
                    Text(vis.detectedSubLabel)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(.white.opacity(0.62))
                }
                Spacer()
                if vm.phase == .jamming {
                    HStack(spacing: 6) {
                        Text("CHART")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundColor(.white.opacity(0.5))
                        Text("\(vm.currentChord)  →  \(vm.nextChord)")
                            .font(.system(size: 14, weight: .heavy, design: .rounded))
                            .foregroundColor(.white)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Color.black.opacity(0.48))
                    .clipShape(Capsule())
                }
            }
            .padding(10)
        }
        .frame(height: 224)
    }
}
