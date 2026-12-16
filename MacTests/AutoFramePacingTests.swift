import Foundation
import XCTest

/// Auto pacing: the cap during input, 15 while the picture changes, 5 once
/// it settles; up at once, down only after a hold.
final class AutoFramePacingTests: XCTestCase {

    func testStartsInteractiveAtTheCap() {
        let pacing = AutoFramePacing(now: 0)
        XCTAssertEqual(pacing.activity, .interactive)
        XCTAssertEqual(pacing.fps(ceiling: 30), 30)
    }

    func testRatesStayUnderTheCeiling() {
        var pacing = AutoFramePacing(now: 0)
        XCTAssertEqual(pacing.fps(ceiling: 12), 12)
        _ = pacing.noteChange(now: 1)
        _ = pacing.tick(now: 2)
        XCTAssertEqual(pacing.activity, .changing)
        XCTAssertEqual(pacing.fps(ceiling: 30), 15)
        XCTAssertEqual(pacing.fps(ceiling: 10), 10, "heat or a user limit below 15 wins")
        _ = pacing.tick(now: 10)
        XCTAssertEqual(pacing.activity, .quiet)
        XCTAssertEqual(pacing.fps(ceiling: 30), 5)
        XCTAssertEqual(pacing.fps(ceiling: 3), 3)
    }

    func testInputHoldsTheCapForAMomentThenSteps() {
        var pacing = AutoFramePacing(now: 0)
        XCTAssertNil(pacing.noteInput(now: 5))
        XCTAssertNil(pacing.tick(now: 6.4), "inside the hold")
        XCTAssertEqual(pacing.tick(now: 6.5), .quiet, "no change since: straight to quiet")
    }

    func testChangingContentWithoutInputRunsAt15() {
        var pacing = AutoFramePacing(now: 0)
        var now = 0.0
        var activities: [AutoFramePacing.Activity] = []
        while now < 20 {
            now += 1.0 / 15
            if let next = pacing.noteChange(now: now) { activities.append(next) }
        }
        XCTAssertEqual(activities, [.changing], "one step down, then steady")
        XCTAssertEqual(pacing.fps(ceiling: 30), 15)
    }

    func testSettlesToQuietAfterThreeSecondsWithoutAChange() {
        var pacing = AutoFramePacing(now: 0)
        _ = pacing.noteChange(now: 2)
        _ = pacing.tick(now: 2)
        XCTAssertEqual(pacing.activity, .changing)
        XCTAssertNil(pacing.tick(now: 4.9))
        XCTAssertEqual(pacing.tick(now: 5.0), .quiet)
    }

    func testAChangeWakesQuietAtOnce() {
        var pacing = AutoFramePacing(now: 0)
        _ = pacing.tick(now: 10)
        XCTAssertEqual(pacing.activity, .quiet)
        XCTAssertEqual(pacing.noteChange(now: 10.2), .changing)
        XCTAssertEqual(pacing.fps(ceiling: 30), 15)
    }

    func testInputWakesAnyStateToTheCapAtOnce() {
        for settle in [2.0, 10.0] {
            var pacing = AutoFramePacing(now: 0)
            _ = pacing.noteChange(now: 1.9)
            _ = pacing.tick(now: settle)
            XCTAssertNotEqual(pacing.activity, .interactive)
            XCTAssertEqual(pacing.noteInput(now: settle + 0.01), .interactive)
            XCTAssertEqual(pacing.fps(ceiling: 30), 30)
        }
    }

    func testRepeatedTapsNeverFlap() {
        // A tap every half second: interactive throughout, no transitions.
        var pacing = AutoFramePacing(now: 0)
        var transitions = 0
        var now = 0.0
        while now < 30 {
            now += 0.5
            if pacing.noteInput(now: now) != nil { transitions += 1 }
            if pacing.noteChange(now: now + 0.05) != nil { transitions += 1 }
            if pacing.tick(now: now + 0.25) != nil { transitions += 1 }
        }
        XCTAssertEqual(transitions, 0)
        XCTAssertEqual(pacing.activity, .interactive)
    }

    func testChangesJustUnderTheQuietHoldStayChanging() {
        // A change every 2.9 s (an agent printing a line now and then).
        var pacing = AutoFramePacing(now: 0)
        var transitions: [AutoFramePacing.Activity] = []
        var now = 0.0
        while now < 60 {
            now += 2.9
            if let next = pacing.noteChange(now: now) { transitions.append(next) }
            if let next = pacing.tick(now: now + 1) { transitions.append(next) }
        }
        XCTAssertEqual(transitions, [.changing])
    }

    func testMeaningfulChangeShare() {
        let frame = 2_556.0 * 1_179.0
        XCTAssertFalse(AutoFramePacing.isMeaningful(dirtyArea: 4 * 40, frameArea: frame), "a caret blink")
        XCTAssertTrue(AutoFramePacing.isMeaningful(dirtyArea: 1_200 * 40, frameArea: frame), "a line of text")
        XCTAssertTrue(AutoFramePacing.isMeaningful(dirtyArea: 1, frameArea: 0), "unknown size counts")
    }

    // MARK: - The periodic videoWork log line

    func testVideoWorkLineCarriesCountsAndRatesOnly() {
        var window = VideoWorkWindow()
        window.captured = 300
        window.staticSkipped = 40
        window.encoded = 150
        window.sent = 148
        window.sentBytes = 1_250_000
        let line = window.logLine(seconds: 10, targetFPS: 30, reason: "requested", pace: "changing@15fps",
                                  heat: "nominal", videoOn: true, encoderKbps: 18_000)
        XCTAssertEqual(line, "videoWork: 10.0s target=30fps reason=requested pace=changing@15fps heat=nominal video=on "
            + "captured=300 static=40 encoded=150 sent=148 sentFps=14.8 sentKbps=1000 encoderKbps=18000")
    }

    func testAnEmptyWindowLogsZeros() {
        let line = VideoWorkWindow().logLine(seconds: 0, targetFPS: 15, reason: "thermal", pace: "fixed",
                                             heat: "serious", videoOn: false, encoderKbps: 9_000)
        XCTAssertTrue(line.hasPrefix("videoWork: 0.0s target=15fps reason=thermal pace=fixed heat=serious video=off"))
        XCTAssertTrue(line.contains("sent=0 sentFps=0.0 sentKbps=0"))
    }
}
