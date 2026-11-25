import SwiftUI
import UniformTypeIdentifiers
import AppKit

// MARK: - Main Studio Window (v2.0)
//
// One stage, three lenses, zero reflow:
//
//   Stage        top bar · stage bar · soundhole (≈ 60%) · narration · dock (chart · setup/cues · active players)
//   Piano        exactly the same frame, with the Rousseau piano in place of the soundhole
//   Fretboard    exactly the same frame again, with the vibrating six-string neck
//   Solo Glow    the piano or the fretboard takes ≈ 85% of the window; the dock collapses into one 58 pt
//                footer that carries the mic meter and the Piano | Fretboard toggle
//
// The dock stays ≤ 30% of the window in Idle and Jamming, and its slots never change height.

struct JamStudioView: View {
    @ObservedObject var vm: JamStudioViewModel
    @State private var isDropTargeted = false
    @State private var focus = UnitPoint(x: 0.5, y: 0.40)

    var body: some View {
        let theme = vm.theme
        let solo = vm.phase == .soloMonitor
        GeometryReader { window in
            ZStack {
                ZStack {
                    StageBackdrop(theme: theme, signal: vm.signal, focus: focus, lively: vm.phase != .idle)
                        .id(theme.style)
                        .transition(.opacity)
                }
                .animation(.easeInOut(duration: 0.7), value: theme.style)
                .ignoresSafeArea()

                VStack(spacing: 7) {
                    // Top chrome is one tight block (top bar + stage bar, 3 pt apart) so the stage — and the
                    // rising ribbons in the Piano and Fretboard lenses — get every point of height the window can spare.
                    VStack(spacing: 3) {
                        TopBar(vm: vm, width: window.size.width)
                        if !solo {
                            StageBar(vm: vm)
                        }
                    }
                    if let err = vm.errorBanner {
                        errorBanner(err, theme: theme)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                    if solo {
                        // Piano ⇄ Fretboard is only a change of picture: the mic, the tracker and the take
                        // keep running, and both stages draw the same notes from the same state.
                        glowStage(vm.soloVisualizer)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .animation(.easeOut(duration: 0.2), value: vm.soloVisualizer)
                        SoloFooter(vm: vm)
                    } else {
                        stage
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        NarrationStrip(vm: vm)
                        // Long charts are phrased four bars to a row: a 12-bar blues shows all three rows and,
                        // at the default window, sixteen bars show all four; anything longer scrolls with the bar you are on.
                        ChartLane(vm: vm, maxVisibleRows: window.size.height >= 840 ? 4 : (window.size.height >= 760 ? 3 : 2))
                        deck(compact: window.size.width < 1180)
                        BandRow(vm: vm, compact: window.size.width < 1180)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 14)
                .animation(.easeOut(duration: 0.2), value: vm.errorBanner)

                if vm.showShortcuts {
                    ShortcutSheet(vm: vm)
                        .transition(.opacity.combined(with: .scale(scale: 0.97)))
                }
                if isDropTargeted {
                    dropOverlay(theme: theme)
                        .transition(.opacity)
                }
            }
            .coordinateSpace(name: "stage")
            .onPreferenceChange(SoundholeCenterKey.self) { center in
                guard let c = center, window.size.width > 1, window.size.height > 1 else { return }
                let next = UnitPoint(x: c.x / window.size.width, y: c.y / window.size.height)
                if abs(next.x - focus.x) > 0.002 || abs(next.y - focus.y) > 0.002 { focus = next }
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 1040, minHeight: 700)
        .preferredColorScheme(.dark)
        .animation(.easeOut(duration: 0.18), value: vm.showShortcuts)
        .animation(.easeOut(duration: 0.15), value: isDropTargeted)
        .onDrop(of: [UTType.fileURL], isTargeted: $isDropTargeted) { providers in
            // One file at a time: a second drop while the first is still being analysed is refused, not queued.
            guard vm.phase == .idle, !vm.isDetectingChords, let item = providers.first else { return false }
            item.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { data, error in
                // Finder hands over the file URL as Data; other drag sources pass a URL / NSURL object.
                let dropped: URL?
                if let url = data as? URL {
                    dropped = url
                } else if let urlData = data as? Data {
                    dropped = URL(dataRepresentation: urlData, relativeTo: nil)
                } else {
                    dropped = nil
                }
                guard let url = dropped, url.isFileURL else {
                    // The drop was accepted, so say why nothing happened instead of failing silently.
                    let reason = error?.localizedDescription
                    Task { @MainActor in vm.reportDropFailure(reason: reason) }
                    return
                }
                Task { @MainActor in vm.detectChordsFromFile(url: url) }
            }
            return true
        }
        .sheet(item: $vm.debrief) { summary in
            DebriefSheet(debrief: summary, close: { vm.debrief = nil })
        }
    }

    /// The stage frame: soundhole, piano or fretboard — the same size every way (one click, zero reflow).
    @ViewBuilder
    private var stage: some View {
        if let visualizer = vm.stageVisualizer {
            glowStage(visualizer)
        } else {
            HeroStage(vm: vm)
                .transition(.opacity)
        }
    }

    @ViewBuilder
    private func glowStage(_ visualizer: SoloVisualizerMode) -> some View {
        switch visualizer {
        case .piano:
            RousseauStageView(vm: vm, vis: vm.rousseauVis)
                .transition(.opacity)
        case .fretboard:
            FretboardGlowView(vm: vm, vis: vm.rousseauVis)
                .transition(.opacity)
        }
    }

    /// Setup tiles while you are choosing; cue pads the moment the band is live. Same slot, same height.
    @ViewBuilder
    private func deck(compact: Bool) -> some View {
        switch vm.phase {
        case .jamming:
            CuePadRow(vm: vm)
                .transition(.opacity)
        case .idle:
            SetupRow(vm: vm, compact: compact)
                .transition(.opacity)
        default:
            WarmupRow(vm: vm)
                .transition(.opacity)
        }
    }

    private func errorBanner(_ msg: String, theme: StageTheme) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(StageTheme.warning)
            Text(msg)
                .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                .foregroundStyle(theme.ink)
                .lineLimit(2)
            Spacer()
            if vm.errorBannerOffersMicSettings {
                Button { vm.openMicrophoneSettings() } label: {
                    Text("Open Microphone Settings")
                        .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(theme.ink.opacity(0.94))
                        .padding(.horizontal, 11)
                        .frame(height: 24)
                        .background(Capsule().fill(Color.white.opacity(0.14)))
                        .contentShape(Capsule())
                }
                .buttonStyle(StagePressStyle())
                .help("Opens System Settings → Privacy & Security → Microphone")
            }
            Button { vm.errorBanner = nil } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .heavy))
                    .foregroundStyle(theme.ink.opacity(0.86))
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(Color.white.opacity(0.10)))
                    .contentShape(Circle())
            }
            .buttonStyle(StagePressStyle())
            .help("Dismiss")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .stagePanel(tint: StageTheme.warning, strength: 2.4)
    }

    private func dropOverlay(theme: StageTheme) -> some View {
        ZStack {
            Color.black.opacity(0.62)
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(theme.accent, style: StrokeStyle(lineWidth: 2.5, dash: [10, 7]))
                .padding(18)
            VStack(spacing: 12) {
                Image(systemName: "waveform.badge.magnifyingglass")
                    .font(.system(size: 52, weight: .semibold))
                    .foregroundStyle(theme.accent)
                Text(vm.phase == .idle ? "Drop it — I'll work out the chords" : "Stop first to learn a new song")
                    .font(.system(size: 24, weight: .bold, design: .rounded))
                    .foregroundStyle(theme.ink)
                Text("Analysed entirely on this Mac. Nothing leaves it.")
                    .font(.system(size: 13, weight: .medium, design: .rounded))
                    .foregroundStyle(theme.ink.opacity(0.80))
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

// MARK: - Top Bar (brand · venue tabs / solo label · audio route capsule · shortcuts)

struct TopBar: View {
    @ObservedObject var vm: JamStudioViewModel
    let width: CGFloat
    @Namespace private var tabSpace
    @State private var showRoute = false

    static let height: CGFloat = 34

    var body: some View {
        let theme = vm.theme
        // The centre piece lives in its own ZStack layer, pinned to the window midpoint: nothing on either
        // side can push it. Underneath, brand and route share the leftover space equally around an invisible
        // twin of the centre piece, and the route capsule sheds parts (never letters) when its half is tight.
        ZStack {
            HStack(spacing: TopBar.rowSpacing) {
                brand(theme: theme)
                    .frame(maxWidth: .infinity, alignment: .leading)
                // Always the tabs' width, even in Solo Glow, so the route capsule keeps one form across modes.
                venueTabs(theme: theme, ghost: true)
                    .hidden()
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
                HStack(spacing: 8) {
                    routeCapsule(theme: theme)
                    shortcutsButton(theme: theme)
                }
                .padding(.leading, TopBar.tabClearance - TopBar.rowSpacing)
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            center(theme: theme)
        }
        .frame(height: TopBar.height)
    }

    private func brand(theme: StageTheme) -> some View {
        HStack(spacing: 8) {
            ZStack {
                Circle().strokeBorder(theme.accent.opacity(0.85), lineWidth: 1.6)
                Circle().fill(theme.accent.opacity(0.85)).frame(width: 4, height: 4)
            }
            .frame(width: 16, height: 16)
            Text("Fret Positive")
                .font(.system(size: 13, weight: .bold, design: .rounded))
                .foregroundStyle(theme.ink.opacity(0.90))
                .fixedSize()
        }
        .padding(.leading, 64)      // the top bar shares the title-bar band with the traffic lights
        .accessibilityHidden(true)
    }

    /// Band styles while there is a band to choose. In Solo Glow the same spot names the mode and carries
    /// its lens (Piano | Fretboard): what you look at is always chosen from the top of the window, never
    /// from the footer.
    @ViewBuilder
    private func center(theme: StageTheme) -> some View {
        if vm.phase == .soloMonitor {
            HStack(spacing: 12) {
                soloLabel(theme: theme)
                SegmentedPill(
                    segments: SoloVisualizerMode.allCases.map {
                        .init(value: $0, title: $0.label, symbol: $0.symbol, help: $0.help)
                    },
                    selection: vm.soloVisualizer,
                    ink: theme.ink,
                    segmentHeight: 22
                ) { vm.soloVisualizer = $0 }
            }
        } else {
            venueTabs(theme: theme, ghost: false)
        }
    }

    private func soloLabel(theme: StageTheme) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkles")
                .font(.system(size: 11.5, weight: .bold))
                .foregroundStyle(theme.accent)
            Text("Solo Glow")
                .font(.system(size: 13, weight: .bold, design: .rounded))
                .foregroundStyle(theme.ink.opacity(0.94))
            if width >= 1240 {
                Text("·")
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundStyle(theme.ink.opacity(0.50))
                Text("Guitar Only")
                    .font(.system(size: 13, weight: .medium, design: .rounded))
                    .foregroundStyle(theme.ink.opacity(0.78))
            }
        }
        .fixedSize()
        .frame(height: 32)
        .accessibilityElement(children: .combine)
    }

    private func venueTabs(theme: StageTheme, ghost: Bool) -> some View {
        let locked = vm.isLiveOrBusy
        let showIcons = width >= 1300
        return HStack(spacing: 2) {
            ForEach(StageTheme.allStyles, id: \.self) { st in
                let t = StageTheme.forStyle(st)
                let selected = vm.style == st
                Button {
                    guard !locked else { return }
                    withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) { vm.selectStyle(st) }
                } label: {
                    HStack(spacing: 6) {
                        if showIcons {
                            Image(systemName: t.icon).font(.system(size: 10.5, weight: .bold))
                        }
                        Text(t.shortName).font(.system(size: 12.5, weight: .bold, design: .rounded))
                    }
                    .foregroundStyle(selected ? Color.black.opacity(0.88) : theme.ink.opacity(0.80))
                    .padding(.horizontal, 13)
                    .frame(height: 26)
                    .fixedSize()
                    .background {
                        if selected, !ghost {
                            Capsule()
                                .fill(theme.accent.opacity(locked ? 0.78 : 1.0))
                                .matchedGeometryEffect(id: "venue", in: tabSpace)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(StagePressStyle(scale: locked ? 1.0 : 0.965))
                .help(locked ? "\(t.venue) — stop to change the style" : "\(t.venue) — \(t.blurb)")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Capsule().fill(Color.black.opacity(0.30)))
        .overlay(Capsule().strokeBorder(StageTheme.hairline, lineWidth: 1))
        .fixedSize()
        // Subtly dimmed while live: still legible, clearly not the thing to touch right now.
        .opacity(locked ? 0.82 : 1.0)
    }

    // MARK: Audio route capsule — one calm sentence: mic → output · Couch · BT Safe · latency
    //
    // Three states, three distinct marks (never two green ticks side by side):
    //   • `🛡 Couch`    warm amber  — the Speaker-Bleed Guard (Couch Mode) is shaping the mic
    //   • `🛡 BT Safe`  emerald shield, no tick — a Bluetooth mic was bypassed, headphones stay hi-fi
    //   • `✓ 24 ms`    the one tick — latency is measured; an estimate reads `~145 ms` in warm amber
    //
    // A device is called the same thing in every state (`MacBook Mic`, `MacBook Speakers`): names are
    // never re-abbreviated to make room. When the half beside the centred tabs is tight the sentence
    // sheds whole parts instead — the latency read-out, then the badge words, then the mic — and the
    // capsule always stays `tabClearance` clear of the tabs.

    /// Minimum clear space between the centred venue tabs and the route capsule.
    static let tabClearance: CGFloat = 24
    /// The underlying row's own spacing, which already separates the (ghost) tabs from the route group.
    static let rowSpacing: CGFloat = 10

    /// How much of the route sentence fits in the space left beside the centred tabs.
    private enum RouteDetail {
        case full          // Mic → Output · `Couch` / `BT Safe` · latency
        case labelled      // Mic → Output · `Couch` / `BT Safe`
        case icons         // Mic → Output · shield icons
        case outputOnly    // Output · `Couch` / `BT Safe` — the last resort: its name may tail-truncate
    }

    private func routeCapsule(theme: StageTheme) -> some View {
        let avoided = vm.avoidedBluetoothMicName != nil
        // In Solo Glow the footer already names the microphone beside the one real meter, and there is no
        // band to stay in time with: the capsule says only where you are listening (output · BT shield).
        let showMic = vm.phase != .soloMonitor
        let guardNote = showsSpeakerGuard ? " Speaker-Bleed Guard (Couch Mode) is on." : ""
        return Button { showRoute.toggle() } label: {
            ViewThatFits(in: .horizontal) {
                routeLabel(theme: theme, detail: .full, showMic: showMic)
                routeLabel(theme: theme, detail: .labelled, showMic: showMic)
                routeLabel(theme: theme, detail: .icons, showMic: showMic)
                routeLabel(theme: theme, detail: .outputOnly, showMic: showMic)
            }
            .contentShape(Capsule())
        }
        .buttonStyle(StagePressStyle())
        .popover(isPresented: $showRoute, arrowEdge: .bottom) {
            AudioRoutePopover(vm: vm, close: { showRoute = false })
        }
        .help((avoided
              ? "Listening on \(vm.resolvedInputName), so \(vm.avoidedBluetoothMicName ?? "your headphones") stay in hi-fi stereo · \(vm.latencyLabel)."
              : "Mic \(vm.resolvedInputName) → \(vm.outputDeviceName) · \(vm.latencyLabel).") + guardNote + " Click for audio settings.")
        .accessibilityLabel(Text("Audio route: \(vm.resolvedInputName) to \(vm.outputDeviceName), \(vm.latencyLabel)"))
    }

    /// The Speaker-Bleed Guard only matters where a band can bleed: never in Solo Glow.
    private var showsSpeakerGuard: Bool { vm.couchMode && vm.phase != .soloMonitor }

    private func routeLabel(theme: StageTheme, detail: RouteDetail, showMic: Bool = true) -> some View {
        // The three little bars ride the mic only while the band is live. In Solo Glow the footer carries
        // the one real meter, and at rest there is nothing to meter.
        let metering = vm.phase == .jamming || isCalibrating
        let listening = metering || vm.phase == .soloMonitor
        let labelled = detail != .icons
        return HStack(spacing: 6) {
            if detail != .outputOnly, showMic {
                MicLevelMini(signal: vm.signal, active: listening, metering: metering)
                deviceName(vm.resolvedInputName, theme: theme)
                Image(systemName: "arrow.right")
                    .font(.system(size: 9.5, weight: .heavy))
                    .foregroundStyle(theme.ink.opacity(0.74))
            }
            HStack(spacing: 4) {
                Image(systemName: outputSymbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.ink.opacity(0.86))
                deviceName(vm.outputDeviceName, theme: theme)
            }
            // Statuses, not controls: the guard itself lives in the popover (`Speaker-Bleed Guard (Couch Mode)`).
            if showsSpeakerGuard {
                routeBadge(symbol: "shield.lefthalf.filled", label: labelled ? "Couch" : nil, tint: StageTheme.caution)
            }
            if vm.avoidedBluetoothMicName != nil {
                routeBadge(symbol: "shield.fill", label: labelled ? "BT Safe" : nil, tint: StageTheme.emerald)
            }
            if detail == .full, vm.phase != .soloMonitor {
                Rectangle().fill(Color.white.opacity(0.16)).frame(width: 1, height: 13)
                HStack(spacing: 4) {
                    if vm.hasCalibrated {
                        Image(systemName: "checkmark").font(.system(size: 8.5, weight: .heavy))
                            .foregroundStyle(theme.ink.opacity(0.92))
                    }
                    // Measured: plain ink. Still the route's estimate: warm amber, an invitation to calibrate.
                    Text(vm.latencyShortLabel)
                        .font(.system(size: 11.5, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(vm.hasCalibrated ? theme.ink.opacity(0.92) : StageTheme.caution)
                        .fixedSize()
                }
            }
            Image(systemName: "chevron.down")
                .font(.system(size: 8.5, weight: .heavy))
                .foregroundStyle(theme.ink.opacity(0.70))
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        // Every form but the last has an exact width for `ViewThatFits`; the last may squeeze its name.
        .fixedSize(horizontal: detail != .outputOnly, vertical: true)
        .background(Capsule().fill(Color.black.opacity(0.30)))
        .overlay(Capsule().strokeBorder(StageTheme.hairline, lineWidth: 1))
    }

    /// One name per device, everywhere (`shortDeviceName`); only an unusually long third-party name is
    /// capped, with a tail ellipsis.
    private func deviceName(_ raw: String, theme: StageTheme) -> some View {
        Text(JamStudioViewModel.shortDeviceName(raw))
            .font(.system(size: 12, weight: .semibold, design: .rounded))
            .foregroundStyle(theme.ink.opacity(0.94))
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: 150)
    }

    /// `🛡 Couch` / `🛡 BT Safe`: the same quiet mark in two colours — a shield, and its word where there is room.
    private func routeBadge(symbol: String, label: String?, tint: Color) -> some View {
        HStack(spacing: 3.5) {
            Image(systemName: symbol).font(.system(size: 9.5, weight: .bold))
            if let label = label {
                Text(label).font(.system(size: 10.5, weight: .bold, design: .rounded))
            }
        }
        .foregroundStyle(tint)
        .fixedSize()
        .accessibilityHidden(true)
    }

    private var isCalibrating: Bool {
        if case .calibrating = vm.phase { return true }
        return false
    }

    private var outputSymbol: String {
        let n = vm.outputDeviceName.lowercased()
        if n.contains("airpods max") { return "airpodsmax" }
        if n.contains("airpods pro") { return "airpodspro" }
        if n.contains("airpods") { return "airpods" }
        if n.contains("speaker") { return "laptopcomputer" }
        return vm.isBluetooth ? "headphones" : "hifispeaker.fill"
    }

    private func shortcutsButton(theme: StageTheme) -> some View {
        Button { vm.showShortcuts.toggle() } label: {
            HStack(spacing: 6) {
                Keycap(label: "?", ink: theme.ink, size: 9.5)
                if width >= 1440 {
                    Text("Shortcuts")
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(theme.ink.opacity(0.86))
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 28)
            .fixedSize()
            .background(Capsule().fill(Color.black.opacity(0.30)))
            .overlay(Capsule().strokeBorder(StageTheme.hairline, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(StagePressStyle())
        .help("Keyboard shortcuts (?)")
        .accessibilityLabel(Text("Keyboard shortcuts"))
    }
}

/// The mic glyph, plus three tiny bars that ride the live level while the band is playing.
private struct MicLevelMini: View {
    let signal: StageSignal
    /// A mic is open (the glyph turns emerald).
    let active: Bool
    /// Show the level bars (off wherever another meter already does the job).
    var metering: Bool = true

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "mic.fill")
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(active ? StageTheme.emerald : Color.white.opacity(0.80))
            if metering {
                TimelineView(.animation(minimumInterval: 1.0 / 20.0, paused: !active)) { _ in
                    Canvas { ctx, size in
                        let level = active ? min(1.0, max(0.0, signal.frame().mic)) : 0.0
                        let barW: CGFloat = 2.5
                        for i in 0..<3 {
                            let threshold = Double(i) * 0.26
                            let lit = level > threshold + 0.04
                            let h = size.height * CGFloat(0.45 + 0.275 * Double(i))
                            let rect = CGRect(x: CGFloat(i) * (barW + 2), y: size.height - h, width: barW, height: h)
                            ctx.fill(Path(roundedRect: rect, cornerRadius: 1.2), with: .color(lit ? StageTheme.emerald : Color.white.opacity(0.26)))
                        }
                    }
                }
                .frame(width: 12, height: 11)
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Audio Route Popover (input picker · output · latency calibration)

struct AudioRoutePopover: View {
    @ObservedObject var vm: JamStudioViewModel
    let close: () -> Void

    var body: some View {
        let theme = vm.theme
        let idle = vm.phase == .idle
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text("INPUT MIC").stageLabel(theme.ink.opacity(0.80), size: 10)
                inputRow(theme: theme, selected: vm.selectedInputDeviceID == nil,
                         title: "Automatic", detail: "Avoids Bluetooth mics → \(JamStudioViewModel.shortDeviceName(vm.resolvedInputName))",
                         symbol: "wand.and.stars", enabled: idle) { vm.selectInputDevice(nil) }
                ForEach(vm.availableInputDevices) { dev in
                    inputRow(theme: theme, selected: vm.selectedInputDeviceID == dev.id,
                             title: JamStudioViewModel.shortDeviceName(dev.name),
                             detail: dev.isBluetooth ? "Bluetooth — drops your headphones to call quality" : (dev.isBuiltIn ? "Built-in" : "External"),
                             symbol: dev.isBluetooth ? "headphones" : "mic", enabled: idle) { vm.selectInputDevice(dev.id) }
                }
                if !idle {
                    Text("Stop to choose a different microphone.")
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .foregroundStyle(theme.ink.opacity(0.74))
                }
                if vm.resolvedInputChannelCount > 1 {
                    Picker("Input Channel", selection: Binding(get: { vm.selectedInputChannel }, set: { vm.selectInputChannel($0) })) {
                        Text("Auto").tag(nil as Int?)
                        ForEach(0..<vm.resolvedInputChannelCount, id: \.self) { channel in
                            Text("Ch \(channel + 1)").tag(Optional(channel))
                        }
                    }
                    .controlSize(.small)
                    .disabled(!idle)
                }
                inputLevelRow(theme: theme, idle: idle)
            }

            // System output: a read-out, not a picker — macOS decides where the band plays, so this row is
            // deliberately flat (no card, no chevron, no checkmark).
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("SYSTEM OUTPUT").stageLabel(theme.ink.opacity(0.80), size: 10)
                    Text("(macOS Sound)")
                        .font(.system(size: 10.5, weight: .medium, design: .rounded))
                        .foregroundStyle(theme.ink.opacity(0.66))
                    Spacer(minLength: 8)
                    Button {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension") {
                            NSWorkspace.shared.open(url)
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text("Sound Settings")
                            Image(systemName: "arrow.up.right").font(.system(size: 8.5, weight: .heavy))
                        }
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(theme.accent.opacity(0.94))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(StagePressStyle())
                    .help("Choose where the band plays in macOS Sound settings")
                }
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: vm.isBluetooth ? "headphones" : "hifispeaker.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.ink.opacity(0.80))
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(JamStudioViewModel.shortDeviceName(vm.outputDeviceName))
                            .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(theme.ink)
                            .lineLimit(1)
                        Text(outputDetail)
                            .font(.system(size: 11, weight: .medium, design: .rounded))
                            .foregroundStyle(theme.ink.opacity(0.76))
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        if let bt = vm.avoidedBluetoothMicName {
                            Label("BT Safe — \(bt) mic bypassed, stays in hi-fi stereo", systemImage: "shield.fill")
                                .font(.system(size: 11, weight: .semibold, design: .rounded))
                                .foregroundStyle(StageTheme.emerald)
                                .padding(.top, 2)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .accessibilityElement(children: .combine)
                speakerGuardRow(theme: theme)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("LATENCY").stageLabel(theme.ink.opacity(0.80), size: 10)
                HStack(spacing: 10) {
                    HStack(spacing: 6) {
                        if vm.hasCalibrated {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(StageTheme.emerald)
                        }
                        Text(vm.latencyLabel)
                            .font(.system(size: 13, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(vm.hasCalibrated ? theme.ink : StageTheme.caution)
                            .lineLimit(1)
                            .fixedSize()
                    }
                    Spacer(minLength: 8)
                    if idle {
                        Button {
                            close()
                            vm.runCalibrationOnly()
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: "metronome.fill").font(.system(size: 11, weight: .bold))
                                Text("Calibrate Latency").font(.system(size: 12.5, weight: .bold, design: .rounded))
                                    .lineLimit(1)
                                Keycap(label: "⌘K", ink: .black, size: 9.5, onLight: true)
                            }
                            .fixedSize()
                            .foregroundStyle(Color.black.opacity(0.88))
                            .padding(.leading, 12)
                            .padding(.trailing, 8)
                            .frame(height: 30)
                            .background(Capsule().fill(theme.accent))
                            .contentShape(Capsule())
                        }
                        .buttonStyle(StagePressStyle())
                        .help("Four clicks — clap or strum along, and the band locks to your hands (⌘K)")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .stagePanel(cornerRadius: 10)
            }

            if idle {
                Button { vm.refreshOutputDevice() } label: {
                    Label("Refresh audio devices", systemImage: "arrow.clockwise")
                        .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(theme.ink.opacity(0.86))
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .background(Capsule().fill(Color.white.opacity(0.08)))
                        .contentShape(Capsule())
                }
                .buttonStyle(StagePressStyle())
            }
        }
        .padding(16)
        .frame(width: 470)
        .background(theme.baseTop)
        .preferredColorScheme(.dark)
        .onDisappear { vm.stopMicTest() }
    }

    /// A quick "is the guitar reaching the Mac?" check. The bar rides the open mic during a jam, Solo Glow
    /// or calibration; at rest, Test Mic opens the mic alone — no band, nothing recorded.
    private func inputLevelRow(theme: StageTheme, idle: Bool) -> some View {
        let live = vm.isInputLevelLive
        return HStack(spacing: 10) {
            Image(systemName: "waveform")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(live ? StageTheme.emerald : theme.ink.opacity(0.80))
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("Input Level")
                        .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(theme.ink)
                    Text("·")
                        .font(.system(size: 12.5, weight: .heavy, design: .rounded))
                        .foregroundStyle(theme.ink.opacity(0.46))
                    Text(live ? (vm.isMicTesting ? "strum — the bar should dance" : "live") : "press Test Mic and strum")
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .foregroundStyle(theme.ink.opacity(0.72))
                        .lineLimit(1)
                }
                GeometryReader { geo in
                    MicLevelBar(signal: vm.signal, width: geo.size.width, height: 7, active: live)
                }
                .frame(height: 7)
            }
            if idle {
                Button { vm.toggleMicTest() } label: {
                    // One calm neutral button in both states: the dancing bar is the only thing that turns green.
                    HStack(spacing: 5) {
                        Image(systemName: vm.isMicTesting ? "stop.fill" : "mic.fill").font(.system(size: vm.isMicTesting ? 8.5 : 9.5, weight: .bold))
                        Text(vm.isMicTesting ? "Stop Test" : "Test Mic").font(.system(size: 11.5, weight: .bold, design: .rounded))
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .foregroundStyle(theme.ink.opacity(0.94))
                    .frame(width: 96, height: 26)
                    .background(Capsule().fill(Color.white.opacity(vm.isMicTesting ? 0.14 : 0.09)))
                    .overlay(Capsule().strokeBorder(vm.isMicTesting ? Color.white.opacity(0.30) : StageTheme.hairline, lineWidth: 1))
                    .contentShape(Capsule())
                }
                .buttonStyle(StagePressStyle())
                .help(vm.isMicTesting ? "Close the microphone" : "Open the microphone for a moment to check its level — nothing is recorded")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.black.opacity(0.22)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(StageTheme.hairline, lineWidth: 1))
        .padding(.top, 2)
    }

    /// Speaker-Bleed Guard (Couch Mode): the one routing decision that used to sit on the stage.
    private func speakerGuardRow(theme: StageTheme) -> some View {
        let on = vm.couchMode
        let locked = !vm.canChangeCouchMode
        return Button { vm.toggleCouchMode() } label: {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: on ? "shield.lefthalf.filled" : "shield")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(on ? StageTheme.caution : theme.ink.opacity(0.80))
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text("Speaker-Bleed Guard")
                            .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(theme.ink)
                        Text("(Couch Mode)")
                            .font(.system(size: 11, weight: .medium, design: .rounded))
                            .foregroundStyle(theme.ink.opacity(0.66))
                    }
                    Text(locked
                         ? "Set for this jam — stop to change it."
                         : "Raises the pick gate and trims the band when you play through the Mac’s speakers — no bleed into the mic.")
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .foregroundStyle(theme.ink.opacity(0.76))
                        .multilineTextAlignment(.leading)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 6)
                StageSwitch(isOn: on, tint: StageTheme.caution)
                    .opacity(locked ? 0.55 : 1.0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(on ? 0.07 : 0.04)))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(on ? StageTheme.caution.opacity(0.30) : StageTheme.hairline, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(StagePressStyle(scale: locked ? 1.0 : 0.985))
        .animation(.easeOut(duration: 0.15), value: on)
        .help(locked ? "Stop the jam to change the Speaker-Bleed Guard" : (on ? "Turn the Speaker-Bleed Guard off (headphones or an interface)" : "Turn the Speaker-Bleed Guard on (playing through the Mac’s speakers)"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Speaker-Bleed Guard, Couch Mode"))
        .accessibilityValue(Text(on ? "On" : "Off"))
        .accessibilityAddTraits(.isButton)
    }

    private var outputDetail: String {
        if vm.isBluetooth {
            return "Bluetooth — the band is delayed to match. Calibrate once for a tight pocket."
        }
        if vm.outputDeviceName.localizedCaseInsensitiveContains("Speakers") {
            return vm.couchMode
                ? "Built-in speakers — the guard below keeps the band out of the mic."
                : "Built-in speakers — turn the guard on below so the band can’t bleed into the mic."
        }
        return "Wired, low-latency output."
    }

    private func inputRow(theme: StageTheme, selected: Bool, title: String, detail: String, symbol: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: { if enabled { action() } }) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(selected ? theme.accent : theme.ink.opacity(0.80))
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(theme.ink)
                        .lineLimit(1)
                    Text(detail)
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .foregroundStyle(theme.ink.opacity(0.76))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .heavy))
                        .foregroundStyle(theme.accent)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(selected ? 0.10 : 0.04)))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(selected ? theme.accent.opacity(0.6) : StageTheme.hairline, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(StagePressStyle(scale: enabled ? 0.98 : 1.0))
    }
}

/// A drawn on/off switch in the stage's own light (popover rows; never an AppKit control): a crisp
/// white knob that slides across a deep warm track when on, and rests on a quiet grey one when off.
struct StageSwitch: View {
    let isOn: Bool
    var tint: Color = StageTheme.emerald

    var body: some View {
        Capsule()
            .fill(isOn ? tint : Color.white.opacity(0.14))
            // Deepen the lit track so the white knob keeps a clean edge against it.
            .overlay(Capsule().fill(Color.black.opacity(isOn ? 0.26 : 0.0)))
            .overlay(Capsule().strokeBorder(isOn ? tint.opacity(0.70) : Color.white.opacity(0.22), lineWidth: 1))
            .frame(width: 36, height: 21)
            .overlay(alignment: isOn ? .trailing : .leading) {
                Circle()
                    .fill(Color.white.opacity(isOn ? 1.0 : 0.82))
                    .frame(width: 15, height: 15)
                    .shadow(color: .black.opacity(0.45), radius: 1.5, y: 0.5)
                    .padding(.horizontal, 3)
            }
            .accessibilityHidden(true)
    }
}

// MARK: - Keyboard Shortcut Sheet

struct ShortcutSheet: View {
    @ObservedObject var vm: JamStudioViewModel

    private struct Row: Identifiable {
        let id = UUID()
        let keys: [String]
        let text: String
    }

    // Four short sections in two even columns, in the order a session runs:
    //   left  — SETTING UP (it ends with the key that starts the band) · THE BAND
    //   right — WHILE JAMMING · THE STAGE
    private let setup: [Row] = [
        Row(keys: ["⌘1", "–", "⌘4"], text: "Switch venue style"),
        Row(keys: ["T"], text: "Tap tempo"),
        Row(keys: ["↑", "↓"], text: "Tempo ±1  (⇧ for ±5)"),
        Row(keys: ["⌘E"], text: "Type the chart"),
        Row(keys: ["⌘O"], text: "Learn chords from audio"),
        Row(keys: ["⌘K"], text: "Calibrate latency"),
        Row(keys: ["⌘R"], text: "Record sessions on / off"),
        Row(keys: ["space"], text: "Start the jam"),
    ]
    private let band: [Row] = [
        Row(keys: ["1", "–", "5"], text: "Mute a player, left to right"),
        Row(keys: ["⇧1", "–", "⇧5"], text: "Solo a player"),
    ]
    private let jam: [Row] = [
        // Named exactly as the cue pads name them.
        Row(keys: ["space", "N"], text: "Nod — ask the band to answer"),
        Row(keys: ["B"], text: "Breakdown — drop to a hush"),
        Row(keys: ["E"], text: "Shared Ending — land it together"),
        Row(keys: ["R"], text: "Reset Riff — forget my riff"),
        Row(keys: ["esc"], text: "Stop"),
    ]
    private let stage: [Row] = [
        Row(keys: ["P"], text: "Cycle Stage / Piano / Fretboard\nSolo: Piano ⇄ Fretboard"),
        Row(keys: ["S"], text: "Solo Glow (guitar only)"),
        Row(keys: ["G"], text: "Fret diagrams on / off"),
    ]

    var body: some View {
        let theme = vm.theme
        ZStack {
            // A deep scrim: the sheet is the only thing to read while it is up.
            Color.black.opacity(0.76)
                .ignoresSafeArea()
                .onTapGesture { vm.showShortcuts = false }
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Hands on the guitar")
                        .font(.system(size: 20, weight: .bold, design: theme.heroDesign))
                        .foregroundStyle(theme.ink)
                    Spacer()
                    Keycap(label: "esc", ink: theme.ink, size: 10)
                    Button { vm.showShortcuts = false } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .heavy))
                            .foregroundStyle(theme.ink.opacity(0.86))
                            .frame(width: 24, height: 24)
                            .background(Circle().fill(Color.white.opacity(0.10)))
                            .overlay(Circle().strokeBorder(StageTheme.hairline, lineWidth: 1))
                            .contentShape(Circle())
                    }
                    .buttonStyle(StagePressStyle(scale: 0.90))
                    .help("Close (Esc)")
                    .accessibilityLabel(Text("Close shortcuts"))
                }
                HStack(alignment: .top, spacing: 28) {
                    VStack(alignment: .leading, spacing: 18) {
                        section("SETTING UP", rows: setup, theme: theme)
                        section("THE BAND", rows: band, theme: theme)
                    }
                    Rectangle().fill(StageTheme.hairline).frame(width: 1)
                    VStack(alignment: .leading, spacing: 18) {
                        section("WHILE JAMMING", rows: jam, theme: theme)
                        section("THE STAGE", rows: stage, theme: theme)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(24)
            .frame(width: 760)
            .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(theme.baseTop))
            .stagePanel(cornerRadius: 20)
            .shadow(color: .black.opacity(0.5), radius: 40, y: 12)
        }
    }

    private func section(_ title: String, rows: [Row], theme: StageTheme) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).stageLabel(theme.accent, size: 10)
            ForEach(rows) { row in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    HStack(spacing: 3) {
                        ForEach(row.keys, id: \.self) { k in
                            if k == "–" {
                                Text("–").foregroundStyle(theme.ink.opacity(0.7))
                            } else {
                                Keycap(label: k, ink: theme.ink, size: 10)
                            }
                        }
                    }
                    .frame(width: 112, alignment: .leading)
                    Text(row.text)
                        .font(.system(size: 12.5, weight: .medium, design: .rounded))
                        .foregroundStyle(theme.ink.opacity(0.90))
                        .lineLimit(2)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Post-Jam Pocket & Phrasing Debrief

struct DebriefSheet: View {
    let debrief: JamDebrief
    let close: () -> Void

    var body: some View {
        let theme = StageTheme.forStyle(debrief.style)
        let d = debrief
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(d.sharedEnding ? "You landed it together." : "That was a jam.")
                        .font(.system(size: 26, weight: .bold, design: theme.heroDesign))
                        .foregroundStyle(theme.ink)
                    Text("\(theme.venue)  ·  \(ChordParts.prettySuffix(d.keyOrChart).replacingOccurrences(of: "#", with: "♯"))  ·  \(Int(d.bpm)) BPM  ·  \(d.barsPlayed) bars  ·  \(Int(d.durationSec) / 60):\(String(format: "%02d", Int(d.durationSec) % 60))")
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(theme.ink.opacity(0.78))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Button(action: close) {
                    HStack(spacing: 6) {
                        Text("Done").font(.system(size: 13, weight: .bold, design: .rounded))
                        Text("↩").font(.system(size: 11, weight: .bold)).opacity(0.55)
                    }
                    .foregroundStyle(Color.black.opacity(0.85))
                    .padding(.horizontal, 16)
                    .frame(height: 32)
                    .background(Capsule().fill(theme.accent))
                    .contentShape(Capsule())
                }
                .buttonStyle(StagePressStyle())
                .keyboardShortcut(.defaultAction)
            }

            pocketCard(theme: theme)

            HStack(alignment: .top, spacing: 12) {
                phrasingCard(theme: theme)
                momentsCard(theme: theme)
            }

            if let dir = d.sessionDir {
                HStack(spacing: 10) {
                    Image(systemName: "folder.fill").foregroundStyle(theme.accent)
                    Text(dir.path)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(theme.ink.opacity(0.76))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([dir])
                    } label: {
                        Text("Reveal in Finder")
                            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(theme.ink.opacity(0.9))
                            .padding(.horizontal, 11)
                            .frame(height: 26)
                            .background(Capsule().fill(Color.white.opacity(0.10)))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(StagePressStyle())
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .stagePanel()
            }
        }
        .padding(26)
        .frame(width: 640)
        .background(
            ZStack {
                LinearGradient(colors: [theme.baseTop, theme.baseBottom], startPoint: .top, endPoint: .bottom)
                RadialGradient(colors: [theme.glowA.opacity(0.18), .clear], center: .top, startRadius: 0, endRadius: 420)
            }
        )
        .preferredColorScheme(.dark)
    }

    private func cardTitle(_ text: String, theme: StageTheme) -> some View {
        Text(text).stageLabel(theme.ink.opacity(0.80), size: 10)
    }

    // Timing pocket: where your picks landed against the grid

    private func pocketCard(theme: StageTheme) -> some View {
        let d = debrief
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                cardTitle("YOUR POCKET", theme: theme)
                Spacer()
                Text("\(d.pickedOnsets) picked notes")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(theme.ink.opacity(0.76))
            }
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(d.medianOffsetMs.map { String(format: "%+.0f ms", $0) } ?? "—")
                    .font(.system(size: 30, weight: .heavy, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(theme.accent)
                Text(d.pocketFeel)
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                    .foregroundStyle(theme.ink.opacity(0.9))
            }
            PocketHistogram(bins: d.offsetHistogram, median: d.medianOffsetMs, low: d.iqrLowMs, high: d.iqrHighMs, theme: theme)
                .frame(height: 74)
            HStack {
                Label("ahead of the beat", systemImage: "arrow.left")
                Spacer()
                Text("on the grid")
                Spacer()
                Label("behind the beat", systemImage: "arrow.right").labelStyle(TrailingIconLabelStyle())
            }
            .font(.system(size: 10, weight: .semibold, design: .rounded))
            .foregroundStyle(theme.ink.opacity(0.74))
        }
        .padding(14)
        .stagePanel()
    }

    private func phrasingCard(theme: StageTheme) -> some View {
        let d = debrief
        let total = max(1, d.compingBars + d.leadBars + d.spaceBars)
        let parts: [(String, Int, Color)] = [
            ("Comping", d.compingBars, theme.accent),
            ("Lead", d.leadBars, theme.accent2),
            ("Space", d.spaceBars, theme.ink.opacity(0.42)),
        ]
        return VStack(alignment: .leading, spacing: 10) {
            cardTitle("HOW YOU PLAYED", theme: theme)
            GeometryReader { geo in
                HStack(spacing: 2) {
                    ForEach(parts, id: \.0) { part in
                        if part.1 > 0 {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(part.2)
                                .frame(width: max(4, (geo.size.width - 4) * CGFloat(part.1) / CGFloat(total)))
                        }
                    }
                }
            }
            .frame(height: 12)
            HStack(spacing: 14) {
                ForEach(parts, id: \.0) { part in
                    HStack(spacing: 5) {
                        Circle().fill(part.2).frame(width: 7, height: 7)
                        Text("\(part.0) \(part.1)")
                            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(theme.ink.opacity(0.88))
                    }
                }
            }
            Text("bars by what the ear heard most")
                .font(.system(size: 10, weight: .medium, design: .rounded))
                .foregroundStyle(theme.ink.opacity(0.72))
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .stagePanel()
    }

    private func momentsCard(theme: StageTheme) -> some View {
        let d = debrief
        return VStack(alignment: .leading, spacing: 10) {
            cardTitle("BAND MOMENTS", theme: theme)
            HStack(spacing: 16) {
                moment(value: "\(d.answersCount)", label: d.answersCount == 1 ? "answer" : "answers", symbol: "quote.bubble.fill", theme: theme)
                moment(value: "\(d.breakdownsCount)", label: d.breakdownsCount == 1 ? "breakdown" : "breakdowns", symbol: "arrow.down.to.line", theme: theme)
                moment(value: d.sharedEnding ? "Yes" : "No", label: "shared ending", symbol: "flag.checkered", theme: theme)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .stagePanel()
    }

    private func moment(value: String, label: String, symbol: String, theme: StageTheme) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(theme.accent)
            Text(value)
                .font(.system(size: 22, weight: .heavy, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(theme.ink)
            Text(label)
                .font(.system(size: 10.5, weight: .medium, design: .rounded))
                .foregroundStyle(theme.ink.opacity(0.76))
        }
    }
}

private struct TrailingIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.title
            configuration.icon
        }
    }
}

/// Distribution of pick timing against the grid (-60 ms ... +60 ms), with median and middle-half band.
private struct PocketHistogram: View {
    let bins: [Int]
    let median: Double?
    let low: Double?
    let high: Double?
    let theme: StageTheme

    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            let n = max(1, bins.count)
            let peak = CGFloat(max(1, bins.max() ?? 1))
            func x(forMs ms: Double) -> CGFloat { w * CGFloat(min(1.0, max(0.0, (ms + 60.0) / 120.0))) }

            if let lo = low, let hi = high, hi > lo {
                let band = CGRect(x: x(forMs: lo), y: 0, width: max(2, x(forMs: hi) - x(forMs: lo)), height: h)
                ctx.fill(Path(roundedRect: band, cornerRadius: 5), with: .color(theme.ink.opacity(0.10)))
            }
            let slot = w / CGFloat(n)
            for i in 0..<n {
                let v = CGFloat(bins[i]) / peak
                let barH = max(2, (h - 8) * v)
                let rect = CGRect(x: CGFloat(i) * slot + slot * 0.16, y: h - barH, width: slot * 0.68, height: barH)
                ctx.fill(Path(roundedRect: rect, cornerRadius: 2.5), with: .color(theme.accent.opacity(bins[i] == 0 ? 0.14 : 0.35 + 0.6 * Double(v))))
            }
            var grid = Path()
            grid.move(to: CGPoint(x: w / 2, y: 0)); grid.addLine(to: CGPoint(x: w / 2, y: h))
            ctx.stroke(grid, with: .color(theme.ink.opacity(0.35)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            if let m = median {
                let mx = x(forMs: m)
                var line = Path()
                line.move(to: CGPoint(x: mx, y: 0)); line.addLine(to: CGPoint(x: mx, y: h))
                ctx.stroke(line, with: .color(theme.ink), lineWidth: 2)
                ctx.fill(Path(ellipseIn: CGRect(x: mx - 4, y: -1, width: 8, height: 8)), with: .color(theme.ink))
            }
        }
        .accessibilityLabel(Text("Histogram of pick timing relative to the beat"))
    }
}
