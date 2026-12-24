import SwiftUI

extension View {
    /// The width goes last: SwiftUI forgets it when the toggle is removed after it.
    func sidebarStaysOpen(width: CGFloat, in range: ClosedRange<CGFloat>) -> some View {
        toolbar(removing: .sidebarToggle)
            .background(SidebarStaysOpen())
            .navigationSplitViewColumnWidth(min: range.lowerBound, ideal: width, max: range.upperBound)
    }
}

/// SwiftUI closes a sidebar dragged past its minimum width, and only AppKit's split view item can forbid it.
/// SwiftUI sets the item back whenever it closes or reopens the column, so this watches the item.
private struct SidebarStaysOpen: NSViewRepresentable {
    final class Probe: NSView {
        private weak var item: NSSplitViewItem?
        private var watches: [NSKeyValueObservation] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in self?.watch() }
        }

        private func watch() {
            let split = sequence(first: self as NSView, next: \.superview).lazy.compactMap { $0 as? NSSplitView }.first
            guard let found = (split?.delegate as? NSSplitViewController)?.splitViewItems.first, found !== item else { return }
            item = found
            let repin: @Sendable () -> Void = { [weak self] in MainActor.assumeIsolated { self?.pin() } }
            watches = [
                found.observe(\.canCollapse) { _, _ in repin() },
                found.observe(\.canCollapseFromWindowResize) { _, _ in repin() },
                found.observe(\.isCollapsed) { _, _ in repin() },
            ]
            pin()
        }

        private func pin() {
            guard let item else { return }
            if item.canCollapse { item.canCollapse = false }
            if item.canCollapseFromWindowResize { item.canCollapseFromWindowResize = false }
            if item.isCollapsed { item.isCollapsed = false }
        }
    }

    func makeNSView(context: Context) -> Probe { Probe() }

    func updateNSView(_ probe: Probe, context: Context) {}
}
