import SwiftUI

// MARK: - Instrument Pictograms (one consistent hand-drawn line set)

enum InstrumentKind {
    case drums, bass, strings, keys, horns, flute
}

struct InstrumentGlyph: View {
    let kind: InstrumentKind
    var color: Color = .white

    var body: some View {
        Canvas { ctx, size in
            let s = min(size.width, size.height)
            let ox = (size.width - s) / 2
            let oy = (size.height - s) / 2
            func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * s, y: oy + y * s) }
            let style = StrokeStyle(lineWidth: max(1.3, s * 0.075), lineCap: .round, lineJoin: .round)
            var path = Path()
            switch kind {
            case .drums:
                path.addEllipse(in: CGRect(x: ox + 0.16 * s, y: oy + 0.38 * s, width: 0.68 * s, height: 0.22 * s))
                path.move(to: p(0.16, 0.49)); path.addLine(to: p(0.16, 0.72))
                path.addQuadCurve(to: p(0.84, 0.72), control: p(0.50, 0.94))
                path.addLine(to: p(0.84, 0.49))
                path.move(to: p(0.20, 0.10)); path.addLine(to: p(0.50, 0.40))
                path.move(to: p(0.80, 0.10)); path.addLine(to: p(0.56, 0.34))
            case .bass:
                path.addEllipse(in: CGRect(x: ox + 0.27 * s, y: oy + 0.46 * s, width: 0.46 * s, height: 0.46 * s))
                path.move(to: p(0.50, 0.46)); path.addLine(to: p(0.50, 0.10))
                path.move(to: p(0.40, 0.12)); path.addLine(to: p(0.60, 0.12))
                path.move(to: p(0.40, 0.22)); path.addLine(to: p(0.60, 0.22))
                path.move(to: p(0.50, 0.62)); path.addLine(to: p(0.50, 0.78))
            case .strings:
                for (i, y) in [0.26, 0.42, 0.58, 0.74].enumerated() {
                    let amp: CGFloat = i % 2 == 0 ? 0.07 : -0.07
                    path.move(to: p(0.12, CGFloat(y)))
                    path.addCurve(to: p(0.88, CGFloat(y)), control1: p(0.36, CGFloat(y) - amp * 2), control2: p(0.64, CGFloat(y) + amp * 2))
                }
            case .keys:
                path.addRoundedRect(in: CGRect(x: ox + 0.12 * s, y: oy + 0.24 * s, width: 0.76 * s, height: 0.54 * s), cornerSize: CGSize(width: 0.06 * s, height: 0.06 * s))
                path.move(to: p(0.37, 0.50)); path.addLine(to: p(0.37, 0.78))
                path.move(to: p(0.63, 0.50)); path.addLine(to: p(0.63, 0.78))
                path.move(to: p(0.37, 0.24)); path.addLine(to: p(0.37, 0.50))
                path.move(to: p(0.63, 0.24)); path.addLine(to: p(0.63, 0.50))
            case .horns:
                path.move(to: p(0.10, 0.50)); path.addLine(to: p(0.42, 0.50))
                path.move(to: p(0.42, 0.42))
                path.addQuadCurve(to: p(0.86, 0.20), control: p(0.68, 0.40))
                path.addLine(to: p(0.86, 0.80))
                path.addQuadCurve(to: p(0.42, 0.58), control: p(0.68, 0.60))
                path.closeSubpath()
                path.move(to: p(0.22, 0.50)); path.addLine(to: p(0.22, 0.36))
                path.move(to: p(0.32, 0.50)); path.addLine(to: p(0.32, 0.36))
            case .flute:
                path.move(to: p(0.10, 0.66)); path.addLine(to: p(0.90, 0.34))
                path.move(to: p(0.16, 0.50)); path.addLine(to: p(0.24, 0.47))
            }
            ctx.stroke(path, with: .color(color), style: style)
            if kind == .flute {
                for t in [0.42, 0.56, 0.70] as [CGFloat] {
                    let c = p(0.10 + 0.80 * t, 0.66 - 0.32 * t - 0.13)
                    let r = s * 0.045
                    ctx.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)), with: .color(color))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Band Row (only the players this style puts on stage + a fixed transport well)

struct BandPlayer: Identifiable {
    let id: Int
    let name: String
    let source: String
    let glyph: InstrumentKind
    let color: Color
    let hotkey: String
    let volume: Binding<Double>
    let muted: Binding<Bool>
}

struct BandRow: View {
    @ObservedObject var vm: JamStudioViewModel
    var compact: Bool = false

    static let height: CGFloat = 58

    /// Orchestra 5 · Funk 4 · Blues 4 · Neo-Soul 3. A player that sits a style out is not drawn at all,
    /// so the faders that matter get the whole row.
    private var players: [BandPlayer] {
        let t = vm.theme
        let orch = vm.style == .orchestra
        let all = [
            BandPlayer(id: 0, name: orch ? "Percussion" : "Drums", source: vm.drumSourceLabel, glyph: .drums, color: t.players[0],
                       hotkey: "1", volume: $vm.drumsVolume, muted: $vm.drumsMuted),
            BandPlayer(id: 1, name: orch ? "Contrabass" : "Bass", source: vm.bassSourceLabel, glyph: .bass, color: t.players[1],
                       hotkey: "2", volume: $vm.bassVolume, muted: $vm.bassMuted),
            BandPlayer(id: 2, name: orch ? "Strings" : "Keys", source: vm.keysSourceLabel, glyph: orch ? .strings : .keys, color: t.players[2],
                       hotkey: "3", volume: $vm.keysVolume, muted: $vm.keysMuted),
            BandPlayer(id: 3, name: orch && !compact ? "French Horns" : "Horns", source: vm.hornsSourceLabel, glyph: .horns, color: t.players[3],
                       hotkey: "4", volume: $vm.hornsVolume, muted: $vm.hornsMuted),
            BandPlayer(id: 4, name: "Flute", source: vm.windsSourceLabel, glyph: .flute, color: t.players[4],
                       hotkey: "5", volume: $vm.windsVolume, muted: $vm.windsMuted),
        ]
        let active = Set(vm.activePlayerIndices)
        return all.filter { active.contains($0.id) }
    }

    var body: some View {
        HStack(spacing: 8) {
            ForEach(players) { player in
                PlayerStrip(player: player, theme: vm.theme, signal: vm.signal, compact: compact, live: vm.phase == .jamming,
                            soloed: vm.isSoloed(player: player.id), silenced: vm.isSilenced(player: player.id),
                            toggleMute: { vm.toggleMute(player: player.id) }, toggleSolo: { vm.toggleSolo(player: player.id) })
            }
            TransportButton(vm: vm)
                .frame(width: compact ? 124 : 150)
        }
        .frame(height: BandRow.height)
        .animation(.easeOut(duration: 0.2), value: vm.activePlayerIndices)
        .animation(.easeOut(duration: 0.15), value: vm.soloedPlayers)
    }
}

/// One channel strip, laid out like a session-player strip in a DAW:
///
///     ┌──────┐  French Horns                   85%      row 1 · full name · level, only when it says something
///     │ lamp │  Legato                       [M] [S]    row 2 · patch · mute / solo toggles
///     └──────┘  ━━━━━━━━━━━━━━━●────╵─────────────      row 3 · fader (unity tick) over a slim live-activity bar
///
/// Row 1 stays quiet at unity: the readout appears only off 100 %, or as `MUTED` / `SOLO`. The `1`–`5`
/// hotkeys live in the tooltips and the Shortcuts sheet, not on the lamp. A silenced player — muted, or
/// left out of somebody else's solo — recedes (≈ 0.48) instead of shouting, so the ones still playing stand out.
private struct PlayerStrip: View {
    let player: BandPlayer
    let theme: StageTheme
    let signal: StageSignal
    var compact: Bool = false
    var live: Bool = false
    /// `S` is lit on this strip.
    var soloed: Bool = false
    /// Not sounding: muted, or another strip is soloed.
    var silenced: Bool = false
    let toggleMute: () -> Void
    let toggleSolo: () -> Void

    private static let mutedOpacity = 0.48

    /// The patch without the instrument's own name in front of it: `French Horns Legato` under
    /// `French Horns` reads `Legato`, so the subtitle never repeats (or crowds) the title.
    private var patch: String {
        var source = player.source.replacingOccurrences(of: " (Logic EXS)", with: "")
        // `Studio Kit (Built-in Acoustic)` under `Drums` reads `Built-in Acoustic`: the strip is narrow.
        if source.hasPrefix("Studio Kit ("), source.hasSuffix(")") { source = String(source.dropFirst(12).dropLast()) }
        for prefix in [player.name, String(player.name.dropLast())] where prefix.count >= 4 {
            if source.count > prefix.count + 1, source.lowercased().hasPrefix(prefix.lowercased() + " ") {
                return String(source.dropFirst(prefix.count + 1))
            }
        }
        return source
    }

    var body: some View {
        let muted = player.muted.wrappedValue
        let recede = silenced ? PlayerStrip.mutedOpacity : 1.0
        let lamp: CGFloat = compact ? 34 : 38
        HStack(spacing: compact ? 6 : 8) {
            Button(action: toggleMute) {
                PlayerLamp(index: player.id, glyph: player.glyph, color: player.color, muted: silenced, slashed: muted, signal: signal, live: live)
                    .frame(width: lamp, height: lamp)
                    .opacity(recede)
            }
            .buttonStyle(StagePressStyle(scale: 0.92))
            .help(muted ? "Unmute \(player.name) (\(player.hotkey))" : "Mute \(player.name) (\(player.hotkey))")

            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(player.name)
                        .font(.system(size: 12.5, weight: .bold, design: .rounded))
                        .foregroundStyle(theme.ink.opacity(silenced ? 0.62 : 0.96))
                        .lineLimit(1)
                        .fixedSize()
                        .layoutPriority(2)
                    Spacer(minLength: 2)
                    levelReadout(muted: muted)
                }
                .frame(height: 15)
                HStack(alignment: .center, spacing: 4) {
                    Text(patch)
                        .font(.system(size: 10.5, weight: .medium, design: .rounded))
                        .foregroundStyle(theme.ink.opacity(silenced ? 0.50 : 0.72))
                        .lineLimit(1)
                        .minimumScaleFactor(0.9)
                        .truncationMode(.tail)
                    Spacer(minLength: 2)
                    StripToggle(letter: "M", isOn: muted, implied: silenced && !muted, onTint: Color.white.opacity(0.88), ink: theme.ink, compact: compact, action: toggleMute)
                        .help(muted ? "Unmute \(player.name) (\(player.hotkey))" : "Mute \(player.name) (\(player.hotkey))")
                        .accessibilityLabel(Text(muted ? "Unmute \(player.name)" : "Mute \(player.name)"))
                    StripToggle(letter: "S", isOn: soloed, implied: false, onTint: theme.accent, ink: theme.ink, compact: compact, action: toggleSolo)
                        .help(soloed ? "Release the solo on \(player.name) (⇧\(player.hotkey))" : "Solo \(player.name) — everyone else falls silent (⇧\(player.hotkey))")
                        .accessibilityLabel(Text(soloed ? "Unsolo \(player.name)" : "Solo \(player.name)"))
                }
                .frame(height: 18)
                // The fader rides directly on a slim live-activity bar: one glance for level and for who is playing.
                VStack(spacing: 0.5) {
                    StageSlider(value: player.volume, range: 0.0...1.4, resetValue: 1.0, tint: player.color, dimmed: silenced, notch: 1.0, height: 12, knobSize: 10.5)
                        .opacity(recede)
                        .help("Drag to set level · double-click for 100%")
                    StripActivityMeter(index: player.id, color: player.color, volume: player.volume.wrappedValue, silenced: silenced, signal: signal, live: live)
                        .frame(height: 2.5)
                }
            }
        }
        .padding(.leading, compact ? 7 : 9)
        .padding(.trailing, compact ? 8 : 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .stagePanel(tint: silenced ? .white : player.color, strength: silenced ? 0.3 : (soloed ? 1.5 : 1.0))
        .animation(.easeOut(duration: 0.15), value: silenced)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("\(player.name)\(muted ? ", muted" : "")\(soloed ? ", soloed" : "")"))
    }

    /// Right end of row 1: a quiet `MUTED` / `SOLO` state word, or the level in percent once it has left
    /// unity. Five strips all saying `100%` is noise — the fader's unity tick already says it.
    @ViewBuilder
    private func levelReadout(muted: Bool) -> some View {
        let percent = Int((player.volume.wrappedValue * 100).rounded())
        if muted || soloed {
            Text(muted ? "MUTED" : "SOLO")
                .font(.system(size: 9, weight: .heavy, design: .rounded))
                .kerning(0.9)
                .foregroundStyle(muted ? theme.ink.opacity(0.66) : theme.accent.opacity(0.96))
                .lineLimit(1)
                .fixedSize()
        } else if percent != 100 {
            Text("\(percent)%")
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(theme.ink.opacity(silenced ? 0.56 : 0.82))
                .lineLimit(1)
                .fixedSize()
        }
    }
}

/// `M` / `S` on a channel strip, the way a console draws them: a comfortable lettered pill that fills
/// with light when it is on. `implied` is the half-lit `M` of a strip silenced by somebody else's solo.
private struct StripToggle: View {
    let letter: String
    let isOn: Bool
    let implied: Bool
    let onTint: Color
    let ink: Color
    var compact: Bool = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 5.5, style: .continuous)
        Button(action: action) {
            Text(letter)
                .font(.system(size: 10, weight: .heavy, design: .rounded))
                .foregroundStyle(isOn ? Color.black.opacity(0.88) : ink.opacity(implied ? 0.90 : 0.80))
                .frame(width: compact ? 21 : 22, height: 18)
                .background(shape.fill(isOn ? onTint : Color.white.opacity(implied ? 0.22 : (hovering ? 0.16 : 0.10))))
                .overlay(shape.strokeBorder(Color.white.opacity(isOn ? 0.34 : (implied ? 0.34 : 0.26)), lineWidth: 1))
                .contentShape(shape)
        }
        .buttonStyle(StagePressStyle(scale: 0.90))
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: isOn)
        .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

/// A slim activity bar under the fader: it jumps with every note this player sends to CoreAudio and
/// falls back, scaled by the fader — so a glance tells you who is playing and how hot. Dark when silenced.
private struct StripActivityMeter: View {
    let index: Int
    let color: Color
    let volume: Double
    let silenced: Bool
    let signal: StageSignal
    var live: Bool = false

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !live || silenced)) { _ in
            Canvas { ctx, size in
                let pulse = silenced ? 0.0 : min(1.0, max(0.0, signal.frame().pulses[index]))
                // Fader at 100% ≈ 0.8 of full scale; the last stretch only lights above unity.
                let level = pulse * min(1.0, 0.24 + 0.56 * volume)
                let r = size.height / 2
                ctx.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: r),
                         with: .color(Color.white.opacity(silenced ? 0.05 : 0.09)))
                guard level > 0.02 else { return }
                let w = max(size.height, size.width * CGFloat(level))
                ctx.fill(Path(roundedRect: CGRect(x: 0, y: 0, width: w, height: size.height), cornerRadius: r),
                         with: .linearGradient(
                            Gradient(colors: [color.opacity(0.55), level > 0.80 ? Color(red: 1.0, green: 0.90, blue: 0.70) : color.opacity(0.98)]),
                            startPoint: .zero, endPoint: CGPoint(x: w, y: 0)))
            }
        }
        .accessibilityHidden(true)
    }
}

/// The player's icon button. A soft ring flashes with every note the engine sends to CoreAudio;
/// silenced players dim, and an explicitly muted one gets a quiet slash through its glyph.
private struct PlayerLamp: View {
    let index: Int
    let glyph: InstrumentKind
    let color: Color
    let muted: Bool
    var slashed: Bool = false
    let signal: StageSignal
    var live: Bool = false

    var body: some View {
        ZStack {
            // Only animates while notes can actually arrive.
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !live || muted)) { _ in
                Canvas { ctx, size in
                    let pulse = muted ? 0.0 : signal.frame().pulses[index]
                    let c = CGPoint(x: size.width / 2, y: size.height / 2)
                    let half = min(size.width, size.height) / 2
                    let r = half * 0.80
                    let disc = Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
                    if pulse > 0.02 {
                        var light = ctx
                        light.blendMode = .plusLighter
                        light.fill(Path(ellipseIn: CGRect(x: c.x - half, y: c.y - half, width: half * 2, height: half * 2)), with: .radialGradient(
                            Gradient(colors: [color.opacity(0.40 * pulse), color.opacity(0.0)]), center: c, startRadius: r * 0.6, endRadius: half))
                    }
                    ctx.fill(disc, with: .color(muted ? Color.white.opacity(0.05) : color.opacity(0.13 + 0.34 * pulse)))
                    ctx.stroke(disc, with: .color(muted ? Color.white.opacity(0.34) : color.opacity(0.55 + 0.45 * pulse)), lineWidth: 1.3)
                }
            }
            InstrumentGlyph(kind: glyph, color: Color.white.opacity(muted ? 0.70 : 0.96))
                .frame(width: 18, height: 18)
            if slashed {
                Capsule()
                    .fill(Color.white.opacity(0.80))
                    .frame(width: 30, height: 1.6)
                    .rotationEffect(.degrees(-45))
            }
        }
        .contentShape(Circle())
    }
}

// MARK: - Transport

struct TransportButton: View {
    @ObservedObject var vm: JamStudioViewModel

    var body: some View {
        let theme = vm.theme
        let busy = vm.isLiveOrBusy
        let blocked = !busy && !vm.isChordTextValid
        Button {
            if busy { vm.stopJam() } else { vm.startJam() }
        } label: {
            HStack(spacing: 9) {
                if busy {
                    StopSquare(size: 13)
                } else {
                    Image(systemName: "play.fill")
                        .font(.system(size: 14, weight: .bold))
                }
                Text(busy ? stopTitle : "Jam")
                    .font(.system(size: 19, weight: .heavy, design: .rounded))
                Keycap(label: busy ? "esc" : "space", ink: busy ? theme.ink : .black, size: 9.5, onLight: !busy)
            }
            .foregroundStyle(busy ? theme.ink : Color.black.opacity(0.88))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                if busy {
                    StopSurface()
                } else {
                    RoundedRectangle(cornerRadius: StageTheme.radius, style: .continuous).fill(theme.accent)
                    RoundedRectangle(cornerRadius: StageTheme.radius, style: .continuous).strokeBorder(Color.white.opacity(0.35), lineWidth: 1)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: StageTheme.radius, style: .continuous))
        }
        .buttonStyle(StagePressStyle())
        .disabled(blocked)
        .opacity(blocked ? 0.45 : 1.0)
        .animation(.easeOut(duration: 0.2), value: busy)
        .help(busy ? "Stop (Esc)" : (blocked ? "Fix the chart first" : "Start the jam — four clicks, then you're in (Space)"))
    }

    private var stopTitle: String {
        switch vm.phase {
        case .calibrating: return "Cancel"
        default: return "Stop"
        }
    }
}

/// Stop is its own quiet colour: a dark surface with a breath of rose and a soft rose hairline — clearly
/// not a mixer strip, never a neon alarm.
struct StopSurface: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: StageTheme.radius, style: .continuous).fill(Color.black.opacity(0.34))
            RoundedRectangle(cornerRadius: StageTheme.radius, style: .continuous).fill(StageTheme.stopRose.opacity(0.14))
            RoundedRectangle(cornerRadius: StageTheme.radius, style: .continuous).strokeBorder(StageTheme.stopRose.opacity(0.46), lineWidth: 1)
        }
    }
}

struct StopSquare: View {
    var size: CGFloat = 13

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
            .fill(StageTheme.stopRose)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

// MARK: - Deck slot: setup tiles (idle) ⇄ cue pads (live) ⇄ a calm legend while the band warms up

enum DeckMetrics {
    static let rowHeight: CGFloat = 50
}

struct CuePadRow: View {
    @ObservedObject var vm: JamStudioViewModel

    var body: some View {
        let t = vm.theme
        HStack(spacing: 8) {
            CuePad(title: "Nod", detail: "Ask the band to answer you", confirm: "Nod sent — listen for the answer", symbol: "hand.wave.fill", keycap: "space",
                   theme: t, pulse: vm.cuePulse[.nod] ?? 0, action: { vm.sendCue(.nod) })
            // Breakdown and Shared Ending latch: while the band is in that mode the pad stays lit.
            CuePad(title: "Breakdown", detail: "Drop to a hush next bar", confirm: "Breakdown cued", symbol: "arrow.down.to.line", keycap: "B",
                   theme: t, pulse: vm.cuePulse[.breakdown] ?? 0,
                   latchedDetail: vm.bandMode == "BREAKDOWN" ? "On — the band is hushed" : nil, action: { vm.sendCue(.breakdown) })
            CuePad(title: "Shared Ending", detail: "Land the last chord together", confirm: "Ending cued — land it", symbol: "flag.checkered", keycap: "E",
                   theme: t, pulse: vm.cuePulse[.ending] ?? 0,
                   latchedDetail: vm.bandMode == "ENDING" ? "On — landing the last chord" : nil, action: { vm.sendCue(.ending) })
            CuePad(title: "Reset Riff", detail: "Forget the riff I taught you", confirm: "Riff memory cleared", symbol: "arrow.counterclockwise", keycap: "R",
                   theme: t, pulse: vm.cuePulse[.reset] ?? 0, action: { vm.sendCue(.reset) })
        }
        .frame(height: DeckMetrics.rowHeight)
    }
}

private struct CuePad: View {
    let title: String
    let detail: String
    let confirm: String
    let symbol: String
    let keycap: String
    let theme: StageTheme
    let pulse: Int
    /// Non-nil while this cue is the band's current mode (Breakdown / Shared Ending): the pad stays lit.
    var latchedDetail: String? = nil
    let action: () -> Void

    @State private var flash: Double = 0
    @State private var confirmed = false
    @State private var confirmToken = 0

    var body: some View {
        let latched = latchedDetail != nil
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: confirmed ? "checkmark.circle.fill" : symbol)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(confirmed ? StageTheme.emerald : theme.accent)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.system(size: 13.5, weight: .bold, design: .rounded))
                            .foregroundStyle(theme.ink)
                            .lineLimit(1)
                        if latched {
                            Circle().fill(theme.accent)
                                .frame(width: 6, height: 6)
                                .transition(.scale.combined(with: .opacity))
                        }
                    }
                    Text(confirmed ? confirm : (latchedDetail ?? detail))
                        .font(.system(size: 10.5, weight: confirmed || latched ? .semibold : .medium, design: .rounded))
                        .foregroundStyle(confirmed ? StageTheme.emerald : (latched ? theme.accent : theme.ink.opacity(0.72)))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                Spacer(minLength: 0)
                Keycap(label: keycap, ink: theme.ink, size: 10.5)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .stagePanel(tint: latched ? theme.accent : .white, strength: latched ? 3.0 : 1.0)
            .overlay(
                RoundedRectangle(cornerRadius: StageTheme.radius, style: .continuous)
                    .fill(theme.accent.opacity(0.22 * flash))
                    .allowsHitTesting(false)
            )
            .overlay(
                RoundedRectangle(cornerRadius: StageTheme.radius, style: .continuous)
                    .strokeBorder(confirmed ? StageTheme.emerald.opacity(0.70) : theme.accent.opacity(max(latched ? 0.72 : 0.0, 0.9 * flash)), lineWidth: 1.5)
                    .allowsHitTesting(false)
            )
            .animation(.easeOut(duration: 0.2), value: latched)
            .contentShape(RoundedRectangle(cornerRadius: StageTheme.radius, style: .continuous))
        }
        .buttonStyle(StagePressStyle())
        .hoverGlow(color: theme.accent)
        .onChange(of: pulse) { _, _ in
            flash = 1.0
            withAnimation(.easeOut(duration: 0.55)) { flash = 0.0 }
            confirmToken += 1
            let token = confirmToken
            withAnimation(.easeOut(duration: 0.12)) { confirmed = true }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_600_000_000)
                if token == confirmToken {
                    withAnimation(.easeOut(duration: 0.25)) { confirmed = false }
                }
            }
        }
        .accessibilityLabel(Text("\(title). \(latchedDetail ?? detail)"))
        .accessibilityAddTraits(latched ? .isSelected : [])
    }
}

/// While instruments load / the count-in clicks / calibration runs: no dead controls, just what is coming.
struct WarmupRow: View {
    @ObservedObject var vm: JamStudioViewModel

    var body: some View {
        let theme = vm.theme
        HStack(spacing: 14) {
            Image(systemName: isCalibrating ? "metronome" : "hand.wave.fill")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(theme.accent)
            Text(isCalibrating ? "Calibrating — clap or strum on the clicks. Esc cancels." : "Once you're in, cue the band without leaving the guitar:")
                .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                .foregroundStyle(theme.ink.opacity(0.90))
                .lineLimit(1)
            if !isCalibrating {
                ForEach(Array(legend.enumerated()), id: \.offset) { _, item in
                    HStack(spacing: 6) {
                        Keycap(label: item.0, ink: theme.ink, size: 9.5)
                        Text(item.1)
                            .font(.system(size: 12, weight: .medium, design: .rounded))
                            .foregroundStyle(theme.ink.opacity(0.80))
                            .lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity)
        .frame(height: DeckMetrics.rowHeight)
        .stagePanel()
    }

    private var isCalibrating: Bool {
        if case .calibrating = vm.phase { return true }
        return false
    }

    private let legend: [(String, String)] = [("space", "Nod"), ("B", "Breakdown"), ("E", "Shared Ending"), ("R", "Reset Riff")]
}

// MARK: - Setup Tiles (idle)

struct SetupRow: View {
    @ObservedObject var vm: JamStudioViewModel
    var compact: Bool = false
    @State private var showPresets = false
    @State private var showKeys = false
    @State private var tapFlash: Double = 0

    var body: some View {
        let theme = vm.theme
        HStack(spacing: 8) {
            songbookTile(theme: theme)
            tempoTile(theme: theme)
                .frame(width: compact ? 310 : 340)
            // One constant width whether the capo is Off or on fret 7: toggling it never reflows the row.
            keyTile(theme: theme)
                .frame(width: compact ? 170 : 190)
            detectTile(theme: theme)
        }
        .frame(height: DeckMetrics.rowHeight)
    }

    private func tileLabel(_ text: String, theme: StageTheme) -> some View {
        Text(text).stageLabel(theme.ink.opacity(0.76), size: 9.5)
            .lineLimit(1)
            .fixedSize()
    }

    // Songbook

    private func songbookTile(theme: StageTheme) -> some View {
        Button { showPresets.toggle() } label: {
            HStack(spacing: 10) {
                Image(systemName: "music.note.list")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(theme.accent)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 1) {
                    tileLabel("SONGBOOK", theme: theme)
                    Text(vm.activePreset?.name ?? "Your own session")
                        .font(.system(size: 13.5, weight: .bold, design: .rounded))
                        .foregroundStyle(theme.ink)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(theme.ink.opacity(0.70))
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .stagePanel()
            .contentShape(RoundedRectangle(cornerRadius: StageTheme.radius, style: .continuous))
        }
        .buttonStyle(StagePressStyle())
        .hoverGlow()
        .popover(isPresented: $showPresets, arrowEdge: .top) {
            PresetBook(vm: vm, close: { showPresets = false })
        }
        .help("Ready-made progressions for every room")
    }

    // Tempo + Tap

    private func tempoTile(theme: StageTheme) -> some View {
        HStack(spacing: 9) {
            VStack(alignment: .leading, spacing: 0) {
                tileLabel("TEMPO", theme: theme)
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text("\(Int(vm.bpm))")
                        .font(.system(size: 22, weight: .heavy, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(theme.ink)
                        .lineLimit(1)
                        .fixedSize()
                        .contentTransition(.numericText())
                        .animation(.easeOut(duration: 0.12), value: Int(vm.bpm))
                    Text("BPM")
                        .font(.system(size: 9.5, weight: .bold, design: .rounded))
                        .foregroundStyle(theme.ink.opacity(0.74))
                }
            }
            .frame(width: 76, alignment: .leading)

            stepper(symbol: "minus", theme: theme) { vm.nudgeTempo(by: -1) }
                .help("Slower (↓)")
            StageSlider(value: $vm.bpm, range: 60...180, step: 1, tint: theme.accent, height: 20)
            stepper(symbol: "plus", theme: theme) { vm.nudgeTempo(by: 1) }
                .help("Faster (↑)")

            Button { vm.tapTempo() } label: {
                Text("Tap")
                    .font(.system(size: 12, weight: .heavy, design: .rounded))
                    .foregroundStyle(theme.ink)
                    .fixedSize()
                    .padding(.horizontal, 13)
                    .frame(height: 32)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(theme.accent.opacity(0.12 + 0.45 * tapFlash)))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(theme.accent.opacity(0.50 + 0.5 * tapFlash), lineWidth: 1))
                .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .buttonStyle(StagePressStyle(scale: 0.92))
            .help("Tap a few beats to set the tempo (T)")
        }
        .padding(.horizontal, 12)
        .frame(maxHeight: .infinity)
        .stagePanel()
        .onChange(of: vm.tapPulse) { _, _ in
            tapFlash = 1.0
            withAnimation(.easeOut(duration: 0.3)) { tapFlash = 0.0 }
        }
    }

    private func stepper(symbol: String, theme: StageTheme, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .heavy))
                .foregroundStyle(theme.ink.opacity(0.88))
                .frame(width: 22, height: 22)
                .background(Circle().fill(Color.white.opacity(0.10)))
                .contentShape(Circle())
        }
        .buttonStyle(StagePressStyle(scale: 0.85))
    }

    // Key

    private func keyTile(theme: StageTheme) -> some View {
        let fromChart = !vm.usesBuiltInChanges
        let shown = fromChart ? (vm.chartBars.first?.first ?? vm.keyName) : vm.keyName
        // Both forms are pickers: KEY chooses the key of the built-in changes, HOME CHORD moves a typed
        // chart to a new home (every chord follows). Same chevron, same click.
        let canPick = !fromChart || vm.homeChordRootPC != nil
        // The popover always opens: even a chart that cannot be transposed still takes a capo.
        return Button { showKeys.toggle() } label: {
            VStack(alignment: .leading, spacing: 0) {
                // The capo is always on the label row — `· CAPO OFF` quietly, `· CAPO 2` in the venue
                // accent — so it is discoverable before it is ever used, and it is the one place on screen
                // that names the capo outright.
                (Text(fromChart ? "HOME CHORD" : "KEY").foregroundStyle(theme.ink.opacity(0.76))
                 + Text("  ·  ").foregroundStyle(theme.ink.opacity(0.46))
                 + Text(vm.capoBadge ?? "CAPO OFF").foregroundStyle(vm.capoFret > 0 ? theme.accent : theme.ink.opacity(0.62)))
                    .font(.system(size: compact ? 8.6 : 9.5, weight: .bold, design: .rounded))
                    .kerning(compact ? 0.9 : 1.3)
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize()
                    .frame(height: 16)
                HStack(spacing: 6) {
                    ChordGlyph(label: shown, size: 20, design: .rounded, weight: .heavy, color: theme.ink)
                        .frame(height: 25, alignment: .leading)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(theme.ink.opacity(0.70))
                }
            }
            .padding(.horizontal, compact ? 10 : 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .stagePanel()
            .contentShape(RoundedRectangle(cornerRadius: StageTheme.radius, style: .continuous))
        }
        .buttonStyle(StagePressStyle(scale: 0.965))
        .hoverGlow()
        .popover(isPresented: $showKeys, arrowEdge: .top) {
            KeyPicker(vm: vm, close: { showKeys = false })
        }
        .help(keyTileHelp(fromChart: fromChart, canTranspose: canPick, theme: theme))
    }

    private func keyTileHelp(fromChart: Bool, canTranspose: Bool, theme: StageTheme) -> String {
        let capo = vm.capoFret > 0 ? " · capo on fret \(vm.capoFret)" : " · set a capo"
        if !fromChart { return "Key for the built-in \(theme.shortName.lowercased()) changes" + capo }
        return (canTranspose ? "Move the whole chart to a new home chord" : "Home chord of your chart") + capo
    }

    // Learn Song (on-device chord detection from audio)

    private func detectTile(theme: StageTheme) -> some View {
        Button { vm.openAudioFilePicker() } label: {
            HStack(spacing: 10) {
                ZStack {
                    if vm.isDetectingChords {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "waveform.badge.magnifyingglass")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(theme.accent)
                    }
                }
                .frame(width: 24)
                VStack(alignment: .leading, spacing: 1) {
                    tileLabel("LEARN SONG", theme: theme)
                    // Shorter wording at narrow widths — the sentence is never cut off with an ellipsis.
                    ViewThatFits(in: .horizontal) {
                        ForEach(vm.isDetectingChords
                                ? ["Listening to the file…", "Listening…"]
                                : ["Drop audio or choose a file", "Drop or choose audio", "Choose audio"], id: \.self) { line in
                            Text(line)
                                .font(.system(size: 13.5, weight: .bold, design: .rounded))
                                .foregroundStyle(theme.ink)
                                .lineLimit(1)
                        }
                    }
                }
                Spacer(minLength: 0)
                Text("⌘O")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(theme.ink.opacity(0.72))
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .stagePanel()
            .contentShape(RoundedRectangle(cornerRadius: StageTheme.radius, style: .continuous))
        }
        .buttonStyle(StagePressStyle())
        .hoverGlow()
        .help("Analyse a local WAV / MP3 / M4A entirely on-device to extract its chord chart")
    }
}

// MARK: - Solo Footer (the whole dock collapses to this one serene bar during Solo Glow)
//
// The one mic meter on screen lives here. No Couch toggle: there is no band output to guard.
//   [Mic + live meter] | [status copy]  ···  [Rec] [Stop Solo]
// What you see (Piano | Fretboard) is a lens choice, so it lives in the top bar beside `Solo Glow`.

struct SoloFooter: View {
    @ObservedObject var vm: JamStudioViewModel

    static let height: CGFloat = 58

    static func statusCopy(_ status: JamStudioViewModel.SoloRecordingStatus, fretboard: Bool) -> (full: String, short: String) {
        switch status {
        case .saving:   return ("Saving dry take · FretPositiveSessions", "Saving dry take")
        case .starting: return ("Starting dry take…", "Starting take…")
        case .stopped:  return ("Recording stopped — this take is not being saved", "Recording stopped")
        case .off:
            return (fretboard ? "Not recording — just you and the fretboard" : "Not recording — just you and the keys", "Not recording")
        }
    }

    var body: some View {
        let theme = vm.theme
        HStack(spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "mic.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(StageTheme.emerald)
                Text(JamStudioViewModel.shortDeviceName(vm.resolvedInputName))
                    .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(theme.ink.opacity(0.94))
                    .lineLimit(1)
                    .fixedSize()
                MicLevelBar(signal: vm.signal, width: 170, height: 6)
            }
            Rectangle().fill(StageTheme.hairline).frame(width: 1, height: 26)
            // The full sentence where there is room; a shorter one before it would ever truncate.
            // Bound to what is really reaching the disk, not to the Rec switch: a take whose file could not
            // be created, or whose writer failed mid-take, never reads "Saving".
            ViewThatFits(in: .horizontal) {
                status(Self.statusCopy(vm.soloRecordingStatus, fretboard: vm.soloVisualizer == .fretboard).full, theme: theme)
                status(Self.statusCopy(vm.soloRecordingStatus, fretboard: vm.soloVisualizer == .fretboard).short, theme: theme)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            RecPill(isOn: vm.recordSession, live: vm.isRecordingLive, ink: theme.ink, height: 30) { vm.toggleRecording() }
                .help(vm.recordSession
                      ? "Stop recording (saves this take to Documents/FretPositiveSessions and keeps listening)"
                      : "Start recording a new dry take")
            Button { vm.stopJam(reason: "solo_monitor_stop") } label: {
                HStack(spacing: 8) {
                    StopSquare(size: 11)
                    Text("Stop Solo").font(.system(size: 14.5, weight: .heavy, design: .rounded))
                    Keycap(label: "esc", ink: theme.ink, size: 9.5)
                }
                .foregroundStyle(theme.ink)
                .padding(.horizontal, 16)
                .frame(height: 38)
                .background(StopSurface())
                .contentShape(RoundedRectangle(cornerRadius: StageTheme.radius, style: .continuous))
            }
            .buttonStyle(StagePressStyle())
            .help("Stop Solo Glow (Esc)")
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity)
        .frame(height: SoloFooter.height)
        .stagePanel()
    }

    private func status(_ text: String, theme: StageTheme) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .medium, design: .rounded))
            .foregroundStyle(theme.ink.opacity(0.78))
            .lineLimit(1)
            .fixedSize()
    }
}

// MARK: - Popovers

struct PresetBook: View {
    @ObservedObject var vm: JamStudioViewModel
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("SONGBOOK").stageLabel(Color.white.opacity(0.80), size: 10)
                .padding(.leading, 4)
            ForEach(JamPreset.all) { preset in
                let t = StageTheme.forStyle(preset.style)
                let active = vm.activePreset?.id == preset.id
                Button {
                    vm.applyPreset(preset)
                    close()
                } label: {
                    HStack(spacing: 12) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(LinearGradient(colors: [t.glowA.opacity(0.80), t.glowB.opacity(0.70)], startPoint: .topLeading, endPoint: .bottomTrailing))
                            Image(systemName: t.icon)
                                .font(.system(size: 15, weight: .bold))
                                .foregroundStyle(.white)
                        }
                        .frame(width: 38, height: 38)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(preset.name)
                                .font(.system(size: 13, weight: .bold, design: .rounded))
                                .foregroundStyle(.white)
                            Text(preset.subtitle)
                                .font(.system(size: 10.5, weight: .medium, design: .rounded))
                                .foregroundStyle(.white.opacity(0.74))
                                .lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(preset.chords.isEmpty ? "12-bar in \(preset.keyName)" : ChordParts.prettySuffix(preset.chords).replacingOccurrences(of: "#", with: "♯"))
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(t.accent)
                                .lineLimit(1)
                                .fixedSize()
                            Text("\(Int(preset.bpm)) BPM · \(t.venue)")
                                .font(.system(size: 10, weight: .medium, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.white.opacity(0.72))
                        }
                    }
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: StageTheme.radius, style: .continuous).fill(Color.white.opacity(active ? 0.12 : 0.05)))
                    .overlay(RoundedRectangle(cornerRadius: StageTheme.radius, style: .continuous).strokeBorder(active ? t.accent.opacity(0.8) : StageTheme.hairline, lineWidth: 1))
                    .contentShape(RoundedRectangle(cornerRadius: StageTheme.radius, style: .continuous))
                }
                .buttonStyle(StagePressStyle(scale: 0.98))
                .hoverGlow()
            }
        }
        .padding(12)
        .frame(width: 560)
        .background(vm.theme.baseTop)
        .preferredColorScheme(.dark)
    }
}

struct KeyPicker: View {
    @ObservedObject var vm: JamStudioViewModel
    let close: () -> Void

    private static let majors = ["C", "Db", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B"]
    private static let minors = ["Cm", "C#m", "Dm", "Ebm", "Em", "Fm", "F#m", "Gm", "Abm", "Am", "Bbm", "Bm"]

    var body: some View {
        let theme = vm.theme
        VStack(alignment: .leading, spacing: 8) {
            if vm.usesBuiltInChanges {
                Text("KEY").stageLabel(theme.ink.opacity(0.80), size: 10)
                row(KeyPicker.majors, theme: theme)
                row(KeyPicker.minors, theme: theme)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("HOME CHORD").stageLabel(theme.ink.opacity(0.80), size: 10)
                    Text("moves every chord in the chart")
                        .font(.system(size: 10.5, weight: .medium, design: .rounded))
                        .foregroundStyle(theme.ink.opacity(0.66))
                }
                transposeRow(theme: theme)
                    .disabled(vm.homeChordRootPC == nil)
                    .opacity(vm.homeChordRootPC == nil ? 0.45 : 1.0)
            }
            capoSection(theme: theme)
        }
        .padding(14)
        .background(theme.baseTop)
        .preferredColorScheme(.dark)
    }

    /// Capo 0–7. The band never moves — it stays in concert pitch — only the grips do: they are drawn
    /// as the shapes your hand plays above the capo.
    private func capoSection(theme: StageTheme) -> some View {
        let home = vm.usesBuiltInChanges ? vm.keyName : (vm.chartBars.first?.first ?? vm.keyName)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("CAPO").stageLabel(theme.ink.opacity(0.80), size: 10)
                Text(capoHint(home: home))
                    .font(.system(size: 10.5, weight: .medium, design: .rounded))
                    .foregroundStyle(theme.ink.opacity(vm.capoFret > 0 ? 0.86 : 0.66))
                    .lineLimit(1)
            }
            HStack(spacing: 5) {
                ForEach(0..<8, id: \.self) { fret in
                    let selected = vm.capoFret == fret
                    Button { vm.capoFret = fret } label: {
                        Text(fret == 0 ? "Off" : "\(fret)")
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(selected ? Color.black.opacity(0.88) : theme.ink.opacity(0.92))
                            .frame(width: fret == 0 ? 52 : 40, height: 30)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(selected ? theme.accent : Color.white.opacity(0.07)))
                            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(StagePressStyle())
                    .accessibilityLabel(Text(fret == 0 ? "No capo" : "Capo on fret \(fret)"))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
        .padding(.top, 6)
    }

    private func capoHint(home: String) -> String {
        guard vm.capoFret > 0, let shape = vm.capoShapeCaption(for: home) else {
            return "the band stays in concert pitch — only your grips move"
        }
        return "\(ChordParts(home).plain) is played as a \(shape) · the band stays in concert pitch"
    }

    private func transposeRow(theme: StageTheme) -> some View {
        HStack(spacing: 5) {
            ForEach(0..<12, id: \.self) { pc in
                let selected = vm.homeChordRootPC == pc
                Button {
                    vm.transposeChart(toHomeRootPC: pc)
                    close()
                } label: {
                    Text(ChordParts.prettyNote(vm.homeRootName(pc)))
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .foregroundStyle(selected ? Color.black.opacity(0.88) : theme.ink.opacity(0.92))
                        .frame(width: 40, height: 30)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(selected ? theme.accent : Color.white.opacity(0.07)))
                        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(StagePressStyle())
            }
        }
    }

    private func row(_ keys: [String], theme: StageTheme) -> some View {
        HStack(spacing: 5) {
            ForEach(keys, id: \.self) { k in
                let selected = vm.keyName == k
                Button {
                    vm.keyName = k
                    close()
                } label: {
                    Text(ChordParts(k).plain)
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .foregroundStyle(selected ? Color.black.opacity(0.88) : theme.ink.opacity(0.92))
                        .frame(width: 40, height: 30)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(selected ? theme.accent : Color.white.opacity(0.07)))
                        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(StagePressStyle())
            }
        }
    }
}
