import AppKit
import SwiftUI
import Testing

@testable import Kura

@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["KURA_SNAPSHOTS"] != nil))
struct Snapshots {
    private let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["KURA_SNAPSHOTS"] ?? "/tmp")

    @Test func launcher() async throws {
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            let page = SamplePage(folder: folder)
            let launcher = Launcher(root: page)
            try await render(LauncherView(launcher: launcher), size: LauncherView.size, appearance: appearance, name: "launcher")
            page.query = "cat"
            launcher.highlight(2)
            try await render(LauncherView(launcher: launcher), size: LauncherView.size, appearance: appearance, name: "launcher-query")
            page.query = "zzz"
            try await render(LauncherView(launcher: launcher), size: LauncherView.size, appearance: appearance, name: "launcher-empty")
            page.query = ""
            launcher.handle(.toggleActions)
            try await render(LauncherView(launcher: launcher), size: LauncherView.size, appearance: appearance, name: "launcher-actions")
        }
    }

    @Test func keyboardPane() async throws {
        let defaults = UserDefaults(suiteName: "Snapshots-\(UUID())")!
        let keys = Keybindings(defaults: defaults)
        keys.set(.reload, to: nil)
        keys.set(.find, to: KeyCombo(keyCode: 3, key: "f", modifiers: [.command, .shift]))
        let status = HotKeyStatus()
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            let size = CGSize(width: SettingsView.paneWidth, height: 500)
            keys.quickPickEnabled = false
            try await render(KeyboardPane().environment(keys).environment(status), size: size, appearance: appearance, name: "keyboard")
            keys.quickPickEnabled = true
            try await render(KeyboardPane().environment(keys).environment(status), size: size, appearance: appearance, name: "keyboard-on")
            try await render(KeyboardPane(recording: .find).environment(keys).environment(status),
                             size: size, appearance: appearance, name: "keyboard-recording")
            status.taken = keys.combo(for: .quickPick)
            try await render(KeyboardPane().environment(keys).environment(status), size: size, appearance: appearance, name: "keyboard-taken")
            status.taken = nil
        }
    }


    /// The real window, over a library of sample pictures served from memory on localhost.
    @Test func mainWindow() async throws {
        let sample = try await SampleLibrary(in: folder)
        defer { sample.close() }
        let library = sample.library
        for appearance in Self.appearances {
            library.selection = sample.images[0].id
            try await render(sample.window(ContentView()), size: CGSize(width: 960, height: 620), appearance: appearance,
                             name: "mac-main-gif", title: "Kura")
            library.selection = sample.images[3].id
            try await render(sample.window(ContentView()), size: CGSize(width: 960, height: 620), appearance: appearance,
                             name: "mac-main-picture", title: "Kura")
            library.selection = sample.images[1].id
            try await render(sample.window(ContentView()), size: CGSize(width: 960, height: 620), appearance: appearance,
                             name: "mac-main-text", title: "Kura")
            library.selection = sample.images[0].id
            try await render(sample.window(ContentView()), size: CGSize(width: 720, height: 560), appearance: appearance,
                             name: "mac-main-narrow", title: "Kura")
            library.selection = sample.images[1].id
            try await render(sample.window(ContentView()), size: CGSize(width: 1280, height: 720), appearance: appearance,
                             name: "mac-main-wide", title: "Kura")
            try await render(sample.window(ImageDetail(image: sample.images[3], renaming: true)), size: CGSize(width: 640, height: 560),
                             appearance: appearance, name: "mac-detail-rename")
            // The copy burst held mid-play, on the list thumbnail and the picture, to check its shape.
            try await render(sample.window(ContentView().environment(\.copyBurstFrozenAt, 0.4)),
                             size: CGSize(width: 960, height: 620), appearance: appearance, name: "mac-copy-burst-picture", title: "Kura")
            library.searchText = "brain"
            try await render(sample.window(ContentView()), size: CGSize(width: 960, height: 620), appearance: appearance,
                             name: "mac-main-search", title: "Kura")
            library.searchText = ""
        }
    }

    /// Quick Pick over the same library, through the real page.
    @Test func quickPick() async throws {
        let sample = try await SampleLibrary(in: folder)
        defer { sample.close() }
        for appearance in Self.appearances {
            let launcher = Launcher(root: ImagesPage(library: sample.library))
            try await render(LauncherView(launcher: launcher), size: LauncherView.size, appearance: appearance, name: "mac-quick-pick")
        }
    }

    @Test func settings() async throws {
        let sample = try await SampleLibrary(in: folder)
        defer { sample.close() }
        let control = SyncControl(address: sample.server.control)
        sample.library.serverStartedAt = .now.addingTimeInterval(-2 * 3600)
        func model(_ devices: [DeviceRow], tailscale: Bool) -> DevicesModel {
            DevicesModel(control: control, thisDevice: Samples.thisDevice(tailscale: tailscale), devices: devices)
        }
        let size = CGSize(width: 560, height: 600)
        for appearance in Self.appearances {
            // The real Settings window with its sidebar, at its usual size, then at its smallest. Devices is
            // rendered through its own view, with sample devices.
            for pane in SettingsView.Pane.allCases where pane != .devices {
                try await render(sample.window(SettingsView(pane: pane, config: Samples.config)),
                                 size: CGSize(width: SettingsView.sidebarWidth + SettingsView.paneWidth, height: 560),
                                 appearance: appearance, name: "mac-settings-\(pane.title.lowercased())", title: pane.title)
            }
            try await render(sample.window(SettingsView(pane: .keyboard, config: Samples.config)), size: SettingsView.minimum,
                             appearance: appearance, name: "mac-settings-shortcuts-smallest", title: "Shortcuts")
            try await render(DevicesPane(model: model(Samples.devices, tailscale: true), polling: false), size: size,
                             appearance: appearance, name: "mac-settings-devices", title: "Devices")
            for (tailscale, name) in [(true, "mac-settings-kura-synced"), (false, "mac-settings-kura-tailscale-off")] {
                try await render(sample.window(KuraPane(model: model(Samples.devices, tailscale: tailscale), config: Samples.config,
                                                        polling: false)),
                                 size: CGSize(width: SettingsView.paneWidth, height: 600),
                                 appearance: appearance, name: name, title: "Kura")
            }
            try await render(sample.window(KuraPane(model: model(Samples.devices, tailscale: true), config: Samples.config, polling: false)
                                .environment(\.copyBurstFrozenAt, 0.4)),
                             size: CGSize(width: SettingsView.paneWidth, height: 600),
                             appearance: appearance, name: "mac-copy-burst-address", title: "Kura")
            try await render(DevicesPane(model: model([], tailscale: true), polling: false), size: size,
                             appearance: appearance, name: "mac-settings-devices-empty", title: "Devices")
            for (device, name) in [(Samples.devices[0], "synced"), (Samples.devices[1], "offline"), (Samples.devices[2], "refused"),
                                   (Samples.devices[4], "unpaired")] {
                // At the size the popover takes: its content's.
                try await render(DeviceInfo(device: device, pairAgain: {}, remove: {}).background(.regularMaterial),
                                 size: CGSize(width: 280, height: 300), appearance: appearance,
                                 name: "mac-device-popover-\(name)", fit: true)
            }
        }
    }

    @Test func addDevice() async throws {
        let sample = try await SampleLibrary(in: folder)
        defer { sample.close() }
        let model = DevicesModel(control: SyncControl(address: sample.server.control), thisDevice: Samples.thisDevice(tailscale: true),
                                 devices: Samples.devices)
        for appearance in Self.appearances {
            // At the size the sheet takes once its code has loaded.
            try await render(PairingCodeSheet(model: model).background(.regularMaterial), size: CGSize(width: 320, height: 470),
                             appearance: appearance, name: "mac-add-device", fit: true)
        }
    }

    private static let appearances = [NSAppearance.Name.darkAqua, .aqua]

    /// `fit` sizes the window to the view once it has loaded, as a sheet or popover is; `size` is then only the start.
    private func render(_ view: some View, size: CGSize, appearance: NSAppearance.Name, name: String, title: String? = nil,
                        fit: Bool = false) async throws {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: title == nil ? [.borderless] : [.titled, .closable, .resizable], backing: .buffered, defer: false)
        if let title { window.title = title }
        window.appearance = NSAppearance(named: appearance)
        window.backgroundColor = appearance == .darkAqua ? NSColor(white: 0.12, alpha: 1) : NSColor(white: 0.92, alpha: 1)
        let host = NSHostingView(rootView: view.frame(width: fit ? nil : size.width, height: fit ? nil : size.height))
        if title != nil { window.setContentSize(size); window.center() }
        window.contentView = host
        if title != nil { NSApp.setActivationPolicy(.regular); NSApp.activate(); window.makeKeyAndOrderFront(nil) } else { window.orderFrontRegardless() }
        try await Task.sleep(for: .milliseconds(600))
        if fit { window.setContentSize(host.fittingSize) }
        host.layoutSubtreeIfNeeded()
        if ProcessInfo.processInfo.environment["KURA_SCREEN"] != nil {
            let out = folder.appending(path: "screen-\(name)-\(appearance == .darkAqua ? "dark" : "light").png")
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            task.arguments = ["-x", "-o", "-l", String(window.windowNumber), out.path]
            try task.run()
            task.waitUntilExit()
        }
        let suffix = appearance == .darkAqua ? "dark" : "light"
        let content = window.contentView!.superview ?? host
        let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds)!
        content.cacheDisplay(in: content.bounds, to: rep)
        let data = rep.representation(using: .png, properties: [:])!
        try data.write(to: folder.appending(path: "\(name)-\(suffix).png"))
        window.orderOut(nil)
    }
}

@MainActor
private final class SamplePage: LauncherPage {
    let title = "Images"
    let placeholder = "Search Images"
    let layout = LauncherLayout.grid(columns: 5)
    var query = ""
    private let all: [LauncherItem]

    init(folder: URL) {
        // Named as the sample library names them, and shown as stored.
        let names = ["Cat typing", "This is fine", "Distracted boyfriend", "Cat stare", "Galaxy brain",
                     "Drake no", "Drake yes", "Surprised Pikachu", "Cat vibing", "Stonks", "Doge", "Big brain"]
        all = names.enumerated().map { offset, name in
            LauncherItem(id: name, title: name, subtitle: nil,
                         image: ThumbnailSource(hash: name, size: .grid, folder: nil, remote: Self.swatch(offset, in: folder)),
                         animated: name == "Cat typing")
        }
    }

    var items: [LauncherItem] { query.isEmpty ? all : all.filter { $0.title.localizedCaseInsensitiveContains(query) } }
    var emptyTitle: String { query.isEmpty ? "No Images Yet" : "No Matches" }

    func actions(for item: LauncherItem) -> [LauncherAction] {
        [
            LauncherAction(title: "Paste", systemImage: "doc.on.clipboard") { .close() },
            LauncherAction(title: "Copy", systemImage: "doc.on.doc", shortcut: ImagesPage.copyShortcut) { .close() },
            LauncherAction(title: "Show in Kura", systemImage: "macwindow", shortcut: ImagesPage.showShortcut) { .close() },
        ]
    }

    func reset() { query = "" }

    private static func swatch(_ index: Int, in folder: URL) -> URL {
        let url = folder.appending(path: "swatch-\(index).png")
        let hue = CGFloat(index) / 12
        let image = NSImage(size: NSSize(width: 160, height: 160), flipped: false) { rect in
            NSGradient(starting: NSColor(hue: hue, saturation: 0.55, brightness: 0.95, alpha: 1),
                       ending: NSColor(hue: hue + 0.08, saturation: 0.8, brightness: 0.6, alpha: 1))!
                .draw(in: rect, angle: -60)
            return true
        }
        let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
        try? rep.representation(using: .png, properties: [:])!.write(to: url)
        return url
    }
}

/// A library of sample pictures behind a local fake server, and the window environment that points at it.
@MainActor
final class SampleLibrary {
    let server: FakeKura
    let library: LibraryModel
    let images: [KuraImage]
    private let run: Task<Void, Never>

    init(in folder: URL) async throws {
        let directory = folder.appending(path: "sample-library", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let samples = try Samples.library(in: directory)
        server = try await FakeKura()
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        server.set("/images", try encoder.encode(samples.images))
        for image in samples.images {
            if let file = samples.files[image.hash] { server.set(image.fileUrl, type: file.type, file.data) }
        }
        server.set("/sync/pairing", json: #"{"code": "428913", "seconds": 300, "link": "kura://pair?address=192.168.1.20%3A7890&code=428913"}"#)
        server.set("/sync/device", json: "{}")
        server.set("/sync/devices", json: #"{"paired": []}"#)
        let store = SnapshotStore(url: directory.appending(path: "snapshot.json"))
        try store.write(LibrarySnapshot(images: samples.images, thumbnails: samples.thumbnails))
        setenv("KURA_URL", server.url.absoluteString, 1)
        library = LibraryModel(snapshots: store)
        images = samples.images
        let library = library
        run = Task { await library.run() }
        try await Task.sleep(for: .milliseconds(300))
    }

    func window<V: View>(_ view: V) -> some View {
        view.environment(library).environment(Updater()).environment(Keybindings(defaults: UserDefaults(suiteName: "Snapshots-\(UUID())")!))
            .environment(HotKeyStatus())
    }

    func close() {
        run.cancel()
        unsetenv("KURA_URL")
        server.stop()
    }
}
