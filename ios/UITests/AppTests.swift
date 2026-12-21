import UIKit
import XCTest

final class AppTests: KuraTestCase {
    func testUsingTheApp() throws {
        try launch(opening: "This is fine")

        step("Close the image editor") {
            eventually("the editor shows the image's name", within: 30) {
                app.buttons["Close"].exists && app.textFields["Name"].value as? String == "This is fine"
            }
            tap(app.buttons["Close"])
            eventually("the editor closes") { !app.buttons["Close"].exists }
        }
        step("Copy an image from the library") {
            UIPasteboard.general.items = []
            tap(images["Dancing banana"])
            eventually("a Copied notice") { text(startingWith: "Copied").exists }
            XCTAssertTrue(UIPasteboard.general.hasImages, "no image on the clipboard")
        }
        step("Open Devices from Settings") {
            tap(app.buttons["Settings"])
            eventually("Settings ends with the version") { app.staticTexts["About"].exists }
            tap(app.buttons["Devices"])
            eventually("the paired devices") { app.navigationBars["Devices"].exists && device("Studio Mac").exists }
            XCTAssertFalse(app.textFields["Address"].exists, "Devices asks for an address")
        }
        step("Name a device") {
            tap(device("Studio Mac"))
            let name = app.textFields["Name"]
            tap(name)
            name.typeText("Render ")
            eventually("the page takes the name typed so far") { app.navigationBars["Render"].exists }
            XCTAssertEqual(name.value as? String, "Render ", "saving the name took back the space being typed")
            name.typeText("Box\n")
            goBack(from: "Render Box")
            eventually("the list shows the chosen name") { device("Render Box").exists }
        }
        step("Clear the name") {
            tap(device("Render Box"))
            let name = app.textFields["Name"]
            tap(name)
            name.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "Render Box".count) + "\n")
            goBack(from: "Studio Mac")
            eventually("the list shows the device's own name again") { device("Studio Mac").exists }
        }
        step("Choose an icon, then go back to Automatic") {
            let icon = app.buttons["Choose Device Icon"]
            tap(device("Studio Mac"))
            eventually("an automatic icon") { icon.exists && icon.value as? String == "Automatic" }
            choose("Server", on: icon)
            goBack(from: "Studio Mac")
            tap(device("Studio Mac"))
            eventually("the chosen icon stays") { icon.exists && icon.value as? String == "Server" }
            choose("Automatic", on: icon)
            goBack(from: "Studio Mac")
            goBack(from: "Devices")
        }
        step("Open Pair, then its QR code page") {
            tap(app.buttons["Pair"])
            eventually("both ways to pair") { app.buttons["Set Up Manually"].exists && app.buttons["Pair via QR Code"].exists }
            XCTAssertFalse(app.textFields.firstMatch.exists, "Pair asks for typing before manual setup was chosen")
            tap(app.buttons["Pair via QR Code"])
            eventually("what to scan") {
                app.navigationBars["Pair via QR Code"].exists && text(startingWith: "Scan the QR code from").exists
            }
            XCTAssertFalse(app.textFields.firstMatch.exists, "scanning asks for typing")
            goBack(from: "Pair via QR Code")
        }
        step("Set up a device manually") {
            tap(app.buttons["Set Up Manually"])
            let address = app.textFields["Address"], connect = app.buttons["Connect"]
            eventually("Address, Name and Connect") { address.exists && app.textFields["Name"].exists && connect.exists }
            XCTAssertFalse(connect.isEnabled, "Connect works without an address")
            tap(address)
            address.typeText("laptop")
            eventually("Connect works once there is an address") { connect.isEnabled }
        }
    }

    func testKeyboardAndRotation() throws {
        try launch()
        let search = app.searchFields["Search"], keyboard = app.keyboards.firstMatch, first = images.firstMatch
        eventually("the library", within: 30) { first.exists && first.isHittable }

        step("The keyboard stays while the images scroll, and dragging down puts it away") {
            tap(search)
            eventually("the search bar sits above the keyboard") { keyboard.exists && search.frame.maxY <= keyboard.frame.minY + 1 }
            let before = first.frame.minY
            drag(from: 0.45, to: 0.15, velocity: .slow)
            eventually("the images scroll") { !first.exists || first.frame.minY < before - 50 }
            XCTAssertTrue(keyboard.exists, "scrolling the images put the keyboard away")
            drag(from: 0.15, to: 0.98, velocity: 300)
            eventually("the keyboard goes away") { !keyboard.exists }
            eventually("the search bar returns to the bottom") { search.frame.minY > app.frame.height * 0.85 }
        }
        step("The images fill the screen after every turn") {
            for turn in [UIDeviceOrientation.landscapeLeft, .portrait, .landscapeRight, .portrait] {
                XCUIDevice.shared.orientation = turn
                eventually("images from edge to edge") {
                    let screen = app.frame, shown = images.allElementsBoundByIndex.map(\.frame)
                    return (screen.width > screen.height) == turn.isLandscape
                        && shown.contains { $0.minX < screen.width * 0.15 }
                        && shown.contains { $0.maxX > screen.width * 0.85 }
                }
            }
        }
    }

    func testEmptyLibrary() throws {
        try launch(.empty)
        eventually("No Images Yet", within: 30) { app.staticTexts["No Images Yet"].exists }
    }

    func testCameraTurnedOff() throws {
        try checkPairing(without: .turnedOff) { app.buttons["Allow Camera"] }
    }

    func testCameraBlocked() throws {
        try checkPairing(without: .blocked) { text(startingWith: "The camera isn't available to Kura") }
    }

    private func checkPairing(without camera: WithheldCamera, offers help: () -> XCUIElement) throws {
        for largestText in [false, true] {
            try launch(.empty, without: camera, largestText: largestText)
            step(largestText ? "At the largest text size" : "At the normal text size") {
                tap(app.buttons["Settings"])
                tap(app.buttons["Pair"])
                tap(app.buttons["Pair via QR Code"])
                eventually("help that is within reach") { help().exists && help().isHittable }
                XCTAssertTrue(text(startingWith: "Scan the QR code from").exists, "no hint under the help")
            }
        }
    }

    private func step(_ name: String, _ actions: () -> Void) {
        XCTContext.runActivity(named: name) { _ in actions() }
    }

    private func choose(_ title: String, on icon: XCUIElement) {
        tap(icon)
        tap(app.buttons[title])
        eventually("the icon is \(title)") { icon.value as? String == title }
    }

    private func drag(from start: CGFloat, to end: CGFloat, velocity: XCUIGestureVelocity) {
        let screen = { (y: CGFloat) in self.app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: y)) }
        screen(start).press(forDuration: 0.01, thenDragTo: screen(end), withVelocity: velocity, thenHoldForDuration: 0.1)
    }
}
