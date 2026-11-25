import SwiftUI

// MARK: - Venue Themes
//
// Every backing style is a room with its own light: a warm concert hall, an electric funk studio,
// a smoky blues lounge, a midnight neo-soul session. One theme value drives the backdrop lighting,
// the single primary accent, the five player tints and the hero chord typography.
//
// Token rules (v2.0):
//   • one clear primary accent per venue; `accent2` is a close harmonic sibling, never a competing hue
//   • surfaces are dark neutrals with a `white 0.10` hairline and a 12 pt corner radius
//   • text sits on three ink levels that all clear WCAG AA (4.5:1) on those surfaces

/// A plain sRGB triple, so venue colours can be mixed (player tints, note ribbons) without AppKit.
struct RGB: Equatable {
    let r: Double
    let g: Double
    let b: Double

    init(_ r: Double, _ g: Double, _ b: Double) {
        self.r = r; self.g = g; self.b = b
    }

    var color: Color { Color(red: r, green: g, blue: b) }

    func mix(_ other: RGB, _ t: Double) -> RGB {
        let k = min(1.0, max(0.0, t))
        return RGB(r + (other.r - r) * k, g + (other.g - g) * k, b + (other.b - b) * k)
    }

    static let white = RGB(1, 1, 1)

    /// One allocation instead of the two `color.opacity(_:)` makes.
    func color(opacity: Double) -> Color { Color(.sRGB, red: r, green: g, blue: b, opacity: opacity) }
}

/// Solid sRGB shadings built without boxing a `Color`: the 120 Hz canvases fill thousands of shapes a second
/// with a colour that differs only in opacity, and `Color(...).opacity(...)` costs two heap allocations each.
extension GraphicsContext.Shading {
    static func rgb(_ c: RGB, _ opacity: Double = 1) -> GraphicsContext.Shading {
        .color(.sRGB, red: c.r, green: c.g, blue: c.b, opacity: opacity)
    }

    static func white(_ opacity: Double) -> GraphicsContext.Shading { .color(.sRGB, white: 1, opacity: opacity) }

    static func black(_ opacity: Double) -> GraphicsContext.Shading { .color(.sRGB, white: 0, opacity: opacity) }
}

struct StageTheme: Equatable {
    let style: JamStyle
    let venue: String
    let shortName: String
    let blurb: String
    let icon: String

    let baseTop: Color
    let baseBottom: Color
    let glowA: Color
    let glowB: Color
    let accentRGB: RGB
    let accent2RGB: RGB
    let ink: Color

    /// Rising note ribbons: bass register → treble register, both inside the venue's accent family.
    let ribbonLow: RGB
    let ribbonHigh: RGB

    let heroDesign: Font.Design
    let heroWeight: Font.Weight

    var accent: Color { accentRGB.color }
    var accent2: Color { accent2RGB.color }

    /// Drums, bass, keys/strings, horns, flute — five tints of the one venue accent.
    var players: [Color] {
        (0..<5).map { accentRGB.mix(accent2RGB, Double($0) * 0.22).color }
    }

    /// Note colour for a MIDI pitch (shared by ribbons, sparks and lit keys). The register reads as
    /// warmth: copper-amber bass → champagne-gold mids → pale warm-ivory highs, each stop pulled toward
    /// the venue's own ribbon family so a cool room (Neo-Soul) keeps its violet light.
    func ribbon(midi: Int) -> RGB {
        let t = min(1.0, max(0.0, Double(midi - 40) / 44.0))
        let warmRoom = ribbonLow.r >= ribbonLow.b
        let pull = warmRoom ? 1.0 : 0.30
        let low = ribbonLow.mix(RGB(0.97, 0.49, 0.22), 0.46 * pull)
        let mid = ribbonLow.mix(ribbonHigh, 0.56).mix(RGB(1.0, 0.83, 0.50), 0.52 * pull)
        let high = ribbonHigh.mix(RGB(1.0, 0.972, 0.90), 0.66 * (warmRoom ? 1.0 : 0.5))
        return t < 0.5 ? low.mix(mid, t / 0.5) : mid.mix(high, (t - 0.5) / 0.5)
    }

    static let hairline = Color.white.opacity(0.10)
    static let radius: CGFloat = 12
    static let emerald = Color(red: 0.36, green: 0.88, blue: 0.62)
    static let recordRed = Color(red: 1.0, green: 0.40, blue: 0.40)
    /// Restrained rose for Stop: separates it from the mixer strips without neon glare.
    static let stopRose = Color(red: 0.94, green: 0.36, blue: 0.42)
    /// Soft crimson for "Rec Armed": clearly not Off, clearly not the live red.
    static let armedRose = Color(red: 0.90, green: 0.36, blue: 0.44)
    static let warning = Color(red: 1.0, green: 0.56, blue: 0.50)
    /// Warm amber for "heads-up, not an error": an uncalibrated latency estimate, the speaker-bleed guard.
    static let caution = Color(red: 1.0, green: 0.75, blue: 0.38)

    static func == (a: StageTheme, b: StageTheme) -> Bool { a.style == b.style }

    static func forStyle(_ s: JamStyle) -> StageTheme {
        switch s {
        case .orchestra: return .concertHall
        case .funk:      return .electricStudio
        case .blues:     return .smokyLounge
        case .neosoul:   return .midnightSession
        }
    }

    static let allStyles: [JamStyle] = [.orchestra, .funk, .blues, .neosoul]

    static let concertHall = StageTheme(
        style: .orchestra,
        venue: "Concert Hall",
        shortName: "Orchestra",
        blurb: "Strings, French horns, solo flute & contrabass",
        icon: "building.columns.fill",
        baseTop: Color(red: 0.118, green: 0.070, blue: 0.056),
        baseBottom: Color(red: 0.043, green: 0.028, blue: 0.027),
        glowA: Color(red: 0.96, green: 0.68, blue: 0.36),
        glowB: Color(red: 0.60, green: 0.19, blue: 0.22),
        accentRGB: RGB(0.99, 0.80, 0.48),
        accent2RGB: RGB(0.97, 0.62, 0.46),
        ink: Color(red: 1.0, green: 0.972, blue: 0.925),
        ribbonLow: RGB(1.0, 0.58, 0.30),
        ribbonHigh: RGB(1.0, 0.91, 0.66),
        heroDesign: .serif,
        heroWeight: .bold
    )

    /// Funk: club personality without neon glare — the room is ~20% less saturated than v1.5 and the
    /// old cyan counter-accent is gone. Amber leads; the key light is the room's own violet, so a peak
    /// blooms clean amber-on-violet instead of stirring rose into the amber (a muddy rose-brown).
    static let electricStudio = StageTheme(
        style: .funk,
        venue: "Electric Studio",
        shortName: "Funk",
        blurb: "Tight studio kit, electric bass, Rhodes & horn stabs",
        icon: "bolt.fill",
        baseTop: Color(red: 0.094, green: 0.050, blue: 0.128),
        baseBottom: Color(red: 0.036, green: 0.024, blue: 0.058),
        glowA: Color(red: 0.60, green: 0.36, blue: 0.90),
        glowB: Color(red: 0.92, green: 0.58, blue: 0.26),
        accentRGB: RGB(1.0, 0.79, 0.38),
        accent2RGB: RGB(1.0, 0.62, 0.66),
        ink: Color(red: 1.0, green: 0.972, blue: 0.955),
        ribbonLow: RGB(0.98, 0.48, 0.54),
        ribbonHigh: RGB(1.0, 0.84, 0.46),
        heroDesign: .rounded,
        heroWeight: .black
    )

    static let smokyLounge = StageTheme(
        style: .blues,
        venue: "Smoky Lounge",
        shortName: "Blues",
        blurb: "12-bar triplet shuffle, I7 – IV7 – V7",
        icon: "wineglass.fill",
        baseTop: Color(red: 0.044, green: 0.078, blue: 0.190),
        baseBottom: Color(red: 0.018, green: 0.028, blue: 0.072),
        glowA: Color(red: 0.16, green: 0.38, blue: 0.98),
        glowB: Color(red: 0.84, green: 0.50, blue: 0.20),
        accentRGB: RGB(1.0, 0.71, 0.33),
        accent2RGB: RGB(0.50, 0.72, 1.0),
        ink: Color(red: 0.965, green: 0.975, blue: 1.0),
        ribbonLow: RGB(1.0, 0.58, 0.28),
        ribbonHigh: RGB(1.0, 0.88, 0.60),
        heroDesign: .serif,
        heroWeight: .heavy
    )

    static let midnightSession = StageTheme(
        style: .neosoul,
        venue: "Midnight Session",
        shortName: "Neo-Soul",
        blurb: "Laid-back Rhodes, upright bass & behind-the-beat kit",
        icon: "moon.stars.fill",
        baseTop: Color(red: 0.090, green: 0.072, blue: 0.166),
        baseBottom: Color(red: 0.034, green: 0.030, blue: 0.066),
        glowA: Color(red: 0.56, green: 0.45, blue: 0.94),
        glowB: Color(red: 0.74, green: 0.46, blue: 0.88),
        accentRGB: RGB(0.84, 0.76, 1.0),
        accent2RGB: RGB(0.99, 0.87, 0.72),
        ink: Color(red: 0.98, green: 0.965, blue: 1.0),
        ribbonLow: RGB(0.70, 0.56, 1.0),
        ribbonHigh: RGB(0.95, 0.89, 1.0),
        heroDesign: .rounded,
        heroWeight: .bold
    )
}

// MARK: - Shared Surfaces & Small Controls

/// Hand-painted dark neutral panel (deliberately not a system material, so the stage looks identical
/// whether or not the window is key and never flattens to grey mid-jam). `tint` adds only a whisper
/// of colour; the hairline is always `white 0.10`.
struct StagePanel: ViewModifier {
    var cornerRadius: CGFloat = StageTheme.radius
    var tint: Color = .white
    var strength: Double = 1.0

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(tint.opacity(0.045 * strength))
                    .background(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(Color.black.opacity(0.30))
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(StageTheme.hairline, lineWidth: 1)
            )
    }
}

extension View {
    func stagePanel(cornerRadius: CGFloat = StageTheme.radius, tint: Color = .white, strength: Double = 1.0) -> some View {
        modifier(StagePanel(cornerRadius: cornerRadius, tint: tint, strength: strength))
    }

    /// Small tracked caption used for every section label ("NEXT", "TEMPO", ...).
    func stageLabel(_ color: Color, size: CGFloat = 10) -> some View {
        self.font(.system(size: size, weight: .bold, design: .rounded))
            .kerning(1.3)
            .foregroundStyle(color)
    }
}

/// A physical-looking keycap hint (shortcuts are first-class in a hands-on-guitar app).
struct Keycap: View {
    let label: String
    var ink: Color = .white
    var size: CGFloat = 10
    /// Set when the keycap sits on a bright surface (the Jam button).
    var onLight: Bool = false

    var body: some View {
        let plate: Color = onLight ? .black : .white
        Text(label)
            .font(.system(size: size, weight: .bold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(ink.opacity(0.86))
            .padding(.horizontal, size * 0.55)
            .frame(minWidth: size * 2.0, minHeight: size * 1.9)
            .background(
                RoundedRectangle(cornerRadius: size * 0.5, style: .continuous)
                    .fill(plate.opacity(onLight ? 0.14 : 0.10))
            )
            .overlay(
                RoundedRectangle(cornerRadius: size * 0.5, style: .continuous)
                    .strokeBorder(plate.opacity(onLight ? 0.28 : 0.22), lineWidth: 0.8)
            )
            .fixedSize()
    }
}

/// Pressable surface: springs down a touch and brightens on hover. Used by every custom button.
struct StagePressStyle: ButtonStyle {
    var scale: CGFloat = 0.965

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1.0)
            .brightness(configuration.isPressed ? 0.06 : 0.0)
            .animation(.spring(response: 0.22, dampingFraction: 0.62), value: configuration.isPressed)
    }
}

/// Subtle hover lift for interactive tiles.
struct HoverGlow: ViewModifier {
    @State private var hovering = false
    var cornerRadius: CGFloat = StageTheme.radius
    var color: Color = .white
    var enabled: Bool = true

    func body(content: Content) -> some View {
        content
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(color.opacity(hovering && enabled ? 0.06 : 0.0))
                    .allowsHitTesting(false)
            )
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.15), value: hovering)
    }
}

extension View {
    func hoverGlow(cornerRadius: CGFloat = StageTheme.radius, color: Color = .white, enabled: Bool = true) -> some View {
        modifier(HoverGlow(cornerRadius: cornerRadius, color: color, enabled: enabled))
    }
}

/// A labelled on/off pill: icon + word + state. Lit pills stay calm — a dark surface with a whisper of
/// the venue accent and a soft hairline — so three of them in a row never compete with the stage.
struct TogglePill: View {
    let title: String
    let symbolOn: String
    let symbolOff: String
    let isOn: Bool
    var tint: Color = .white
    var ink: Color = .white
    var height: CGFloat = 26
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: isOn ? symbolOn : symbolOff)
                    .font(.system(size: height * 0.44, weight: .bold))
                    .foregroundStyle(isOn ? tint.opacity(0.92) : ink.opacity(0.66))
                Text(title)
                    .font(.system(size: height * 0.45, weight: .bold, design: .rounded))
                    .foregroundStyle(ink.opacity(isOn ? 0.92 : 0.74))
                Text(isOn ? "On" : "Off")
                    .font(.system(size: height * 0.38, weight: .heavy, design: .rounded))
                    .foregroundStyle(ink.opacity(isOn ? 0.74 : 0.62))
            }
            .padding(.horizontal, height * 0.42)
            .frame(height: height)
            .calmPill(tint: isOn ? tint : nil)
            .contentShape(Capsule())
        }
        .buttonStyle(StagePressStyle(scale: 0.95))
        .accessibilityLabel(Text("\(title), \(isOn ? "on" : "off")"))
    }
}

extension View {
    /// The one surface every stage-bar pill shares: dark glass, `tint 0.14` when lit, a subtle hairline.
    func calmPill(tint: Color?) -> some View {
        self
            .background(Capsule().fill(tint.map { $0.opacity(0.14) } ?? Color.clear))
            .background(Capsule().fill(Color.black.opacity(0.30)))
            .overlay(Capsule().strokeBorder(tint.map { $0.opacity(0.24) } ?? StageTheme.hairline, lineWidth: 1))
    }
}

/// A compact capsule of mutually exclusive choices: the stage lens (Stage | Piano | Fretboard) and
/// Solo Glow's visualizer (Piano | Fretboard) are the same control, so they read as the same idea.
struct SegmentedPill<Value: Hashable>: View {
    struct Segment {
        let value: Value
        let title: String
        let symbol: String
        let help: String
    }

    let segments: [Segment]
    let selection: Value
    var ink: Color = .white
    var segmentHeight: CGFloat = 24
    let select: (Value) -> Void
    @Namespace private var space

    var body: some View {
        HStack(spacing: 2) {
            ForEach(segments, id: \.value) { seg in
                let selected = seg.value == selection
                Button {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) { select(seg.value) }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: seg.symbol)
                            .font(.system(size: 11, weight: .bold))
                        Text(seg.title)
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                    }
                    .foregroundStyle(selected ? Color.black.opacity(0.88) : ink.opacity(0.80))
                    .padding(.horizontal, 12)
                    .frame(height: segmentHeight)
                    .background {
                        if selected {
                            Capsule().fill(ink.opacity(0.92))
                                .matchedGeometryEffect(id: "segment", in: space)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(StagePressStyle())
                .help(seg.help)
                .accessibilityLabel(Text(seg.title))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Capsule().fill(Color.black.opacity(0.30)))
        .overlay(Capsule().strokeBorder(StageTheme.hairline, lineWidth: 1))
        .fixedSize()
    }
}

/// Recording has three honest states that can be told apart from across the room:
///   Off     — a hollow neutral ring on plain glass, muted "Rec Off": nothing will be recorded
///   Armed   — a soft muted-crimson dot on a neutral capsule: the next take is recorded
///   Live    — one crisp red dot (slow breath) on a dark neutral surface: a take is being written right now
/// The pill itself never wears a red border or fill: Stop is the only crimson surface on screen.
struct RecPill: View {
    let isOn: Bool
    /// True only while audio is actually being written (jamming or Solo Glow, with recording on).
    let live: Bool
    var ink: Color = .white
    var locked: Bool = false
    var height: CGFloat = 26
    let action: () -> Void

    var body: some View {
        let recording = isOn && live
        let dot = height * 0.34
        Button(action: { if !locked { action() } }) {
            HStack(spacing: 6) {
                ZStack {
                    if recording {
                        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
                            let phase = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4) / 1.4
                            let breath = 0.5 - 0.5 * cos(phase * 2.0 * .pi)
                            ZStack {
                                Circle().fill(StageTheme.recordRed.opacity(0.22 - 0.14 * breath))
                                    .frame(width: dot * (1.34 + 0.34 * breath), height: dot * (1.34 + 0.34 * breath))
                                Circle().fill(Color(red: 1.0, green: 0.27, blue: 0.27))
                                    .frame(width: dot, height: dot)
                            }
                        }
                    } else if isOn {
                        Circle().strokeBorder(ink.opacity(0.30), lineWidth: 1.2)
                            .frame(width: dot * 1.56, height: dot * 1.56)
                        Circle().fill(StageTheme.armedRose.opacity(0.88))
                            .frame(width: dot * 0.86, height: dot * 0.86)
                    } else {
                        Circle().strokeBorder(ink.opacity(0.42), lineWidth: 1.4)
                            .frame(width: dot * 1.08, height: dot * 1.08)
                    }
                }
                .frame(width: height * 0.56, height: height * 0.56)
                Text(recording ? "Recording" : "Rec")
                    .font(.system(size: height * 0.45, weight: .bold, design: .rounded))
                    .foregroundStyle(ink.opacity(isOn ? 0.94 : 0.62))
                if !recording {
                    Text(isOn ? "Armed" : "Off")
                        .font(.system(size: height * 0.38, weight: .heavy, design: .rounded))
                        .foregroundStyle(ink.opacity(isOn ? 0.72 : 0.50))
                }
            }
            .padding(.horizontal, height * 0.42)
            .frame(height: height)
            .background(Capsule().fill(Color.white.opacity(recording ? 0.055 : (isOn ? 0.04 : 0.0))))
            .background(Capsule().fill(Color.black.opacity(recording ? 0.46 : 0.30)))
            .overlay(Capsule().strokeBorder(isOn ? Color.white.opacity(0.16) : StageTheme.hairline, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(StagePressStyle(scale: locked ? 1.0 : 0.95))
        .help(recording ? "Recording this take" : (isOn ? "Armed: the next take will be recorded" : "Off: nothing will be recorded"))
        .accessibilityLabel(Text(recording ? "Recording" : (isOn ? "Recording armed" : "Recording off")))
    }
}

/// Thin custom slider (drag anywhere on the track, double-click to reset).
struct StageSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double? = nil
    var resetValue: Double? = nil
    var tint: Color = .white
    var dimmed: Bool = false
    var notch: Double? = nil
    var height: CGFloat = 16
    /// Thumb diameter; derived from `height` when nil.
    var knobSize: CGFloat? = nil

    var body: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            let span = range.upperBound - range.lowerBound
            let frac = CGFloat(min(1.0, max(0.0, (value - range.lowerBound) / span)))
            let knob: CGFloat = knobSize ?? min(12, max(9, height * 0.8))
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.13))
                    .frame(height: 3)
                Capsule()
                    .fill(tint.opacity(dimmed ? 0.30 : 0.92))
                    .frame(width: max(3, knob / 2 + frac * (w - knob)), height: 3)
                if let n = notch {
                    let nf = CGFloat((n - range.lowerBound) / span)
                    // The detent tick stands a hair taller than the thumb, so "parked at unity" is still visible.
                    Capsule()
                        .fill(Color.white.opacity(0.46))
                        .frame(width: 1.5, height: knob + 4)
                        .offset(x: knob / 2 + nf * (w - knob) - 0.75)
                }
                Circle()
                    .fill(dimmed ? Color.white.opacity(0.50) : Color.white)
                    .frame(width: knob, height: knob)
                    .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
                    .offset(x: frac * (w - knob))
            }
            .frame(height: geo.size.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        let f = Double(min(1, max(0, (g.location.x - knob / 2) / max(1, w - knob))))
                        var v = range.lowerBound + f * span
                        if let s = step { v = (v / s).rounded() * s }
                        if let n = notch, abs(v - n) < span * 0.025 { v = n }
                        if v != value { value = v }
                    }
            )
            .simultaneousGesture(
                TapGesture(count: 2).onEnded {
                    if let r = resetValue { value = r }
                }
            )
        }
        .frame(height: height)
    }
}

/// A calm live level bar (mic input). Samples the realtime signal itself, so it never invalidates SwiftUI.
struct MicLevelBar: View {
    let signal: StageSignal
    var tint: Color = StageTheme.emerald
    var width: CGFloat = 120
    var height: CGFloat = 6
    /// Animate only while a mic is actually open.
    var active: Bool = true

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !active)) { _ in
            Canvas { ctx, size in
                let level = active ? min(1.0, max(0.0, signal.frame().mic)) : 0.0
                let track = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: size.height / 2)
                ctx.fill(track, with: .color(Color.white.opacity(0.13)))
                let w = max(size.height, size.width * CGFloat(level))
                if level > 0.01 {
                    let fill = Path(roundedRect: CGRect(x: 0, y: 0, width: w, height: size.height), cornerRadius: size.height / 2)
                    ctx.fill(fill, with: .color(level > 0.92 ? StageTheme.warning : tint))
                }
            }
        }
        .frame(width: width, height: height)
        .accessibilityLabel(Text("Microphone level"))
    }
}
