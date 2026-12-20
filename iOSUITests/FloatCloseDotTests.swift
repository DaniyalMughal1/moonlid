import XCTest
import UIKit

/// The selected float's close dot on an iPhone, in Demo Mode with the default Simple Controls:
/// it shows on the float a phone opens (no resizing first), beside a title pill that keeps clear
/// of it at any title length and text size, in both orientations. It goes while the float is
/// tucked and comes back with it, moves with the float, and a finger that starts on it and
/// drags never moves, resizes or arms anything.
final class FloatCloseDotTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
    }

    override func tearDown() {
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor
    func testTheDefaultPortraitFloatShowsItsCloseDot() throws {
        let float = try openFloat(orientation: .portrait)
        try assertCloseDot(on: float, "portrait")
    }

    @MainActor
    func testTheDefaultLandscapeFloatShowsItsCloseDot() throws {
        let float = try openFloat(orientation: .landscapeLeft)
        try assertCloseDot(on: float, "landscape")
    }

    /// A long title truncates in the pill instead of covering the corner.
    @MainActor
    func testALongTitleLeavesRoomForTheCloseDot() throws {
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            let float = try openFloat(orientation: orientation, environment: ["MEOW_UITEST_LONG_TITLES": "1"])
            let pill = try XCTUnwrap(pillFrame(of: float), "its title pill")
            XCTAssertLessThan(pill.width, float.frame.width, "a long title stays inside the float's width")
            try assertCloseDot(on: float, "long-title-\(orientation == .portrait ? "portrait" : "landscape")")
            app.terminate()
        }
    }

    /// Larger text makes the title taller, never wider than the room beside the close dot.
    @MainActor
    func testLargerTextLeavesRoomForTheCloseDot() throws {
        let float = try openFloat(orientation: .portrait, environment: ["MEOW_UITEST_LONG_TITLES": "1"],
                                  arguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"])
        try assertCloseDot(on: float, "larger-text")
    }

    /// Moved by its title, the dot comes along to the new corner. Thrown into an edge, the float
    /// and its dot go; brought back, the dot is on its corner again.
    @MainActor
    func testTheCloseDotFollowsAMoveAndATuck() throws {
        let float = try openFloat(orientation: .portrait)
        let title = try XCTUnwrap(floatTitle(float))
        let window = app.frame
        let pill = try XCTUnwrap(pillCentre(of: float), "its title pill")
        let before = float.frame
        let by = CGVector(dx: 0, dy: window.midY - before.midY > 0 ? 90 : -90)
        pill.press(forDuration: 0.05, thenDragTo: pill.withOffset(by), withVelocity: 300, thenHoldForDuration: 0.3)
        XCTAssertTrue(waitFor { abs(float.frame.minY - (before.minY + by.dy)) < 24 }, "moved: \(before) → \(float.frame)")
        try assertCloseDot(on: float, "after-move")

        let thrown = try XCTUnwrap(pillCentre(of: float))
        thrown.press(forDuration: 0.05, thenDragTo: thrown.withOffset(CGVector(dx: window.width * 0.45, dy: 0)),
                     withVelocity: 3000, thenHoldForDuration: 0)
        let handle = app.descendants(matching: .any).matching(identifier: "floatTuckHandle")
            .matching(NSPredicate(format: "label == %@", "Restore \(title)")).firstMatch
        XCTAssertTrue(handle.waitForExistence(timeout: 5), "tucked: its strip")
        XCTAssertTrue(closeDot.waitForNonExistence(timeout: 5), "no close dot while tucked")
        keep("tucked")
        handle.tap()
        let back = floatNamed(title)
        XCTAssertTrue(back.waitForExistence(timeout: 5), "back out of the edge")
        XCTAssertTrue(waitFor { !handle.exists })
        try assertCloseDot(on: back, "after-tuck")
    }

    /// A finger that lands on the dot and slides well off it cancels it: nothing moves, resizes
    /// or arms. (Within the system's tap tolerance, about 70 pt, a slide still counts as a tap and
    /// only arms it: closing still takes a second tap.)
    @MainActor
    func testDraggingFromTheCloseDotNeitherMovesNorArms() throws {
        let float = try openFloat(orientation: .portrait)
        try assertCloseDot(on: float, "before-drag")
        let before = float.frame
        let start = closeDot.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        for offset in [CGVector(dx: 140, dy: 0), CGVector(dx: 0, dy: 150), CGVector(dx: 110, dy: 110)] {
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(offset), withVelocity: 300, thenHoldForDuration: 0.2)
            XCTAssertTrue(float.exists, "still open after a drag \(offset) from its close dot")
            XCTAssertEqual(float.frame.origin.x, before.origin.x, accuracy: 1, "not moved by a drag \(offset)")
            XCTAssertEqual(float.frame.origin.y, before.origin.y, accuracy: 1, "not moved by a drag \(offset)")
            XCTAssertEqual(float.frame.width, before.width, accuracy: 1, "not resized by a drag \(offset)")
            XCTAssertEqual(float.frame.height, before.height, accuracy: 1, "not resized by a drag \(offset)")
            XCTAssertEqual(closeDot.label, "Close Floating Pane", "not armed by a drag \(offset)")
        }
        // Still a working close: two taps.
        closeDot.tap()
        XCTAssertEqual(closeDot.label, "Confirm Close Floating Pane")
        closeDot.tap()
        XCTAssertTrue(float.waitForNonExistence(timeout: 5))
    }

    // MARK: Checks

    private var closeDot: XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "floatQuickClose-")).firstMatch
    }

    /// The dot shows with a 44 pt target on the float's top-left corner, inside the window, and
    /// clear of the title pill's whole touch area (its title and ⋯).
    @MainActor
    private func assertCloseDot(on float: XCUIElement, _ name: String) throws {
        XCTAssertTrue(closeDot.waitForExistence(timeout: 5), "\(name): the close dot shows on \(float.frame)")
        let dot = closeDot.frame, f = float.frame
        // 44 pt; the corner's fractional offset leaves the reported size a rounding error short.
        XCTAssertGreaterThanOrEqual(dot.width, 44 - 1e-6, name)
        XCTAssertGreaterThanOrEqual(dot.height, 44 - 1e-6, name)
        XCTAssertEqual(dot.midX, f.minX + 3, accuracy: 4, "\(name): on the top-left corner of \(f)")
        XCTAssertEqual(dot.midY, f.minY + 3, accuracy: 4, "\(name): on the top-left corner of \(f)")
        XCTAssertTrue(app.frame.contains(CGRect(x: dot.midX - 12, y: dot.midY - 12, width: 24, height: 24)),
                      "\(name): its dot is on screen")
        let pill = try XCTUnwrap(pillFrame(of: float), "\(name): its title pill")
        XCTAssertFalse(dot.intersects(pill), "\(name): close \(dot) clear of the title pill \(pill)")
        XCTAssertTrue(closeDot.isHittable, "\(name): reachable")
        keep(name)
    }

    // MARK: Demo

    @MainActor
    private func openFloat(orientation: UIDeviceOrientation, environment: [String: String] = [:],
                           arguments: [String] = []) throws -> XCUIElement {
        XCUIDevice.shared.orientation = orientation
        app = XCUIApplication()
        app.launchEnvironment.merge(environment) { $1 }
        app.launchArguments += arguments
        app.launch()
        if app.buttons["Close"].waitForExistence(timeout: 3) { app.buttons["Close"].tap() }
        let explore = app.buttons["exploreDemo"]
        XCTAssertTrue(explore.waitForExistence(timeout: 8), "the home screen's Try the Demo")
        // The demo button can sit below the fold in iPhone landscape or at larger text sizes.
        for _ in 0..<6 where !explore.isHittable { app.scrollViews.firstMatch.swipeUp(velocity: .slow) }
        XCTAssertTrue(waitUntil(explore, "isHittable == true"))
        explore.tap()
        let toggle = app.buttons["demoWindowViewToggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 8))
        XCTAssertTrue(waitUntil(toggle, "isHittable == true"))
        toggle.tap()
        let open = app.buttons["demoOpenFloating"]
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        XCTAssertTrue(waitUntil(open, "isHittable == true"))
        open.tap()
        let float = app.descendants(matching: .any).matching(identifier: "workspaceFloat").firstMatch
        XCTAssertTrue(float.waitForExistence(timeout: 5), "a float opened")
        if app.buttons["Dismiss Tip"].exists { app.buttons["Dismiss Tip"].tap() }
        // Its own new frame, settled: two reads in a row agree.
        var last = CGRect.null
        XCTAssertTrue(waitFor { let f = float.frame; defer { last = f }; return f == last }, "the float settles")
        return float
    }

    /// The ⋯ button on `float`'s top edge.
    @MainActor
    private func options(of float: XCUIElement) -> XCUIElement? {
        let f = float.frame
        return app.buttons.matching(identifier: "floatOptions").allElementsBoundByIndex
            .filter { abs($0.frame.midY - f.minY) <= 8 && $0.frame.midX >= f.minX && $0.frame.midX <= f.maxX }
            .min { abs($0.frame.midX - f.midX) < abs($1.frame.midX - f.midX) }
    }

    /// The title pill's touch area: its title (one button for VoiceOver) and its ⋯ button.
    @MainActor
    private func pillFrame(of float: XCUIElement) -> CGRect? {
        guard let options = options(of: float), let title = floatTitle(float) else { return nil }
        let o = options.frame
        let label = app.buttons.matching(NSPredicate(format: "label == %@", title)).allElementsBoundByIndex
            .filter { abs($0.frame.midY - o.midY) <= 6 && $0.frame.maxX <= o.minX + 2 }
            .min { o.minX - $0.frame.maxX < o.minX - $1.frame.maxX }
        return label.map { $0.frame.union(o) }
    }

    @MainActor
    private func pillCentre(of float: XCUIElement) -> XCUICoordinate? {
        options(of: float)?.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).withOffset(CGVector(dx: -40, dy: 0))
    }

    /// "<title>, floating window".
    @MainActor
    private func floatTitle(_ float: XCUIElement) -> String? {
        let label = float.label
        guard let r = label.range(of: ", floating window", options: .backwards) else { return nil }
        return String(label[..<r.lowerBound])
    }

    @MainActor
    private func floatNamed(_ title: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "workspaceFloat")
            .matching(NSPredicate(format: "label == %@", "\(title), floating window")).firstMatch
    }

    // MARK: Waiting

    @MainActor
    private func waitFor(timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline
        return condition()
    }

    @MainActor
    private func waitUntil(_ element: XCUIElement, _ format: String, timeout: TimeInterval = 5) -> Bool {
        let done = expectation(for: NSPredicate(format: format), evaluatedWith: element)
        return XCTWaiter().wait(for: [done], timeout: timeout) == .completed
    }

    @MainActor
    private func keep(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "close-dot-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
