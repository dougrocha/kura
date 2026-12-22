import AppKit
import SwiftUI

@main
struct KuraApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate

    var body: some Scene {
        WindowGroup("Kura") {
            ContentView()
                .environment(appDelegate.library)
                .environment(appDelegate.updater)
                .frame(minWidth: ContentView.minimum.width, minHeight: ContentView.minimum.height)
        }
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { appDelegate.updater.checkForUpdates() }
            }
            CommandGroup(replacing: .appSettings) { SettingsMenuItem() }
            CommandGroup(replacing: .newItem) {
                Button("Add Images…") { appDelegate.library.requestAdd() }
                    .keyboardShortcut(keys.shortcut(for: .addImages))
                Button("Quick Pick") { appDelegate.launcher.show() }
                    .keyboardShortcut(keys.quickPickEnabled ? keys.shortcut(for: .quickPick) : nil)
            }
            CommandGroup(after: .textEditing) {
                Button("Find") { appDelegate.library.focusSearch() }
                    .keyboardShortcut(keys.shortcut(for: .find))
            }
            ImageCommands(library: appDelegate.library, keys: keys)
            CommandGroup(after: .toolbar) {
                Button("Reload") { Task { await appDelegate.library.load() } }
                    .keyboardShortcut(keys.shortcut(for: .reload))
            }
        }

        Window("Settings", id: SettingsView.windowID) {
            SettingsView()
                .environment(appDelegate.library)
                .environment(appDelegate.updater)
                .environment(appDelegate.keybindings)
                .environment(appDelegate.hotKeyStatus)
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: SettingsView.sidebarWidth + SettingsView.paneWidth, height: 650)
        .windowToolbarStyle(.unified)
        .restorationBehavior(.disabled)
        .commandsRemoved()
    }

    private var keys: Keybindings { appDelegate.keybindings }
}

struct ImageCommands: Commands {
    let library: LibraryModel
    let keys: Keybindings

    private var enabled: Bool { library.selected != nil && !library.isSearching }

    var body: some Commands {
        CommandMenu("Image") {
            Group {
                Button("Copy") { Task { await library.copy() } }
                Divider()
                Button("Rename") { library.requestRename() }
                    .keyboardShortcut(keys.shortcut(for: .rename))
                Button("Add Tag") { library.request(.addTag) }
                Button(library.selected?.scanTitle ?? "Scan for Text") { library.request(.scan) }
                Divider()
                Button("Delete…") { library.requestDelete() }
                    .keyboardShortcut(keys.shortcut(for: .delete))
                    .disabled(library.isEditing)
            }
            .disabled(!enabled)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let library = LibraryModel()
    let updater = Updater()
    let keybindings = Keybindings()
    let hotKeyStatus = HotKeyStatus()
    lazy var launcher = LauncherPanel(launcher: Launcher(root: ImagesPage(library: library)))

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Under `swift run` there's no app bundle, so macOS treats the process
        // as a background tool.
        NSApp.setActivationPolicy(.regular)
        if !ScreenTour.enabled { NSApp.activate() }
        Appearance.applySaved()
        Task { [library] in await library.run() }
        updater.relaunchWhenHidden = { [library] in library.config?.relaunchWhenHidden ?? true }
        Task { [updater] in
            try? await Task.sleep(for: .seconds(1))
            updater.start()
        }
        registerQuickPick()
        if ScreenTour.enabled { Task { [library, launcher, updater] in await ScreenTour.run(library: library, launcher: launcher, updater: updater) } }
        keybindings.onChange = { [weak self] command in
            if command == .quickPick { self?.registerQuickPick() }
        }
    }

    private func registerQuickPick() {
        guard keybindings.quickPickEnabled else {
            launcher.registerHotKey(nil)
            hotKeyStatus.taken = nil
            return
        }
        let combo = keybindings.combo(for: .quickPick)
        hotKeyStatus.taken = launcher.registerHotKey(combo) ? nil : combo
        if let taken = hotKeyStatus.taken {
            print("Kura: \(taken.label) is taken by another app; Quick Pick is in the File menu")
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        library.shutdown()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !keybindings.quickPickEnabled
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows visible: Bool) -> Bool {
        if !visible { NSApp.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil) }
        return true
    }
}

@MainActor
@Observable
final class HotKeyStatus {
    var taken: KeyCombo?
}

/// Settings is a plain window, not a `Settings` scene, because a `Settings` scene can't be resized.
private struct SettingsMenuItem: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Settings…") { openWindow(id: SettingsView.windowID) }
            .keyboardShortcut(",")
    }
}
