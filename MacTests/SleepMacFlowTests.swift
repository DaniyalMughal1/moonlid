import XCTest

/// Sleep Mac (PROTOCOL.md 6.16b): owner opt-in on the Mac, control, the
/// console session, no sleep-disabled conflict and no transfer under way.
/// The Mac answers before sleeping; the device never infers success from a
/// dropped link and never retries by itself.
final class SleepMacFlowTests: XCTestCase {
    private func inputs(admitted: Bool = true, ownerAllows: Bool = true, control: Bool = true, console: Bool = true,
                        sleepDisabled: Bool = false, transfers: Bool = false) -> SleepMacPolicy.Inputs {
        .init(admitted: admitted, ownerAllows: ownerAllows, controlAllowed: control, onConsole: console,
              sleepDisabled: sleepDisabled, transfersActive: transfers)
    }

    // MARK: Mac

    func testOnlyAnAdmittedSessionGetsAnAnswer() {
        XCTAssertNil(SleepMacPolicy.decide(inputs(admitted: false)))
    }

    func testEachRefusalComesBeforeAcceptance() {
        XCTAssertEqual(SleepMacPolicy.decide(inputs()), .accepted)
        XCTAssertEqual(SleepMacPolicy.decide(inputs(ownerAllows: false)), .notAllowed, "off until the owner turns it on")
        XCTAssertEqual(SleepMacPolicy.decide(inputs(control: false)), .control)
        XCTAssertEqual(SleepMacPolicy.decide(inputs(console: false)), .notConsole)
        XCTAssertEqual(SleepMacPolicy.decide(inputs(sleepDisabled: true)), .sleepDisabled)
        XCTAssertEqual(SleepMacPolicy.decide(inputs(transfers: true)), .busy)
        // The owner's opt-in is checked first: a device without it learns nothing else.
        XCTAssertEqual(SleepMacPolicy.decide(inputs(ownerAllows: false, control: false, sleepDisabled: true)), .notAllowed)
    }

    func testTheAnswerLeavesBeforeSleep() {
        XCTAssertGreaterThan(SleepMacPolicy.acknowledgeLead, 0.2)
        XCTAssertLessThan(SleepMacPolicy.acknowledgeLead, 2)
    }

    func testOptInIsOffByDefault() {
        let defaults = UserDefaults(suiteName: "SleepMacFlowTests-\(UUID().uuidString)")!
        XCTAssertFalse(SleepMacPolicy.ownerAllows(defaults))
        defaults.set(true, forKey: SleepMacPolicy.allowKey)
        XCTAssertTrue(SleepMacPolicy.ownerAllows(defaults))
    }

    func testWireNamesAndResults() {
        XCTAssertEqual(SleepMacWire.welcomeFeature, "sleepMac")
        XCTAssertEqual(SleepMacWire.request, "sleepMac")
        XCTAssertEqual(SleepMacWire.result, "sleepMacResult")
        for result in SleepMacResult.allCases {
            XCTAssertEqual(SleepMacResult(rawValue: result.rawValue), result)
            XCTAssertFalse(SleepMacFlow.text(.result(result)).isEmpty)
        }
        XCTAssertNil(SleepMacResult(rawValue: "sleepNowPlease"))
        XCTAssertTrue(MacSender.welcomeFeatures(windowStreamingAllowed: false).contains(SleepMacWire.welcomeFeature))
        XCTAssertTrue(MacSender.welcomeFeatures(windowStreamingAllowed: true).contains(SleepMacWire.welcomeFeature))
        for windows in [false, true] {
            let features = MacSender.welcomeFeatures(windowStreamingAllowed: windows)
            XCTAssertLessThanOrEqual(features.count, WindowWorkspaceWire.welcomeFeatureLimit)
            XCTAssertEqual(features.last, SleepMacWire.welcomeFeature, "appended: an older receiver's first 20 are unchanged")
        }
    }

    // MARK: Device

    func testNothingIsSentWithoutConfirmation() {
        var flow = SleepMacFlow()
        flow.begin(canSleep: true, controlGranted: true)
        XCTAssertTrue(flow.isConfirming)
        flow.cancel()
        XCTAssertEqual(flow.phase, .idle)
        XCTAssertNil(flow.confirm(req: 1), "cancelled: nothing to confirm")
    }

    func testWithoutControlItSaysSoAndSendsNothing() {
        var flow = SleepMacFlow()
        flow.begin(canSleep: true, controlGranted: false)
        XCTAssertEqual(flow.phase, .done(.result(.control)))
        XCTAssertNil(flow.confirm(req: 1))
    }

    func testAnOlderMacNeverGetsTheRequest() {
        var flow = SleepMacFlow()
        flow.begin(canSleep: false, controlGranted: true)
        XCTAssertEqual(flow.phase, .idle)
        XCTAssertNil(flow.confirm(req: 1))
    }

    func testConfirmSendsOnceAndAcceptanceIsTheMacsWord() {
        var flow = SleepMacFlow()
        flow.begin(canSleep: true, controlGranted: true)
        XCTAssertEqual(flow.confirm(req: 4), 4)
        XCTAssertNil(flow.confirm(req: 5), "one request per confirmation")
        XCTAssertEqual(flow.phase, .sending(req: 4))
        flow.received(req: 3, result: .accepted)
        XCTAssertEqual(flow.phase, .sending(req: 4), "an answer to an older request is ignored")
        flow.received(req: 4, result: .accepted)
        XCTAssertEqual(flow.phase, .done(.result(.accepted)))
        // macOS refused after the acknowledgement: the later failure wins.
        flow.received(req: 4, result: .failed)
        XCTAssertEqual(flow.phase, .done(.result(.failed)))
    }

    func testADroppedLinkIsNeverSuccess() {
        var flow = SleepMacFlow()
        flow.begin(canSleep: true, controlGranted: true)
        _ = flow.confirm(req: 1)
        flow.connectionLost()
        XCTAssertEqual(flow.phase, .done(.noAnswer))
        XCTAssertTrue(SleepMacFlow.text(.noAnswer).contains("didn't confirm"))
        // A late answer after the link came back doesn't rewrite it, and nothing is resent.
        flow.received(req: 1, result: .accepted)
        XCTAssertEqual(flow.phase, .done(.noAnswer))
        XCTAssertNil(flow.confirm(req: 2))
    }

    func testTimeoutIsNoAnswer() {
        var flow = SleepMacFlow()
        flow.begin(canSleep: true, controlGranted: true)
        _ = flow.confirm(req: 9)
        flow.timedOut(req: 8)
        XCTAssertEqual(flow.phase, .sending(req: 9))
        flow.timedOut(req: 9)
        XCTAssertEqual(flow.phase, .done(.noAnswer))
    }

    func testAcceptedAndDroppedStaysAccepted() {
        var flow = SleepMacFlow()
        flow.begin(canSleep: true, controlGranted: true)
        _ = flow.confirm(req: 2)
        flow.received(req: 2, result: .accepted)
        flow.connectionLost()   // the Mac went to sleep, as it said it would
        XCTAssertEqual(flow.phase, .done(.result(.accepted)))
    }

    func testConfirmationExplainsTheInterruption() {
        XCTAssertTrue(SleepMacFlow.confirmMessage(macName: "Studio").contains("stream ends"))
        XCTAssertTrue(SleepMacFlow.confirmMessage(macName: "Studio").contains("Studio"))
    }
}
