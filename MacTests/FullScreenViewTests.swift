import XCTest

/// Full Screen (Session Actions): the picture alone, with Talk where it was
/// and a small Exit always on screen. Session-only: saved choices stay.
final class FullScreenViewTests: XCTestCase {
    func testOfferedOverTheLiveSessionAndToggles() {
        let off = ReceiverSessionActionsPolicy.actions(surfaceRetained: true, presentation: .session, fullScreen: false)
        XCTAssertTrue(off.contains(.fullScreen))
        let home = ReceiverSessionActionsPolicy.actions(surfaceRetained: true, presentation: .homeKeepingSession(macPeerID: nil),
                                                        fullScreen: false)
        XCTAssertFalse(home.contains(.fullScreen), "only over the picture it would fill")
        XCTAssertEqual(ReceiverSessionActionsPolicy.fullScreenTitle(active: false), "Full Screen")
        XCTAssertEqual(ReceiverSessionActionsPolicy.fullScreenTitle(active: true), "Exit Full Screen")
    }

    func testChoosingItClosesTheOverlayAndKeepsTheKeyboardForLater() {
        var state = ReceiverSessionActionsState()
        XCTAssertTrue(state.open(keyboardActive: true))
        XCTAssertEqual(state.choose(.fullScreen), .fullScreen(reopenKeyboardAfter: true))
        XCTAssertFalse(state.isPresented)
    }

    func testWhatStaysAndWhatHides() {
        var view = FullScreenView()
        XCTAssertFalse(view.hidesChrome)
        view.enter()
        XCTAssertTrue(view.hidesChrome, "trays, rails and launchers step away")
        XCTAssertTrue(FullScreenView.keepsTalk)
        XCTAssertTrue(view.showsExit, "the way out is always on screen")
        view.exit()
        XCTAssertFalse(view.hidesChrome)
        XCTAssertFalse(view.showsExit)
    }

    func testEndsWithTheSessionAndWhenTheControlsAreNeeded() {
        var view = FullScreenView()
        view.enter()
        view.sessionEnded()
        XCTAssertFalse(view.hidesChrome, "a new session starts with its controls")
        view.enter()
        view.controlsNeeded()
        XCTAssertFalse(view.hidesChrome, "the keyboard, a prompt or Settings brings the controls back")
    }
}
