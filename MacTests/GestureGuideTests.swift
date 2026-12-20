import XCTest

/// The gesture guide: every Mac gesture a finger can make has an entry and a
/// button that does the same, and zooming the picture is told apart from
/// zooming in the Mac's app.
final class GestureGuideTests: XCTestCase {
    func testEveryFingerGestureHasAButtonAlternative() {
        let reachable: Set<ReceiverGesture> = [.missionControl, .appExpose, .nextSpace, .previousSpace, .showDesktop, .launchpad, .spotlight]
        let guided = Set(GestureGuide.macEntries.map(\.gesture))
        XCTAssertTrue(reachable.isSubset(of: guided))
        for entry in GestureGuide.macEntries {
            XCTAssertFalse(entry.fingers.isEmpty, entry.title)
            XCTAssertFalse(entry.title.isEmpty)
            XCTAssertTrue(ReceiverGesture.shouldRoute(name: entry.gesture.rawValue, inputAllowed: true), "the button sends a real gesture")
        }
        XCTAssertEqual(Set(GestureGuide.macEntries.map(\.id)).count, GestureGuide.macEntries.count)
    }

    func testTheGuideMatchesWhatTheRecognizersDo() {
        XCTAssertEqual(ReceiverGesture.swipe(translationX: 0, translationY: -200), .missionControl)
        XCTAssertTrue(GestureGuide.entry(.missionControl)?.fingers.contains("up") == true)
        XCTAssertEqual(ReceiverGesture.swipe(translationX: 0, translationY: 200), .appExpose)
        XCTAssertTrue(GestureGuide.entry(.appExpose)?.fingers.contains("down") == true)
        XCTAssertEqual(ReceiverGesture.swipe(translationX: -200, translationY: 0), .nextSpace)
        XCTAssertTrue(GestureGuide.entry(.nextSpace)?.fingers.contains("left") == true)
        XCTAssertEqual(ReceiverGesture.swipe(translationX: 200, translationY: 0), .previousSpace)
        XCTAssertTrue(GestureGuide.entry(.previousSpace)?.fingers.contains("right") == true)
        XCTAssertEqual(ReceiverGesture.spreadGesture(start: 100, current: 200), .showDesktop)
        XCTAssertTrue(GestureGuide.entry(.showDesktop)?.fingers.contains("Spread") == true)
        XCTAssertEqual(ReceiverGesture.spreadGesture(start: 200, current: 100), .launchpad)
        XCTAssertTrue(GestureGuide.entry(.launchpad)?.fingers.contains("Pinch") == true)
    }

    func testLocalZoomIsToldApartFromAppZoom() {
        XCTAssertTrue(GestureGuide.zoomNote(pinchTarget: .viewport).contains("only on this"))
        XCTAssertTrue(GestureGuide.zoomNote(pinchTarget: .app).contains("Mac's app"))
        XCTAssertNotEqual(GestureGuide.zoomNote(pinchTarget: .viewport), GestureGuide.zoomNote(pinchTarget: .app))
    }
}
