import XCTest

/// The one-hold Talk button on the stream, with a simulated Skydive-speaking
/// Mac (no Mac, no microphone: the button is never pressed here).
final class TalkThumbTests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testThumbSitsLowerTrailingInPortrait() {
        checkThumb(in: .portrait)
    }

    @MainActor
    func testThumbSitsLowerTrailingInLandscape() {
        checkThumb(in: .landscapeLeft)
    }

    /// The Mac couldn't confirm Skydive off and holds its virtual microphone: the
    /// phone says so and offers Retry Mute and Restore Mac Mic, the latter only
    /// behind a warning. Nothing reaches a Mac here (the fixture has none).
    @MainActor
    func testHeldSkydiveOffersRetryAndAWarnedRestore() {
        let app = XCUIApplication()
        app.launchEnvironment["MEOW_UITEST_RECEIVER_CHROME"] = "1"
        app.launchEnvironment["MEOW_UITEST_TALK"] = "1"
        app.launchEnvironment["MEOW_UITEST_TALK_HELD"] = "1"
        app.launch()
        defer { app.terminate() }
        let line = app.staticTexts["skydive.talkLine"]
        XCTAssertTrue(line.waitForExistence(timeout: 10), "the tray opens on the held line")
        XCTAssertTrue(line.label.contains("Phone muted · Check Skydive"), line.label)
        let retry = app.buttons["skydive.retryMute"]
        let restore = app.buttons["skydive.restoreMacMic"]
        XCTAssertTrue(retry.waitForExistence(timeout: 3))
        XCTAssertTrue(restore.exists)
        XCTAssertFalse(app.buttons["skydive.checkMic"].exists, "recovery replaces the read-only check")

        restore.tap()
        // Restore asks first: the warning and its own confirm button (an action sheet, or a
        // popover from the button, where tapping outside cancels).
        let dialog = app.sheets["Restore the Mac microphone?"]
        XCTAssertTrue(dialog.waitForExistence(timeout: 3), "Restore asks first")
        XCTAssertTrue(dialog.buttons["Restore Mac Mic"].exists)
        XCTAssertTrue(dialog.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "could hear the room")).firstMatch.exists)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "talk-held-restore-warning"
        shot.lifetime = .keepAlways
        add(shot)
        let keep = app.buttons["Keep It Muted"]
        if keep.exists {
            keep.tap()
        } else {
            app.otherElements["PopoverDismissRegion"].firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08)).tap()
        }
        XCTAssertTrue(waitUntil { !dialog.exists }, "cancelling closes the warning")
        XCTAssertTrue(retry.exists && restore.exists, "cancelling keeps both choices")
    }

    @MainActor
    private func checkThumb(in orientation: UIDeviceOrientation) {
        XCUIDevice.shared.orientation = orientation
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = XCUIApplication()
        app.launchEnvironment["MEOW_UITEST_RECEIVER_CHROME"] = "1"
        app.launchEnvironment["MEOW_UITEST_TALK"] = "1"
        app.launch()
        defer { app.terminate() }
        let menu = app.buttons["receiverChromeFixtureMenu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        XCUIDevice.shared.orientation = orientation
        let window = app.receiverWindow
        #if targetEnvironment(simulator)
        // The simulator doesn't always rotate: the fixture can lay out landscape itself.
        if orientation.isLandscape, !waitUntil(2, { window.frame.width > window.frame.height }) {
            app.terminate()
            app.launchEnvironment["MEOW_UITEST_RECEIVER_LANDSCAPE"] = orientation == .landscapeLeft ? "leading" : "trailing"
            app.launch()
            XCTAssertTrue(menu.waitForExistence(timeout: 10))
        }
        #endif
        let picture = app.descendants(matching: .any)["Mac screen"].firstMatch
        XCTAssertTrue(picture.waitForExistence(timeout: 3))
        XCTAssertTrue(waitUntil {
            let bounds = picture.frame
            return !bounds.isEmpty && (bounds.width > bounds.height) == orientation.isLandscape
        }, "The receiver did not lay out in orientation \(orientation.rawValue)")

        let thumb = app.buttons["talkThumb"]
        XCTAssertTrue(thumb.waitForExistence(timeout: 5), "the Talk button shows once the Mac speaks Skydive")
        XCTAssertTrue(waitUntil { thumb.isHittable }, "the Talk button is on screen and can be touched")
        let screen = window.frame
        let frame = thumb.frame
        XCTAssertEqual(frame.width, 52, accuracy: 6)
        XCTAssertEqual(frame.height, 52, accuracy: 6)
        XCTAssertGreaterThan(frame.midX, screen.midX, "trailing side")
        XCTAssertGreaterThan(frame.midY, screen.midY, "lower half")
        XCTAssertTrue(screen.contains(frame), "fully on screen")
        XCTAssertEqual(thumb.label, "Talk")

        // Clear of the other controls on the stream.
        for id in ["receiverChromeFixtureMenu", "receiverSettingsButton", "keyboardButton"] {
            let other = app.buttons[id]
            if other.exists { XCTAssertFalse(other.frame.intersects(frame), "\(id) overlaps the Talk button") }
        }

        // The whole screen: an app-only capture comes out black in the simulated landscape.
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "talk-thumb-\(orientation.isLandscape ? "landscape" : "portrait")"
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
