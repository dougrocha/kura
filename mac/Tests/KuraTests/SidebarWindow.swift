import AppKit
import SwiftUI
import Testing

@testable import Kura

@MainActor
struct SidebarWindow {
    let window: NSWindow
    let split: NSSplitView
    let controller: NSSplitViewController
    let range: ClosedRange<CGFloat>

    var item: NSSplitViewItem { controller.splitViewItems[0] }
    var sidebar: NSView { split.arrangedSubviews[0] }
    var detail: NSView { split.arrangedSubviews[1] }

    static func with(_ kind: Sidebar, savedFrame: String? = nil, _ test: @MainActor (SidebarWindow) async throws -> Void) async throws {
        _ = NSApplication.shared
        let key = "NSWindow Frame KuraSettings", before = UserDefaults.standard.string(forKey: key)
        UserDefaults.standard.set(savedFrame, forKey: key)
        let window = NSWindow(contentViewController: NSHostingController(rootView: kind.view))
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 1000, height: 640))
        defer {
            window.setFrameAutosaveName("")
            window.contentViewController = nil
            window.close()
            UserDefaults.standard.set(before, forKey: key)
        }
        try await eventually("the window never showed a sidebar") { splitView(in: window)?.delegate is NSSplitViewController }
        let split = try #require(splitView(in: window))
        let controller = try #require(split.delegate as? NSSplitViewController)
        let opened = SidebarWindow(window: window, split: split, controller: controller, range: kind.range)
        try await opened.expectOpen("opened")
        try await test(opened)
    }

    func expectOpen(_ step: String, width: CGFloat? = nil) async throws {
        try await settle(step)
        let now = look()
        try #require(!now.collapsed && !now.hidden, "\(step): the sidebar closed")
        try #require(!now.canCollapse && !now.canCollapseFromWindowResize, "\(step): the sidebar can close")
        try #require(range.contains(now.sidebar), "\(step): the sidebar is \(now.sidebar) wide")
        if let width { try #require(now.sidebar == width, "\(step): the sidebar is \(now.sidebar) wide") }
    }

    func drag(to targets: CGFloat..., step: String) throws {
        split.layoutSubtreeIfNeeded()
        var x = sidebar.frame.maxX, position = x
        for target in targets {
            for wanted in stride(from: x, to: target, by: target < x ? -8 : 8) + [target] {
                try #require(!controller.splitView(split, canCollapseSubview: sidebar), "\(step): the sidebar may close at \(wanted)")
                let next = allowed(wanted)
                guard next != position else { continue }
                position = next
                split.setPosition(position, ofDividerAt: 0)
                split.layoutSubtreeIfNeeded()
                try #require(!sidebar.isHidden && sidebar.frame.width > 0, "\(step): the sidebar closed at \(wanted)")
            }
            x = target
        }
    }

    private func allowed(_ wanted: CGFloat) -> CGFloat {
        var position = wanted
        if controller.responds(to: #selector(NSSplitViewDelegate.splitView(_:constrainMinCoordinate:ofSubviewAt:))) {
            position = max(position, controller.splitView(split, constrainMinCoordinate: 0, ofSubviewAt: 0))
        }
        if controller.responds(to: #selector(NSSplitViewDelegate.splitView(_:constrainMaxCoordinate:ofSubviewAt:))) {
            position = min(position, controller.splitView(split, constrainMaxCoordinate: split.bounds.width, ofSubviewAt: 0))
        }
        if controller.responds(to: #selector(NSSplitViewDelegate.splitView(_:constrainSplitPosition:ofSubviewAt:))) {
            position = controller.splitView(split, constrainSplitPosition: position, ofSubviewAt: 0)
        }
        return position
    }

    private func settle(_ step: String) async throws {
        var last = look(), unchanged = 0
        try await eventually("\(step): the window never settled") {
            let now = look()
            unchanged = now == last ? unchanged + 1 : 0
            last = now
            return unchanged == 6
        }
    }

    private struct Look: Equatable {
        let window: NSRect, sidebar: CGFloat, detail: CGFloat
        let hidden: Bool, collapsed: Bool, canCollapse: Bool, canCollapseFromWindowResize: Bool
    }

    private func look() -> Look {
        split.layoutSubtreeIfNeeded()
        return Look(
            window: window.frame, sidebar: sidebar.frame.width, detail: detail.frame.width,
            hidden: sidebar.isHidden, collapsed: item.isCollapsed, canCollapse: item.canCollapse,
            canCollapseFromWindowResize: item.canCollapseFromWindowResize)
    }

    private static func splitView(in window: NSWindow) -> NSSplitView? {
        func find(_ view: NSView) -> NSSplitView? { (view as? NSSplitView) ?? view.subviews.lazy.compactMap(find).first }
        return window.contentView.flatMap(find)
    }
}

enum Sidebar: CaseIterable {
    case main, settings, restoredClosed

    @MainActor var range: ClosedRange<CGFloat> {
        switch self {
        case .main: ContentView.sidebarRange
        case .settings: SettingsView.sidebarRange
        case .restoredClosed: 220...320
        }
    }

    @MainActor var minimum: CGSize {
        switch self {
        case .main: ContentView.minimum
        case .settings: SettingsView.minimum
        case .restoredClosed: CGSize(width: 760, height: 480)
        }
    }

    @MainActor fileprivate var view: AnyView {
        let library = LibraryModel(snapshots: nil)
        return switch self {
        case .main:
            AnyView(ContentView().environment(library).environment(Updater()).frame(minWidth: minimum.width, minHeight: minimum.height))
        case .settings:
            AnyView(SettingsView().environment(library).environment(Updater()).environment(Keybindings()).environment(HotKeyStatus()))
        case .restoredClosed:
            AnyView(RestoredClosed(range: range).frame(minWidth: minimum.width, minHeight: minimum.height))
        }
    }
}

private struct RestoredClosed: View {
    let range: ClosedRange<CGFloat>
    @State private var columns = NavigationSplitViewVisibility.detailOnly

    var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            List { Text("Image") }.sidebarStaysOpen(width: 260, in: range)
        } detail: {
            Text("Detail")
        }
    }
}

struct NeverHappened: Error, CustomStringConvertible {
    let description: String
}

@MainActor
func eventually(_ problem: String, _ holds: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !holds() {
        guard ContinuousClock.now < deadline else { throw NeverHappened(description: problem) }
        try await Task.sleep(for: .milliseconds(10))
    }
}
