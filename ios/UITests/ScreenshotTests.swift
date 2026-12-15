import XCTest
import UIKit

@MainActor
final class ScreenshotTests: XCTestCase {
    private let app = XCUIApplication()

    override func setUp() async throws {
        continueAfterFailure = true
        let environment = ProcessInfo.processInfo.environment
        // The simulator shares the Mac's network: keep the app's sync server off the port a real Kura on this Mac uses.
        app.launchEnvironment["KURA_SYNC_BIND"] = "127.0.0.1:0"
        app.launchEnvironment["KURA_SAMPLE_DEVICES"] = "1"
        let library = name.contains("testEmptyLibrary") ? environment["KURA_EMPTY_LIBRARY"] : environment["KURA_SAMPLE_LIBRARY"]
        if let library { app.launchEnvironment["KURA_LIBRARY"] = library }
        if name.contains("testEditor") { app.launchEnvironment["KURA_OPEN_IMAGE"] = "This is fine" }
        if name.contains("testCameraOff") { app.launchEnvironment["KURA_SAMPLE_CAMERA"] = "off" }
        if name.contains("testCameraBlocked") { app.launchEnvironment["KURA_SAMPLE_CAMERA"] = "blocked" }
        app.launchArguments = ["-libraryLayout", name.contains("testSmallGrid") ? "small" : "large"]
        XCUIDevice.shared.appearance = .light
        app.launch()
    }

    private func attach(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func shot(_ name: String) {
        attach("\(name)-light")
        XCUIDevice.shared.appearance = .dark
        settle(0.6)
        attach("\(name)-dark")
        XCUIDevice.shared.appearance = .light
        settle(0.4)
    }

    private func settle(_ seconds: TimeInterval = 0.6) {
        Thread.sleep(forTimeInterval: seconds)
    }

    private func tap(_ label: String, in query: XCUIElementQuery? = nil, timeout: TimeInterval = 10) {
        let element = (query ?? app.buttons).matching(NSPredicate(format: "label == %@", label)).firstMatch
        XCTAssertTrue(element.waitForExistence(timeout: timeout), "no \(label)")
        element.tap()
    }

    private func tile(_ name: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label == %@", "tile-", name)).firstMatch
    }

    private var cell: XCUIElement { tile("Dancing banana") }

    private var still: XCUIElement { tile("This is fine") }

    func testEmptyLibrary() {
        let empty = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "No Images")).firstMatch
        XCTAssertTrue(empty.waitForExistence(timeout: 30))
        settle()
        shot("ios-library-empty")
    }

    func testSmallGrid() {
        XCTAssertTrue(cell.waitForExistence(timeout: 30), "the seeded library didn't show")
        settle(2)
        shot("ios-library-small")
    }

    func testRotation() {
        let first = app.scrollViews.firstMatch.buttons.firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 30), "the seeded library didn't show")
        for (n, turn) in [UIDeviceOrientation.landscapeLeft, .portrait, .landscapeRight, .portrait].enumerated() {
            XCUIDevice.shared.orientation = turn
            settle(2)
            XCTAssertTrue(app.scrollViews.firstMatch.buttons.firstMatch.exists, "no tiles after turn \(n + 1)")
        }
    }

    func testKeyboardFollowsScroll() {
        XCTAssertTrue(app.scrollViews.firstMatch.buttons.firstMatch.waitForExistence(timeout: 30), "the seeded library didn't show")
        let search = app.searchFields["Search"]
        search.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "no keyboard")
        settle(1)
        XCTAssertLessThan(search.frame.maxY, app.keyboards.firstMatch.frame.minY + 1, "the search bar is under the keyboard")
        let screen = { (y: CGFloat) in self.app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: y)) }
        screen(0.45).press(forDuration: 0.01, thenDragTo: screen(0.15), withVelocity: .slow, thenHoldForDuration: 0.1)
        settle(1)
        XCTAssertTrue(app.keyboards.firstMatch.exists, "scrolling the grid put the keyboard away")
        screen(0.15).press(forDuration: 0.01, thenDragTo: screen(0.98), withVelocity: 300, thenHoldForDuration: 0.1)
        settle(1)
        XCTAssertFalse(app.keyboards.firstMatch.exists, "dragging down didn't put the keyboard away")
        XCTAssertGreaterThan(search.frame.minY, app.frame.height * 0.85, "the search bar didn't return to the bottom")
    }

    func testScreens() {
        if !cell.waitForExistence(timeout: 30) {
            attach("ios-library-missing")
            XCTFail("the seeded library didn't show: \(app.debugDescription)")
            return
        }
        settle(2)
        shot("ios-library")

        UIPasteboard.general.items = []
        cell.tap()
        let copied = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Copied")).firstMatch
        XCTAssertTrue(copied.waitForExistence(timeout: 5), "tapping a picture showed no Copied notice")
        XCTAssertTrue(UIPasteboard.general.hasImages, "tapping a picture put no image on the clipboard")
        _ = copied.waitForNonExistence(timeout: 5)

        tap("Settings")
        settle(1)
        shot("ios-settings")
        app.swipeUp()
        settle()
        shot("ios-settings-scrolled")
        app.swipeDown()
        tap("Add Device")
        settle(1)
        shot("ios-add-device")
        tap("Enter Code")
        settle(1)
        shot("ios-add-device-code")

        let pair = app.buttons["Pair"]
        let code = app.textFields["Code"]
        XCTAssertFalse(pair.isEnabled, "Pair is on with nothing entered")
        app.textFields["Address"].tap()
        app.textFields["Address"].typeText("studio-mac.local\n")
        code.typeText("12345")
        XCTAssertFalse(pair.isEnabled, "Pair is on with five digits")
        code.typeText("67")
        XCTAssertEqual(code.value as? String, "123456", "the code field took more than six digits")
        XCTAssertTrue(pair.isEnabled, "Pair is off with an address and six digits")
    }

    func testRenameDevice() {
        tap("Settings")
        let studio = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Studio Mac")).firstMatch
        XCTAssertTrue(studio.waitForExistence(timeout: 10), "the sample devices didn't show")
        studio.tap()
        let name = app.textFields["Name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5), "the device page has no name field")
        name.tap()
        name.typeText("Render ")
        settle()
        XCTAssertEqual(name.value as? String, "Render ", "the saved name took back the trailing space being typed")
        name.typeText("Box\n")
        settle()
        shot("ios-device-page")
        back(from: "Render Box")
        let renamed = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Render Box")).firstMatch
        XCTAssertTrue(renamed.waitForExistence(timeout: 5), "the list still shows the device's own name")

        renamed.tap()
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap()
        name.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "Render Box".count) + "\n")
        back(from: "Studio Mac")
        XCTAssertTrue(studio.waitForExistence(timeout: 5), "clearing the name didn't bring back the device's own")

        studio.tap()
        let icon = app.buttons["Choose Device Icon"]
        XCTAssertTrue(icon.waitForExistence(timeout: 5), "the device page has no icon button")
        XCTAssertEqual(icon.value as? String, "Automatic")
        chooseIcon("Server", on: icon)
        back(from: "Studio Mac")
        studio.tap()
        XCTAssertTrue(icon.waitForExistence(timeout: 5))
        XCTAssertEqual(icon.value as? String, "Server", "the icon didn't stay saved")
        chooseIcon("Automatic", on: icon)
        back(from: "Studio Mac")
    }

    func testPairAgain() {
        tap("Settings")
        let device = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "alexs-ipad")).firstMatch
        XCTAssertTrue(device.waitForExistence(timeout: 10), "the sample devices have none to pair again")
        device.tap()
        let nameFields = app.textFields.matching(identifier: "Name")
        let iconButtons = app.buttons.matching(identifier: "Choose Device Icon")
        XCTAssertTrue(nameFields.firstMatch.waitForExistence(timeout: 5), "the device page has no name field")
        let (names, icons) = (nameFields.count, iconButtons.count)
        tap("Pair")
        let code = app.textFields["Code"]
        XCTAssertTrue(code.waitForExistence(timeout: 10), "pairing again didn't ask for the code")
        settle(1)
        XCTAssertTrue(app.staticTexts["Pairing again with alexs-ipad"].exists, "the sheet doesn't name the device")
        XCTAssertFalse(app.textFields["Address"].exists, "pairing again asks for an address")
        XCTAssertEqual(nameFields.count, names, "pairing again shows a Name field")
        XCTAssertEqual(iconButtons.count, icons, "pairing again shows an icon button")
        XCTAssertEqual(code.value(forKey: "hasKeyboardFocus") as? Bool, true, "the code field isn't focused")
        guard let pair = app.buttons.matching(identifier: "Pair").allElementsBoundByIndex.first(where: \.isHittable) else {
            return XCTFail("no Pair button to reach")
        }
        XCTAssertFalse(pair.isEnabled, "Pair is on with no code")
        code.typeText("12345")
        XCTAssertFalse(pair.isEnabled, "Pair is on with five digits")
        code.typeText("6")
        XCTAssertTrue(pair.isEnabled, "Pair is off with six digits")
    }

    func testCameraOffHelp() {
        checkWithheldCamera { [self.app.buttons["Allow Camera"]] }
    }

    func testCameraBlockedHelp() {
        checkWithheldCamera { [self.app.staticTexts["The camera isn't available to Kura on this iPhone."], self.app.buttons["Enter Code Instead"]] }
    }

    /// The camera is dropped at accessibility sizes, and the status and hint scroll below where it was.
    private func checkWithheldCamera(help: () -> [XCUIElement]) {
        for large in [false, true] {
            if large {
                app.terminate()
                app.launchArguments += ["-UIPreferredContentSizeCategoryName", UIContentSizeCategory.accessibilityExtraExtraExtraLarge.rawValue]
                app.launch()
            }
            let size = large ? "at an accessibility text size" : "at the normal text size"
            tap("Settings")
            tap("Add Device")
            for element in help() {
                XCTAssertTrue(element.waitForExistence(timeout: 10), "no camera help \(size): \(element)")
                XCTAssertTrue(element.isHittable, "the camera help is out of reach \(size): \(element)")
            }
            let hint = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Scan the code from")).firstMatch
            XCTAssertTrue(hint.exists, "no hint under the camera help \(size)")
        }
    }

    private func chooseIcon(_ title: String, on icon: XCUIElement) {
        icon.tap()
        tap(title)
        XCTAssertEqual(icon.value as? String, title, "choosing \(title) didn't change the icon")
    }

    /// The library's bar sits under the Settings sheet, so match the page's own.
    private func back(from title: String) {
        let bar = app.navigationBars[title]
        XCTAssertTrue(bar.waitForExistence(timeout: 5), "the page isn't titled \(title)")
        bar.buttons.element(boundBy: 0).tap()
        settle(0.8)
    }

    /// Opened by KURA_OPEN_IMAGE rather than from the touch-and-hold menu: XCTest waits 60 s before every action while
    /// that menu is open, because the menu never reports its animations finished.
    func testEditor() {
        XCTAssertTrue(app.buttons["Close"].waitForExistence(timeout: 30), "the editor didn't open")
        settle(1)
        shot("ios-image-editor")
        app.swipeUp()
        settle()
        shot("ios-image-editor-scrolled")
        tap("Close")
        XCTAssertTrue(still.waitForExistence(timeout: 5), "closing the editor didn't go back to the library")
    }
}
