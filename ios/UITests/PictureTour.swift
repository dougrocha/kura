import UIKit
import XCTest

final class PictureTour: KuraTestCase {
    func testScreens() throws {
        try launch(opening: "This is fine")
        XCTAssertTrue(app.buttons["Close"].waitForExistence(timeout: 30))
        picture("image-editor")
        app.swipeUp()
        picture("image-editor-scrolled")
        tap(app.buttons["Close"])
        picture("library")

        tap(app.buttons["Settings"])
        picture("settings")
        tap(app.buttons["Devices"])
        picture("devices")
        tap(device("Studio Mac"))
        picture("device-page")
        goBack(from: "Studio Mac")
        goBack(from: "Devices")

        tap(app.buttons["Pair"])
        picture("add-device")
        tap(app.buttons["Pair via QR Code"])
        picture("pair-scan")
        goBack(from: "Pair via QR Code")
        tap(app.buttons["Set Up Manually"])
        picture("pair-manual")
    }

    func testSmallGrid() throws {
        try launch(grid: "small")
        XCTAssertTrue(images.firstMatch.waitForExistence(timeout: 30))
        picture("library-small")
    }

    func testEmptyLibrary() throws {
        try launch(.empty)
        XCTAssertTrue(app.staticTexts["No Images Yet"].waitForExistence(timeout: 30))
        picture("library-empty")
    }

    private func picture(_ name: String) {
        for (look, appearance) in [("light", XCUIDevice.Appearance.light), ("dark", .dark)] {
            XCUIDevice.shared.appearance = appearance
            Thread.sleep(forTimeInterval: 1)
            let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            attachment.name = "ios-\(name)-\(look)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        XCUIDevice.shared.appearance = .light
    }
}
