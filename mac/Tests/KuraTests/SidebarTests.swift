import AppKit
import SwiftUI
import Testing

@testable import Kura

@MainActor
@Suite(.serialized)
struct SidebarTests {
    private struct OpensClosed: View {
        @State private var columns = NavigationSplitViewVisibility.detailOnly

        var body: some View {
            NavigationSplitView(columnVisibility: $columns) {
                List { Text("Image") }
                    .sidebarStaysOpen(width: 260, in: 220...320)
            } detail: {
                Text("Detail")
            }
            .frame(minWidth: 760, minHeight: 480)
        }
    }

    private struct Opened {
        let window: NSWindow
        let split: NSSplitView
        let controller: NSSplitViewController

        @MainActor var item: NSSplitViewItem { controller.splitViewItems[0] }
        @MainActor var sidebar: CGFloat { split.arrangedSubviews[0].frame.width }
    }

    private func open(_ view: some View) async throws -> Opened {
        _ = NSApplication.shared
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.isReleasedWhenClosed = false
        await settle()
        func find(_ view: NSView) -> NSSplitView? {
            (view as? NSSplitView) ?? view.subviews.lazy.compactMap(find).first
        }
        let split = try #require(window.contentView.flatMap(find))
        return Opened(window: window, split: split, controller: try #require(split.delegate as? NSSplitViewController))
    }

    private func settle() async {
        try? await Task.sleep(for: .milliseconds(400))
    }

    private func staysOpen(_ view: some View, in range: ClosedRange<CGFloat>, minimum: CGSize) async throws {
        let opened = try await open(view)
        defer { opened.window.close() }
        func expectOpen(_ step: Comment, width: CGFloat? = nil) async {
            await settle()
            #expect(!opened.item.isCollapsed, step)
            #expect(!opened.item.canCollapse, step)
            #expect(range.contains(opened.sidebar), step)
            if let width { #expect(opened.sidebar == width, step) }
        }
        opened.window.setContentSize(NSSize(width: 1000, height: 600))
        await expectOpen("opened")
        opened.split.setPosition(0, ofDividerAt: 0)
        await expectOpen("dragged to 0", width: range.lowerBound)
        opened.split.setPosition(2000, ofDividerAt: 0)
        await expectOpen("dragged to 2000", width: range.upperBound)
        opened.controller.toggleSidebar(nil)
        await expectOpen("toggled")
        opened.window.setContentSize(NSSize(width: 100, height: 100))
        await expectOpen("window shrunk")
        #expect(opened.window.contentLayoutRect.width == minimum.width)
        #expect(opened.split.frame.width - opened.sidebar >= minimum.width - range.upperBound)
        opened.item.isCollapsed = true
        await expectOpen("collapsed by code")
        opened.split.setPosition(0, ofDividerAt: 0)
        await expectOpen("dragged to 0 again", width: range.lowerBound)
    }

    private func library() -> LibraryModel {
        LibraryModel(snapshots: SnapshotStore(url: FileManager.default.temporaryDirectory.appending(path: "kura-\(UUID())/library.json")))
    }

    @Test func theMainSidebarStaysOpen() async throws {
        let view = ContentView().environment(library()).environment(Updater())
            .frame(minWidth: ContentView.minimum.width, minHeight: ContentView.minimum.height)
        try await staysOpen(view, in: ContentView.sidebarRange, minimum: ContentView.minimum)
    }

    @Test func theSettingsSidebarStaysOpen() async throws {
        let view = SettingsView().environment(library()).environment(Updater()).environment(Keybindings()).environment(HotKeyStatus())
        try await staysOpen(view, in: SettingsView.sidebarRange, minimum: SettingsView.minimum)
    }

    @Test func aSidebarRestoredClosedOpensAndStaysOpen() async throws {
        try await staysOpen(OpensClosed(), in: 220...320, minimum: CGSize(width: 760, height: 480))
    }
}
