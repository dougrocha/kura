import AppKit
import SwiftUI

@MainActor
enum CopiedPanel {
    static let lift: CGFloat = 60
    private static var panel: NSPanel?
    private static var hiding: Task<Void, Never>?

    static func show(_ text: String) {
        hiding?.cancel()
        panel?.orderOut(nil)
        let shown = make(text)
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        if let frame = screen?.visibleFrame {
            shown.setFrameOrigin(NSPoint(x: frame.midX - shown.frame.width / 2, y: frame.minY + lift))
        }
        shown.orderFrontRegardless()
        panel = shown
        hiding = Task {
            try? await Task.sleep(for: .seconds(1.4))
            guard !Task.isCancelled else { return }
            shown.orderOut(nil)
            if panel === shown { panel = nil }
        }
    }

    static func make(_ text: String) -> NSPanel {
        let hosting = NSHostingView(rootView: NoticeBar(notice: Notice(text: text), dismiss: {}).lineLimit(1).frame(maxWidth: 480).fixedSize())
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: hosting.fittingSize),
            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.contentView = hosting
        return panel
    }
}
