import AppKit
import Testing

@testable import Kura

@MainActor
@Suite(.serialized)
struct SidebarTests {
    @Test(arguments: Sidebar.allCases) func draggingNeverClosesItAtAnyWindowSize(_ kind: Sidebar) async throws {
        let screen = try #require(NSScreen.main)
        let usable = screen.visibleFrame
        try await SidebarWindow.with(kind) { opened in
            @MainActor func dragToBothEnds(_ size: String) async throws {
                let far = opened.window.frame.width + 600
                try opened.drag(to: -600, far, -600, step: size)
                try await opened.expectOpen("\(size), dragged past the narrow end", width: kind.range.lowerBound)
                try opened.drag(to: far, step: size)
                try await opened.expectOpen("\(size), dragged past the wide end", width: kind.range.upperBound)
            }
            try await dragToBothEnds("1000 wide")
            try opened.drag(to: kind.range.lowerBound + 20, step: "inside")
            try await opened.expectOpen("dragged inside its range", width: kind.range.lowerBound + 20)
            for (size, frame) in [
                ("whole screen", screen.frame),
                ("left half", NSRect(x: usable.minX, y: usable.minY, width: usable.width / 2, height: usable.height)),
                ("quarter", NSRect(x: usable.minX, y: usable.minY, width: usable.width / 2, height: usable.height / 2)),
            ] {
                opened.window.setFrame(frame, display: true)
                try await opened.expectOpen(size)
                try await dragToBothEnds(size)
            }
            opened.window.setContentSize(NSSize(width: 100, height: 100))
            try await opened.expectOpen("smallest")
            #expect(opened.window.contentLayoutRect.width == kind.minimum.width)
            try await dragToBothEnds("smallest")
            #expect(opened.detail.frame.width >= kind.minimum.width - kind.range.upperBound - 2)
        }
    }

    @Test(arguments: Sidebar.allCases) func closingItInCodeOpensItAgain(_ kind: Sidebar) async throws {
        try await SidebarWindow.with(kind) { opened in
            opened.controller.toggleSidebar(nil)
            try await opened.expectOpen("toggled")
            opened.item.isCollapsed = true
            try await opened.expectOpen("collapsed")
            opened.item.canCollapse = true
            try await opened.expectOpen("allowed to collapse")
            opened.item.canCollapseFromWindowResize = true
            try await opened.expectOpen("allowed to collapse with the window")
            opened.split.setPosition(0, ofDividerAt: 0)
            try await opened.expectOpen("moved to 0", width: kind.range.lowerBound)
            opened.split.setPosition(2000, ofDividerAt: 0)
            try await opened.expectOpen("moved to 2000", width: kind.range.upperBound)
        }
    }

    @Test func switchingSettingsPanesWhileDraggingKeepsIt() async throws {
        try await SidebarWindow.with(.settings) { opened in
            let panes: [SettingsView.Pane] = [.devices, .keyboard, .general]
            for (pane, x) in zip(panes + panes, [-600, 2000, -600, 2000, -600, 2000] as [CGFloat]) {
                NotificationCenter.default.post(name: ScreenTour.showPane, object: pane)
                try opened.drag(to: x, step: pane.title)
                try await opened.expectOpen(pane.title)
                #expect(opened.window.title == pane.title)
            }
        }
    }

    @Test func twoMainWindowsEachKeepTheirOwn() async throws {
        try await SidebarWindow.with(.main) { first in
            try await SidebarWindow.with(.main) { second in
                try first.drag(to: -600, step: "first")
                try second.drag(to: 2000, step: "second")
                try await first.expectOpen("first", width: first.range.lowerBound)
                try await second.expectOpen("second", width: second.range.upperBound)
                second.controller.toggleSidebar(nil)
                try await second.expectOpen("second toggled", width: second.range.upperBound)
                try await first.expectOpen("first after the second", width: first.range.lowerBound)
            }
        }
    }

    @Test func aSettingsFrameSavedTooSmallOpensAtTheMinimum() async throws {
        try await SidebarWindow.with(.settings, savedFrame: "100 100 300 200 0 0 1440 870 ") { opened in
            #expect(opened.window.contentLayoutRect.size == SettingsView.minimum)
        }
    }

    @Test func closingAWindowFreesItsSidebar() async throws {
        weak var item: NSSplitViewItem?
        weak var watcher: NSView?
        try await SidebarWindow.with(.settings) { opened in
            @MainActor func find(_ view: NSView) -> NSView? {
                NSStringFromClass(type(of: view)).contains("Probe") ? view : view.subviews.lazy.compactMap(find).first
            }
            item = opened.item
            watcher = opened.window.contentView.flatMap(find)
            #expect(item != nil && watcher != nil)
        }
        try await eventually("the closed window kept its split view item") { item == nil }
        try await eventually("the closed window kept its watcher") { watcher == nil }
    }
}
