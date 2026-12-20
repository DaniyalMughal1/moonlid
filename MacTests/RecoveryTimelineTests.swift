import XCTest

/// The recovery timing the device tests read (`recoveryTiming:` log lines).
final class RecoveryTimelineTests: XCTestCase {
    func testPictureAndInputAfterALossAreTimedFromTheLossAndTheLastFrame() {
        var core = RecoveryTimelineCore()
        _ = core.route("Wi-Fi")
        XCTAssertNil(core.frame(nowMs: 1_000))
        XCTAssertNil(core.lost(nowMs: 1_800))
        _ = core.route("Relay")
        XCTAssertNil(core.session(nowMs: 3_300))
        XCTAssertEqual(core.frame(nowMs: 3_900),
                       "picture back 2100 ms after the loss (2900 ms after the last frame), session at 1500 ms, via Relay, was Wi-Fi")
        XCTAssertNil(core.frame(nowMs: 3_950), "only the first frame is timed")
        XCTAssertEqual(core.input(allowed: true, nowMs: 4_100), "input back 2300 ms after the loss via Relay")
        XCTAssertNil(core.run, "both are back: the run is over")
    }

    func testLosingItAgainBeforeThePictureKeepsTheFirstLoss() {
        var core = RecoveryTimelineCore()
        _ = core.route("Wi-Fi")
        _ = core.frame(nowMs: 0)
        _ = core.lost(nowMs: 500)
        _ = core.session(nowMs: 1_000)
        _ = core.lost(nowMs: 1_200)        // the first route back failed too
        _ = core.route("5G")
        _ = core.session(nowMs: 4_000)
        let line = core.frame(nowMs: 4_500)
        XCTAssertEqual(line, "picture back 4000 ms after the loss (4500 ms after the last frame), session at 3500 ms, via 5G, was Wi-Fi")
    }

    func testDisconnectEndsTheRunWithNoLine() {
        var core = RecoveryTimelineCore()
        _ = core.lost(nowMs: 0)
        _ = core.cancel()
        _ = core.session(nowMs: 100)
        XCTAssertNil(core.frame(nowMs: 200))
        XCTAssertNil(core.input(allowed: true, nowMs: 300))
    }

    func testNoLineWithoutALossOrBeforeTheSession() {
        var core = RecoveryTimelineCore()
        XCTAssertNil(core.session(nowMs: 0))
        XCTAssertNil(core.frame(nowMs: 10))
        XCTAssertNil(core.input(allowed: true, nowMs: 20))
        _ = core.lost(nowMs: 100)
        XCTAssertNil(core.frame(nowMs: 150), "a queued frame from the old session is not the picture coming back")
        XCTAssertNil(core.input(allowed: true, nowMs: 160))
        XCTAssertNil(core.input(allowed: false, nowMs: 170))
    }

    func testInputAllowedLongAfterTheSessionIsNotRecovery() {
        var core = RecoveryTimelineCore()
        _ = core.lost(nowMs: 0)
        _ = core.session(nowMs: 1_000)
        _ = core.frame(nowMs: 1_200)
        XCTAssertNil(core.input(allowed: true, nowMs: 1_000 + RecoveryTimelineCore.inputWindowMs + 1))
        XCTAssertNil(core.run)
    }

    func testANewLossAfterThePictureStartsANewRun() {
        var core = RecoveryTimelineCore()
        _ = core.route("Relay")
        _ = core.lost(nowMs: 0)
        _ = core.session(nowMs: 100)
        _ = core.frame(nowMs: 200)        // input never came back
        _ = core.lost(nowMs: 10_000)
        XCTAssertEqual(core.run?.lostAtMs, 10_000)
        XCTAssertEqual(core.run?.lastFrameAtMs, 200)
        XCTAssertEqual(core.run?.wasRoute, "Relay")
    }
}
