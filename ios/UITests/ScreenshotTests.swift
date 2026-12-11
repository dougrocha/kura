import XCTest
import UIKit

/// Walks the real app and saves a screenshot of each main screen as an attachment named for the
/// screen. `scripts/screens.sh` runs it in light and dark, with an empty library and with a seeded one,
/// and pulls the PNGs out of the result bundle.
@MainActor
final class ScreenshotTests: XCTestCase {
    private let app = XCUIApplication()

    override func setUp() async throws {
        continueAfterFailure = true
        // The simulator shares the Mac's network: keep the app's sync server off the port a real Kura on this Mac uses.
        app.launchEnvironment["KURA_SYNC_BIND"] = "127.0.0.1:7893"
        // Settings shows two paired devices, as the Mac screenshots do; there is no real peer to pair with here.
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

    /// The newest picture, a GIF, first in the grid, found again each time because the grid redraws as thumbnails load.
    private var cell: XCUIElement { app.buttons["Dancing banana"].firstMatch }

    func testEmptyLibrary() {
        let empty = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "No Images")).firstMatch
        XCTAssertTrue(empty.waitForExistence(timeout: 30))
        settle()
        shot("ios-library-empty")
    }

    /// Turning the phone and back, twice, leaves the grid whole and tappable.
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

    func testScreens() {
        if !cell.waitForExistence(timeout: 30) {
            shot("ios-library-missing")
            XCTFail("the seeded library didn't show: \(app.debugDescription)")
            return
        }
        settle(4)
        shot("ios-library")

        // The bar button switches to small tiles in four columns and back.
        tap("Small Tiles")
        settle(2)
        shot("ios-library-small")
        tap("Large Tiles")
        settle(2)

        // One tap on a picture copies it: the clipboard holds an image and the notice says so.
        UIPasteboard.general.items = []
        cell.tap()
        let copied = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Copied")).firstMatch
        XCTAssertTrue(copied.waitForExistence(timeout: 5), "tapping a picture showed no Copied notice")
        XCTAssertTrue(UIPasteboard.general.hasImages, "tapping a picture put no image on the clipboard")
        settle(3)

        // Press and hold: the preview and its menu, then the editor from the menu.
        // By position: the grid redraws while thumbnails load, and a query would lose the cell mid-press.
        let frame = cell.frame
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY)).press(forDuration: 1.5)
        settle()
        shot("ios-hold-to-preview")
        tap("Edit")
        settle(2)
        shot("ios-image-editor")
        tap("Done")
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
