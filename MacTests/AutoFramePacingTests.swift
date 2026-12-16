import Foundation
import XCTest

/// Auto pacing: the cap during input, 15 while the picture changes, 5 once
/// it settles, 2 when idle; up at once, down only after a hold. Every test
/// runs on a virtual clock.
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

    // MARK: - Idle

    func testTheWholeLadderDownAndBackUp() {
        var pacing = AutoFramePacing(now: 0)
        var steps: [AutoFramePacing.Activity] = []
        func note(_ step: AutoFramePacing.Activity?) { if let step { steps.append(step) } }
        note(pacing.noteInput(now: 0))
        // An agent writes for 5 s after the last touch, then the screen rests.
        for i in 0..<75 { note(pacing.noteChange(now: Double(i) / 15)) }
        var now = 5.0
        while now < 30 { note(pacing.tick(now: now)); now += 0.25 }
        XCTAssertEqual(steps, [.changing, .quiet, .idle])
        XCTAssertEqual(pacing.fps(ceiling: 30), 2)
        // A meaningful change wakes it to 15 at once; input to the cap at once.
        XCTAssertEqual(pacing.noteChange(now: 30), .changing)
        XCTAssertEqual(pacing.fps(ceiling: 30), 15)
        XCTAssertEqual(pacing.noteInput(now: 31), .interactive)
        XCTAssertEqual(pacing.fps(ceiling: 30), 30)
    }

    func testIdleComesTenSecondsAfterTheLastInputOrMeaningfulChange() {
        var pacing = AutoFramePacing(now: 0)
        _ = pacing.noteInput(now: 4)
        XCTAssertEqual(pacing.tick(now: 5.5), .quiet)
        XCTAssertNil(pacing.tick(now: 13.99))
        XCTAssertEqual(pacing.tick(now: 14), .idle)

        var changed = AutoFramePacing(now: 0)
        _ = changed.noteChange(now: 6)
        _ = changed.tick(now: 9)
        XCTAssertEqual(changed.activity, .quiet)
        XCTAssertNil(changed.tick(now: 15.99))
        XCTAssertEqual(changed.tick(now: 16), .idle)
    }

    func testChangesThatOnlyRepeatDoNotHoldAnyRate() {
        // A spinner repainting 60 times a second: the sender reports each
        // frame as a tick (not meaningful), so the stream settles anyway.
        var pacing = AutoFramePacing(now: 0)
        var steps: [AutoFramePacing.Activity] = []
        var now = 0.0
        while now < 15 {
            now += 1.0 / 60
            if let step = pacing.tick(now: now) { steps.append(step) }
        }
        XCTAssertEqual(steps, [.quiet, .idle])
        XCTAssertEqual(pacing.fps(ceiling: 30), 2)
    }

    func testOnlyIdleSlowsTheCapture() {
        var pacing = AutoFramePacing(now: 0)
        XCTAssertNil(pacing.captureFPS, "interactive")
        _ = pacing.noteChange(now: 1)
        _ = pacing.tick(now: 2)
        XCTAssertNil(pacing.captureFPS, "changing")
        _ = pacing.tick(now: 5)
        XCTAssertEqual(pacing.activity, .quiet)
        XCTAssertNil(pacing.captureFPS, "quiet")
        _ = pacing.tick(now: 11)
        XCTAssertEqual(pacing.activity, .idle)
        XCTAssertEqual(pacing.captureFPS, AutoFramePacing.idleCaptureFPS)
        XCTAssertGreaterThan(AutoFramePacing.idleCaptureFPS, AutoFramePacing.idleFPS)
        _ = pacing.noteInput(now: 12)
        XCTAssertNil(pacing.captureFPS, "input restores the full capture")
    }

    func testRestartGoesBackToInteractiveAndForgetsChanges() {
        var pacing = AutoFramePacing(now: 0)
        _ = pacing.tick(now: 2)
        _ = pacing.tick(now: 11)
        XCTAssertEqual(pacing.activity, .idle)
        XCTAssertEqual(pacing.restart(now: 20), .interactive)
        XCTAssertNil(pacing.restart(now: 20.5), "already there")
        XCTAssertEqual(pacing.fps(ceiling: 30), 30)
        XCTAssertNil(pacing.captureFPS)
        XCTAssertEqual(pacing.tick(now: 22), .quiet, "the hold runs from the restart")
    }

    /// Heat or a lower limit changes the ceiling while a pace runs: the
    /// lower one always wins, and the pace itself is kept.
    func testACeilingChangeMidPace() {
        var pacing = AutoFramePacing(now: 0)
        XCTAssertEqual(pacing.fps(ceiling: 30), 30)
        XCTAssertEqual(pacing.fps(ceiling: StreamingFPSPolicy.seriousHeatCapFPS), 15, "interactive under heat")
        _ = pacing.noteChange(now: 1)
        _ = pacing.tick(now: 2)
        XCTAssertEqual(pacing.fps(ceiling: 15), 15)
        XCTAssertEqual(pacing.fps(ceiling: 10), 10)
        _ = pacing.tick(now: 5)
        XCTAssertEqual(pacing.fps(ceiling: 15), 5)
        XCTAssertEqual(pacing.fps(ceiling: 4), 4)
        _ = pacing.tick(now: 11)
        XCTAssertEqual(pacing.activity, .idle)
        XCTAssertEqual(pacing.fps(ceiling: 60), 2)
        XCTAssertEqual(pacing.fps(ceiling: 1), 1)
        XCTAssertEqual(pacing.fps(ceiling: 0), 1, "never zero")
    }

    // MARK: - With the change classifier (regions, no pixels)

    /// Drives pacing as the sender does: each captured frame's changed
    /// regions go through the classifier; meaningful ones are changes, the
    /// rest only ticks. Returns the pace at the end and the steps taken.
    private func pace(seconds: Double, regions: (Double, Int) -> [CGRect]?) -> (AutoFramePacing, [AutoFramePacing.Activity]) {
        var pacing = AutoFramePacing(now: 0)
        var classifier = ScreenChangeClassifier()
        var steps: [AutoFramePacing.Activity] = []
        let frameArea = 3_024.0 * 1_964.0
        for tick in 0..<Int(seconds * 60) {
            let now = Double(tick) / 60
            guard let changed = regions(now, tick) else {
                // The ping's tick, every 2 s: a still screen sends no frames.
                if tick % 120 == 0, let step = pacing.tick(now: now) { steps.append(step) }
                continue
            }
            let step = classifier.classify(changed, frameArea: frameArea, now: now) == .meaningful
                ? pacing.noteChange(now: now) : pacing.tick(now: now)
            if let step { steps.append(step) }
        }
        return (pacing, steps)
    }

    func testABlinkingCaretSettlesToIdle() {
        let (pacing, steps) = pace(seconds: 20) { _, tick in
            tick % 32 == 0 ? [CGRect(x: 800, y: 600, width: 4, height: 40)] : nil
        }
        XCTAssertEqual(pacing.activity, .idle)
        XCTAssertEqual(steps.last, .idle)
    }

    func testATickingClockSettlesToIdle() {
        let (pacing, _) = pace(seconds: 20) { _, tick in
            tick % 60 == 0 ? [CGRect(x: 2_800, y: 4, width: 120, height: 28)] : nil
        }
        XCTAssertEqual(pacing.activity, .idle)
    }

    func testScrollingKeepsChanging() {
        let (pacing, steps) = pace(seconds: 20) { _, _ in [CGRect(x: 0, y: 100, width: 1_600, height: 1_700)] }
        XCTAssertEqual(pacing.activity, .changing)
        XCTAssertEqual(steps, [.changing])
    }

    func testTypingKeepsChangingAndThenSettles() {
        let (typing, _) = pace(seconds: 20) { _, tick in
            guard tick % 5 == 0 else { return nil }
            let glyph = tick / 5
            return [CGRect(x: 100 + (glyph % 70) * 24, y: 300 + (glyph / 70) * 40, width: 30, height: 40)]
        }
        XCTAssertEqual(typing.activity, .changing, "12 glyphs a second")
        let (stopped, steps) = pace(seconds: 25) { now, tick in
            guard now < 5, tick % 5 == 0 else { return nil }
            let glyph = tick / 5
            return [CGRect(x: 100 + glyph * 24, y: 300, width: 30, height: 40)]
        }
        XCTAssertEqual(steps, [.changing, .quiet, .idle], "the frames stop, and the ping's ticks finish the job")
        XCTAssertEqual(stopped.activity, .idle)
    }

    // MARK: - Admission

    /// Reconnects and the phone's keyframe requests: the keyframe goes out
    /// with the next frame whatever the pace.
    func testResyncAdmitsTheNextFrameAtOnce() {
        var admission = FrameAdmission(fps: AutoFramePacing.idleFPS)
        XCTAssertEqual(admission.offer(now: 0), .send)
        XCTAssertEqual(admission.offer(now: 0.25), .hold(retryAt: 1.0))
        admission.resync()
        XCTAssertEqual(admission.offer(now: 0.375), .send, "not at 1.0")
        XCTAssertFalse(admission.isHolding)
        XCTAssertEqual(admission.offer(now: 0.5), .hold(retryAt: 1.375), "then the pace again")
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

    func testAutoCountsAndTheCaptureRateAreAppended() {
        var window = VideoWorkWindow()
        window.captured = 100
        window.staticSkipped = 30
        window.duplicates = 28
        window.meaningful = 2
        window.repeating = 70
        window.encoded = 20
        window.sent = 20
        window.sentBytes = 50_000
        window.probeSeconds = 0.0034
        let line = window.logLine(seconds: 10, targetFPS: 30, reason: "requested", pace: "idle@2fps",
                                  heat: "nominal", videoOn: true, encoderKbps: 18_000, captureFPS: 10, autoChanges: true)
        XCTAssertEqual(line, "videoWork: 10.0s target=30fps reason=requested pace=idle@2fps heat=nominal video=on "
            + "captured=100 static=30 encoded=20 sent=20 sentFps=2.0 sentKbps=40 encoderKbps=18000 "
            + "meaningful=2 repeating=70 duplicate=28 probeMs=3.4 captureCap=10")
        let fixed = window.logLine(seconds: 10, targetFPS: 60, reason: "requested", pace: "fixed",
                                   heat: "nominal", videoOn: true, encoderKbps: 18_000, captureFPS: 120)
        XCTAssertTrue(fixed.hasSuffix("encoderKbps=18000 captureCap=120"), "only the capture rate without Auto")
    }

    func testAnEmptyWindowLogsZeros() {
        let line = VideoWorkWindow().logLine(seconds: 0, targetFPS: 15, reason: "thermal", pace: "fixed",
                                             heat: "serious", videoOn: false, encoderKbps: 9_000)
        XCTAssertTrue(line.hasPrefix("videoWork: 0.0s target=15fps reason=thermal pace=fixed heat=serious video=off"))
        XCTAssertTrue(line.contains("sent=0 sentFps=0.0 sentKbps=0"))
    }
}
