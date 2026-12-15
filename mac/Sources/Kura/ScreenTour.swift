import AppKit

@MainActor
enum ScreenTour {
    static let enabled = ProcessInfo.processInfo.environment["KURA_SCREEN_TOUR"] == "1"
    static let showPane = Notification.Name("KuraScreenTourShowPane")
    static let showDevice = Notification.Name("KuraScreenTourShowDevice")

    static func run(library: LibraryModel, launcher: LauncherPanel) async {
        while library.client == nil || library.visibleImages.isEmpty || library.config == nil {
            try? await Task.sleep(for: .milliseconds(100))
        }
        while case .unknown = library.sync { try? await Task.sleep(for: .milliseconds(100)) }
        if case .off(let why) = library.sync { return finish("sync is off: \(why)") }
        NSApp.activate()
        guard let main = NSApp.windows.first(where: { $0.canBecomeMain && $0.isVisible }) else {
            return finish("no main window")
        }
        let images = library.visibleImages
        let gif = images.first { $0.mimeType == "image/gif" } ?? images[0]
        let captioned = images.first { $0.caption != nil } ?? images[0]
        let still = images.first { $0.mimeType != "image/gif" && $0.caption == nil } ?? images[0]

        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            NSApp.appearance = NSAppearance(named: appearance)
            main.makeKeyAndOrderFront(nil)
            resize(main, 960, 620)
            library.selection = gif.id
            await shot(main, "mac-main-gif-\(name)", settle: .seconds(2))
            library.selection = still.id
            await shot(main, "mac-main-picture-\(name)")
            library.selection = captioned.id
            await shot(main, "mac-main-text-\(name)")
            library.selection = still.id
            library.requestRename()
            await shot(main, "mac-main-rename-\(name)")
            main.makeFirstResponder(nil)
            library.searchText = String(still.name.prefix(4))
            await shot(main, "mac-main-search-\(name)")
            library.searchText = ""
            resize(main, 720, 560)
            await shot(main, "mac-main-narrow-\(name)")
            resize(main, 960, 620)

            guard let settings = await openSettings(besides: main) else { return finish("Settings didn't open") }
            for pane in SettingsView.Pane.allCases {
                NotificationCenter.default.post(name: showPane, object: pane)
                await shot(settings, "mac-settings-\(pane.title.lowercased())-\(name)")
                if pane == .devices {
                    NotificationCenter.default.post(name: showDevice, object: nil)
                    await shot(settings, "mac-device-sheet-\(name)")
                    if let sheet = settings.attachedSheet { settings.endSheet(sheet) }
                }
            }
            settings.close()

            launcher.show()
            guard let panel = NSApp.windows.first(where: { $0 is NSPanel && $0.isVisible }) else {
                return finish("Quick Pick didn't open")
            }
            await shot(panel, "mac-quick-pick-\(name)")
            launcher.close()
        }
        finish(nil)
    }

    private static func resize(_ window: NSWindow, _ width: CGFloat, _ height: CGFloat) {
        window.setContentSize(NSSize(width: width, height: height))
        window.center()
    }

    private static func openSettings(besides main: NSWindow) async -> NSWindow? {
        guard let menu = NSApp.mainMenu?.items.first?.submenu,
              let index = menu.items.firstIndex(where: { $0.keyEquivalent == "," }) else { return nil }
        menu.performActionForItem(at: index)
        for _ in 0..<50 {
            if let window = NSApp.windows.first(where: { $0 !== main && $0.isVisible && !($0 is NSPanel) }) {
                return window
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    /// scripts/screens.sh captures the window the line names, then answers on stdin.
    private static func shot(_ window: NSWindow, _ name: String, settle: Duration = .milliseconds(700)) async {
        try? await Task.sleep(for: settle)
        window.displayIfNeeded()
        print("kura-tour shot \(window.windowNumber) \(name)")
        fflush(stdout)
        await withCheckedContinuation { done in
            DispatchQueue.global().async {
                _ = readLine()
                done.resume()
            }
        }
    }

    private static func finish(_ failure: String?) {
        print(failure.map { "kura-tour failed \($0)" } ?? "kura-tour done")
        fflush(stdout)
        NSApp.terminate(nil)
    }
}
