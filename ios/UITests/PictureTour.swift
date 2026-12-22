import UIKit
import XCTest

final class PictureTour: KuraTestCase {
    func testScreens() throws {
        try launch(opening: "This is fine")
        let name = app.textFields["Name"]
        XCTAssertTrue(name.waitForExistence(timeout: 30))
        picture("image")
        tap(app.textFields["Add Tag"])
        picture("image-typing")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)).press(forDuration: 0.01, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.98)), withVelocity: .fast, thenHoldForDuration: 0.1)
        eventually("the card closes") { !name.exists }
        picture("library")
    }

    func testSettings() throws {
        try launch()
        tap(app.buttons["Settings"])
        picture("settings")
        tap(app.buttons["Devices"])
        picture("devices")
        tap(device("Alex's MacBook Pro"))
        picture("device-page-synced")
        goBack(from: "Alex's MacBook Pro")
        tap(device("Studio Mac"))
        picture("device-page")
        tap(app.buttons["Choose Device Icon"])
        picture("device-icons")
        tap(app.buttons["Automatic"])
        goBack(from: "Studio Mac")
        goBack(from: "Devices")

        picturePairing()
    }

    private func picturePairing() {
        tap(app.buttons["Pair"])
        eventually("the camera") { app.buttons["Camera"].exists }
        picture("pair-scan")
        tap(app.buttons["Set Up Manually"])
        picture("pair-manual")
        tap(app.textFields["Address"])
        app.textFields["Address"].typeText("offline")
        picture("pair-manual-typing")
        tap(app.buttons["Pair Device"])
        eventually("the problem") { text(startingWith: "Can't Reach").exists }
        picture("pair-problem")
        tap(app.buttons["Scan QR Code"])
        tap(app.buttons["Camera"])
        eventually("the paired device") { text(startingWith: "Gaming PC").exists }
        Thread.sleep(forTimeInterval: 2)
        picture("pair-done")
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
        Thread.sleep(forTimeInterval: 1)
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "ios-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
