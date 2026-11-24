import SwiftUI

// MARK: - Rousseau-Style Guitar-Only Live Light-Up Piano (Council v2: 120 Hz Event-Driven + Backdated Ribbons + LED Onset Pulse)

struct RisingGuitarRibbon {
    let voiceID: UInt64
    let midi: Int
    let onsetHostSec: Double     // Backdated exact acoustic pluck timestamp (preserves 134ms 16th-note rhythm!)
    var releaseHostSec: Double?  // nil while string is actively ringing!
    let velocity: Double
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
    var ribbons: [RisingGuitarRibbon] = []
    var particles: [GlowParticle] = []
    // Per-key visual envelope state (computed continuously from elapsed time in 120Hz Canvas -> ZERO 10Hz pulsing!)
    var keyState: [Int: (onsetHost: Double, releaseHost: Double?, velocity: Double)] = [:]
    var lastHorizonPulseHost: Double = -10.0
    var lastHorizonPulseStrength: Double = 0.0

    @Published var detectedReadout: String = "Play a note or chord..."
    @Published var detectedSubLabel: String = "Hybrid JIT-MPE + SuperFlux • Guitar Only"

    private var activeVoicePitches: [UInt64: Int] = [:]
    private var activeChordLabel: String? = nil

    static let minMidi = 40 // E2 (low E on acoustic guitar)
    static let maxMidi = 84 // C6

    func reset() {
        ribbons.removeAll()
        particles.removeAll()
        keyState.removeAll()
        activeVoicePitches.removeAll()
        activeChordLabel = nil
        lastHorizonPulseHost = -10.0
        lastHorizonPulseStrength = 0.0
        detectedReadout = "Play a note or chord..."
        detectedSubLabel = "Hybrid JIT-MPE + SuperFlux • Guitar Only"
    }

    /// Consumes exact timestamped `GuitarVisualEvent`s from PolyphonicGuitarTracker (Astra + Fable Council architecture!).
    func ingest(events: [GuitarVisualEvent], jamStartHostSec: Double) {
        let now = ProcessInfo.processInfo.systemUptime
        var readoutDirty = false

        for ev in events {
            switch ev.kind {
            case .onsetPulse(let strength):
                // Immediate ~15ms tactile LED horizon bar pulse (never flashes a wrong provisional key!)
                lastHorizonPulseHost = now
                lastHorizonPulseStrength = max(lastHorizonPulseStrength * 0.5, strength)

            case .noteOn(let voiceID, let midi, let onsetSec, let velocity, _):
                let m = max(Self.minMidi, min(Self.maxMidi, midi))
                // Backdate ribbon top to exact physical pluck time (clamped reasonably to avoid stale jumps)
                let estOnsetHost = min(now, max(now - 0.12, jamStartHostSec + onsetSec))

                // Close any earlier open ribbon on this exact MIDI key at the exact pluck boundary
                for i in ribbons.indices where ribbons[i].midi == m && ribbons[i].releaseHostSec == nil {
                    ribbons[i].releaseHostSec = estOnsetHost
                }
                ribbons.append(RisingGuitarRibbon(
                    voiceID: voiceID,
                    midi: m,
                    onsetHostSec: estOnsetHost,
                    releaseHostSec: nil,
                    velocity: velocity
                ))
                keyState[m] = (onsetHost: estOnsetHost, releaseHost: nil, velocity: velocity)
                activeVoicePitches[voiceID] = m
                spawnSparks(forMidi: m, count: Int(6 + velocity * 7), now: now, color: Self.registerColor(midi: m))
                readoutDirty = true

            case .noteOff(let voiceID, let midi):
                let m = max(Self.minMidi, min(Self.maxMidi, midi))
                let relHost = min(now, max(now - 0.05, jamStartHostSec + ev.commitTimeSec))
                for i in ribbons.indices where ribbons[i].voiceID == voiceID && ribbons[i].releaseHostSec == nil {
                    ribbons[i].releaseHostSec = relHost
                }
                activeVoicePitches.removeValue(forKey: voiceID)
                // Only release key glow if no newer voice owns this exact MIDI key!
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
            let uniqueNotes = Array(Set(activeVoicePitches.values)).sorted()
            if !uniqueNotes.isEmpty {
                let noteStr = uniqueNotes.map { Self.midiNoteName($0) }.joined(separator: " • ")
                if let ch = activeChordLabel, uniqueNotes.count >= 2 {
                    detectedReadout = ch
                    detectedSubLabel = noteStr
                } else if let latestMidi = ribbons.last?.midi {
                    detectedReadout = Self.midiNoteName(latestMidi)
                    detectedSubLabel = uniqueNotes.count > 1 ? noteStr : "Differential Pitch Lock"
                }
            }
        }
    }

    func prune(now: Double) {
        ribbons.removeAll { r in
            if let rel = r.releaseHostSec { return (now - rel) > 2.6 }
            return (now - r.onsetHostSec) > 7.0
        }
        particles.removeAll { (now - $0.bornAt) > $0.lifetime }
        for (m, ks) in keyState {
            if let rel = ks.releaseHost, (now - rel) > 0.65 {
                keyState.removeValue(forKey: m)
            }
        }
    }

    private func spawnSparks(forMidi midi: Int, count: Int, now: Double, color: Color) {
        let xN = Self.keyCenterNorm(midi: midi)
        for _ in 0..<count {
            particles.append(GlowParticle(
                xNorm: xN + Double.random(in: -0.010...0.010),
                yOffset: Double.random(in: 0...6),
                vx: Double.random(in: -18...18),
                vy: Double.random(in: 38...115),
                radius: Double.random(in: 1.4...3.3),
                bornAt: now,
                lifetime: Double.random(in: 0.42...1.05),
                hueColor: color
            ))
        }
        if particles.count > 240 {
            particles.removeFirst(particles.count - 190)
        }
    }

    /// Subtle Rousseau register gradient: warm amber-gold bass -> radiant ivory-gold mids -> luminous ice-gold treble
    static func registerColor(midi: Int) -> Color {
        let t = max(0.0, min(1.0, Double(midi - minMidi) / Double(maxMidi - minMidi)))
        if t < 0.45 {
            return Color(red: 1.0, green: 0.64 + t * 0.35, blue: 0.22 + t * 0.25)
        } else {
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

// MARK: - 120 Hz ProMotion Rousseau Guitar-Only Light-Up Piano Stage View

struct RousseauStageView: View {
    @ObservedObject var vm: JamStudioViewModel
    @ObservedObject var vis: RousseauVisualizerState

    var body: some View {
        ZStack(alignment: .top) {
            TimelineView(.animation(minimumInterval: 1.0 / 120.0)) { timeline in
                Canvas { ctx, size in
                    let _ = timeline.date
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
                                Color(red: 0.032, green: 0.038, blue: 0.065),
                                Color(red: 0.062, green: 0.070, blue: 0.112),
                                Color(red: 0.088, green: 0.090, blue: 0.128)
                            ]),
                            startPoint: .zero,
                            endPoint: CGPoint(x: 0, y: stageH)
                        )
                    )

                    // Subtle C-octave guide lines
                    for (idx, m) in RousseauVisualizerState.whiteKeys.enumerated() where m % 12 == 0 {
                        let x = CGFloat(idx) * whiteW
                        var p = Path()
                        p.move(to: CGPoint(x: x, y: 0))
                        p.addLine(to: CGPoint(x: x, y: stageH))
                        ctx.stroke(p, with: .color(Color.white.opacity(0.05)), lineWidth: 1)
                    }

                    // 2) BACKDATED RISING GUITAR RIBBONS (with crisp attack cap for contiguous 134ms re-plucks!)
                    let risePxPerSec: Double = Double(stageH) / 1.85
                    for r in vis.ribbons {
                        let ageStart = max(0.0, now - r.onsetHostSec)
                        let ageEnd = r.releaseHostSec.map { max(0.0, now - $0) } ?? 0.0
                        let yTop = max(0, stageH - CGFloat(ageStart * risePxPerSec))
                        let yBottom = stageH - CGFloat(ageEnd * risePxPerSec)
                        if yBottom <= 0 || yBottom <= yTop + 1 { continue }
                        let h = max(5, yBottom - yTop)
                        let isBlack = RousseauVisualizerState.isBlackKey(r.midi)
                        let w = isBlack ? blackW * 0.90 : whiteW * 0.78
                        let cx = CGFloat(RousseauVisualizerState.keyCenterNorm(midi: r.midi)) * size.width
                        let rect = CGRect(x: cx - w * 0.5, y: yTop, width: w, height: h)
                        let fade = max(0.0, min(1.0, 1.0 - ageEnd / 2.2))
                        let col = RousseauVisualizerState.registerColor(midi: r.midi)

                        // Soft bloom halo + luminous ribbon + bright inner core
                        ctx.fill(Path(roundedRect: rect.insetBy(dx: -3.5, dy: -1.5), cornerRadius: 6), with: .color(col.opacity(0.26 * fade)))
                        ctx.fill(Path(roundedRect: rect, cornerRadius: 4), with: .color(col.opacity(0.92 * fade)))
                        ctx.fill(Path(roundedRect: rect.insetBy(dx: w * 0.28, dy: 1.5), cornerRadius: 2), with: .color(Color.white.opacity(0.55 * fade)))

                        // Crisp bright attack cap at the leading top edge (clearly separates 134ms same-string re-plucks!)
                        let capH = min(4.0, h * 0.45)
                        let capRect = CGRect(x: rect.minX + 1, y: rect.minY, width: max(2, rect.width - 2), height: capH)
                        ctx.fill(Path(roundedRect: capRect, cornerRadius: 2), with: .color(Color.white.opacity(0.88 * fade)))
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

                    // 4) INSTANT ~15ms ROUSSEAU LED HORIZON PULSE BAR RIGHT ABOVE THE KEYS
                    let pulseAge = now - vis.lastHorizonPulseHost
                    let pulseAmt = (pulseAge >= 0 && pulseAge < 0.22)
                        ? exp(-pulseAge / 0.065) * vis.lastHorizonPulseStrength
                        : 0.0
                    let ledRect = CGRect(x: 0, y: stageH - 3, width: size.width, height: 3)
                    ctx.fill(Path(ledRect), with: .color(Color(red: 1.0, green: 0.86, blue: 0.50).opacity(0.14 + pulseAmt * 0.65)))
                    if pulseAmt > 0.04 {
                        let ledGlow = CGRect(x: 0, y: stageH - 9, width: size.width, height: 10)
                        ctx.fill(Path(ledGlow), with: .color(Color(red: 1.0, green: 0.80, blue: 0.36).opacity(pulseAmt * 0.24)))
                    }

                    // Continuous time-based key glow evaluator (ZERO 10Hz pulsing!)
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

                    // 5) WHITE PIANO KEYS
                    for (idx, m) in RousseauVisualizerState.whiteKeys.enumerated() {
                        let x = CGFloat(idx) * whiteW
                        let keyRect = CGRect(x: x + 0.5, y: stageH, width: max(2, whiteW - 1), height: kbHeight)
                        let gGlow = keyGlow(m)

                        if gGlow > 0.04 {
                            let col = RousseauVisualizerState.registerColor(midi: m)
                            ctx.fill(Path(roundedRect: keyRect, cornerRadius: 3), with: .linearGradient(
                                Gradient(colors: [Color.white, col.opacity(0.45 + gGlow * 0.55)]),
                                startPoint: CGPoint(x: x, y: stageH),
                                endPoint: CGPoint(x: x, y: stageH + kbHeight)
                            ))
                            let halo = CGRect(x: x - 3, y: stageH - 13, width: whiteW + 6, height: 20)
                            ctx.fill(Path(ellipseIn: halo), with: .color(col.opacity(0.60 * gGlow)))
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
                        let gGlow = keyGlow(m)

                        if gGlow > 0.04 {
                            let col = RousseauVisualizerState.registerColor(midi: m)
                            ctx.fill(Path(roundedRect: keyRect, cornerRadius: 2.5), with: .color(col.opacity(0.55 + gGlow * 0.45)))
                            let halo = CGRect(x: cx - blackW, y: stageH - 12, width: blackW * 2, height: 16)
                            ctx.fill(Path(ellipseIn: halo), with: .color(col.opacity(0.65 * gGlow)))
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
                if vm.phase == .soloMonitor {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(vm.micLevel > 0.08 ? Color(red: 0.22, green: 0.88, blue: 0.56) : Color.white.opacity(0.28))
                            .frame(width: 7, height: 7)
                            .shadow(color: vm.micLevel > 0.08 ? Color(red: 0.22, green: 0.88, blue: 0.56).opacity(0.9) : .clear, radius: 5)
                        Text("MIC")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundColor(.white.opacity(0.55))
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.12)).frame(width: 48, height: 5)
                            Capsule()
                                .fill(Color(red: 1.0, green: 0.82, blue: 0.36))
                                .frame(width: max(3, 48 * CGFloat(vm.micLevel)), height: 5)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.black.opacity(0.48))
                    .clipShape(Capsule())
                } else if vm.phase == .jamming {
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
