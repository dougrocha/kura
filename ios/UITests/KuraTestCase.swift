import UIKit
import XCTest

@MainActor
class KuraTestCase: XCTestCase {
    enum Library: String {
        case samples = "KURA_SAMPLE_LIBRARY"
        case empty = "KURA_EMPTY_LIBRARY"
    }

    enum WithheldCamera: String {
        case turnedOff = "off"
        case blocked
    }

    let app = XCUIApplication()

    override func setUp() async throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    func launch(
        _ library: Library = .samples, opening image: String? = nil, without camera: WithheldCamera? = nil,
        largestText: Bool = false, grid: String = "large"
    ) throws {
        app.launchEnvironment = [
            "KURA_LIBRARY": try XCTUnwrap(ProcessInfo.processInfo.environment[library.rawValue], "run this with just ios-test"),
            "KURA_SYNC_BIND": "127.0.0.1:0",
            "KURA_SAMPLE_DEVICES": "1",
        ]
        app.launchEnvironment["KURA_OPEN_IMAGE"] = image
        app.launchEnvironment["KURA_SAMPLE_CAMERA"] = camera?.rawValue
        app.launchArguments = ["-libraryLayout", grid]
        if largestText {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", UIContentSizeCategory.accessibilityExtraExtraExtraLarge.rawValue]
        }
        app.launch()
    }

    func eventually(
        _ expected: String, within seconds: TimeInterval = 10,
        file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool
    ) {
        XCTAssertTrue(holds(within: seconds, condition), "never happened: \(expected)", file: file, line: line)
    }

    func holds(within seconds: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: seconds)
        while !condition() {
            if Date() > deadline { return false }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        return true
    }

    func tap(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let reachable = { element.exists && element.isHittable }
        var swipes = 0
        while !holds(within: 1, reachable), swipes < 6 {
            app.swipeUp()
            swipes += 1
        }
        eventually("\(element) can be tapped", file: file, line: line, reachable)
        element.tap()
    }

    func goBack(from title: String, file: StaticString = #filePath, line: UInt = #line) {
        tap(app.navigationBars[title].buttons.firstMatch, file: file, line: line)
        eventually("\(title) closes", file: file, line: line) { !app.navigationBars[title].exists }
    }

    func text(startingWith start: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", start)).firstMatch
    }

    func device(_ name: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
    }

    var images: XCUIElementQuery {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tile-'"))
    }
}
