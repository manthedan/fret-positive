import SwiftUI

// MARK: - Chart Lane
//
// The progression as a lead sheet: one stationary cell per bar, laid out in musical rows. Every cell
// reserves a left gutter for its bar number, so the sweeping playhead never covers it. While jamming
// the current bar fills left-to-right with the same clock that drives the soundhole. While idle every
// cell is a button — click to re-voice that bar, or flip the whole lane into a text field.

struct ChartLane: View {
    @ObservedObject var vm: JamStudioViewModel
    /// Short windows show one row of a long chart at a time (it follows the playhead), keeping the dock ≤ 30%.
    var maxVisibleRows: Int = 2
    @State private var editingBar: Int? = nil
    @State private var textSnapshot: String = ""
    @FocusState private var textFocused: Bool

    static let headerHeight: CGFloat = 22
    static let singleRowHeight: CGFloat = 44
    static let multiRowHeight: CGFloat = 26
    static let rowSpacing: CGFloat = 5
    /// Rows of a phrased chart sit a little closer than the cells in a row, so each row reads as a phrase.
    static let phraseRowSpacing: CGFloat = 4

    /// Up to eight bars read as one line. Anything longer is phrased four bars to a row — a 12-bar blues
    /// is three rows, sixteen bars are four — so bars 1 / 5 / 9 / 13 stack in one column and no bar is
    /// ever squeezed into a ribbon.
    static func barsPerRow(_ count: Int) -> Int {
        count <= 8 ? max(1, count) : 4
    }

    /// Height of the bar grid for a chart of `count` bars when at most `maxRows` rows are visible.
    static func gridHeight(barCount count: Int, maxRows: Int) -> CGFloat {
        let perRow = barsPerRow(count)
        let rows = Int(ceil(Double(max(1, count)) / Double(perRow)))
        if rows == 1 { return singleRowHeight }
        let shown = min(rows, max(1, maxRows))
        return multiRowHeight * CGFloat(shown) + phraseRowSpacing * CGFloat(shown - 1)
    }

    var body: some View {
        let theme = vm.theme
        let bars = vm.chartBars
        let perRow = ChartLane.barsPerRow(bars.count)
        let rowCount = Int(ceil(Double(max(1, bars.count)) / Double(perRow)))
        let rowH: CGFloat = rowCount == 1 ? ChartLane.singleRowHeight : ChartLane.multiRowHeight
        let idle = vm.phase == .idle

        VStack(spacing: 6) {
            header(theme: theme, barCount: bars.count)
            if vm.isEditingChartText, idle {
                textEditor(theme: theme, height: ChartLane.gridHeight(barCount: bars.count, maxRows: maxVisibleRows))
                    .transition(.opacity)
            } else if rowCount > maxVisibleRows {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        grid(theme: theme, bars: bars, perRow: perRow, rowCount: rowCount, rowH: rowH)
                    }
                    .frame(height: ChartLane.gridHeight(barCount: bars.count, maxRows: maxVisibleRows))
                    .onChange(of: vm.activeBarIndexInChart) { _, newValue in
                        withAnimation(.easeInOut(duration: 0.25)) { proxy.scrollTo("row-\(newValue / perRow)", anchor: .center) }
                    }
                }
            } else {
                grid(theme: theme, bars: bars, perRow: perRow, rowCount: rowCount, rowH: rowH)
            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: bars)
        .animation(.easeOut(duration: 0.2), value: vm.isEditingChartText)
        .onChange(of: vm.isEditingChartText) { _, editing in
            if editing {
                textSnapshot = vm.chordsText
                editingBar = nil
                textFocused = true
            }
        }
        .onChange(of: vm.phase) { _, _ in editingBar = nil }
    }

    // MARK: Header (always present: edit actions while idle, loop position while live)

    private func header(theme: StageTheme, barCount: Int) -> some View {
        let idle = vm.phase == .idle
        return HStack(spacing: 8) {
            // `CHART · …` reads the same at rest and live.
            Text("CHART").stageLabel(theme.ink.opacity(0.84))
            Text("·").stageLabel(theme.ink.opacity(0.50))
            Text(headerDetail(theme: theme, barCount: barCount))
                .font(.system(size: 11.5, weight: .medium, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(theme.ink.opacity(0.74))
                .lineLimit(1)
            if !vm.isChordTextValid {
                Label("can't read that yet", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(StageTheme.warning)
            }
            Spacer(minLength: 8)
            if idle {
                // Offered only when it would actually change something.
                if !vm.chartMatchesBuiltIn {
                    laneButton(symbol: "arrow.uturn.backward", title: "Built-in", theme: theme) {
                        vm.isEditingChartText = false
                        vm.resetToBuiltInChanges()
                    }
                    .help("Clear the custom chart and use the style's built-in changes")
                }
                laneButton(symbol: "plus", title: "Bar", theme: theme) {
                    vm.isEditingChartText = false
                    let last = vm.chartBars.count - 1
                    vm.insertBar(after: last)
                    editingBar = last + 1
                }
                .help("Add a bar to the end")
                laneButton(symbol: vm.isEditingChartText ? "checkmark" : "pencil",
                           title: vm.isEditingChartText ? "Done" : "Type", theme: theme) {
                    vm.isEditingChartText.toggle()
                }
                .help("Type the whole progression, e.g.  C | G/B | Am7 | F G  (⌘E)")
            }
            // No loop counter here: `Loop 2` is said once, beside the elapsed time in the narration strip.
        }
        .frame(height: ChartLane.headerHeight)
    }

    private func headerDetail(theme: StageTheme, barCount: Int) -> String {
        let bars = "\(barCount) bar\(barCount == 1 ? "" : "s")"
        switch vm.phase {
        case .idle:
            if vm.isEditingChartText { return "\(bars) · return to keep, esc to cancel" }
            return vm.usesBuiltInChanges
                ? "built-in \(theme.shortName.lowercased()) changes in \(ChordParts(vm.keyName).plain) · \(bars) · click a bar to edit"
                : "\(bars) · click a bar to edit"
        default:
            return bars
        }
    }

    private func laneButton(symbol: String, title: String, theme: StageTheme, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 10, weight: .bold))
                Text(title).font(.system(size: 11.5, weight: .semibold, design: .rounded))
            }
            .foregroundStyle(theme.ink.opacity(0.88))
            .padding(.horizontal, 10)
            .frame(height: ChartLane.headerHeight)
            .background(Capsule().fill(Color.black.opacity(0.26)))
            .overlay(Capsule().strokeBorder(StageTheme.hairline, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(StagePressStyle())
    }

    // MARK: Grid of stationary bar cells

    private func grid(theme: StageTheme, bars: [ChartBar], perRow: Int, rowCount: Int, rowH: CGFloat) -> some View {
        VStack(spacing: rowCount > 1 ? ChartLane.phraseRowSpacing : ChartLane.rowSpacing) {
            ForEach(0..<rowCount, id: \.self) { r in
                HStack(spacing: ChartLane.rowSpacing) {
                    ForEach(0..<perRow, id: \.self) { col in
                        let idx = r * perRow + col
                        if idx < bars.count {
                            cell(theme: theme, bar: bars[idx], index: idx, rowH: rowH)
                        } else {
                            Color.clear.frame(maxWidth: .infinity).frame(height: rowH)
                        }
                    }
                }
                .id("row-\(r)")
            }
        }
    }

    /// A bar cell = [number gutter | chord area]. The playhead sweeps only the chord area, so it can
    /// never cover the bar number.
    private func cell(theme: StageTheme, bar: ChartBar, index: Int, rowH: CGFloat) -> some View {
        let jamming = vm.phase == .jamming
        let isCurrent = jamming && vm.activeBarIndexInChart == index
        let isSelected = editingBar == index
        let idle = vm.phase == .idle
        let glyph: CGFloat = rowH >= 40 ? 23 : 17.5
        let radius = StageTheme.radius
        let gutter: CGFloat = rowH >= 40 ? 24 : 20

        return Button {
            guard idle else { return }
            vm.isEditingChartText = false
            editingBar = isSelected ? nil : index
        } label: {
            HStack(spacing: 0) {
                Text("\(index + 1)")
                    .font(.system(size: rowH >= 40 ? 11.5 : 10.5, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(isCurrent ? theme.accent : theme.ink.opacity(0.76))
                    .frame(width: gutter)
                    .frame(maxHeight: .infinity)
                    .background(Color.white.opacity(isCurrent ? 0.07 : 0.035))
                Rectangle().fill(StageTheme.hairline).frame(width: 1)
                ZStack {
                    if isCurrent {
                        BarProgressFill(signal: vm.signal, color: theme.accent, split: bar.second != nil,
                                        fallbackProgress: (Double(vm.currentBeat) + 0.5) / 4.0)
                    }
                    HStack(spacing: 0) {
                        chordHalf(theme: theme, label: bar.first, glyph: glyph, isCurrent: isCurrent, half: 0,
                                  split: bar.second != nil, jamming: jamming)
                        if let second = bar.second {
                            Rectangle().fill(theme.ink.opacity(0.18)).frame(width: 1, height: rowH * 0.42)
                            chordHalf(theme: theme, label: second, glyph: glyph, isCurrent: isCurrent, half: 1,
                                      split: true, jamming: jamming)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity)
            .frame(height: rowH)
            .background(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(Color.black.opacity(0.30))
            )
            .background(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(isCurrent ? theme.accent.opacity(0.10) : Color.white.opacity(isSelected ? 0.10 : 0.0))
            )
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(isCurrent ? theme.accent.opacity(0.85) : (isSelected ? theme.ink.opacity(0.70) : StageTheme.hairline),
                                  lineWidth: isCurrent || isSelected ? 1.5 : 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        }
        .buttonStyle(StagePressStyle(scale: idle ? 0.97 : 1.0))
        .hoverGlow(cornerRadius: radius, enabled: idle)
        .animation(.easeOut(duration: 0.14), value: isCurrent)
        .popover(isPresented: Binding(
            get: { editingBar == index && vm.phase == .idle },
            set: { if !$0, editingBar == index { editingBar = nil } }
        ), arrowEdge: .top) {
            BarEditor(vm: vm, index: index, close: { editingBar = nil })
        }
        .accessibilityLabel(Text("Bar \(index + 1): \(bar.label)"))
    }

    /// One chord of a bar. In a split bar that is sounding, only the half under the beat is lit:
    /// beats 1–2 the first chord, beats 3–4 the second — the other half steps back.
    private func chordHalf(theme: StageTheme, label: String, glyph: CGFloat, isCurrent: Bool, half: Int, split: Bool, jamming: Bool) -> some View {
        let activeHalf = isCurrent && split && (half == 1) == (vm.currentBeat >= 2)
        return ChordGlyph(label: label, size: glyph, design: theme.heroDesign, weight: theme.heroWeight,
                          color: theme.ink.opacity(chordOpacity(isCurrent: isCurrent, half: half, split: split, jamming: jamming)),
                          bassColor: theme.accent)
            .padding(.horizontal, 5)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(theme.accent.opacity(activeHalf ? 0.20 : 0.0))
            .overlay(alignment: .bottom) {
                Rectangle().fill(theme.accent.opacity(activeHalf ? 0.95 : 0.0)).frame(height: 2.5)
            }
            .animation(.easeOut(duration: 0.12), value: activeHalf)
    }

    /// The half of a split bar that is not sounding stays fully legible (≥ 7:1): the lit half is told
    /// apart by its accent wash, its underline and the playhead bar — never by dimming its neighbour.
    private func chordOpacity(isCurrent: Bool, half: Int, split: Bool, jamming: Bool) -> Double {
        guard jamming else { return 0.94 }
        guard isCurrent else { return 0.80 }
        guard split else { return 1.0 }
        let inSecondHalf = vm.currentBeat >= 2
        return (half == 1) == inSecondHalf ? 1.0 : 0.80
    }

    // MARK: Whole-chart text editing (replaces the cells in place — the dock never grows)

    private func textEditor(theme: StageTheme, height: CGFloat) -> some View {
        HStack(spacing: 10) {
            Image(systemName: vm.isChordTextValid ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(vm.isChordTextValid ? StageTheme.emerald : StageTheme.warning)
                .font(.system(size: 14, weight: .semibold))
            TextField("D | Am | C | G     (leave empty for the built-in changes)", text: $vm.chordsText)
                .textFieldStyle(.plain)
                .font(.system(size: 16, weight: .semibold, design: .monospaced))
                .foregroundStyle(theme.ink)
                .focused($textFocused)
                .onSubmit {
                    if vm.isChordTextValid { vm.isEditingChartText = false }
                }
                .onExitCommand {
                    vm.chordsText = textSnapshot
                    vm.isEditingChartText = false
                }
            Text("| between bars  ·  F G = two chords  ·  % = repeat  ·  D/F# = slash bass")
                .font(.system(size: 11, weight: .medium, design: .rounded))
                .foregroundStyle(theme.ink.opacity(0.72))
                .lineLimit(1)
                .layoutPriority(-1)
            Keycap(label: "return", ink: theme.ink)
        }
        .padding(.horizontal, 12)
        .frame(height: height)
        .stagePanel(tint: vm.isChordTextValid ? .white : StageTheme.warning)
    }
}

/// Smooth fill + playhead for the bar that is sounding right now.
private struct BarProgressFill: View {
    let signal: StageSignal
    let color: Color
    let split: Bool
    /// Used when no live clock is running (design-time previews).
    var fallbackProgress: Double = 0.0

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { _ in
            Canvas { ctx, size in
                let f = signal.frame()
                let progress = f.clock == .live ? f.barProgress : fallbackProgress
                let x = size.width * CGFloat(progress)
                ctx.fill(Path(CGRect(x: 0, y: 0, width: x, height: size.height)), with: .linearGradient(
                    Gradient(colors: [color.opacity(0.06), color.opacity(0.24)]),
                    startPoint: .zero, endPoint: CGPoint(x: max(1, x), y: 0)))
                ctx.fill(Path(CGRect(x: max(0, x - 1.5), y: 0, width: 2.5, height: size.height)), with: .color(color.opacity(0.98)))
                // Beat ticks along the floor of the bar
                for b in 1..<4 {
                    let tx = size.width * CGFloat(b) / 4.0
                    let tall = (b == 2 && split)
                    ctx.fill(Path(CGRect(x: tx - 0.5, y: size.height - (tall ? 9 : 5), width: 1, height: tall ? 9 : 5)),
                             with: .color(color.opacity(0.60)))
                }
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Bar Editor Popover

struct BarEditor: View {
    @ObservedObject var vm: JamStudioViewModel
    let index: Int
    let close: () -> Void

    @State private var slot: Int = 0
    @State private var typed: String = ""
    @State private var typedInvalid = false

    private static let roots = ChordSymbol.noteNames
    private static let qualities: [(suffix: String, title: String)] = [
        ("", "maj"), ("m", "m"), ("7", "7"), ("maj7", "maj7"), ("m7", "m7"),
        ("9", "9"), ("m9", "m9"), ("sus2", "sus2"), ("sus4", "sus4"), ("5", "5"),
        ("dim", "dim"), ("m7b5", "m7♭5"), ("aug", "aug"),
    ]

    private var bar: ChartBar? {
        vm.chartBars.indices.contains(index) ? vm.chartBars[index] : nil
    }

    private var slotLabels: [String] {
        guard let b = bar else { return [] }
        return b.second.map { [b.first, $0] } ?? [b.first]
    }

    private var activeLabel: String {
        let labels = slotLabels
        return labels.isEmpty ? "C" : labels[min(slot, labels.count - 1)]
    }

    var body: some View {
        let theme = vm.theme
        let sym = ChordSymbol.parse(activeLabel)
        let activeKind = sym.map { GuitarShapes.kind(for: $0) }
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("BAR \(index + 1)").stageLabel(theme.accent, size: 11)
                Spacer()
                if slotLabels.count == 1 {
                    smallButton("Split bar", symbol: "square.split.2x1", theme: theme) {
                        commit(labels: [slotLabels[0], slotLabels[0]])
                        slot = 1
                    }
                } else {
                    smallButton("One chord", symbol: "square", theme: theme) {
                        commit(labels: [slotLabels[min(slot, slotLabels.count - 1)]])
                        slot = 0
                    }
                }
                smallButton("Remove", symbol: "trash", theme: theme) {
                    close()
                    vm.removeBar(at: index)
                }
                .disabled(vm.chartBars.count <= 1)
                .opacity(vm.chartBars.count <= 1 ? 0.35 : 1)
            }

            HStack(alignment: .top, spacing: 14) {
                VStack(spacing: 8) {
                    HStack(spacing: 6) {
                        ForEach(Array(slotLabels.enumerated()), id: \.offset) { i, label in
                            Button { slot = i } label: {
                                ChordGlyph(label: label, size: 24, design: theme.heroDesign, weight: theme.heroWeight, color: theme.ink, bassColor: theme.accent)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 40)
                                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(i == slot ? 0.14 : 0.05)))
                                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(i == slot ? theme.accent : Color.white.opacity(0.10), lineWidth: i == slot ? 1.5 : 1))
                            }
                            .buttonStyle(StagePressStyle())
                        }
                    }
                    ChordGripView(label: activeLabel, theme: theme, width: 108)
                        .padding(.top, 2)
                }
                .frame(width: 136)

                VStack(alignment: .leading, spacing: 10) {
                    Text("ROOT").stageLabel(theme.ink.opacity(0.78), size: 9.5)
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(36), spacing: 5), count: 6), spacing: 5) {
                        ForEach(0..<12, id: \.self) { pc in
                            chip(ChordParts.prettyNote(BarEditor.roots[pc]), selected: sym?.rootPC == pc, theme: theme, width: 36) {
                                applyRoot(pc)
                            }
                        }
                    }
                    Text("QUALITY").stageLabel(theme.ink.opacity(0.78), size: 9.5)
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(44), spacing: 5), count: 5), spacing: 5) {
                        ForEach(BarEditor.qualities, id: \.suffix) { q in
                            let kind = ChordSymbol.parse("C" + q.suffix).map { GuitarShapes.kind(for: $0) }
                            chip(q.title, selected: kind != nil && kind == activeKind, theme: theme, width: 44) {
                                applyQuality(q.suffix)
                            }
                        }
                    }
                    HStack(spacing: 6) {
                        TextField("or type it — D/F#, Bbmaj7…", text: $typed)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .onSubmit { applyTyped() }
                        if typedInvalid {
                            Image(systemName: "exclamationmark.circle.fill")
                                .foregroundStyle(StageTheme.warning)
                                .font(.system(size: 12))
                        }
                    }
                    .padding(.horizontal, 9)
                    .frame(width: 241, height: 28)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.07)))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(StageTheme.hairline, lineWidth: 1))
                }
            }
        }
        .padding(16)
        .frame(width: 430)
        .background(theme.baseTop)
        .preferredColorScheme(.dark)
        .onChange(of: typed) { _, _ in typedInvalid = false }
    }

    private func smallButton(_ title: String, symbol: String, theme: StageTheme, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(theme.ink.opacity(0.88))
                .padding(.horizontal, 9)
                .frame(height: 24)
                .background(Capsule().fill(Color.white.opacity(0.08)))
                .contentShape(Capsule())
        }
        .buttonStyle(StagePressStyle())
    }

    private func chip(_ title: String, selected: Bool, theme: StageTheme, width: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .foregroundStyle(selected ? Color.black.opacity(0.88) : theme.ink.opacity(0.90))
                .frame(width: width, height: 28)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(selected ? theme.accent : Color.white.opacity(0.07)))
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(StagePressStyle())
    }

    /// ASCII suffix of a chord label, without its root or slash bass ("F#m7/A" -> "m7").
    private func rawSuffix(_ label: String) -> String {
        var main = label
        if let slash = label.lastIndex(of: "/") {
            let after = label[label.index(after: slash)...]
            if let c = after.first, "ABCDEFG".contains(c) { main = String(label[..<slash]) }
        }
        var chars = Array(main)
        if !chars.isEmpty { chars.removeFirst() }
        if let c = chars.first, c == "#" || c == "b" || c == "♯" || c == "♭" { chars.removeFirst() }
        return String(chars)
    }

    private func replaceActive(with label: String) {
        var labels = slotLabels
        guard !labels.isEmpty else { return }
        labels[min(slot, labels.count - 1)] = label
        commit(labels: labels)
    }

    private func commit(labels: [String]) {
        vm.setBar(at: index, label: labels.joined(separator: " "))
    }

    private func applyRoot(_ pc: Int) {
        replaceActive(with: BarEditor.roots[pc] + rawSuffix(activeLabel))
    }

    private func applyQuality(_ suffix: String) {
        let root = ChordSymbol.parse(activeLabel).map { BarEditor.roots[$0.rootPC] } ?? "C"
        replaceActive(with: root + suffix)
    }

    private func applyTyped() {
        let tokens = typed.split(whereSeparator: { $0 == " " || $0 == "," }).map(String.init)
        guard !tokens.isEmpty else { return }
        guard tokens.count <= 2, tokens.allSatisfy({ ChordSymbol.parse($0) != nil }) else {
            typedInvalid = true
            return
        }
        if tokens.count == 2 {
            // "F G" re-voices the whole bar as a split.
            commit(labels: tokens)
            slot = 0
        } else {
            replaceActive(with: tokens[0])
        }
        typed = ""
    }
}
