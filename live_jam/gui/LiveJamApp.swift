import SwiftUI
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    var onTerminate: (() -> Void)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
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
        .defaultSize(width: 1060, height: 700)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }

    private func installKeyboardShortcuts() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Do not intercept typing when user is editing the chord chart text field!
            if let responder = NSApp.keyWindow?.firstResponder, responder is NSTextView {
                return event
            }
            guard !event.modifierFlags.contains(.command) && !event.modifierFlags.contains(.control) else {
                return event
            }
            if event.keyCode == 53 { // Escape
                if vm.isLiveOrBusy {
                    vm.stopJam(reason: "escape_key")
                    return nil
                }
                return event
            }
            guard let chars = event.charactersIgnoringModifiers?.lowercased() else { return event }
            switch chars {
            case " ":
                if vm.phase == .jamming { vm.cueNodAnswer(); return nil }
            case "b":
                if vm.phase == .jamming { vm.cueBreakdown(); return nil }
            case "e":
                if vm.phase == .jamming { vm.cueSharedEnding(); return nil }
            case "r":
                if vm.phase == .jamming { vm.cueResetRiff(); return nil }
            case "m":
                vm.keysMuted.toggle(); return nil
            case "h":
                vm.hornsMuted.toggle(); return nil
            case "w":
                vm.windsMuted.toggle(); return nil
            default:
                break
            }
            return event
        }
    }
}
