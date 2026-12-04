import SwiftUI

@main
struct ReyerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("Reyer", id: "main") {
            PlayerWindowContent()
                .frame(minWidth: 520, minHeight: 300)
                .ignoresSafeArea()
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 960, height: 540)
        .commands { ReyerCommands(player: Player.shared) }

        Settings {
            SettingsView()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Keys.install()
        // files passed on the command line (`open -a Reyer --args file`)
        let files = CommandLine.arguments.dropFirst().filter { FileManager.default.fileExists(atPath: $0) }
        if !files.isEmpty { Player.shared.open(files.map { URL(fileURLWithPath: $0) }) }
        Updates.check()
    }

    /// Finder: Open With, double click, drop on the Dock icon.
    func application(_ application: NSApplication, open urls: [URL]) {
        Player.shared.open(urls)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        Player.shared.shutdown()
    }
}

struct ReyerCommands: Commands {
    @ObservedObject var player: Player

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button(tr("Open…")) { player.openPanel() }
                .keyboardShortcut("o")
        }
        CommandMenu(tr("Playback")) {
            Button(player.paused ? tr("Play") : tr("Pause")) { player.togglePause() }
            Divider()
            Button(tr("Next")) { player.next() }
            Button(tr("Previous")) { player.previous() }
            Divider()
            Button(tr("Faster")) { player.stepSpeed(1) }
            Button(tr("Slower")) { player.stepSpeed(-1) }
            Button(tr("Normal Speed")) { player.setSpeed(1) }
            Divider()
            Button(tr("Add Subtitle File…")) { player.addSubtitleFile() }
            Button(tr("File Info")) { player.showInfo = true }
                .keyboardShortcut("i")
                .disabled(player.idle)
        }
        CommandGroup(after: .windowArrangement) {
            Toggle(tr("Float on Top"), isOn: Binding(get: { player.onTop }, set: { player.setOnTop($0) }))
        }
    }
}

/// Player keys, independent of the keyboard layout (key codes, not characters).
enum Keys {
    static func install() {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            handle(event) ? nil : event
        }
    }

    private static func handle(_ e: NSEvent) -> Bool {
        let p = Player.shared
        guard let w = e.window, w === p.window, w.attachedSheet == nil else { return false }
        let mods = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let big = mods.contains(.command) || mods.contains(.control)
        let shift = mods.contains(.shift)
        // Cmd shortcuts belong to the menus, except Cmd+arrows (30 s seek)
        if mods.contains(.command) && e.keyCode != 123 && e.keyCode != 124 { return false }
        switch e.keyCode {
        case 49: p.togglePause()                                 // Space
        case 123: p.seek(by: big ? -30 : shift ? -1 : -5)        // ←
        case 124: p.seek(by: big ? 30 : shift ? 1 : 5)           // →
        case 126: p.changeVolume(5)                              // ↑
        case 125: p.changeVolume(-5)                             // ↓
        case 46: p.toggleMute()                                  // M
        case 3, 36, 76: p.toggleFullscreen()                     // F, Return, Enter
        case 53:                                                 // Esc
            guard p.isFullscreen else { return false }
            p.toggleFullscreen()
        case 31: p.openPanel()                                   // O
        case 45, 121: p.next()                                   // N, Page Down
        case 35, 116: p.previous()                               // P, Page Up
        case 30: p.stepSpeed(1)                                  // ]
        case 33: p.stepSpeed(-1)                                 // [
        case 51: p.setSpeed(1)                                   // Delete
        case 0: p.cycleAudio()                                   // A
        case 1: p.cycleSubtitle()                                // S
        case 34: if !p.idle { p.showInfo = true }                // I
        case 17: p.setOnTop(!p.onTop)                            // T
        case 115: p.seek(to: 0)                                  // Home
        default: return false
        }
        return true
    }
}
