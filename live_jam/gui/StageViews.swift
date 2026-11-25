import SwiftUI

// MARK: - Room Lighting Backdrop
//
// A few large, restrained additive light pools painted in one Canvas at 30 fps. The room breathes with the beat,
// brightens with the band's energy tier and the guitar's dynamics, narrows to a soloist's spotlight
// when the ear hears a lead line, and drops to a hush for breakdowns.

struct StageBackdrop: View {
    let theme: StageTheme
    let signal: StageSignal
    /// Soundhole centre in unit coordinates of the window (the spotlight follows it).
    var focus: UnitPoint = UnitPoint(x: 0.5, y: 0.36)
    /// Full frame rate only while the band is live; the idle room just drifts.
    var lively: Bool = true

    var body: some View {
        TimelineView(.animation(minimumInterval: lively ? 1.0 / 30.0 : 1.0 / 12.0)) { tl in
            Canvas { ctx, size in
                StageBackdrop.draw(&ctx, size: size, theme: theme, f: signal.frame(), focus: focus,
                                   time: tl.date.timeIntervalSinceReferenceDate)
            }
        }
        .accessibilityHidden(true)
    }

    private static func pool(_ ctx: inout GraphicsContext, center: CGPoint, radius: CGFloat, color: Color, alpha: Double) {
        guard alpha > 0.004, radius > 1 else { return }
        let rect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        let gradient = Gradient(stops: [
            .init(color: color.opacity(min(1.0, alpha)), location: 0.0),
            .init(color: color.opacity(min(1.0, alpha) * 0.40), location: 0.45),
            .init(color: color.opacity(0.0), location: 1.0),
        ])
        ctx.fill(Path(ellipseIn: rect), with: .radialGradient(gradient, center: center, startRadius: 0, endRadius: radius))
    }

    static func draw(_ ctx: inout GraphicsContext, size: CGSize, theme: StageTheme, f: StageSignal.Frame, focus: UnitPoint, time: Double) {
        let w = size.width
        let h = size.height
        let full = CGRect(origin: .zero, size: size)
        ctx.fill(Path(full), with: .linearGradient(
            Gradient(colors: [theme.baseTop, theme.baseBottom]),
            startPoint: CGPoint(x: w * 0.5, y: 0), endPoint: CGPoint(x: w * 0.5, y: h)))

        let energy = f.energy
        let live = f.clock == .live || f.clock == .steps
        let beat = f.beatPulse * (f.isDownbeat ? 1.0 : 0.5) * (live ? 1.0 : 0.35)
        let big = max(w, h)
        let fc = CGPoint(x: w * focus.x, y: h * focus.y)

        var light = ctx
        light.blendMode = .plusLighter

        // Key light from above
        pool(&light,
             center: CGPoint(x: w * (0.5 + 0.10 * sin(time * 0.11)), y: -h * 0.10),
             radius: big * 0.80, color: theme.glowA, alpha: 0.05 + 0.17 * energy + 0.02 * beat)
        // Floor washes
        pool(&light,
             center: CGPoint(x: w * (0.10 + 0.07 * cos(time * 0.07)), y: h * 1.06),
             radius: w * 0.58, color: theme.glowB, alpha: 0.045 + 0.15 * energy)
        pool(&light,
             center: CGPoint(x: w * (0.92 + 0.05 * sin(time * 0.09 + 1.3)), y: h * 0.98),
             radius: w * 0.46, color: theme.glowA, alpha: 0.03 + 0.09 * energy)
        // Spotlight on the soundhole: your dynamics and the downbeat live here
        pool(&light, center: fc, radius: min(w, h) * (0.44 + 0.06 * f.mic), color: theme.accent,
             alpha: 0.03 + 0.04 * energy + 0.07 * f.mic + 0.03 * beat)
        if f.lead > 0.01 {
            pool(&light, center: fc, radius: min(w, h) * 0.36, color: theme.accent2, alpha: 0.12 * f.lead)
        }

        // Band moments
        switch f.moment {
        case .slam where f.momentAge < 1.0:
            // The slam blooms in the accent itself, tight on the instrument: the venue's key light keeps
            // the room's own hue at the edges, so the peak never stirs two colours into mud.
            light.fill(Path(full), with: .color(theme.accent.opacity(0.06 * exp(-f.momentAge / 0.20))))
            pool(&light, center: fc, radius: big * 0.52, color: theme.accent, alpha: 0.13 * exp(-f.momentAge / 0.35))
        case .answer where f.momentAge < 1.8:
            let p = f.momentAge / 1.8
            pool(&light, center: CGPoint(x: w * (0.15 + 0.7 * p), y: h * 0.30), radius: w * 0.34,
                 color: theme.accent2, alpha: 0.26 * sin(Double.pi * p))
        case .finale where f.momentAge < 6.0:
            pool(&light, center: fc, radius: big * 0.75, color: theme.accent, alpha: 0.22 * min(1.0, f.momentAge / 1.2) * max(0.0, 1.0 - f.momentAge / 6.0))
        case .lift where f.momentAge < 1.4:
            pool(&light, center: CGPoint(x: w * 0.5, y: h * 1.05), radius: w * 0.7, color: theme.glowB, alpha: 0.22 * exp(-f.momentAge / 0.45))
        default:
            break
        }

        // Vignette keeps the eye on the chord
        let vignette = Gradient(stops: [
            .init(color: .black.opacity(0.0), location: 0.0),
            .init(color: .black.opacity(0.0), location: 0.42),
            .init(color: .black.opacity(0.56), location: 1.0),
        ])
        ctx.fill(Path(full), with: .radialGradient(vignette, center: CGPoint(x: w * 0.5, y: h * 0.42), startRadius: 0, endRadius: big * 0.78))
    }
}

// MARK: - The Soundhole
//
// One instrument-shaped readout for everything rhythmic: a four-segment beat ring with a smooth
// playhead (one lap per bar), four countable beat pips under the chord, a rosette that resonates with
// the guitar's level, and ripples for every pick attack the SuperFlux detector hears.

struct SoundholeView: View {
    let theme: StageTheme
    let signal: StageSignal
    let size: CGFloat
    var lively: Bool = true
    /// Hidden while the disc carries calibration / warm-up copy.
    var showPips: Bool = true

    static let noteNames = ["C", "C♯", "D", "E♭", "E", "F", "F♯", "G", "A♭", "A", "B♭", "B"]

    var body: some View {
        TimelineView(.animation(minimumInterval: lively ? 1.0 / 60.0 : 1.0 / 30.0)) { tl in
            Canvas { ctx, canvas in
                SoundholeView.draw(&ctx, canvas: canvas, radius: size / 2, theme: theme, f: signal.frame(),
                                   time: tl.date.timeIntervalSinceReferenceDate, showPips: showPips)
            }
        }
        .frame(width: size * 1.7, height: size * 1.7)
        .frame(width: size, height: size)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private static func point(_ c: CGPoint, _ r: CGFloat, progress p: Double) -> CGPoint {
        let a = -Double.pi / 2 + 2 * Double.pi * p
        return CGPoint(x: c.x + r * CGFloat(cos(a)), y: c.y + r * CGFloat(sin(a)))
    }

    private static func arc(_ c: CGPoint, _ r: CGFloat, from p0: Double, to p1: Double) -> Path {
        var path = Path()
        guard p1 > p0 else { return path }
        let steps = max(2, Int((p1 - p0) * 160))
        for i in 0...steps {
            let p = p0 + (p1 - p0) * Double(i) / Double(steps)
            let pt = point(c, r, progress: p)
            if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
        }
        return path
    }

    private static func circle(_ c: CGPoint, _ r: CGFloat) -> Path {
        Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
    }

    static func draw(_ ctx: inout GraphicsContext, canvas: CGSize, radius R: CGFloat, theme: StageTheme, f: StageSignal.Frame, time: Double, showPips: Bool = true) {
        let c = CGPoint(x: canvas.width / 2, y: canvas.height / 2)
        let r0 = R * 0.70
        let rb = R * 0.795
        let locked = f.clock == .live || f.clock == .steps
        // Idle rests on beat 1: nothing sweeps and nothing counts until the band is actually playing.
        // The room keeps a slow breath of warmth (with a whisper of the chosen tempo) instead.
        let resting = f.clock == .idle
        let breath = 0.5 + 0.5 * sin(time * 1.15)
        let lead = f.lead
        let beatAmt = resting ? 0.0 : f.beatPulse * (f.isDownbeat ? 1.0 : 0.5)

        var light = ctx
        light.blendMode = .plusLighter

        // Halo behind the instrument
        let haloAlpha = 0.08 + 0.18 * f.mic + (locked ? 0.08 : 0.025) * beatAmt + (resting ? 0.030 * breath : 0.0)
        let haloR = R * 1.55
        light.fill(circle(c, haloR), with: .radialGradient(
            Gradient(stops: [
                .init(color: theme.accent.opacity(haloAlpha), location: 0.0),
                .init(color: theme.accent.opacity(haloAlpha * 0.55), location: 0.50),
                .init(color: theme.accent.opacity(0.0), location: 1.0),
            ]), center: c, startRadius: r0 * 0.6, endRadius: haloR))

        // Dark glass disc that carries the chord
        ctx.fill(circle(c, r0), with: .radialGradient(
            Gradient(colors: [Color.black.opacity(0.62), Color.black.opacity(0.46)]),
            center: c, startRadius: 0, endRadius: r0))
        // Deep dark core behind the hero chord: cream glyphs stay above 12:1 even at peak venue glow.
        ctx.fill(circle(c, r0 * 0.93), with: .color(Color.black.opacity(0.62)))
        ctx.stroke(circle(c, r0), with: .color(theme.ink.opacity(0.18)), lineWidth: 1)
        if beatAmt > 0.02 {
            light.stroke(circle(c, r0), with: .color(theme.accent.opacity((locked ? 0.55 : 0.14) * beatAmt)), lineWidth: max(1.5, R * 0.014))
        } else if resting {
            light.stroke(circle(c, r0), with: .color(theme.accent.opacity(0.05 + 0.07 * breath)), lineWidth: max(1.5, R * 0.012))
        }

        // Rosette: three rings that stand still in silence and resonate like strings when you play
        var pluck = 0.0
        for rp in f.ripples { pluck = max(pluck, rp.strength * exp(-rp.age / 0.22)) }
        let waves: [Double] = [6, 8, 12]
        for k in 0..<3 {
            let baseR = R * (0.905 + 0.048 * CGFloat(k))
            let amp = R * CGFloat((0.030 * f.mic + 0.020 * pluck) * (1.0 - 0.22 * Double(k)))
            let alpha = 0.16 + 0.36 * f.mic + 0.16 * pluck
            var ring = Path()
            if amp < 0.35 {
                ring = circle(c, baseR)
            } else {
                let n = 144
                let spin = time * 0.35 * (k % 2 == 0 ? 1.0 : -1.0)
                let shimmer = cos(time * 34.0 + Double(k) * 1.9)
                for i in 0...n {
                    let p = Double(i) / Double(n)
                    let r = baseR + amp * CGFloat(sin(waves[k] * (2 * Double.pi * p + spin)) * shimmer)
                    let pt = point(c, r, progress: p)
                    if i == 0 { ring.move(to: pt) } else { ring.addLine(to: pt) }
                }
                ring.closeSubpath()
            }
            // The middle ring always carries the venue's sibling hue (cobalt in the Blues lounge, champagne
            // at the Midnight Session); when you take a lead the outer rings join it in the primary accent,
            // so the wobble stays inside the room's own two-colour family.
            let sibling = k == 1
            ctx.stroke(ring, with: .color((sibling ? theme.accent2 : theme.ink).opacity(alpha * (sibling ? 1.25 : 1.0) * (1.0 - 0.75 * lead))),
                       lineWidth: sibling ? 1.3 : 1.1)
            if lead > 0.02 {
                ctx.stroke(ring, with: .color((sibling ? theme.accent2 : theme.accent).opacity(min(1.0, alpha * 1.3) * lead)), lineWidth: 1.3)
            }
        }

        // Pick-attack ripples
        for rp in f.ripples {
            let t = rp.age / 1.1
            let rr = R * CGFloat(1.03 + 0.52 * t)
            let a = rp.strength * 0.50 * pow(1.0 - t, 2.0)
            if a > 0.01 {
                light.stroke(circle(c, rr), with: .color(theme.accent.opacity(a)), lineWidth: 1.6)
            }
        }

        // Beat ring
        let lineW = max(4, R * 0.048)
        let gap = 0.014
        let progress = resting ? 0.0 : f.barProgress
        let capStyle = StrokeStyle(lineWidth: lineW, lineCap: .round, lineJoin: .round)
        for i in 0..<4 {
            let p0 = Double(i) / 4.0 + gap
            let p1 = Double(i + 1) / 4.0 - gap
            ctx.stroke(arc(c, rb, from: p0, to: p1), with: .color(theme.ink.opacity(0.16)), style: capStyle)
            guard f.clock != .frozen else { continue }
            let fillEnd = min(p1, progress)
            if fillEnd > p0 {
                let a = locked ? 0.96 : 0.30
                ctx.stroke(arc(c, rb, from: p0, to: fillEnd), with: .color(theme.accent.opacity(a)), style: capStyle)
            }
            if locked, i == f.beatIndex, f.beatPulse > 0.03 {
                light.stroke(arc(c, rb, from: p0, to: p1), with: .color(theme.accent.opacity(0.40 * f.beatPulse)),
                             style: StrokeStyle(lineWidth: lineW * 1.9, lineCap: .round))
            }
        }

        if f.clock == .frozen {
            // Warm-up comet while instruments load / the room is measured
            let head = (time * 0.85).truncatingRemainder(dividingBy: 1.0)
            for s in 0..<10 {
                let a0 = head - 0.20 + 0.02 * Double(s)
                let seg = arc(c, rb, from: a0, to: a0 + 0.021)
                ctx.stroke(seg, with: .color(theme.accent.opacity(0.08 + 0.085 * Double(s))), style: capStyle)
            }
        } else {
            // Playhead (idle: parked at twelve o'clock, breathing, ready for beat 1)
            let ph = point(c, rb, progress: progress)
            let glowR = R * (resting ? 0.10 + 0.02 * CGFloat(breath) : 0.11)
            let glowA = locked ? 0.75 : (resting ? 0.26 + 0.16 * breath + 0.10 * f.beatPulse : 0.30)
            light.fill(circle(ph, glowR), with: .radialGradient(
                Gradient(colors: [theme.accent.opacity(glowA), theme.accent.opacity(0.0)]),
                center: ph, startRadius: 0, endRadius: glowR))
            ctx.fill(circle(ph, max(3, R * 0.030)), with: .color(Color.white.opacity(locked ? 1.0 : (resting ? 0.66 : 0.55))))
        }

        // Band moments, drawn on the instrument itself
        switch f.moment {
        case .slam where f.momentAge < 0.8:
            let t = f.momentAge / 0.8
            // A slim shock ring: it announces the slam, then gets out of the timing comet's way.
            light.stroke(circle(c, R * CGFloat(1.0 + 1.1 * t)), with: .color(theme.accent.opacity(0.58 * (1.0 - t))), lineWidth: 2.2 * (1.0 - t) + 0.8)
        case .answer where f.momentAge < 1.8:
            let t = f.momentAge / 1.8
            let a = sin(Double.pi * t)
            let ro = R * 1.0
            light.stroke(arc(c, ro, from: t - 0.10, to: t + 0.10), with: .color(theme.accent2.opacity(0.9 * a)),
                         style: StrokeStyle(lineWidth: 3, lineCap: .round))
            light.stroke(arc(c, ro, from: 0.9 - t, to: 1.1 - t), with: .color(theme.accent2.opacity(0.9 * a)),
                         style: StrokeStyle(lineWidth: 3, lineCap: .round))
        case .nod where f.momentAge < 0.6:
            let t = f.momentAge / 0.6
            light.stroke(circle(c, rb), with: .color(theme.accent2.opacity(0.7 * (1.0 - t))), lineWidth: lineW * (1.0 + 1.4 * t))
        case .finale where f.momentAge < 5.0:
            let t = (f.momentAge.truncatingRemainder(dividingBy: 1.6)) / 1.6
            light.stroke(circle(c, R * CGFloat(1.0 + 0.7 * t)), with: .color(theme.accent.opacity(0.45 * (1.0 - t))), lineWidth: 2)
        default:
            break
        }

        // Four countable beat pips under the chord:  ● ○ ○ ○
        if showPips, f.clock != .frozen, f.clock != .solo {
            BeatPips.draw(&ctx, center: CGPoint(x: c.x, y: c.y + r0 * 0.635), radius: max(5.5, R * 0.040), spacing: R * 0.178,
                          theme: theme, f: f)
        }
    }
}

// MARK: - Hero Stage (grip · soundhole · next)

struct SoundholeCenterKey: PreferenceKey {
    static let defaultValue: CGPoint? = nil
    static func reduce(value: inout CGPoint?, nextValue: () -> CGPoint?) {
        value = nextValue() ?? value
    }
}

struct HeroStage: View {
    @ObservedObject var vm: JamStudioViewModel

    var body: some View {
        GeometryReader { geo in
            let theme = vm.theme
            let diameter = max(170, min(geo.size.height * 0.86, geo.size.width * 0.34, 520))
            let centerW = diameter * 1.16
            let sideW = max(110, (geo.size.width - centerW) / 2)
            HStack(spacing: 0) {
                flank(theme: theme, diameter: diameter, isNext: false)
                    .frame(width: sideW)
                ZStack {
                    SoundholeView(theme: theme, signal: vm.signal, size: diameter, lively: vm.phase != .idle, showPips: showsChords)
                    discContent(theme: theme, diameter: diameter)
                        .frame(width: diameter * 0.60, height: diameter * 0.62)
                }
                .frame(width: centerW, height: diameter)
                .background(
                    GeometryReader { g in
                        Color.clear.preference(
                            key: SoundholeCenterKey.self,
                            value: CGPoint(x: g.frame(in: .named("stage")).midX, y: g.frame(in: .named("stage")).midY))
                    }
                )
                flank(theme: theme, diameter: diameter, isNext: true)
                    .frame(width: sideW)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    // MARK: Disc content

    /// `NOW` while you set up; the position inside the chart once the band is in (`BAR 1 OF 4`). The loop
    /// count is said once, beside the elapsed time in the narration strip.
    private var heroCaption: String {
        vm.phase == .jamming ? vm.barPositionCaption : "NOW"
    }

    @ViewBuilder
    private func discContent(theme: StageTheme, diameter: CGFloat) -> some View {
        let labelSize = max(11, diameter * 0.036)
        switch vm.phase {
        case .idle, .jamming, .soloMonitor:
            VStack(spacing: diameter * 0.008) {
                Text(heroCaption)
                    .stageLabel(vm.phase == .jamming ? theme.accent : theme.ink.opacity(0.84), size: labelSize * (vm.phase == .jamming ? 1.12 : 1.0))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                ZStack {
                    ChordGlyph(label: vm.currentChord, size: diameter * 0.30,
                               design: theme.heroDesign, weight: theme.heroWeight,
                               color: theme.ink, bassColor: theme.accent, minScale: 0.55)
                        .lineLimit(1)
                        .minimumScaleFactor(0.55)
                        .id(vm.currentChord)
                        .transition(.asymmetric(
                            insertion: .scale(scale: 0.88).combined(with: .opacity),
                            removal: .scale(scale: 1.06).combined(with: .opacity)))
                }
                .frame(maxWidth: .infinity)
                .frame(height: diameter * 0.34)
                .animation(.spring(response: 0.26, dampingFraction: 0.72), value: vm.currentChord)
                // Room for the four beat pips the soundhole draws under the chord.
                Color.clear.frame(height: diameter * 0.13)
            }
        case .countingIn(let beat, _):
            VStack(spacing: diameter * 0.008) {
                Text("COUNT-IN  ·  THEN \(ChordParts(vm.currentChord).plain)")
                    .stageLabel(theme.accent, size: labelSize)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text("\(beat)")
                    .font(.system(size: diameter * 0.30, weight: theme.heroWeight, design: theme.heroDesign))
                    .monospacedDigit()
                    .foregroundStyle(beat == 1 ? theme.accent : theme.ink)
                    .id(beat)
                    .transition(.asymmetric(insertion: .scale(scale: 1.35).combined(with: .opacity), removal: .opacity))
                    .frame(height: diameter * 0.34)
                    .animation(.spring(response: 0.22, dampingFraction: 0.6), value: beat)
                Color.clear.frame(height: diameter * 0.13)
            }
        case .starting:
            VStack(spacing: diameter * 0.03) {
                Image(systemName: "music.quarternote.3")
                    .font(.system(size: diameter * 0.13, weight: .semibold))
                    .foregroundStyle(theme.accent)
                Text("Warming up\nthe band")
                    .font(.system(size: max(13, diameter * 0.065), weight: .semibold, design: .rounded))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(theme.ink.opacity(0.92))
            }
        case .calibrating(let step, let beat, let total):
            calibrationContent(theme: theme, diameter: diameter, step: step, beat: beat, total: total)
        }
    }

    @ViewBuilder
    private func calibrationContent(theme: StageTheme, diameter: CGFloat, step: CalibrationStep, beat: Int, total: Int) -> some View {
        let title: String = {
            switch step {
            case .warmup: return "Getting ready"
            case .noise:  return "Stay quiet"
            case .countIn: return "Listen"
            case .tap:    return "Clap or strum!"
            case .done:   return "Got it"
            }
        }()
        let symbol: String = {
            switch step {
            case .warmup: return "metronome"
            case .noise:  return "ear"
            case .countIn: return "metronome"
            case .tap:    return "hand.tap.fill"
            case .done:   return "checkmark"
            }
        }()
        VStack(spacing: diameter * 0.02) {
            Text("CALIBRATION").stageLabel(theme.accent, size: max(11, diameter * 0.036))
            if step == .countIn || step == .tap {
                Text("\(beat)")
                    .font(.system(size: diameter * 0.28, weight: theme.heroWeight, design: theme.heroDesign))
                    .monospacedDigit()
                    .foregroundStyle(step == .tap ? theme.accent : theme.ink.opacity(0.86))
                    .id("\(step == .tap ? "t" : "c")\(beat)")
                    .transition(.asymmetric(insertion: .scale(scale: 1.4).combined(with: .opacity), removal: .opacity))
                    .frame(height: diameter * 0.28)
                    .animation(.spring(response: 0.22, dampingFraction: 0.6), value: beat)
            } else {
                Image(systemName: symbol)
                    .font(.system(size: diameter * 0.15, weight: .semibold))
                    .foregroundStyle(theme.accent)
                    .frame(height: diameter * 0.28)
            }
            Text(title)
                .font(.system(size: max(13, diameter * 0.064), weight: .bold, design: .rounded))
                .foregroundStyle(theme.ink)
            Text(step == .tap ? "on each of the \(total) clicks" : (step == .countIn ? "four clicks, then your turn" : (step == .noise ? "measuring the room" : " ")))
                .font(.system(size: max(11, diameter * 0.040), weight: .medium, design: .rounded))
                .foregroundStyle(theme.ink.opacity(0.80))
        }
    }

    // MARK: Flanks — GRIP ← hero chord → NEXT. Both fret diagrams share one baseline.

    private var showsChords: Bool {
        switch vm.phase {
        case .idle, .jamming, .countingIn: return true
        default: return false
        }
    }

    private var isCountIn: Bool {
        if case .countingIn = vm.phase { return true }
        return false
    }

    /// Left: `GRIP` and the diagram for the chord in the soundhole (the chord's name is said once, in the
    /// hero) — during the count-in it becomes `ENTRY · D`, the chord you come in on. Right: the next
    /// *different* chord with its diagram: `NEXT →` when it changes on the next bar, `NEXT · 2 BEATS →`
    /// inside a split bar, and `HOLD · 3 BARS  A7 AT BAR 5 →` when the current chord repeats first.
    /// With a capo both diagrams show the shape the hand plays, named as an instruction under each one
    /// (`Play C shape` / `Play Gm barre · fr 5`); a shape up the neck adds a quiet `3 above capo`.
    private func flank(theme: StageTheme, diameter: CGFloat, isNext: Bool) -> some View {
        let gripW = min(150, max(84, diameter * 0.33))
        let gripH = gripW / 0.86
        let glyph = min(64, max(34, diameter * 0.152))
        let labelSize = max(11, diameter * 0.032)
        let ahead = vm.lookahead
        let countIn = isCountIn
        // The chord named on this side (concert pitch); a one-chord vamp has nothing new on the right.
        let label = isNext ? (ahead.chord ?? vm.currentChord) : vm.currentChord
        let vamp = isNext && ahead.chord == nil
        let anticipating = isNext && vm.isAnticipatingChange
        let labelColor: Color = anticipating ? theme.accent : theme.ink.opacity(0.84)
        let shape = vamp ? nil : GuitarShapes.shape(for: vm.displayChordForGrip(label))
        // The grip column on the left is purely the diagram's; without diagrams only NEXT remains.
        let visible = showsChords && (isNext || vm.showDiagrams || countIn)
        let shapeCaption: String = {
            var parts: [String] = []
            if !vamp, let c = vm.capoPlayCaption(for: label) { parts.append(c) }
            if let b = shape?.bassNote { parts.append("bass \(b)") }
            return parts.isEmpty ? " " : parts.joined(separator: "  ·  ")
        }()
        let fretCaption = vamp ? nil : vm.capoFretCaption(for: label)
        let captionSize = max(12.5, gripW * 0.088)

        return VStack(spacing: 0) {
            if isNext {
                HStack(spacing: 7) {
                    if let detail = ahead.detail, !countIn {
                        Text(detail).stageLabel(theme.ink.opacity(0.66), size: labelSize * 0.90)
                            .monospacedDigit()
                            .lineLimit(1)
                            .fixedSize()
                        Circle().fill(theme.ink.opacity(0.34)).frame(width: 3, height: 3)
                    }
                    Text(ahead.title).stageLabel(labelColor, size: labelSize)
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize()
                    if !vamp {
                        Image(systemName: "arrow.right")
                            .font(.system(size: labelSize * 0.92, weight: .heavy))
                            .foregroundStyle(labelColor)
                    }
                }
                .frame(height: labelSize * 1.5)
                ChordGlyph(label: label, size: glyph, design: theme.heroDesign, weight: theme.heroWeight,
                           color: theme.ink.opacity(anticipating ? 1.0 : (vamp ? 0.46 : (ahead.isHold ? 0.90 : 0.96))),
                           bassColor: theme.accent, minScale: 0.5)
                    .padding(.horizontal, 10)
                    .frame(height: glyph * 1.2)
                    .id(label)
                    .transition(.opacity)
            } else {
                // Same two rows as the right flank, so the diagrams line up — with the label resting
                // directly on the diagram instead of a second copy of the chord name.
                Group {
                    if countIn {
                        Text("ENTRY  ·  \(ChordParts(vm.currentChord).plain)")
                            .stageLabel(theme.accent, size: labelSize * 1.28)
                            .lineLimit(1)
                            .fixedSize()
                    } else if let badge = vm.capoBadge {
                        // The capo is named once on stage, quietly, right on the grip caption.
                        (Text("GRIP").foregroundStyle(labelColor)
                         + Text("   ·   \(badge)").foregroundStyle(theme.accent.opacity(0.86)))
                            .font(.system(size: labelSize, weight: .bold, design: .rounded))
                            .kerning(1.3)
                            .monospacedDigit()
                            .lineLimit(1)
                            .fixedSize()
                    } else {
                        Text("GRIP").stageLabel(labelColor, size: labelSize)
                    }
                }
                .frame(height: labelSize * 1.5 + glyph * 1.2, alignment: .bottom)
            }
            Color.clear.frame(height: max(6, diameter * 0.018))
            ZStack {
                if let shape = shape {
                    ChordDiagramView(shape: shape, ink: theme.ink, accent: theme.accent, capo: vm.capoFret)
                        .frame(width: gripW, height: gripH)
                        .id("grip-\(label)-\(vm.capoFret)")
                        .transition(.opacity)
                }
            }
            .frame(width: gripW, height: gripH)
            .opacity(vm.showDiagrams ? (isNext && ahead.isHold ? 0.90 : 1.0) : 0.0)
            // Two caption rows under BOTH diagrams (always reserved, so nothing reflows):
            //   what the hand plays (and the fret it sits on) · then, quietly, that fret counted from the capo.
            VStack(spacing: 1) {
                Text(shapeCaption)
                    .font(.system(size: captionSize, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(theme.ink.opacity(0.94))
                    .lineLimit(1)
                    .fixedSize()
                    .frame(height: 17)
                Text(fretCaption ?? " ")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(theme.ink.opacity(0.66))
                    .lineLimit(1)
                    .fixedSize()
                    .frame(height: 14)
            }
            .padding(.top, 3)
            .opacity(vm.showDiagrams ? 1.0 : 0.0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Count-in: all eyes on the entry chord — what comes after it steps back.
        .opacity(visible ? (isNext && countIn ? 0.36 : 1.0) : 0.0)
        .animation(.easeOut(duration: 0.18), value: label)
        .animation(.easeOut(duration: 0.18), value: anticipating)
        .animation(.easeOut(duration: 0.18), value: vm.showDiagrams)
        .animation(.easeOut(duration: 0.18), value: countIn)
        .accessibilityHidden(!visible)
    }
}

// MARK: - Stage Bar (lens: Stage | Piano | Fretboard · Solo Glow  ………  Grips [Stage lens only] · Rec)
//
// The speaker-bleed guard ("Couch Mode") is a routing decision, so it lives in the Audio Route popover.

struct StageBar: View {
    @ObservedObject var vm: JamStudioViewModel

    static let height: CGFloat = 28

    var body: some View {
        let theme = vm.theme
        let idle = vm.phase == .idle
        HStack(spacing: 8) {
            lensToggle(theme: theme)
            if idle {
                soloPill(theme: theme)
                    .transition(.opacity)
            }
            Spacer(minLength: 8)
            // Grips belong to the Stage lens only: neither Piano nor Fretboard draws the flanking chord
            // diagrams, so neither shows the toggle.
            if vm.stageDisplayMode == .teleprompter {
                TogglePill(title: "Grips", symbolOn: "grid", symbolOff: "grid", isOn: vm.showDiagrams,
                           tint: theme.accent, ink: theme.ink) { vm.showDiagrams.toggle() }
                    .help(vm.showDiagrams ? "Hide the fret diagrams (G)" : "Show a fret diagram for the current and next chord (G)")
                    .transition(.opacity)
            }
            // Off: hollow neutral ring. Armed: soft crimson dot on a neutral pill. Live: one crisp red dot.
            RecPill(isOn: vm.recordSession, live: vm.isRecordingLive, ink: theme.ink, locked: !idle) { vm.toggleRecording() }
                .help(idle
                      ? (vm.recordSession ? "Armed — each jam is recorded to Documents/FretPositiveSessions (⌘R)" : "Not recording (⌘R)")
                      : (vm.isRecordingLive ? "Recording this jam to Documents/FretPositiveSessions" : (vm.recordSession ? "Recording stopped due to an error" : "This jam is not being recorded")))
        }
        .frame(height: StageBar.height)
        .animation(.easeOut(duration: 0.18), value: idle)
        .animation(.easeOut(duration: 0.18), value: vm.stageDisplayMode)
    }

    private func lensToggle(theme: StageTheme) -> some View {
        SegmentedPill(
            segments: StageDisplayMode.allCases.map {
                .init(value: $0, title: $0.label, symbol: $0.symbol, help: $0.help)
            },
            selection: vm.stageDisplayMode,
            ink: theme.ink,
            segmentHeight: StageBar.height - 6
        ) { vm.stageDisplayMode = $0 }
    }

    private func soloPill(theme: StageTheme) -> some View {
        Button { vm.toggleSoloPianoMonitor() } label: {
            HStack(spacing: 6) {
                Image(systemName: "sparkles").font(.system(size: 11, weight: .bold))
                    .foregroundStyle(theme.accent)
                Text("Solo Glow").font(.system(size: 12, weight: .bold, design: .rounded))
                    .foregroundStyle(theme.ink.opacity(0.92))
                Text("guitar only").font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(theme.ink.opacity(0.70))
                Keycap(label: "S", ink: theme.ink, size: 9)
            }
            .padding(.horizontal, 12)
            .frame(height: StageBar.height)
            .background(Capsule().fill(Color.black.opacity(0.26)))
            .overlay(Capsule().strokeBorder(theme.accent.opacity(0.42), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(StagePressStyle())
        .hoverGlow(cornerRadius: StageBar.height / 2, color: theme.accent)
        .help("Solo Glow: no band, no count-in — just your guitar lighting up the piano or the fretboard (S)")
    }
}

// MARK: - Narration Strip (time · tempo · loop · what you're doing  |  one calm caption  |  band energy)
//
// One row, one voice. Left: the only read-out of elapsed time, tempo and loop, plus what the ear hears
// you doing in plain English. Centre: a single narration pill. Right: the labelled three-step band-energy
// meter and nothing else — the band's mode is already what the narration pill is telling you.

struct NarrationStrip: View {
    @ObservedObject var vm: JamStudioViewModel

    var body: some View {
        let theme = vm.theme
        HStack(spacing: 12) {
            elapsed(theme: theme)
                .frame(width: NarrationStrip.sideWidth, alignment: .leading)
            Spacer(minLength: 0)
            captionView(theme: theme)
            Spacer(minLength: 0)
            bandEnergy(theme: theme)
                .frame(width: NarrationStrip.sideWidth, alignment: .trailing)
        }
        .frame(height: 30)
        // Breathing space between this line and the `CHART · N bars` label below it.
        .padding(.bottom, NarrationStrip.bottomBreath)
    }

    static let sideWidth: CGFloat = 300
    static let bottomBreath: CGFloat = 10
    static let height: CGFloat = 30 + bottomBreath

    @ViewBuilder
    private func elapsed(theme: StageTheme) -> some View {
        if vm.phase == .jamming {
            TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                let secs = Int(vm.elapsedJamSeconds())
                let f = vm.signal.frame()
                let role = activity(f)
                // No dot here: the live recording light lives in exactly one place (the Rec pill, top right).
                HStack(spacing: 0) {
                    Text(String(format: "%d:%02d", secs / 60, secs % 60))
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(theme.ink.opacity(0.94))
                    separator(theme)
                    Text("\(Int(vm.bpm)) BPM")
                        .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(theme.ink.opacity(0.80))
                    separator(theme)
                    Text("Loop \(vm.loopNumber)")
                        .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(theme.ink.opacity(0.80))
                    Rectangle().fill(theme.ink.opacity(0.22)).frame(width: 1, height: 12)
                        .padding(.horizontal, 10)
                    Text(role.text)
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(role.lead ? theme.accent : theme.ink.opacity(0.86))
                        .lineLimit(1)
                }
                .fixedSize()
                // Its own quiet capsule: the read-out belongs to this line, not to the chart label under it.
                .padding(.horizontal, 12)
                .frame(height: 26)
                .background(Capsule().fill(Color.black.opacity(0.26)))
                .overlay(Capsule().strokeBorder(StageTheme.hairline, lineWidth: 1))
            }
            .help("Elapsed · tempo · loop · what the ear hears you doing")
        }
    }

    private func separator(_ theme: StageTheme) -> some View {
        Text("·")
            .font(.system(size: 12, weight: .heavy, design: .rounded))
            .foregroundStyle(theme.ink.opacity(0.46))
            .padding(.horizontal, 6)
    }

    /// What the ear thinks you are doing, in plain English (plus the note it tracks when you solo).
    private func activity(_ f: StageSignal.Frame) -> (text: String, lead: Bool) {
        let role = f.clock == .live ? f.role : (vm.playerRole == "LEAD" ? 2 : (vm.playerRole == "COMPING" ? 1 : 0))
        switch role {
        case 2:
            if let m = f.pitchMidi {
                return ("Soloing · \(SoundholeView.noteNames[((m % 12) + 12) % 12])\(m / 12 - 1)", true)
            }
            return ("Soloing", true)
        case 1:  return ("Playing Rhythm", false)
        default: return ("Listening", false)
        }
    }

    private func captionView(theme: StageTheme) -> some View {
        let cap = vm.caption
        let isMoment = cap?.tone == .moment
        let text = cap?.text ?? idleOrReason
        let symbol = cap?.symbol ?? (vm.phase == .jamming ? "waveform" : theme.icon)
        let tint: Color = {
            switch cap?.tone {
            case .moment?:  return theme.accent
            case .cue?:     return theme.accent
            case .success?: return StageTheme.emerald
            default:        return theme.ink.opacity(0.78)
            }
        }()
        return HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
            Text(text)
                .font(.system(size: 13, weight: isMoment ? .bold : .medium, design: .rounded))
                .foregroundStyle(theme.ink.opacity(cap == nil ? 0.84 : 0.96))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 14)
        .frame(height: 28)
        .background(Capsule().fill(Color.black.opacity(0.30)))
        .overlay(Capsule().strokeBorder(isMoment ? tint.opacity(0.55) : StageTheme.hairline, lineWidth: 1))
        .id(cap?.id ?? -1)
        .transition(.asymmetric(
            insertion: .scale(scale: 0.94).combined(with: .opacity).combined(with: .offset(y: 4)),
            removal: .opacity))
        .animation(.spring(response: 0.32, dampingFraction: 0.78), value: cap?.id)
    }

    private var idleOrReason: String {
        switch vm.phase {
        case .jamming:
            // The latched Breakdown pad already says "Breakdown": this line says what it means for you.
            if vm.bandMode == "BREAKDOWN" { return JamStudioViewModel.breakdownNarration }
            return vm.stemAwareNarration(vm.bandReason)   // never credits a muted stem
        case .idle:
            let t = vm.theme
            return "\(t.venue) — \(t.blurb)"
        case .starting: return "Loading studio instruments and starting CoreAudio…"
        case .countingIn: return "Four clicks, then you're in."
        case .calibrating: return "Latency & room calibration — keeps the band glued to your hands."
        case .soloMonitor: return "Solo Glow — guitar only."
        }
    }

    /// `ENERGY ▬ ▬ ▬`: how hard the band is playing (tier 1–3). Level steps laid flat and named, so the
    /// meter can never be mistaken for the emerald mic-level glyph (three rising bars) in the top bar.
    @ViewBuilder
    private func bandEnergy(theme: StageTheme) -> some View {
        if vm.phase == .jamming {
            HStack(spacing: 8) {
                Text("ENERGY")
                    .font(.system(size: 9.5, weight: .bold, design: .rounded))
                    .kerning(1.3)
                    .foregroundStyle(theme.ink.opacity(0.58))
                    .fixedSize()
                HStack(spacing: 3) {
                    ForEach(1...3, id: \.self) { t in
                        Capsule()
                            .fill(vm.bandTier >= t ? theme.accent : theme.ink.opacity(0.20))
                            .frame(width: 15, height: 5)
                    }
                }
            }
            .frame(height: 26, alignment: .center)
            .padding(.trailing, 4)
            .animation(.easeOut(duration: 0.2), value: vm.bandTier)
            .help("Band energy: \(vm.bandTier) of 3")
            .accessibilityElement()
            .accessibilityLabel(Text("Band energy \(vm.bandTier) of 3"))
        }
    }
}
