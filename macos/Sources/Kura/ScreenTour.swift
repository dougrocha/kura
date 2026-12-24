import AppKit

@MainActor
enum ScreenTour {
    static let enabled = ProcessInfo.processInfo.environment["KURA_SCREEN_TOUR"] == "1"
    static let showPane = Notification.Name("KuraScreenTourShowPane")
    static let showDevice = Notification.Name("KuraScreenTourShowDevice")
    static let showPairing = Notification.Name("KuraScreenTourShowPairing")
    static let showManual = Notification.Name("KuraScreenTourShowManual")
    static let closeSheets = Notification.Name("KuraScreenTourCloseSheets")

    static func run(library: LibraryModel, launcher: LauncherPanel, updater: Updater) async {
        while library.client == nil || library.visibleImages.isEmpty || library.config == nil {
            try? await Task.sleep(for: .milliseconds(100))
        }
        while case .unknown = library.sync { try? await Task.sleep(for: .milliseconds(100)) }
        if case .off(let why) = library.sync { return finish("sync is off: \(why)") }
        guard let main = await window(where: { $0.canBecomeMain }) else { return finish("no main window") }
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
            resize(main, ContentView.minimum.width, ContentView.minimum.height)
            await atSidebarExtremes(of: main) { edge in
                await shot(main, "mac-main-min-sidebar-\(edge)-\(name)")
            }
            resize(main, 960, 620)

            for (what, phase) in pills {
                updater.stage(phase)
                await shot(main, "mac-update-\(what)-\(name)")
            }
            updater.stage(.current)

            guard let settings = await openSettings(besides: main) else { return finish("Settings didn't open") }
            for pane in SettingsView.Pane.allCases {
                NotificationCenter.default.post(name: showPane, object: pane)
                await shot(settings, "mac-settings-\(pane.title.lowercased())-\(name)")
                if pane == .devices {
                    NotificationCenter.default.post(name: showDevice, object: nil)
                    await shot(settings, "mac-device-\(name)")
                    await closeSheets(of: settings)
                    NotificationCenter.default.post(name: showPairing, object: nil)
                    guard let pairing = await window(where: \.isSheet) else { return finish("the Pair sheet didn't open") }
                    await shot(pairing, "mac-pair-sheet-\(name)", settle: .seconds(2))
                    NotificationCenter.default.post(name: showManual, object: nil)
                    await shot(pairing, "mac-pair-manual-\(name)")
                    await closeSheets(of: settings)
                }
            }
            let usual = settings.frame
            for (size, width, height) in [("min", SettingsView.minimum.width, SettingsView.minimum.height), ("wide", 1400, 800)] {
                resize(settings, width, height)
                await atSidebarExtremes(of: settings) { edge in
                    for pane in SettingsView.Pane.allCases {
                        NotificationCenter.default.post(name: showPane, object: pane)
                        await shot(settings, "mac-settings-\(size)-sidebar-\(edge)-\(pane.title.lowercased())-\(name)")
                    }
                }
            }
            settings.setFrame(usual, display: true)
            settings.close()

            keepPanelsOutOfOtherSpaces()
            launcher.show()
            guard let panel = NSApp.windows.first(where: { $0 is NSPanel && $0.isVisible }) else {
                return finish("Quick Pick didn't open")
            }
            await shot(panel, "mac-quick-pick-\(name)")
            launcher.close()
        }
        finish(nil)
    }

    private static let pills: [(String, Updater.Phase)] = [
        ("downloading", .downloading), ("ready", .ready), ("offline", .failed(UpdateProblem.offline.text)),
    ]

    private static func resize(_ window: NSWindow, _ width: CGFloat, _ height: CGFloat) {
        window.setContentSize(NSSize(width: width, height: height))
        window.center()
    }

    private static func atSidebarExtremes(of window: NSWindow, _ capture: (String) async -> Void) async {
        func find(_ view: NSView) -> NSSplitView? {
            (view as? NSSplitView) ?? view.subviews.lazy.compactMap(find).first
        }
        guard let split = window.contentView.flatMap(find), let sidebar = split.arrangedSubviews.first else {
            return finish("no sidebar in \(window.title)")
        }
        let usual = sidebar.frame.width
        for (edge, x) in [("narrowest", 0), ("widest", window.frame.width)] {
            dragWithMouse(split, sidebar, to: x)
            await capture(edge)
        }
        dragWithMouse(split, sidebar, to: usual)
    }

    private static func closeSheets(of window: NSWindow) async {
        NotificationCenter.default.post(name: closeSheets, object: nil)
        while window.attachedSheet != nil { try? await Task.sleep(for: .milliseconds(100)) }
    }

    private static func keepPanelsOutOfOtherSpaces() {
        for window in NSApp.windows where window is NSPanel { window.collectionBehavior = .fullScreenNone }
    }

    private static func dragWithMouse(_ split: NSSplitView, _ sidebar: NSView, to x: CGFloat) {
        (split.delegate as? NSSplitViewController)?.splitViewItems.first?.isCollapsed = false
        split.layoutSubtreeIfNeeded()
        func event(_ type: NSEvent.EventType, _ x: CGFloat) -> NSEvent {
            NSEvent.mouseEvent(
                with: type, location: split.convert(NSPoint(x: x, y: split.bounds.midY), to: nil), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: split.window?.windowNumber ?? 0, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        let down = event(.leftMouseDown, sidebar.frame.maxX)
        NSApp.postEvent(event(.leftMouseDragged, x), atStart: false)
        NSApp.postEvent(event(.leftMouseUp, x), atStart: false)
        split.mouseDown(with: down)
    }

    private static func openSettings(besides main: NSWindow) async -> NSWindow? {
        guard let menu = NSApp.mainMenu?.items.first?.submenu,
              let index = menu.items.firstIndex(where: { $0.keyEquivalent == "," }) else { return nil }
        menu.performActionForItem(at: index)
        return await window { $0 !== main && !($0 is NSPanel) }
    }

    private static func window(where matches: (NSWindow) -> Bool) async -> NSWindow? {
        for _ in 0..<100 {
            if let window = NSApp.windows.first(where: { $0.isVisible && matches($0) }) { return window }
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
