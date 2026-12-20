import AVFoundation
import XCTest

/// After the quick retries are spent, new evidence (not a timer) starts
/// recovery again: coalesced, backed off, and never from foreground alone.
final class ExhaustedRecoveryPolicyTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    func testFirstEvidenceStartsAtOnce() {
        var policy = ExhaustedRecoveryPolicy()
        XCTAssertTrue(policy.shouldStartRun(for: .networkChanged, now: t0))
        XCTAssertEqual(policy.runs, 1)
    }

    func testForegroundAloneNeverStartsARun() {
        var policy = ExhaustedRecoveryPolicy()
        XCTAssertFalse(policy.shouldStartRun(for: .foreground, now: t0))
        XCTAssertEqual(policy.runs, 0)
    }

    func testBurstOfPathNotificationsCoalesces() {
        var policy = ExhaustedRecoveryPolicy()
        XCTAssertTrue(policy.shouldStartRun(for: .networkChanged, now: t0))
        for i in 1...20 {
            XCTAssertFalse(policy.shouldStartRun(for: .networkChanged, now: t0.addingTimeInterval(Double(i) * 0.2)))
        }
        XCTAssertEqual(policy.runs, 1)
    }

    func testBackoffGrowsAndIsBounded() {
        var policy = ExhaustedRecoveryPolicy()
        var now = t0
        XCTAssertTrue(policy.shouldStartRun(for: .wake, now: now))
        var waits: [TimeInterval] = []
        for _ in 0..<8 {
            let wait = policy.requiredWait()
            waits.append(wait)
            XCTAssertFalse(policy.shouldStartRun(for: .networkChanged, now: now.addingTimeInterval(wait - 0.5)))
            now = now.addingTimeInterval(wait)
            XCTAssertTrue(policy.shouldStartRun(for: .networkChanged, now: now))
        }
        XCTAssertEqual(waits, [10, 30, 60, 120, 300, 300, 300, 300])
        XCTAssertLessThanOrEqual(waits.max() ?? 0, 300)
    }

    func testJitterStaysInsideItsBand() {
        var policy = ExhaustedRecoveryPolicy()
        _ = policy.shouldStartRun(for: .wake, now: t0)
        XCTAssertEqual(policy.requiredWait(random: 0.85), 8.5, accuracy: 0.001)
        XCTAssertEqual(policy.requiredWait(random: 5), 11.5, accuracy: 0.001)   // clamped
        XCTAssertEqual(policy.requiredWait(random: 0), 8.5, accuracy: 0.001)    // clamped
    }

    func testReturnManyMinutesLaterIsAllowed() {
        var policy = ExhaustedRecoveryPolicy()
        _ = policy.shouldStartRun(for: .networkChanged, now: t0)
        XCTAssertTrue(policy.shouldStartRun(for: .intendedMacSeen, now: t0.addingTimeInterval(20 * 60)))
    }

    func testResetStartsFresh() {
        var policy = ExhaustedRecoveryPolicy()
        _ = policy.shouldStartRun(for: .networkChanged, now: t0)
        policy.reset()
        XCTAssertTrue(policy.shouldStartRun(for: .networkChanged, now: t0.addingTimeInterval(1)))
    }

    // MARK: Path signatures

    func testFirstReadingIsABaselineNotAChange() {
        let path = NetworkPathSignature(satisfied: true, interfaces: ["wifi:en0"])
        XCTAssertFalse(path.isMeaningfulChange(from: nil))
    }

    func testNetworkReturningIsAChange() {
        let down = NetworkPathSignature(satisfied: false, interfaces: [])
        let up = NetworkPathSignature(satisfied: true, interfaces: ["wifi:en0"])
        XCTAssertTrue(up.isMeaningfulChange(from: down))
        XCTAssertFalse(down.isMeaningfulChange(from: up))
    }

    func testDuplicateNotificationIsNotAChange() {
        let up = NetworkPathSignature(satisfied: true, interfaces: ["wifi:en0"])
        XCTAssertFalse(up.isMeaningfulChange(from: up))
    }

    func testInterfaceMoveIsAChange() {
        let wifi = NetworkPathSignature(satisfied: true, interfaces: ["wifi:en0"])
        let cell = NetworkPathSignature(satisfied: true, interfaces: ["cellular:pdp_ip0"])
        XCTAssertTrue(cell.isMeaningfulChange(from: wifi))
    }

    // MARK: Session state

    func testResumeAfterEvidenceOnlyAfterUnexpectedLoss() {
        var state = ReceiverSessionState()
        _ = state.connectionAdopted()
        _ = state.connectionEstablished()
        _ = state.connectionLost(reason: .transportLost)
        while state.beginReconnectAttempt() != nil { _ = state.endReconnectAttempt() }
        _ = state.exhaustRecovery()
        XCTAssertEqual(state.phase, .reconnectFailed)
        XCTAssertFalse(state.resumeAfterEvidence(autoReconnectPreferenceEnabled: false))
        let generation = state.generation
        XCTAssertTrue(state.resumeAfterEvidence(autoReconnectPreferenceEnabled: true))
        XCTAssertEqual(state.phase, .reconnecting)
        XCTAssertEqual(state.reconnectAttempt, 0)
        XCTAssertGreaterThan(state.generation, generation)
    }

    func testNoResumeAfterExplicitDisconnectOrMacGoodbye() {
        var explicit = ReceiverSessionState()
        _ = explicit.connectionAdopted(); _ = explicit.connectionEstablished()
        _ = explicit.connectionLost(reason: .explicitDisconnect)
        XCTAssertFalse(explicit.resumeAfterEvidence(autoReconnectPreferenceEnabled: true))

        var goodbye = ReceiverSessionState()
        _ = goodbye.connectionAdopted(); _ = goodbye.connectionEstablished()
        _ = goodbye.connectionLost(reason: .peerClosed)
        XCTAssertFalse(goodbye.resumeAfterEvidence(autoReconnectPreferenceEnabled: true))
    }
}

/// Recovered only on a fresh frame: a reconnected socket without a new
/// picture still reads "Reconnecting…".
@MainActor
final class FreshFrameRecoveryTests: XCTestCase {
    private func live() -> ReceiverSessionState {
        var state = ReceiverSessionState()
        _ = state.connectionAdopted(); _ = state.connectionEstablished()
        return state
    }

    func testReconnectedWithoutAFrameStillReadsReconnecting() {
        var state = live()
        _ = state.connectionLost(reason: .transportLost)
        var awaiting = ReceiverRecoveryPresentation.awaitingAfter(state, awaiting: false)
        XCTAssertTrue(awaiting)
        _ = state.connectionAdopted(); _ = state.connectionEstablished()
        awaiting = ReceiverRecoveryPresentation.awaitingAfter(state, awaiting: awaiting)
        XCTAssertEqual(ReceiverRecoveryPresentation.interruption(
            session: state, awaitingFrameAfterRecovery: awaiting, videoEnabled: true), .reconnecting)
        XCTAssertNil(ReceiverRecoveryPresentation.interruption(
            session: state, awaitingFrameAfterRecovery: false, videoEnabled: true), "a fresh frame ends it")
        XCTAssertNil(ReceiverRecoveryPresentation.interruption(
            session: state, awaitingFrameAfterRecovery: awaiting, videoEnabled: false), "no video, no frame to wait for")
    }

    func testFirstConnectAndDeliberateEndsDontWait() {
        var first = ReceiverSessionState()
        _ = first.connectionAdopted()
        XCTAssertFalse(ReceiverRecoveryPresentation.awaitingAfter(first, awaiting: false))
        var ended = live()
        _ = ended.connectionLost(reason: .explicitDisconnect)
        XCTAssertFalse(ReceiverRecoveryPresentation.awaitingAfter(ended, awaiting: true))
    }

    func testReceiverClearsTheWaitOnTheFirstFreshFrame() {
        let receiver = StreamReceiver(displayLayer: AVSampleBufferDisplayLayer(),
                                      deviceKind: "Test", fallbackServiceName: "Test",
                                      isPeerPinned: { _ in true })
        var state = live()
        _ = state.connectionLost(reason: .transportLost)
        receiver.applyUISessionSnapshot(state)
        XCTAssertTrue(receiver.awaitingFrameAfterRecovery)
        _ = state.connectionAdopted(); _ = state.connectionEstablished()
        receiver.applyUISessionSnapshot(state)
        XCTAssertTrue(receiver.awaitingFrameAfterRecovery, "connected is not recovered yet")
        receiver.applyFreshFrameSinceVideoReset(true)
        XCTAssertFalse(receiver.awaitingFrameAfterRecovery)
    }
}

final class RecoveryNoteTests: XCTestCase {
    func testWaitingForWiFiOnlyWithoutLocalNetworkOrRemoteRoute() {
        XCTAssertNotNil(ReceiverSessionInterruption.networkNote(.reconnecting, localNetworkAvailable: false,
                                                               remoteRouteConfigured: false))
        XCTAssertNotNil(ReceiverSessionInterruption.networkNote(.reconnectFailed, localNetworkAvailable: false,
                                                               remoteRouteConfigured: false))
        XCTAssertNil(ReceiverSessionInterruption.networkNote(.reconnecting, localNetworkAvailable: false,
                                                            remoteRouteConfigured: true), "Remote carries on")
        XCTAssertNil(ReceiverSessionInterruption.networkNote(.reconnecting, localNetworkAvailable: true,
                                                            remoteRouteConfigured: false))
        XCTAssertNil(ReceiverSessionInterruption.networkNote(.peerDisconnected, localNetworkAvailable: false,
                                                            remoteRouteConfigured: false), "the Mac said goodbye")
    }

    func testRetryNowIsOfferedMidRunToo() {
        XCTAssertTrue(ReceiverSessionInterruption.reconnecting.offersRetryNow)
        XCTAssertTrue(ReceiverSessionInterruption.reconnectFailed.offersRetryNow)
        XCTAssertTrue(ReceiverSessionInterruption.peerDisconnected.offersRetryNow)
        XCTAssertFalse(ReceiverSessionInterruption.paused.offersRetryNow)
        XCTAssertFalse(ReceiverSessionInterruption.unrecoverable.offersRetryNow)
    }
}
