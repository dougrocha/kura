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
        // A library folder on the Mac to open instead of the app's own (xcodebuild passes TEST_RUNNER_KURA_LIBRARY).
        if let library = ProcessInfo.processInfo.environment["KURA_LIBRARY"] { app.launchEnvironment["KURA_LIBRARY"] = library }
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

    func testScreens() {
        if !cell.waitForExistence(timeout: 30) {
            shot("ios-library-missing")
            XCTFail("the seeded library didn't show: \(app.debugDescription)")
            return
        }
        settle(4)
        shot("ios-library")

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
        shot("ios-add-device")
    }

    /// Not a screenshot: pinches the grid out and in, slow and fast, several column counts at a time,
    /// for a screen recording of the zoom. Each pinch is on the picture in the middle of the screen, so
    /// the fingers start on the grid rather than on the status or bottom bar.
    func testPinch() {
        XCTAssertTrue(app.scrollViews.firstMatch.waitForExistence(timeout: 30))
        settle(3)
        for (scale, velocity) in [(0.55, -0.3), (0.3, -0.6), (2.5, 0.8), (4.0, 3.0), (0.45, -2.0), (1.6, 0.3)] {
            middle().pinch(withScale: scale, velocity: velocity)
            settle(1.5)
        }
    }

    private func middle() -> XCUIElement {
        let window = app.windows.firstMatch.frame
        let center = CGPoint(x: window.midX, y: window.midY)
        let buttons = app.buttons
        var best: (button: XCUIElement, distance: CGFloat)?
        for index in 0..<min(buttons.count, 60) {
            let button = buttons.element(boundBy: index)
            let frame = button.frame
            guard frame.width < window.width / 2, frame.minY > 100, frame.maxY < window.maxY - 120 else { continue }
            let distance = hypot(frame.midX - center.x, frame.midY - center.y)
            if distance < (best?.distance ?? .infinity) { best = (button, distance) }
        }
        return best?.button ?? app.scrollViews.firstMatch
    }
}
