import SwiftUI
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Asks the studio to wind down whatever is live. Returns false when nothing is running; otherwise
    /// calls the handed-in closure once the take is closed and its files are on disk.
    var beginTermination: ((@escaping @MainActor @Sendable () -> Void) -> Bool)?
    /// Answers the pending quit exactly once: when the wind-down finishes, or when the watchdog gives up on it.
    private var terminationReply: DeadlineOneShot?
    /// How long a quit waits for the take to close. CoreAudio can hang tearing down a device that vanished;
    /// without a bound, `.terminateLater` would then leave the app unquittable short of a force-quit.
    static let terminationWatchdogSec = 8.0

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        // The stage is always dark: keep menus, popovers and sheets in the same light.
        NSApp.appearance = NSAppearance(named: .darkAqua)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }

    /// ⌘Q (or closing the window) mid-take: hold the quit until the recording is closed and the session
    /// telemetry is flushed — `applicationWillTerminate` is too late to wait for another queue.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminationReply != nil { return .terminateLater }
        // Armed before the wind-down starts, so even a teardown that never returns is answered. The one-shot
        // guarantees `reply(toApplicationShouldTerminate:)` is sent once, whichever of the two gets there first.
        let reply = DeadlineOneShot(timeoutSec: Self.terminationWatchdogSec, queue: .main, onTimeout: {
            NSLog("Quit watchdog expired after 8 seconds waiting for session teardown.")
        }) {
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        guard let begin = beginTermination, begin({ reply.fulfill() }) else {
            reply.cancel()
            return .terminateNow
        }
        terminationReply = reply
        return .terminateLater
    }
}

@main
struct LiveJamStudioApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var vm = JamStudioViewModel()
    @State private var keyMonitor: Any?

    var body: some Scene {
        WindowGroup("Fret Positive") {
            JamStudioView(vm: vm)
                .onAppear {
                    appDelegate.beginTermination = { [vm] finished in
                        vm.stopJamForTermination(completion: finished)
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
                Toggle("Speaker-Bleed Guard (Couch Mode)", isOn: $vm.couchMode)
                    .disabled(!vm.canChangeCouchMode)
                Divider()
                Button("Keyboard Shortcuts") { vm.showShortcuts.toggle() }
                    .keyboardShortcut("/")
            }
            CommandMenu("Stage") {
                Picker("Lens", selection: $vm.stageDisplayMode) {
                    ForEach(StageDisplayMode.allCases, id: \.self) { mode in
                        Label(mode.label, systemImage: mode.symbol).tag(mode)
                    }
                }
                .pickerStyle(.inline)
                Divider()
                Button(vm.phase == .soloMonitor ? "Stop Solo Glow  (Esc)" : "Solo Glow — Guitar Only  (S)") {
                    vm.toggleSoloPianoMonitor()
                }
                .disabled(vm.isLiveOrBusy && vm.phase != .soloMonitor)
                Picker("Solo Glow Shows", selection: $vm.soloVisualizer) {
                    ForEach(SoloVisualizerMode.allCases, id: \.self) { mode in
                        Label(mode.label, systemImage: mode.symbol).tag(mode)
                    }
                }
                .pickerStyle(.inline)
                Divider()
                Toggle("Show Fret Diagrams (Grips)", isOn: $vm.showDiagrams)
                Picker("Capo", selection: $vm.capoFret) {
                    Text("No Capo").tag(0)
                    ForEach(1...7, id: \.self) { fret in
                        Text("Fret \(fret)").tag(fret)
                    }
                }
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
                if vm.isLiveOrBusy || vm.isMicTesting {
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
            // ⇧1–5 solos a player. Shift changes the character ("!" on a US layout), so match the key itself.
            if mods.contains(.shift), vm.phase != .soloMonitor,
               let player = [18: 0, 19: 1, 20: 2, 21: 3, 23: 4][Int(event.keyCode)] {
                vm.toggleSolo(player: player)
                return nil
            }
            guard let chars = event.charactersIgnoringModifiers?.lowercased() else { return event }
            switch chars {
            case " ":
                if event.isARepeat { return nil }
                if vm.phase == .jamming {
                    vm.sendCue(.nod)
                } else if vm.phase == .idle {
                    vm.startJam()
                }
                return nil
            case "n":
                // A second Nod key: easier to find than Space with a guitar in your lap.
                if event.isARepeat { return nil }
                if vm.phase == .jamming {
                    vm.sendCue(.nod)
                    return nil
                }
            case "b":
                if vm.phase == .jamming {
                    vm.sendCue(.breakdown)
                    return nil
                }
            case "e":
                if vm.phase == .jamming {
                    vm.sendCue(.ending)
                    return nil
                }
            case "r":
                if vm.phase == .jamming {
                    vm.sendCue(.reset)
                    return nil
                }
            case "1", "2", "3", "4", "5":
                if vm.phase == .soloMonitor { return event }
                if let n = Int(chars) { vm.toggleMute(player: n - 1) }
                return nil
            case "p":
                // Stage → Piano → Fretboard with a band; Piano ⇄ Fretboard in Solo Glow.
                if vm.phase == .idle || vm.phase == .jamming || vm.phase == .soloMonitor { vm.cycleLens(); return nil }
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
