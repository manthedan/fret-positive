import SwiftUI
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    var onTerminate: (() -> Void)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        // The stage is always dark: keep menus, popovers and sheets in the same light.
        NSApp.appearance = NSAppearance(named: .darkAqua)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        onTerminate?()
    }
}

@main
struct LiveJamStudioApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var vm = JamStudioViewModel()
    @State private var keyMonitor: Any?

    var body: some Scene {
        WindowGroup("Live Acoustic Jam Studio") {
            JamStudioView(vm: vm)
                .onAppear {
                    appDelegate.onTerminate = { [weak vm] in
                        Task { @MainActor in vm?.stopJam(reason: "app_quit") }
                    }
                    installKeyboardShortcuts()
                }
                .onDisappear {
                    if let mon = keyMonitor {
                        NSEvent.removeMonitor(mon)
                        keyMonitor = nil
                    }
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1320, height: 860)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("Jam") {
                Button(vm.isLiveOrBusy ? "Stop  (Esc)" : "Start Jam  (Space)") {
                    if vm.isLiveOrBusy { vm.stopJam() } else { vm.startJam() }
                }
                Divider()
                Button("Type the Chart") { vm.isEditingChartText = true }
                    .keyboardShortcut("e")
                    .disabled(vm.isLiveOrBusy)
                Button("Learn Chords from Audio File…") { vm.openAudioFilePicker() }
                    .keyboardShortcut("o")
                    .disabled(vm.isLiveOrBusy || vm.isDetectingChords)
                Button("Calibrate Latency") { vm.runCalibrationOnly() }
                    .keyboardShortcut("k")
                    .disabled(vm.isLiveOrBusy)
                Divider()
                Toggle("Record Sessions", isOn: $vm.recordSession)
                    .keyboardShortcut("r")
                    .disabled(vm.isLiveOrBusy)
                Toggle("Couch Mode (Speaker-Bleed Guard)", isOn: $vm.couchMode)
                    .disabled(vm.isLiveOrBusy)
                Divider()
                Button("Keyboard Shortcuts") { vm.showShortcuts.toggle() }
                    .keyboardShortcut("/")
            }
            CommandMenu("Stage") {
                Picker("Lens", selection: $vm.stageDisplayMode) {
                    ForEach(StageDisplayMode.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.inline)
                Button(vm.phase == .soloMonitor ? "Stop Solo Glow  (Esc)" : "Solo Glow — Guitar Only  (S)") {
                    vm.toggleSoloPianoMonitor()
                }
                .disabled(vm.isLiveOrBusy && vm.phase != .soloMonitor)
                Divider()
                Toggle("Show Fret Diagrams (Grips)", isOn: $vm.showDiagrams)
            }
            CommandMenu("Venue") {
                ForEach(Array(StageTheme.allStyles.enumerated()), id: \.offset) { idx, st in
                    let t = StageTheme.forStyle(st)
                    Button("\(t.venue) — \(t.shortName)") { vm.selectStyle(st) }
                        .keyboardShortcut(KeyEquivalent(Character("\(idx + 1)")))
                        .disabled(vm.isLiveOrBusy)
                }
                Divider()
                Menu("Songbook") {
                    ForEach(JamPreset.all) { preset in
                        Button("\(preset.name)  ·  \(Int(preset.bpm)) BPM") { vm.applyPreset(preset) }
                    }
                }
                .disabled(vm.isLiveOrBusy)
            }
        }
    }

    /// Single-key shortcuts for a player whose hands are on a guitar. Only the main stage window
    /// listens, and never while a text field, sheet, popover or open panel has the keyboard.
    private func installKeyboardShortcuts() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard let window = event.window, !(window is NSPanel), !window.isSheet,
                  window.attachedSheet == nil, window.styleMask.contains(.titled) else {
                return event
            }
            // Do not intercept typing when user is editing the chord chart text field!
            if let responder = window.firstResponder, responder is NSTextView {
                return event
            }
            let mods = event.modifierFlags
            guard !mods.contains(.command), !mods.contains(.control), !mods.contains(.option) else {
                return event
            }
            if event.keyCode == 53 { // Escape
                if vm.showShortcuts {
                    vm.showShortcuts = false
                    return nil
                }
                if vm.isLiveOrBusy {
                    vm.stopJam(reason: "escape_key")
                    return nil
                }
                return event
            }
            if event.keyCode == 126 || event.keyCode == 125 { // Up / Down arrows
                guard vm.phase == .idle else { return event }
                let stepSize: Double = mods.contains(.shift) ? 5 : 1
                vm.nudgeTempo(by: event.keyCode == 126 ? stepSize : -stepSize)
                return nil
            }
            guard let chars = event.charactersIgnoringModifiers?.lowercased() else { return event }
            switch chars {
            case " ":
                if event.isARepeat { return nil }
                if vm.phase == .jamming { vm.cueNodAnswer(); return nil }
                if vm.phase == .idle { vm.startJam(); return nil }
                return nil
            case "b":
                if vm.phase == .jamming { vm.cueBreakdown(); return nil }
            case "e":
                if vm.phase == .jamming { vm.cueSharedEnding(); return nil }
            case "r":
                if vm.phase == .jamming { vm.cueResetRiff(); return nil }
            case "1", "2", "3", "4", "5":
                if vm.phase == .soloMonitor { return event }
                if let n = Int(chars) { vm.toggleMute(player: n - 1) }
                return nil
            case "p":
                if vm.phase == .idle || vm.phase == .jamming { vm.toggleStageLens(); return nil }
            case "s":
                if vm.phase == .idle { vm.toggleSoloPianoMonitor(); return nil }
            case "t":
                if vm.phase == .idle { vm.tapTempo(); return nil }
            case "g":
                vm.showDiagrams.toggle(); return nil
            case "?", "/":
                vm.showShortcuts.toggle(); return nil
            default:
                break
            }
            return event
        }
    }
}
