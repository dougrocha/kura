import UIKit
import XCTest

final class AppTests: KuraTestCase {
    func testUsingTheApp() throws {
        try launch(opening: "This is fine")

        step("Tag the open image, then take the tag off again") {
            eventually("the card shows the image's name", within: 30) {
                app.textFields["Name"].exists && app.textFields["Name"].value as? String == "This is fine"
            }
            tap(app.textFields["Add Tag"])
            app.textFields["Add Tag"].typeText("mood\n")
            tap(app.buttons["mood"])
            tap(app.buttons["Remove Tag"])
            eventually("the tag is gone") { !app.buttons["mood"].exists }
        }
        step("Rename it and swipe the card away") {
            let name = app.textFields["Name"]
            tapEnd(of: name)
            name.typeText(" again")
            swipeAway(from: 0.35, name)
            eventually("the library shows the new name") { images["This is fine again"].exists }
        }
        step("Copy an image from the library") {
            UIPasteboard.general.items = []
            tap(images["This is fine again"])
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
        }
        step("Start pairing from Devices, then go back to Settings") {
            tap(app.buttons["Pair"])
            eventually("the pairing card") { app.staticTexts["Scan QR Code"].exists }
            swipeAway(from: 0.6, app.staticTexts["Scan QR Code"])
            goBack(from: "Devices")
        }
        step("Pair by scanning") {
            tap(app.buttons["Pair"])
            eventually("the camera, and the way to type instead") {
                app.staticTexts["Scan QR Code"].exists && app.buttons["Set Up Manually"].exists
            }
            XCTAssertFalse(app.textFields.firstMatch.exists, "scanning asks for typing")
            tap(app.buttons["Camera"])
            eventually("the paired device") { text(startingWith: "Gaming PC").label.contains("Paired") }
            swipePairedCardAway()
        }
        step("Pair by typing an address") {
            tap(app.buttons["Pair"])
            tap(app.buttons["Set Up Manually"])
            let address = app.textFields["Address"], pair = app.buttons["Pair Device"]
            tap(pair)
            eventually("Pair without an address asks for one") { app.keyboards.firstMatch.exists }
            address.typeText("offline\n")
            eventually("why it didn't pair") { text(startingWith: "Can't Reach").exists }
            XCTAssertEqual(address.value as? String, "offline", "the typed address is gone")
            tap(app.textFields["Name"])
            app.textFields["Name"].typeText("Attic")
            choose("Server", on: app.buttons["Choose Device Icon"])
            tap(address)
            address.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "offline".count) + "attic")
            tap(pair)
            eventually("the paired device under its chosen name") { text(startingWith: "Attic").label.contains("Paired") }
            swipePairedCardAway()
        }
    }

    func testKeyboardAndRotation() throws {
        try launch()
        let search = app.searchFields.firstMatch, keyboard = app.keyboards.firstMatch, first = images.firstMatch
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
        step("Every image keeps its own shape, two side by side with even gaps") {
            for (name, shape) in ["Galaxy brain": 800.0 / 500, "Distracted boyfriend": 500.0 / 700, "Doge": 600.0 / 800] {
                eventually("\(name) in its own shape") {
                    images[name].exists && abs(images[name].frame.width / images[name].frame.height - shape) < 0.02
                }
                let frame = images[name].frame
                XCTAssertEqual(frame.width / frame.height, shape, accuracy: 0.02, "\(name) is cropped")
            }
            let newestFirst = ["Dancing banana", "Cat typing", "Surprised pikachu", "Success kid", "Stonks", "Monkey puppet"].map { images[$0].frame.minY }
            XCTAssertEqual(newestFirst, newestFirst.sorted(), "an image is above a newer one")
            let columns = Dictionary(grouping: images.allElementsBoundByIndex.map(\.frame).sorted { $0.minY < $1.minY }, by: \.minX)
            XCTAssertEqual(columns.count, 2)
            if let left = columns.values.map({ $0[0] }).min(by: { $0.minX < $1.minX }), let right = columns.keys.max() {
                XCTAssertEqual(right - left.maxX, 8, accuracy: 0.5)
            }
            for column in columns.values {
                for (above, below) in zip(column, column.dropFirst()) { XCTAssertEqual(below.minY - above.maxY, 8, accuracy: 0.5) }
            }
        }
        step("The images fill the screen after every turn") {
            for turn in [UIDeviceOrientation.landscapeLeft, .portrait, .landscapeRight, .portrait] {
                XCUIDevice.shared.orientation = turn
                eventually("the screen turns") { (app.frame.width > app.frame.height) == turn.isLandscape }
                eventually("images from edge to edge") {
                    let screen = app.frame, shown = images.allElementsBoundByIndex.map(\.frame)
                    return shown.contains { $0.minX < screen.width * 0.15 }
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
                eventually("help that is within reach") { help().exists && help().isHittable }
                XCTAssertTrue(app.buttons["Set Up Manually"].exists, "no way to pair without the camera")
            }
        }
    }

    private func step(_ name: String, _ actions: () -> Void) {
        XCTContext.runActivity(named: name) { _ in actions() }
    }

    private func swipeAway(from start: CGFloat, _ card: XCUIElement) {
        drag(from: start, to: 0.98, velocity: .fast)
        eventually("swiping down closes the card") { !card.exists }
    }

    private func swipePairedCardAway() {
        eventually("the paired card is down to its final size") { app.buttons["Sheet Grabber"].frame.minY > app.frame.height * 0.65 }
        swipeAway(from: 0.78, text(containing: "Paired"))
    }

    private func text(containing part: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", part)).firstMatch
    }

    private func tapEnd(of field: XCUIElement) {
        eventually("\(field) can be tapped") { field.exists && field.isHittable }
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.99, dy: 0.5)).tap()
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
