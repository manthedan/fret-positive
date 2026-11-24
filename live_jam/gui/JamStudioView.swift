import SwiftUI
import UniformTypeIdentifiers
import AppKit

// MARK: - Main Studio Window View (Dark Hardware Studio Aesthetic)

struct JamStudioView: View {
    @ObservedObject var vm: JamStudioViewModel
    @State private var isDropTargeted = false

    private let studioBg = Color(red: 0.08, green: 0.085, blue: 0.10)
    private let panelBg = Color(red: 0.125, green: 0.132, blue: 0.155)
    private let panelBorder = Color.white.opacity(0.08)
    private let accentAmber = Color(red: 0.96, green: 0.68, blue: 0.22)
    private let accentCyan = Color(red: 0.25, green: 0.80, blue: 0.92)
    private let accentEmerald = Color(red: 0.22, green: 0.84, blue: 0.56)
    private let accentRose = Color(red: 0.94, green: 0.34, blue: 0.44)

    var body: some View {
        ZStack {
            studioBg.ignoresSafeArea()

            VStack(spacing: 14) {
                topHeaderBar
                if let err = vm.errorBanner {
                    errorBannerView(err)
                }

                HStack(alignment: .top, spacing: 14) {
                    // Left + Center Stage & Controls
                    VStack(spacing: 14) {
                        chordTeleprompterStage
                        styleAndProgressionCard
                        liveEarAndCueRow
                    }
                    .frame(maxWidth: .infinity)

                    // Right Rail: 5-Bus Studio Mixer
                    studioMixerRail
                        .frame(width: 248)
                }
            }
            .padding(16)

            if isDropTargeted {
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(accentCyan, style: StrokeStyle(lineWidth: 3, dash: [10, 6]))
                    .background(accentCyan.opacity(0.10))
                    .overlay(
                        VStack(spacing: 8) {
                            Image(systemName: "waveform.badge.magnifyingglass")
                                .font(.system(size: 42, weight: .semibold))
                                .foregroundColor(accentCyan)
                            Text("Drop Local Audio File to Auto-Detect Chords On-Device")
                                .font(.title3.weight(.semibold))
                                .foregroundColor(.white)
                        }
                    )
                    .padding(10)
            }
        }
        .frame(minWidth: 960, minHeight: 680)
        .preferredColorScheme(.dark)
        .onDrop(of: [UTType.fileURL], isTargeted: $isDropTargeted) { providers in
            guard let item = providers.first else { return false }
            item.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { data, _ in
                if let urlData = data as? Data, let url = URL(dataRepresentation: urlData, relativeTo: nil) {
                    Task { @MainActor in vm.detectChordsFromFile(url: url) }
                }
            }
            return true
        }
        .sheet(item: $vm.debrief) { summary in
            debriefSheet(summary)
        }
    }

    // MARK: - Top Transport & Device Bar

    private var topHeaderBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(LinearGradient(colors: [accentAmber, Color.orange], startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 36, height: 36)
                    Image(systemName: "guitars.fill")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundColor(.black)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("Live Acoustic Jam Studio")
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                        .foregroundColor(.white)
                    Text("Zero-Cloud CoreAudio Reactive Band & Full Orchestra")
                        .font(.system(size: 11))
                        .foregroundColor(.white.opacity(0.55))
                }
            }

            Spacer()

            // Input Mic Picker (Auto-Avoids AirPods Mic!) + Output & Calibration pill
            HStack(spacing: 10) {
                Menu {
                    Button {
                        vm.selectInputDevice(nil)
                    } label: {
                        Text("\(vm.selectedInputDeviceID == nil ? "✓ " : "")Auto (Avoid AirPods / BT Mic) → \(vm.resolvedInputName)")
                    }
                    Divider()
                    ForEach(vm.availableInputDevices) { dev in
                        Button {
                            vm.selectInputDevice(dev.id)
                        } label: {
                            let tag = dev.isBluetooth ? " [BT - lowers output quality]" : (dev.isBuiltIn ? " [Mac Built-In]" : "")
                            Text("\(vm.selectedInputDeviceID == dev.id ? "✓ " : "")\(dev.name)\(tag)")
                        }
                    }
                    Divider()
                    Button("Refresh Audio Devices") { vm.refreshOutputDevice() }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "mic.fill")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(vm.avoidedBluetoothMicName != nil ? accentEmerald : accentCyan)
                        VStack(alignment: .leading, spacing: 0) {
                            Text("Mic: \(vm.resolvedInputName)")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(.white.opacity(0.92))
                                .lineLimit(1)
                            Text(vm.avoidedBluetoothMicName != nil ? "Auto-avoided BT mic (hi-fi stereo!)" : (vm.selectedInputDeviceID == nil ? "Auto (avoids AirPods mic)" : "Manual input"))
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundColor(vm.avoidedBluetoothMicName != nil ? accentEmerald : .white.opacity(0.5))
                        }
                    }
                }
                .menuStyle(.borderlessButton)
                .disabled(vm.isLiveOrBusy)

                Divider().frame(height: 24).opacity(0.25)

                Circle()
                    .fill(vm.isBluetooth ? accentAmber : accentEmerald)
                    .frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 0) {
                    Text("Out: \(vm.outputDeviceName)")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.white.opacity(0.9))
                        .lineLimit(1)
                    Text(vm.calibrationSummary)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(.white.opacity(0.55))
                }
                Button(action: { vm.runCalibrationOnly() }) {
                    Label("Calibrate", systemImage: "metronome")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .disabled(vm.isLiveOrBusy)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(panelBg)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(panelBorder, lineWidth: 1))

            // Primary Start / Stop Jam Button
            Button(action: {
                if vm.isLiveOrBusy { vm.stopJam() } else { vm.startJam() }
            }) {
                HStack(spacing: 8) {
                    Image(systemName: vm.isLiveOrBusy ? "stop.fill" : "play.fill")
                        .font(.system(size: 14, weight: .bold))
                    Text(vm.isLiveOrBusy ? "STOP JAM" : "START JAM")
                        .font(.system(size: 14, weight: .heavy, design: .rounded))
                }
                .foregroundColor(vm.isLiveOrBusy ? .white : .black)
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(vm.isLiveOrBusy ? accentRose : accentEmerald)
                )
            }
            .buttonStyle(.plain)
            .disabled(!vm.isChordTextValid && !vm.isLiveOrBusy)
        }
    }

    private func errorBannerView(_ msg: String) -> some View {
        HStack {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(accentAmber)
            Text(msg)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.white)
            Spacer()
            Button("Dismiss") { vm.errorBanner = nil }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.white.opacity(0.7))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(accentRose.opacity(0.22))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(accentRose.opacity(0.5), lineWidth: 1))
    }

    // MARK: - Hero Guitar-in-Lap Chord Teleprompter Stage

    private var chordTeleprompterStage: some View {
        VStack(spacing: 14) {
            HStack(alignment: .center) {
                // Bar counter & Style Badge
                VStack(alignment: .leading, spacing: 4) {
                    Text(vm.phase == .jamming ? "BAR \(String(format: "%02d", vm.currentBar))" : "READY TO JAM")
                        .font(.system(size: 12, weight: .heavy, design: .monospaced))
                        .foregroundColor(vm.phase == .jamming ? accentCyan : .white.opacity(0.5))
                    Text(styleTitle(vm.style))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.white.opacity(0.85))
                }

                Spacer()

                // 4-Beat Glowing Pulse Strip
                HStack(spacing: 14) {
                    ForEach(0..<4, id: \.self) { beat in
                        let isActive = (vm.phase == .jamming || isCountingInOrCalibrating) && vm.currentBeat == beat
                        let beatColor: Color = (beat == 0) ? accentAmber : accentCyan
                        Circle()
                            .fill(isActive ? beatColor : Color.white.opacity(0.14))
                            .frame(width: beat == 0 ? 18 : 14, height: beat == 0 ? 18 : 14)
                            .shadow(color: isActive ? beatColor.opacity(0.85) : .clear, radius: 8)
                            .scaleEffect(isActive ? 1.18 : 1.0)
                            .animation(.easeOut(duration: 0.08), value: vm.currentBeat)
                    }
                }

                Spacer()

                // Stage View Toggle (Chord Teleprompter <-> Rousseau Light-Up Piano!) + Solo Guitar Glow button
                HStack(spacing: 6) {
                    Picker("", selection: $vm.stageDisplayMode) {
                        ForEach(StageDisplayMode.allCases, id: \.self) { m in
                            Text(m.rawValue).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 156)

                    Button(action: { vm.toggleSoloPianoMonitor() }) {
                        HStack(spacing: 4) {
                            Image(systemName: vm.phase == .soloMonitor ? "stop.circle.fill" : "sparkles")
                                .font(.system(size: 11, weight: .bold))
                            Text(vm.phase == .soloMonitor ? "Stop Solo" : "Solo Glow")
                                .font(.system(size: 11, weight: .bold))
                        }
                        .foregroundColor(vm.phase == .soloMonitor ? .white : .black)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 7).fill(vm.phase == .soloMonitor ? accentRose : accentAmber))
                    }
                    .buttonStyle(.plain)
                    .disabled(vm.isLiveOrBusy && vm.phase != .soloMonitor)
                    .help("Listen to your acoustic guitar solo and light up the Rousseau piano keys + sparks in real time!")
                }
            }

            if vm.stageDisplayMode == .rousseau {
                RousseauStageView(vm: vm, vis: vm.rousseauVis)
            } else {
            // Centerpiece: Current Chord -> Next Chord (or Calibration / Count-In Overlay)
            Group {
                switch vm.phase {
                case .calibrating(let stage, let beat, let total):
                    VStack(spacing: 8) {
                        Text("LATENCY & ROOM CALIBRATION")
                            .font(.system(size: 12, weight: .heavy, design: .monospaced))
                            .foregroundColor(accentAmber)
                        Text(stage)
                            .font(.system(size: 24, weight: .bold, design: .rounded))
                            .foregroundColor(.white)
                        if beat > 0 {
                            Text("\(beat) / \(total)")
                                .font(.system(size: 32, weight: .heavy, design: .monospaced))
                                .foregroundColor(accentCyan)
                        }
                    }
                    .frame(height: 112)

                case .countingIn(let beat, _):
                    VStack(spacing: 6) {
                        Text("COUNT-IN")
                            .font(.system(size: 13, weight: .heavy, design: .monospaced))
                            .foregroundColor(accentAmber)
                        Text("\(beat)")
                            .font(.system(size: 74, weight: .black, design: .rounded))
                            .foregroundColor(beat == 1 ? accentAmber : .white)
                    }
                    .frame(height: 112)

                case .starting:
                    HStack(spacing: 10) {
                        ProgressView().scaleEffect(0.9)
                        Text("Loading Studio Instruments & Starting CoreAudio...")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.white.opacity(0.8))
                    }
                    .frame(height: 112)

                case .idle, .jamming, .soloMonitor:
                    HStack(alignment: .firstTextBaseline, spacing: 26) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("NOW PLAYING")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundColor(.white.opacity(0.45))
                            Text(vm.currentChord)
                                .font(.system(size: 72, weight: .black, design: .rounded))
                                .foregroundColor(.white)
                                .minimumScaleFactor(0.5)
                                .lineLimit(1)
                        }
                        Image(systemName: "arrow.right")
                            .font(.system(size: 26, weight: .bold))
                            .foregroundColor(.white.opacity(0.3))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("NEXT BAR")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundColor(.white.opacity(0.45))
                            Text(vm.nextChord)
                                .font(.system(size: 40, weight: .bold, design: .rounded))
                                .foregroundColor(.white.opacity(0.55))
                                .minimumScaleFactor(0.6)
                                .lineLimit(1)
                        }
                        Spacer()
                        // Live Arrangement Energy Tier Pillar (T1 / T2 / T3)
                        VStack(alignment: .trailing, spacing: 6) {
                            Text("BAND ENERGY")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundColor(.white.opacity(0.45))
                            HStack(alignment: .bottom, spacing: 5) {
                                ForEach(1...3, id: \.self) { t in
                                    let active = vm.phase == .jamming && vm.bandTier >= t
                                    RoundedRectangle(cornerRadius: 4)
                                        .fill(active ? tierColor(t) : Color.white.opacity(0.12))
                                        .frame(width: 14, height: CGFloat(14 + t * 10))
                                }
                            }
                            Text(vm.bandMode)
                                .font(.system(size: 11, weight: .heavy, design: .monospaced))
                                .foregroundColor(modeBadgeColor(vm.bandMode))
                        }
                    }
                    .frame(height: 112)
                }
            }
            } // end stageDisplayMode else

            // Full Bar-by-Bar Chord Progression Pill Strip
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(vm.displayedChartBars.enumerated()), id: \.offset) { idx, label in
                        let isCur = (vm.phase == .jamming && vm.activeBarIndexInChart == idx)
                        HStack(spacing: 5) {
                            Text("\(idx + 1)")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundColor(isCur ? .black.opacity(0.65) : .white.opacity(0.4))
                            Text(label)
                                .font(.system(size: 14, weight: .bold, design: .rounded))
                                .foregroundColor(isCur ? .black : .white.opacity(0.9))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(isCur ? accentAmber : Color.white.opacity(0.07))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(isCur ? accentAmber : panelBorder, lineWidth: 1)
                        )
                    }
                }
            }
        }
        .padding(18)
        .background(
            LinearGradient(
                colors: [Color(red: 0.14, green: 0.15, blue: 0.19), Color(red: 0.105, green: 0.112, blue: 0.14)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
        )
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.10), lineWidth: 1))
    }

    // MARK: - Style, Tempo, Presets & Custom Chord Chart Card

    private var styleAndProgressionCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Style Selector + Preset Picker
            HStack(spacing: 8) {
                ForEach([JamStyle.orchestra, .funk, .blues, .neosoul], id: \.self) { st in
                    let selected = (vm.style == st)
                    Button(action: { vm.selectStyle(st) }) {
                        HStack(spacing: 6) {
                            Image(systemName: styleIcon(st))
                                .font(.system(size: 12, weight: .semibold))
                            Text(styleShortName(st))
                                .font(.system(size: 12, weight: .bold))
                        }
                        .foregroundColor(selected ? .black : .white.opacity(0.85))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(selected ? accentCyan : Color.white.opacity(0.07))
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(vm.isLiveOrBusy)
                }

                Spacer()

                Menu {
                    ForEach(JamPreset.all) { preset in
                        Button("\(preset.name) — \(preset.chords.isEmpty ? preset.keyName : preset.chords) (\(Int(preset.bpm)) BPM)") {
                            vm.applyPreset(preset)
                        }
                    }
                } label: {
                    Label("Presets", systemImage: "sparkles")
                        .font(.system(size: 12, weight: .semibold))
                }
                .disabled(vm.isLiveOrBusy)

                Button(action: { vm.openAudioFilePicker() }) {
                    if vm.isDetectingChords {
                        ProgressView().scaleEffect(0.6)
                    } else {
                        Label("Detect Chords...", systemImage: "waveform.badge.magnifyingglass")
                            .font(.system(size: 12, weight: .semibold))
                    }
                }
                .buttonStyle(.bordered)
                .disabled(vm.isLiveOrBusy || vm.isDetectingChords)
                .help("Analyze a local WAV/MP3/M4A file 100% on-device to extract its chord chart")
            }

            // Chord Progression Field + Tempo Slider + Tap Tempo
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text("CHORD PROGRESSION")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundColor(.white.opacity(0.5))
                        if !vm.chordsText.trimmingCharacters(in: .whitespaces).isEmpty {
                            Image(systemName: vm.isChordTextValid ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundColor(vm.isChordTextValid ? accentEmerald : accentRose)
                        } else {
                            Text("(using built-in \(vm.style.rawValue) changes in \(vm.keyName))")
                                .font(.system(size: 10))
                                .foregroundColor(.white.opacity(0.4))
                        }
                    }
                    TextField("e.g. D | Am | C | G  or  C | G/B | Am7 | F G", text: $vm.chordsText)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .disabled(vm.isLiveOrBusy)
                        .onChange(of: vm.chordsText) { _, _ in vm.syncIdlePreviewChords() }
                }
                .frame(maxWidth: .infinity)

                // Key Picker (for built-in progressions or ending tonic fallback)
                VStack(alignment: .leading, spacing: 4) {
                    Text("KEY")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(.white.opacity(0.5))
                    Picker("", selection: $vm.keyName) {
                        ForEach(["D", "G", "C", "A", "E", "F", "Bb", "Am", "Em", "Bm", "Cm", "Dm"], id: \.self) { k in
                            Text(k).tag(k)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 68)
                    .disabled(vm.isLiveOrBusy)
                    .onChange(of: vm.keyName) { _, _ in vm.syncIdlePreviewChords() }
                }

                // BPM Slider + Tap Tempo
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("TEMPO: \(Int(vm.bpm)) BPM")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundColor(.white.opacity(0.5))
                        Spacer()
                        Button("Tap") { vm.tapTempo() }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .disabled(vm.isLiveOrBusy)
                    }
                    Slider(value: $vm.bpm, in: 60...180, step: 1)
                        .frame(width: 170)
                        .disabled(vm.isLiveOrBusy)
                }
            }
        }
        .padding(14)
        .background(panelBg)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(panelBorder, lineWidth: 1))
    }

    // MARK: - Live Acoustic Ear + Performance Cue Pads

    private var liveEarAndCueRow: some View {
        HStack(alignment: .top, spacing: 14) {
            // Acoustic Ear Telemetry Card
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("ACOUSTIC EAR", systemImage: "mic.fill")
                        .font(.system(size: 11, weight: .heavy, design: .monospaced))
                        .foregroundColor(.white.opacity(0.6))
                    Spacer()
                    Text(vm.playerRole)
                        .font(.system(size: 11, weight: .heavy, design: .monospaced))
                        .foregroundColor(.black)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(roleBadgeColor(vm.playerRole)))
                }

                // Smooth Mic Level Bar
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 5)
                            .fill(Color.white.opacity(0.08))
                        RoundedRectangle(cornerRadius: 5)
                            .fill(LinearGradient(colors: [accentEmerald, accentAmber, accentRose], startPoint: .leading, endPoint: .trailing))
                            .frame(width: max(4, geo.size.width * CGFloat(vm.micLevel)))
                            .animation(.linear(duration: 0.05), value: vm.micLevel)
                    }
                }
                .frame(height: 12)

                Text(vm.bandReason)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.white.opacity(0.82))
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if !vm.cueFeed.isEmpty {
                    Divider().opacity(0.2)
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(vm.cueFeed.prefix(3), id: \.self) { item in
                            Text("• \(item)")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundColor(.white.opacity(0.55))
                                .lineLimit(1)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 162)
            .background(panelBg)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(panelBorder, lineWidth: 1))

            // Performance Cue Pads (Clickable + Single-Key Shortcuts)
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("LIVE BAND CUES", systemImage: "hand.raised.fill")
                        .font(.system(size: 11, weight: .heavy, design: .monospaced))
                        .foregroundColor(.white.opacity(0.6))
                    Spacer()
                    Toggle("Couch", isOn: $vm.couchMode)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 11))
                        .foregroundColor(vm.couchMode ? accentAmber : .white.opacity(0.7))
                        .disabled(vm.isLiveOrBusy)
                        .help("Speaker Bleed Guard: raises mic gate & lowers speaker spill when jamming without headphones")
                    Toggle("Rec", isOn: $vm.recordSession)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 11))
                        .foregroundColor(.white.opacity(0.7))
                        .disabled(vm.isLiveOrBusy)
                }

                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                    cuePadButton(title: "Nod / Answer", keyHint: "SPACE", icon: "sparkles", color: accentCyan, action: vm.cueNodAnswer)
                        .help("Nod at the band: triggers a featured Flute + Horn / Brass melodic answer & drum fill on Beat 2 or next bar!")
                    cuePadButton(title: "Breakdown", keyHint: "B", icon: "arrow.down.to.line", color: accentAmber, action: vm.cueBreakdown)
                    cuePadButton(title: "Shared Ending", keyHint: "E", icon: "flag.checkered", color: accentRose, action: vm.cueSharedEnding)
                    cuePadButton(title: "Reset Riff", keyHint: "R", icon: "arrow.counterclockwise", color: Color.white.opacity(0.75), action: vm.cueResetRiff)
                }
            }
            .padding(14)
            .frame(minWidth: 280, maxWidth: 280, minHeight: 162)
            .background(panelBg)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(panelBorder, lineWidth: 1))
        }
    }

    private func cuePadButton(title: String, keyHint: String, icon: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Image(systemName: icon)
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(color)
                    Spacer()
                    Text(keyHint)
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundColor(.white.opacity(0.45))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                Text(title)
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(.white)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.white.opacity(vm.phase == .jamming ? 0.08 : 0.04))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(vm.phase == .jamming ? color.opacity(0.35) : panelBorder, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(vm.phase != .jamming)
    }

    // MARK: - Right Rail: 5-Bus Studio Mixer

    private var studioMixerRail: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("5-BUS MIXER", systemImage: "slider.vertical.3")
                    .font(.system(size: 11, weight: .heavy, design: .monospaced))
                    .foregroundColor(.white.opacity(0.65))
                Spacer()
                Text(vm.style == .orchestra ? "HALL" : "ROOM")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundColor(accentAmber)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(accentAmber.opacity(0.15))
                    .clipShape(Capsule())
            }

            mixerChannelStrip(
                trackKey: "drums",
                title: vm.style == .orchestra ? "Percussion" : "Drums",
                subtitle: vm.drumSourceLabel,
                shortcut: nil,
                isUnusedInStyle: false,
                muted: $vm.drumsMuted,
                volume: $vm.drumsVolume,
                color: accentAmber
            )
            mixerChannelStrip(
                trackKey: "bass",
                title: vm.style == .orchestra ? "Contrabass" : "Bass",
                subtitle: vm.bassSourceLabel,
                shortcut: nil,
                isUnusedInStyle: false,
                muted: $vm.bassMuted,
                volume: $vm.bassVolume,
                color: accentEmerald
            )
            mixerChannelStrip(
                trackKey: "keys",
                title: vm.style == .orchestra ? "Strings" : "Rhodes Keys",
                subtitle: vm.keysSourceLabel,
                shortcut: "M",
                isUnusedInStyle: false,
                muted: $vm.keysMuted,
                volume: $vm.keysVolume,
                color: accentCyan
            )
            mixerChannelStrip(
                trackKey: "horns",
                title: vm.style == .orchestra ? "French Horns" : "Horn Section",
                subtitle: vm.style == .neosoul ? "Unused in Neo-Soul" : vm.hornsSourceLabel,
                shortcut: "H",
                isUnusedInStyle: vm.style == .neosoul,
                muted: $vm.hornsMuted,
                volume: $vm.hornsVolume,
                color: Color(red: 0.96, green: 0.54, blue: 0.32)
            )
            mixerChannelStrip(
                trackKey: "winds",
                title: "Solo Flute",
                subtitle: vm.style == .orchestra ? vm.windsSourceLabel : "Orchestra mode only",
                shortcut: "W",
                isUnusedInStyle: vm.style != .orchestra,
                muted: $vm.windsMuted,
                volume: $vm.windsVolume,
                color: Color(red: 0.72, green: 0.62, blue: 0.98)
            )

            Spacer(minLength: 4)

            Text("Shortcuts: Space=Nod • B=Break • E=End • M/H/W=Mute • Esc=Stop")
                .font(.system(size: 10))
                .foregroundColor(.white.opacity(0.4))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxHeight: .infinity)
        .background(panelBg)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(panelBorder, lineWidth: 1))
    }

    private func mixerChannelStrip(trackKey: String, title: String, subtitle: String, shortcut: String?, isUnusedInStyle: Bool, muted: Binding<Bool>, volume: Binding<Double>, color: Color) -> some View {
        let isPlayingNow = vm.activeBusTracks.contains(trackKey) && !muted.wrappedValue && !isUnusedInStyle
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Circle()
                    .fill(isUnusedInStyle || muted.wrappedValue ? Color.white.opacity(0.14) : (isPlayingNow ? color : color.opacity(0.42)))
                    .frame(width: 8, height: 8)
                    .shadow(color: isPlayingNow ? color.opacity(0.95) : .clear, radius: 6)
                    .scaleEffect(isPlayingNow ? 1.25 : 1.0)
                    .animation(.easeOut(duration: 0.12), value: isPlayingNow)
                VStack(alignment: .leading, spacing: 0) {
                    Text(title)
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(isUnusedInStyle || muted.wrappedValue ? .white.opacity(0.35) : .white)
                    Text(subtitle)
                        .font(.system(size: 9))
                        .foregroundColor(.white.opacity(0.45))
                        .lineLimit(1)
                }
                Spacer()
                if isUnusedInStyle {
                    Text("OFF")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundColor(.white.opacity(0.3))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(0.05)))
                } else {
                    Button(action: { muted.wrappedValue.toggle() }) {
                        Text(muted.wrappedValue ? "MUTED" : (shortcut ?? "ON"))
                            .font(.system(size: 9, weight: .heavy, design: .monospaced))
                            .foregroundColor(muted.wrappedValue ? .white : .black)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(RoundedRectangle(cornerRadius: 5).fill(muted.wrappedValue ? accentRose : color.opacity(0.85)))
                    }
                    .buttonStyle(.plain)
                }
            }
            HStack(spacing: 6) {
                Slider(value: volume, in: 0.0...1.4)
                    .controlSize(.small)
                    .tint(muted.wrappedValue || isUnusedInStyle ? .gray : color)
                    .disabled(isUnusedInStyle)
                Text("\(Int((volume.wrappedValue * 100).rounded()))%")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.white.opacity(isUnusedInStyle ? 0.25 : 0.55))
                    .frame(width: 34, alignment: .trailing)
            }
        }
        .padding(8)
        .background(Color.white.opacity(isUnusedInStyle ? 0.02 : 0.04))
        .clipShape(RoundedRectangle(cornerRadius: 9))
    }

    // MARK: - Post-Jam Pocket & Phrasing Debrief Sheet

    private func debriefSheet(_ d: JamDebrief) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Post-Jam Pocket & Phrasing Debrief")
                        .font(.system(size: 20, weight: .bold, design: .rounded))
                    Text("\(d.styleName) • \(d.keyOrChart) @ \(Int(d.bpm)) BPM • \(d.barsPlayed) bars")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button("Done") { vm.debrief = nil }
                    .buttonStyle(.borderedProminent)
            }

            Divider()

            HStack(spacing: 14) {
                statBox(
                    label: "TIMING POCKET",
                    value: d.medianOffsetMs.map { String(format: "%+.1f ms", $0) } ?? "—",
                    detail: d.pocketFeel
                )
                statBox(
                    label: "PICKED ONSETS",
                    value: "\(d.pickedOnsets)",
                    detail: "Comp \(d.compingBars) • Lead \(d.leadBars) • Space \(d.spaceBars)"
                )
                statBox(
                    label: "BAND MOMENTS",
                    value: "\(d.answersCount) answers",
                    detail: "Breakdowns \(d.breakdownsCount) • Ending \(d.sharedEnding ? "Yes" : "No")"
                )
            }

            if let dir = d.sessionDir {
                HStack {
                    Image(systemName: "folder.fill").foregroundColor(accentAmber)
                    Text(dir.path)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Reveal in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([dir])
                    }
                    .buttonStyle(.bordered)
                }
                .padding(10)
                .background(Color.white.opacity(0.05))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(22)
        .frame(width: 560)
    }

    private func statBox(label: String, value: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundColor(.secondary)
            Text(value)
                .font(.system(size: 22, weight: .heavy, design: .rounded))
            Text(detail)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Helpers

    private var isCountingInOrCalibrating: Bool {
        switch vm.phase {
        case .countingIn, .calibrating: return true
        default: return false
        }
    }

    private func styleTitle(_ s: JamStyle) -> String {
        switch s {
        case .orchestra: return "Full Symphonic Orchestra"
        case .funk:      return "Dorian Funk Band"
        case .blues:     return "12-Bar Blues Shuffle"
        case .neosoul:   return "Laid-Back Neo-Soul"
        }
    }

    private func styleShortName(_ s: JamStyle) -> String {
        switch s {
        case .orchestra: return "Orchestra"
        case .funk:      return "Funk"
        case .blues:     return "Blues"
        case .neosoul:   return "Neo-Soul"
        }
    }

    private func styleIcon(_ s: JamStyle) -> String {
        switch s {
        case .orchestra: return "music.quarternote.3"
        case .funk:      return "bolt.fill"
        case .blues:     return "guitars"
        case .neosoul:   return "moon.stars.fill"
        }
    }

    private func tierColor(_ t: Int) -> Color {
        switch t {
        case 1: return accentEmerald
        case 2: return accentAmber
        default: return accentRose
        }
    }

    private func roleBadgeColor(_ r: String) -> Color {
        switch r {
        case "LEAD":    return accentRose
        case "COMPING": return accentEmerald
        case "SILENT":  return accentCyan
        default:        return Color.white.opacity(0.7)
        }
    }

    private func modeBadgeColor(_ m: String) -> Color {
        switch m {
        case "LICK_ANSWER", "RIFF_QUOTE": return accentCyan
        case "BREAKDOWN":                 return accentAmber
        case "SLAM_IN", "ENDING":         return accentRose
        default:                          return accentEmerald
        }
    }
}
