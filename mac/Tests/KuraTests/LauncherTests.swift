import AppKit
import SwiftUI
import Testing

@testable import Kura

@Suite @MainActor struct ActionPanelPlacementTests {
    @Test(arguments: [LauncherMetrics.columns, 12])
    func theActionsPanelOpensAboveTheFooterWhicheverColumnIsSelected(results: Int) async throws {
        let launcher = Launcher(root: GridPage(count: results))
        let size = CGSize(width: LauncherView.size.width, height: launcher.height)
        let footerTop = size.height - LauncherMetrics.footerHeight - LauncherMetrics.hairline
        let shadow: CGFloat = 16
        for column in 0..<LauncherMetrics.columns {
            launcher.highlight(column)
            let closed = try await render(launcher, size: size)
            launcher.handle(.toggleActions)
            let open = try await render(launcher, size: size)
            let panel = try #require(changes(from: closed, to: open, width: size.width))

            let trailing = size.width - LauncherActionPanel.margin
            let bottom = footerTop - LauncherActionPanel.margin
            #expect(panel.minY > 0, "column \(column) does not fit in the window: \(panel)")
            #expect(panel.maxX >= trailing - 1, "column \(column) opens short of the trailing edge: \(panel)")
            #expect(panel.minX >= trailing - LauncherActionPanel.width - shadow, "column \(column) opens toward its tile: \(panel)")
            #expect(panel.maxY >= bottom - 1 && panel.maxY <= bottom + shadow, "column \(column) misses the footer: \(panel)")
        }
    }

    private func render(_ launcher: Launcher, size: CGSize) async throws -> NSBitmapImageRep {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        let host = NSHostingView(rootView: LauncherView(launcher: launcher).frame(width: size.width, height: size.height))
        window.contentView = host
        try await Task.sleep(for: .milliseconds(300))
        host.layoutSubtreeIfNeeded()
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        return rep
    }

    private func changes(from before: NSBitmapImageRep, to after: NSBitmapImageRep, width: CGFloat) -> CGRect? {
        guard let old = before.bitmapData, let new = after.bitmapData else { return nil }
        var changed = CGRect.null
        for y in 0..<after.pixelsHigh {
            for x in 0..<after.pixelsWide {
                let start = y * after.bytesPerRow + x * after.bitsPerPixel / 8
                if (start..<start + after.samplesPerPixel).contains(where: { abs(Int(old[$0]) - Int(new[$0])) > 8 }) {
                    changed = changed.union(CGRect(x: x, y: y, width: 1, height: 1))
                }
            }
        }
        let scale = CGFloat(after.pixelsWide) / width
        return changed.isNull ? nil : changed.applying(CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
    }
}

@MainActor
private final class GridPage: LauncherPage {
    let title = "Images"
    let placeholder = "Search Images"
    let layout = LauncherLayout.grid(columns: LauncherMetrics.columns)
    var query = ""
    let emptyTitle = "No Images Yet"
    let items: [LauncherItem]

    init(count: Int) {
        items = (0..<count).map { LauncherItem(id: "\($0)", title: "Image \($0)", subtitle: nil, image: nil) }
    }

    func actions(for item: LauncherItem) -> [LauncherAction] {
        ["Paste", "Copy", "Show in Kura"].map { LauncherAction(title: $0, systemImage: "doc") { .close() } }
    }

    func reset() { query = "" }
}
