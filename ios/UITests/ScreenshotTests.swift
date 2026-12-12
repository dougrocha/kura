import XCTest
import UIKit

@MainActor
final class ScreenshotTests: XCTestCase {
    private let app = XCUIApplication()

    override func setUp() async throws {
        continueAfterFailure = true
        // The simulator shares the Mac's network: keep the app's sync server off the port a real Kura on this Mac uses.
        app.launchEnvironment["KURA_SYNC_BIND"] = "127.0.0.1:7893"
        if name.contains("testScreens") { app.launchEnvironment["KURA_SAMPLE_DEVICES"] = "1" }
        app.launch()
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func settle(_ seconds: TimeInterval = 1.5) {
        Thread.sleep(forTimeInterval: seconds)
    }

    private func tap(_ label: String, in query: XCUIElementQuery? = nil, timeout: TimeInterval = 10) {
        let element = (query ?? app.buttons).matching(NSPredicate(format: "label == %@", label)).firstMatch
        XCTAssertTrue(element.waitForExistence(timeout: timeout), "no \(label)")
        element.tap()
    }

    private func chooseGrid(_ title: String) {
        tap("Settings")
        settle()
        let grid = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Grid")).firstMatch
        XCTAssertTrue(grid.waitForExistence(timeout: 10), "no Grid picker")
        if !grid.isHittable { app.swipeUp() }
        grid.tap()
        let option = app.buttons.matching(NSPredicate(format: "label == %@", title)).firstMatch
        if !option.waitForExistence(timeout: 3) { grid.tap() }
        tap(title)
        settle()
        tap("Done")
        settle(2)
    }

    private var cell: XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label == %@", "tile-", "Dancing banana")).firstMatch
    }

    func testEmptyLibrary() {
        let empty = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "No Images")).firstMatch
        XCTAssertTrue(empty.waitForExistence(timeout: 30))
        settle()
        shot("ios-library-empty")
    }

    func testRotation() {
        let first = app.scrollViews.firstMatch.buttons.firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 30), "the seeded library didn't show")
        settle(2)
        shot("rotate-0-portrait")
        for (n, turn) in [UIDeviceOrientation.landscapeLeft, .portrait, .landscapeRight, .portrait].enumerated() {
            XCUIDevice.shared.orientation = turn
            settle(2)
            shot("rotate-\(n + 1)-\(turn == .portrait ? "portrait" : "landscape")")
            XCTAssertTrue(app.scrollViews.firstMatch.buttons.firstMatch.exists, "no tiles after turn \(n + 1)")
        }
    }

    func testKeyboardFollowsScroll() {
        XCTAssertTrue(app.scrollViews.firstMatch.buttons.firstMatch.waitForExistence(timeout: 30), "the seeded library didn't show")
        let search = app.searchFields["Search"]
        search.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "no keyboard")
        settle(1)
        shot("keyboard-open")
        XCTAssertLessThan(search.frame.maxY, app.keyboards.firstMatch.frame.minY + 1, "the search bar is under the keyboard")
        let screen = { (y: CGFloat) in self.app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: y)) }
        screen(0.45).press(forDuration: 0.01, thenDragTo: screen(0.15), withVelocity: .slow, thenHoldForDuration: 0.1)
        settle(1)
        XCTAssertTrue(app.keyboards.firstMatch.exists, "scrolling the grid put the keyboard away")
        shot("keyboard-scrolled")
        screen(0.15).press(forDuration: 0.01, thenDragTo: screen(0.98), withVelocity: 300, thenHoldForDuration: 0.1)
        settle(1)
        XCTAssertFalse(app.keyboards.firstMatch.exists, "dragging down didn't put the keyboard away")
        XCTAssertGreaterThan(search.frame.minY, app.frame.height * 0.85, "the search bar didn't return to the bottom")
        shot("keyboard-dismissed")
    }

    func testScreens() {
        if !cell.waitForExistence(timeout: 30) {
            shot("ios-library-missing")
            XCTFail("the seeded library didn't show: \(app.debugDescription)")
            return
        }
        settle(4)
        shot("ios-library")

        chooseGrid("Small")
        shot("ios-library-small")
        chooseGrid("Large")

        UIPasteboard.general.items = []
        cell.tap()
        let copied = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Copied")).firstMatch
        XCTAssertTrue(copied.waitForExistence(timeout: 5), "tapping a picture showed no Copied notice")
        XCTAssertTrue(UIPasteboard.general.hasImages, "tapping a picture put no image on the clipboard")
        settle(3)

        XCTAssertTrue(cell.waitForExistence(timeout: 10), "the tile vanished while thumbnails loaded")
        cell.press(forDuration: 1.5)
        settle()
        shot("ios-hold-to-preview")
        tap("Edit")
        settle(2)
        shot("ios-image-editor")
        app.swipeUp()
        settle()
        shot("ios-image-editor-scrolled")
        tap("Close")
        settle()

        tap("Settings")
        settle(3)
        shot("ios-settings")
        app.swipeUp()
        settle()
        shot("ios-settings-scrolled")
        app.swipeDown()
        tap("Add Device")
        settle(3)
        // A fresh simulator's keyboard first shows a swipe-typing tip over the page.
        let tip = app.buttons["Continue"]
        if tip.exists { tip.tap(); settle() }
        shot("ios-add-device")
    }
}
