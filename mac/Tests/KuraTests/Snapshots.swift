import AppKit
import SwiftUI
import Testing

@testable import Kura

@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["KURA_SNAPSHOTS"] != nil))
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
            let size = CGSize(width: 500, height: 560)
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

    private func render(_ view: some View, size: CGSize, appearance: NSAppearance.Name, name: String) async throws {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
        window.backgroundColor = appearance == .darkAqua ? NSColor(white: 0.12, alpha: 1) : NSColor(white: 0.92, alpha: 1)
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        window.contentView = host
        window.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(600))
        host.layoutSubtreeIfNeeded()
        if ProcessInfo.processInfo.environment["KURA_SCREEN"] != nil {
            let out = folder.appending(path: "screen-\(name)-\(appearance == .darkAqua ? "dark" : "light").png")
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            task.arguments = ["-x", "-o", "-l", String(window.windowNumber), out.path]
            try task.run()
            task.waitUntilExit()
        }
        let content = window.contentView!.superview ?? host
        let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds)!
        content.cacheDisplay(in: content.bounds, to: rep)
        let suffix = appearance == .darkAqua ? "dark" : "light"
        try rep.representation(using: .png, properties: [:])!
            .write(to: folder.appending(path: "\(name)-\(suffix).png"))
        window.orderOut(nil)
    }
}

@MainActor
private final class SamplePage: LauncherPage {
    let title = "Memes"
    let placeholder = "Find a meme by name, tag or the words in it"
    let layout = LauncherLayout.grid(columns: 5)
    var query = ""
    private let all: [LauncherItem]

    init(folder: URL) {
        let names = ["cat typing", "this is fine", "distracted boyfriend", "cat stare", "galaxy brain",
                     "drake no", "drake yes", "surprised pikachu", "cat vibing", "stonks", "doge", "big brain"]
        all = names.enumerated().map { offset, name in
            LauncherItem(id: name, title: name, subtitle: nil, image: ThumbnailSource(hash: name, size: .grid, folder: nil, remote: Self.swatch(offset, in: folder)))
        }
    }

    var items: [LauncherItem] { query.isEmpty ? all : all.filter { $0.title.contains(query) } }
    var emptyTitle: String { query.isEmpty ? "No Memes Yet" : "No Matches" }

    func actions(for item: LauncherItem) -> [LauncherAction] {
        [
            LauncherAction(title: "Paste", systemImage: "doc.on.clipboard") { .close() },
            LauncherAction(title: "Copy", systemImage: "doc.on.doc", shortcut: .command("c")) { .close() },
            LauncherAction(title: "Show in Kura", systemImage: "macwindow", shortcut: .command("o")) { .close() },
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
