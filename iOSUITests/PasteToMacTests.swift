import XCTest

/// Paste to Mac's review sheet, opened by the fixture with a pasted
/// two-line command (no Mac, no clipboard read). Nothing is typed here.
final class PasteToMacTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testMultilineTextIsReviewedBeforeAnythingIsTyped() {
        let app = XCUIApplication()
        app.launchEnvironment["MEOW_UITEST_RECEIVER_CHROME"] = "1"
        app.launchEnvironment["MEOW_UITEST_PASTE"] = "echo one\\necho two\\n"
        app.launch()
        defer { app.terminate() }

        let destination = app.descendants(matching: .any).matching(identifier: "pasteToMacDestination").firstMatch
        XCTAssertTrue(destination.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Nothing is pressed after it")).firstMatch.exists)
        let type = app.buttons["pasteToMacType"]
        XCTAssertTrue(type.exists)
        XCTAssertFalse(type.isEnabled, "two lines are never typed as is")
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'line breaks'")).firstMatch.exists)
        attach(app, "paste-review")

        app.buttons["pasteToMacOneLine"].tap()
        let text = app.textViews["pasteToMacText"]
        XCTAssertEqual(text.value as? String, "echo one echo two")
        XCTAssertFalse(app.buttons["pasteToMacOneLine"].exists, "nothing left to review")
        attach(app, "paste-one-line")

        app.buttons["pasteToMacCancel"].tap()
        XCTAssertTrue(destination.waitForNonExistence(timeout: 5))
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
