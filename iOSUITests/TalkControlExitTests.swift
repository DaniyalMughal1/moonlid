import XCTest

/// The one-hold Talk button through a whole Control round trip, with a
/// simulated Mac that answers Request Control and Turn Off (no Mac, no
/// microphone: the first hold's permission prompt is answered Don't Allow, so
/// nothing is ever recorded). The same button stays mounted and touchable in
/// View Only, while requesting, in Control and after Exit Control, and leaving
/// Control keeps the stream.
final class TalkControlExitTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor
    func testMicStaysThroughControlAndExitControlKeepsTheStream() {
        let app = XCUIApplication()
        app.launchEnvironment["MEOW_UITEST_RECEIVER_CHROME"] = "1"
        app.launchEnvironment["MEOW_UITEST_TALK"] = "1"
        app.launchEnvironment["MEOW_UITEST_VIEW_ONLY"] = "1"
        app.launch()
        defer { app.terminate() }
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

        let picture = app.descendants(matching: .any)["Mac screen"].firstMatch
        XCTAssertTrue(picture.waitForExistence(timeout: 10))
        let thumb = app.buttons["talkThumb"]
        XCTAssertTrue(thumb.waitForExistence(timeout: 5), "the Talk button shows in View Only")
        XCTAssertTrue(waitUntil { thumb.isHittable })

        // View Only: the Request Control prompt and the mic are both reachable, apart.
        let prompt = app.buttons.matching(NSPredicate(format: "label == %@ AND identifier != %@",
                                                      "Request Control", "controlChipRequest")).firstMatch
        XCTAssertTrue(prompt.waitForExistence(timeout: 5), "View Only offers Request Control")
        XCTAssertFalse(prompt.frame.intersects(thumb.frame), "the prompt and the mic don't overlap")
        assertStatusClear(app, of: prompt)
        attach("talk-control-view-only")

        hold(thumb, app: app, springboard: springboard)
        XCTAssertTrue(thumb.exists && thumb.isHittable, "the mic stays after a hold in View Only")
        XCTAssertTrue(prompt.exists, "a hold doesn't take the prompt away")

        // Request Control: the mic stays mounted while requesting and once allowed.
        prompt.tap()
        XCTAssertTrue(thumb.exists, "the mic stays while Control is requested")
        let exit = app.buttons["exitControl"]
        XCTAssertTrue(exit.waitForExistence(timeout: 5), "Control shows Exit Control beside the controls")
        XCTAssertTrue(waitUntil { thumb.exists && thumb.isHittable }, "the mic stays mounted in Control")
        let window = app.receiverWindow.frame
        XCTAssertTrue(window.contains(thumb.frame), "fully on screen in Control")
        XCTAssertFalse(exit.frame.intersects(thumb.frame), "Exit Control and the mic don't overlap")
        for id in ["receiverChromeFixtureMenu", "receiverSettingsButton", "keyboardButton"] {
            let other = app.buttons[id]
            if other.exists {
                XCTAssertFalse(other.frame.intersects(thumb.frame), "\(id) overlaps the Talk button")
                XCTAssertFalse(other.frame.intersects(exit.frame), "\(id) overlaps Exit Control")
            }
        }
        attach("talk-control-allowed")
        let controlSlot = thumb.frame

        hold(thumb, app: app, springboard: springboard)
        XCTAssertTrue(thumb.exists && thumb.isHittable, "the mic stays after a hold in Control")
        XCTAssertTrue(exit.exists, "a hold doesn't leave Control")

        // Exit Control: back to View Only, the stream and the mic stay, Request Control is one tap away.
        exit.tap()
        let again = app.buttons["controlChipRequest"]
        XCTAssertTrue(again.waitForExistence(timeout: 5), "Request Control is easy to find again after leaving")
        XCTAssertFalse(exit.exists)
        XCTAssertTrue(picture.exists, "leaving Control keeps the stream")
        XCTAssertTrue(app.buttons["receiverChromeFixtureMenu"].exists, "the session is still up")
        XCTAssertTrue(thumb.exists && thumb.isHittable, "the mic stays after Exit Control")
        XCTAssertEqual(thumb.frame, controlSlot, "the mic doesn't move back and forth with Control")
        attach("talk-control-exited")

        hold(thumb, app: app, springboard: springboard)
        XCTAssertTrue(thumb.exists && thumb.isHittable)

        // And back into Control from the same place.
        again.tap()
        XCTAssertTrue(exit.waitForExistence(timeout: 5), "Request Control from the chip gets Control back")
        XCTAssertTrue(thumb.exists && thumb.isHittable)
        XCTAssertEqual(thumb.frame, controlSlot)
    }

    /// A short tap (under the hold threshold) says how to use it.
    @MainActor
    func testAShortTapSaysHoldToTalk() {
        let app = XCUIApplication()
        app.launchEnvironment["MEOW_UITEST_RECEIVER_CHROME"] = "1"
        app.launchEnvironment["MEOW_UITEST_TALK"] = "1"
        app.launch()
        defer { app.terminate() }
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let thumb = app.buttons["talkThumb"]
        XCTAssertTrue(thumb.waitForExistence(timeout: 10))
        XCTAssertTrue(waitUntil { thumb.isHittable })
        thumb.tap()
        dismissMicPrompt(springboard)
        let status = app.staticTexts["talkThumbStatus"]
        // The line is hidden from VoiceOver (the button's value says it), so look it up by text too.
        let line = app.staticTexts.matching(NSPredicate(format: "label == %@", "Hold to talk")).firstMatch
        XCTAssertTrue(waitUntil(3) { (status.exists && status.label == "Hold to talk") || line.exists
                                     || thumb.value as? String == "Hold to talk" },
                      "a quick tap says Hold to talk")
    }

    // MARK: Helpers

    @MainActor
    private func hold(_ thumb: XCUIElement, app: XCUIApplication, springboard: XCUIApplication) {
        thumb.press(forDuration: 1.0)
        dismissMicPrompt(springboard)
        XCTAssertTrue(waitUntil(3) { thumb.exists }, "the hold ended with the mic still mounted")
    }

    /// The first hold asks for the microphone: answer Don't Allow, so the test never records.
    @MainActor
    private func dismissMicPrompt(_ springboard: XCUIApplication) {
        let alert = springboard.alerts.firstMatch
        guard alert.waitForExistence(timeout: 2) else { return }
        let deny = alert.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Don")).firstMatch
        if deny.exists { deny.tap() }
        XCTAssertTrue(waitUntil(3) { !alert.exists }, "the microphone prompt closed")
    }

    @MainActor
    private func assertStatusClear(_ app: XCUIApplication, of other: XCUIElement) {
        let status = app.staticTexts["talkThumbStatus"]
        if status.exists { XCTAssertFalse(status.frame.intersects(other.frame), "the mic's status covers \(other)") }
    }

    @MainActor
    private func attach(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return condition()
    }
}
