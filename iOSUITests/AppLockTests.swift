import XCTest

/// The optional app lock, locked by the fixture (no Face ID is asked for
/// real: the simulator has no passcode). The cover hides the stream and
/// takes every touch.
final class AppLockTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testTheCoverHidesTheMacAndTakesEveryTouch() {
        let app = XCUIApplication()
        app.launchEnvironment["MEOW_UITEST_RECEIVER_CHROME"] = "1"
        app.launchEnvironment["MEOW_UITEST_APPLOCK"] = "1"
        app.launch()
        defer { app.terminate() }

        let cover = app.descendants(matching: .any).matching(identifier: "appLockCover").firstMatch
        XCTAssertTrue(cover.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Moonlid is locked"].exists)
        XCTAssertTrue(app.buttons["appLockUnlock"].waitForExistence(timeout: 5))
        let menu = app.buttons["receiverChromeFixtureMenu"]
        XCTAssertFalse(menu.exists && menu.isHittable, "nothing of the session can be touched under the cover")
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "app-lock-cover"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
