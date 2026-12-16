import XCTest

/// A stall is a frame that came late, not a stream that is quiet on purpose.
final class VideoStallCounterTests: XCTestCase {

    /// Frames every `intervalMs` on both clocks (the phone's 5 s ahead), `delays` added to some arrivals.
    private func stalls(frames: Int, intervalMs: Double, delays: [Int: Double] = [:], senderTimes: Bool = true) -> Int {
        var counter = VideoStallCounter()
        var count = 0
        for i in 0..<frames {
            let sent = 1_000_000 + Double(i) * intervalMs
            let arrival = sent + 5_000 + 8 + (delays[i] ?? 0)
            if counter.noteFrame(arrivalMs: arrival, senderMs: senderTimes ? sent : nil) { count += 1 }
        }
        return count
    }

    func testAPacedStreamHasNoStalls() {
        XCTAssertEqual(stalls(frames: 150, intervalMs: 1_000.0 / 15), 0, "15 fps: the old rule counted every frame")
        XCTAssertEqual(stalls(frames: 30, intervalMs: 200), 0, "5 fps")
        XCTAssertEqual(stalls(frames: 12, intervalMs: 500), 0, "2 fps")
    }

    func testAStillScreenBetweenFramesIsNoStall() {
        var counter = VideoStallCounter()
        XCTAssertFalse(counter.noteFrame(arrivalMs: 10_000, senderMs: 2_000))
        XCTAssertFalse(counter.noteFrame(arrivalMs: 40_000, senderMs: 32_000), "30 s without a change, then one")
    }

    func testAFrameHeldBackIsOneStall() {
        // 30 fps, frame 40 arrives 120 ms late: it is a stall, the frame after it is not.
        XCTAssertEqual(stalls(frames: 90, intervalMs: 1_000.0 / 30, delays: [40: 120]), 1)
        XCTAssertEqual(stalls(frames: 30, intervalMs: 500, delays: [10: 400]), 1, "late at 2 fps too")
    }

    func testSmallJitterIsNoStall() {
        XCTAssertEqual(stalls(frames: 60, intervalMs: 1_000.0 / 30, delays: [10: 30, 20: 45, 30: 20]), 0)
    }

    func testWithoutTheMacsTimesTheOldRuleApplies() {
        XCTAssertEqual(stalls(frames: 16, intervalMs: 1_000.0 / 15, senderTimes: false), 15,
                       "an old sender: every gap over 50 ms, as before")
        XCTAssertEqual(stalls(frames: 61, intervalMs: 1_000.0 / 60, delays: [30: 60], senderTimes: false), 1)
    }

    func testAJumpOfTheMacsClockFallsBackToTheOldRule() {
        XCTAssertFalse(VideoStallCounter.isStall(arrivalGapMs: 40, senderGapMs: -5_000))
        XCTAssertTrue(VideoStallCounter.isStall(arrivalGapMs: 70, senderGapMs: -5_000))
        XCTAssertTrue(VideoStallCounter.isStall(arrivalGapMs: 70, senderGapMs: 7_200_000))
    }

    func testTheThresholdIsFiftyMillisecondsLate() {
        XCTAssertFalse(VideoStallCounter.isStall(arrivalGapMs: 116, senderGapMs: 66))
        XCTAssertTrue(VideoStallCounter.isStall(arrivalGapMs: 117, senderGapMs: 66))
    }

    func testResetStartsOver() {
        var counter = VideoStallCounter()
        _ = counter.noteFrame(arrivalMs: 0, senderMs: 0)
        counter.reset()
        XCTAssertFalse(counter.noteFrame(arrivalMs: 5_000, senderMs: 100), "nothing to follow after a reset")
    }
}
