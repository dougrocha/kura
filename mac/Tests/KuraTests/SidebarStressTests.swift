import AppKit
import SwiftUI
import Testing

@testable import Kura

@MainActor
@Suite(.serialized)
struct SidebarStressTests {
    private func library() -> LibraryModel {
        LibraryModel(snapshots: SnapshotStore(url: FileManager.default.temporaryDirectory.appending(path: "kura-\(UUID())/library.json")))
    }

    private func mainView() -> some View {
        ContentView().environment(library()).environment(Updater())
            .frame(minWidth: ContentView.minimum.width, minHeight: ContentView.minimum.height)
    }

    private func settingsView() -> some View {
        SettingsView().environment(library()).environment(Updater()).environment(Keybindings()).environment(HotKeyStatus())
    }

    private func settle(_ ms: Int = 400) async { try? await Task.sleep(for: .milliseconds(ms)) }

    private func split(_ window: NSWindow) -> NSSplitView? {
        func find(_ view: NSView) -> NSSplitView? { (view as? NSSplitView) ?? view.subviews.lazy.compactMap(find).first }
        return window.contentView.flatMap(find)
    }

    private func item(_ window: NSWindow) -> NSSplitViewItem? {
        (split(window)?.delegate as? NSSplitViewController)?.splitViewItems.first
    }

    private func width(_ window: NSWindow) -> CGFloat {
        guard let side = split(window)?.arrangedSubviews.first else { return -1 }
        return side.isHidden ? 0 : side.frame.width
    }

    private func open(_ view: some View, size: NSSize = NSSize(width: 1000, height: 640)) async throws -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.isReleasedWhenClosed = false
        window.setContentSize(size)
        await settle()
        _ = try #require(split(window))
        return window
    }

    private func simulateDrag(_ window: NSWindow, to targets: [CGFloat]) {
        guard let split = split(window), let controller = split.delegate as? NSSplitViewController else { return }
        split.layoutSubtreeIfNeeded()
        let sidebar = split.arrangedSubviews[0]
        var x = sidebar.frame.maxX
        for target in targets {
            let steps = max(1, Int((abs(target - x) / 8).rounded(.up)))
            for k in 1...steps {
                let wanted = x + (target - x) * CGFloat(k) / CGFloat(steps)
                #expect(!controller.splitView(split, canCollapseSubview: sidebar), "the delegate lets the sidebar collapse")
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
                split.setPosition(position, ofDividerAt: 0)
                split.layoutSubtreeIfNeeded()
                #expect(!sidebar.isHidden && sidebar.frame.width > 0, "closed mid-drag at \(wanted)")
            }
            x = target
        }
    }

    private func expectOpen(_ window: NSWindow, _ range: ClosedRange<CGFloat>, _ step: Comment, width want: CGFloat? = nil) {
        split(window)?.layoutSubtreeIfNeeded()
        let now = width(window)
        #expect(item(window)?.isCollapsed == false, step)
        #expect(item(window)?.canCollapse == false, step)
        #expect(now >= range.lowerBound - 0.5 && now <= range.upperBound + 0.5, "\(step): sidebar \(now)")
        if let want { #expect(abs(now - want) <= 1, "\(step): sidebar \(now), want \(want)") }
    }

    private func bothEnds(_ window: NSWindow, _ range: ClosedRange<CGFloat>, _ step: String) async {
        simulateDrag(window, to: [-600])
        await settle()
        expectOpen(window, range, "\(step): dragged past the narrow end", width: range.lowerBound)
        simulateDrag(window, to: [window.frame.width + 600])
        await settle()
        expectOpen(window, range, "\(step): dragged past the wide end", width: range.upperBound)
        simulateDrag(window, to: [-600, window.frame.width + 600, -600, range.lowerBound + 20])
        await settle()
        expectOpen(window, range, "\(step): dragged back and forth", width: range.lowerBound + 20)
    }

    @Test func realDragsHoldBothSidebarsAtEveryWindowSize() async throws {
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 870)
        for (name, view, range, minimum) in [
            ("main", AnyView(mainView()), ContentView.sidebarRange, ContentView.minimum),
            ("settings", AnyView(settingsView()), SettingsView.sidebarRange, SettingsView.minimum),
        ] {
            let window = try await open(view)
            defer { window.close() }
            await bothEnds(window, range, "\(name) 1000 wide")
            for (size, frame) in [
                ("screen-sized", NSScreen.main?.frame ?? screen),
                ("left half", NSRect(x: screen.minX, y: screen.minY, width: screen.width / 2, height: screen.height)),
                ("quarter", NSRect(x: screen.minX, y: screen.minY, width: screen.width / 2, height: screen.height / 2)),
            ] {
                window.setFrame(frame, display: true)
                await settle()
                await bothEnds(window, range, "\(name) \(size)")
            }
            window.setContentSize(NSSize(width: 100, height: 100))
            await settle()
            #expect(window.contentLayoutRect.width >= minimum.width - 0.5, "\(name) minimum")
            simulateDrag(window, to: [window.frame.width + 600])
            await settle()
            expectOpen(window, range, "\(name) at its minimum, dragged widest", width: range.upperBound)
            let detail = split(window)!.arrangedSubviews.last!.frame.width
            #expect(detail >= minimum.width - range.upperBound - 2, "\(name) detail at minimum with the widest sidebar: \(detail)")
        }
    }

    @Test func switchingSettingsPanesAroundDragsKeepsTheSidebar() async throws {
        let window = try await open(settingsView())
        defer { window.close() }
        for (i, pane) in (SettingsView.Pane.allCases + SettingsView.Pane.allCases).enumerated() {
            NotificationCenter.default.post(name: ScreenTour.showPane, object: pane)
            simulateDrag(window, to: [i.isMultiple(of: 2) ? -600 : 2000])
            await settle(250)
            expectOpen(window, SettingsView.sidebarRange, "\(pane.title) right after a drag")
        }
    }

    @Test func twoMainWindowsEachStayOpen() async throws {
        let first = try await open(mainView())
        let second = try await open(mainView())
        defer { first.close(); second.close() }
        simulateDrag(first, to: [-600])
        simulateDrag(second, to: [2000])
        await settle()
        expectOpen(first, ContentView.sidebarRange, "first", width: ContentView.sidebarRange.lowerBound)
        expectOpen(second, ContentView.sidebarRange, "second", width: ContentView.sidebarRange.upperBound)
        (split(second)?.delegate as? NSSplitViewController)?.toggleSidebar(nil)
        await settle()
        expectOpen(second, ContentView.sidebarRange, "second toggled", width: ContentView.sidebarRange.upperBound)
    }

    @Test func aSavedSettingsFrameBelowTheMinimumGrowsBack() async throws {
        let key = "NSWindow Frame KuraSettings"
        UserDefaults.standard.set("100 100 300 200 0 0 1440 870 ", forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let window = try await open(settingsView(), size: NSSize(width: 300, height: 200))
        defer { window.close() }
        await settle(600)
        #expect(window.contentLayoutRect.width >= SettingsView.minimum.width - 0.5, "\(window.contentLayoutRect.size)")
        #expect(window.contentLayoutRect.height >= SettingsView.minimum.height - 0.5, "\(window.contentLayoutRect.size)")
        expectOpen(window, SettingsView.sidebarRange, "restored small")
    }

    @Test func closedWindowsFreeTheirSidebarWatchers() async throws {
        final class Weak { weak var object: AnyObject?; init(_ object: AnyObject) { self.object = object } }
        var watchers: [Weak] = [], items: [Weak] = []
        for _ in 0..<10 {
            let window = try await open(settingsView())
            func walk(_ view: NSView) {
                if NSStringFromClass(type(of: view)).contains("Probe") { watchers.append(Weak(view)) }
                view.subviews.forEach(walk)
            }
            window.contentView.map(walk)
            if let item = item(window) { items.append(Weak(item)) }
            window.contentViewController = nil
            window.close()
            await settle(100)
        }
        await settle(1000)
        #expect(watchers.count == 10)
        #expect(watchers.filter { $0.object != nil }.count == 0, "watchers alive: \(watchers.filter { $0.object != nil }.count)")
        #expect(items.filter { $0.object != nil }.count == 0, "split view items alive: \(items.filter { $0.object != nil }.count)")
    }
}
