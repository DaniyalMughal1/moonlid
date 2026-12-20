import Foundation
import XCTest

/// A static screen costs no encodes, and a resting pointer no 120 Hz poll.
final class StaticFrameAndCursorCadenceTests: XCTestCase {

    // MARK: - StaticFrameFilter

    func testAFrameWithNoDirtyRectIsSkippedWhenThePointerIsNotDrawn() {
        XCTAssertTrue(StaticFrameFilter.isRedundant(dirtyRectCount: 0, cursorInPicture: false, keyframePending: false))
    }

    func testAChangedFrameIsNeverSkipped() {
        for cursor in [false, true] {
            XCTAssertFalse(StaticFrameFilter.isRedundant(dirtyRectCount: 1, cursorInPicture: cursor, keyframePending: false))
            XCTAssertFalse(StaticFrameFilter.isRedundant(dirtyRectCount: 12, cursorInPicture: cursor, keyframePending: false))
        }
    }

    func testAFrameWithoutADirtyRectListCountsAsChanged() {
        XCTAssertFalse(StaticFrameFilter.isRedundant(dirtyRectCount: nil, cursorInPicture: false, keyframePending: false))
    }

    func testAPointerDrawnIntoThePictureKeepsTheFrame() {
        // A pointer move can change pixels with no dirty rectangle: keep the
        // cursor aligned rather than save the encode.
        XCTAssertFalse(StaticFrameFilter.isRedundant(dirtyRectCount: 0, cursorInPicture: true, keyframePending: false))
    }

    func testAnOwedKeyframeIsCarriedByAnyFrame() {
        XCTAssertFalse(StaticFrameFilter.isRedundant(dirtyRectCount: 0, cursorInPicture: false, keyframePending: true))
    }

    // MARK: - CursorPollCadence

    func testStartsAtFullRate() {
        var cadence = CursorPollCadence()
        XCTAssertNil(cadence.poll(moved: false, now: 0))
        XCTAssertFalse(cadence.isIdle)
        XCTAssertEqual(cadence.positionInterval, 0.008)
        XCTAssertEqual(cadence.spriteInterval, 0.033)
    }

    func testSlowsDownAfterTwoQuietSeconds() {
        var cadence = CursorPollCadence()
        _ = cadence.poll(moved: true, now: 0)
        for now in [0.5, 1.0, 1.5, 1.99] {
            XCTAssertNil(cadence.poll(moved: false, now: now))
        }
        XCTAssertEqual(cadence.poll(moved: false, now: 2.0), .becameIdle)
        XCTAssertTrue(cadence.isIdle)
        XCTAssertEqual(cadence.positionInterval, 0.05)
        XCTAssertEqual(cadence.spriteInterval, 0.1)
        XCTAssertNil(cadence.poll(moved: false, now: 2.05), "reported once")
    }

    func testTheFirstMoveRestoresFullRateAtOnce() {
        var cadence = CursorPollCadence()
        _ = cadence.poll(moved: true, now: 0)
        XCTAssertEqual(cadence.poll(moved: false, now: 3), .becameIdle)
        XCTAssertEqual(cadence.poll(moved: true, now: 3.05), .becameActive)
        XCTAssertFalse(cadence.isIdle)
        XCTAssertEqual(cadence.positionInterval, 0.008)
        XCTAssertNil(cadence.poll(moved: true, now: 3.058))
    }

    func testSteadyMovementNeverGoesIdle() {
        var cadence = CursorPollCadence()
        var now = 0.0
        for _ in 0..<2_000 {
            now += 0.008
            XCTAssertNil(cadence.poll(moved: true, now: now))
        }
        XCTAssertFalse(cadence.isIdle)
    }

    func testAMoveJustBeforeTheThresholdRestartsTheQuietSpell() {
        var cadence = CursorPollCadence()
        _ = cadence.poll(moved: true, now: 0)
        XCTAssertNil(cadence.poll(moved: true, now: 1.9))
        XCTAssertNil(cadence.poll(moved: false, now: 3.0), "only 1.1 s quiet")
        XCTAssertEqual(cadence.poll(moved: false, now: 3.9), .becameIdle)
    }

    func testNothingToSendSlowsBothPollsRightDownOnce() {
        var cadence = CursorPollCadence()
        _ = cadence.poll(moved: true, now: 0)
        XCTAssertEqual(cadence.gated(), .becameGated)
        XCTAssertTrue(cadence.isGated)
        XCTAssertEqual(cadence.positionInterval, 0.25)
        XCTAssertEqual(cadence.spriteInterval, 1)
        XCTAssertNil(cadence.gated(), "reported once, however long it stays locked")
    }

    func testAllowedAgainRestoresFullRateAtOnceEvenWithoutAMove() {
        var cadence = CursorPollCadence()
        _ = cadence.poll(moved: false, now: 0)
        XCTAssertEqual(cadence.poll(moved: false, now: 3), .becameIdle)
        _ = cadence.gated()
        XCTAssertEqual(cadence.poll(moved: false, now: 600), .becameActive)
        XCTAssertFalse(cadence.isGated)
        XCTAssertFalse(cadence.isIdle)
        XCTAssertEqual(cadence.positionInterval, 0.008)
        XCTAssertEqual(cadence.spriteInterval, 0.033)
        // And it goes idle again only after its own quiet spell.
        XCTAssertNil(cadence.poll(moved: false, now: 601))
        XCTAssertEqual(cadence.poll(moved: false, now: 602), .becameIdle)
    }
}
