import Foundation
import XCTest

/// Skydive Remote: a phone already paired over Wi-Fi was plugged in when the
/// Mac app relaunched. The Mac didn't know which cable it was on, started a
/// USB pairing, both owners accepted the code again, and the Mac then refused
/// every reconnect ("media auto-connect suppressed reason=pairingInProgress")
/// because the USB path never finished the pairing that accepting it began.
final class SkydivePairingRecoveryTests: XCTestCase {
    private let phoneID = "11111111-1111-1111-1111-111111111111"

    private func hello(key: String) -> PairingHello {
        PairingHandshake(role: .responder, deviceID: phoneID, displayName: "iPhone",
                         identitySPKI: TestSPKI.of(key)).localHello
    }

    // MARK: Pairing hold expiry

    func testAPairingThatNeverReportsBackStopsHoldingOffTheConnection() {
        var policy = AutoConnectPolicy(knownIdentifiers: ["install:\(phoneID)"])
        let start = Date(timeIntervalSince1970: 1_000)
        policy.beginPairing(["install:\(phoneID)"], now: start)
        XCTAssertTrue(policy.isPairing(["install:\(phoneID)"]))
        XCTAssertNil(policy.beginAutomaticAttempt(logicalID: phoneID, identifiers: ["install:\(phoneID)"], hasSessionOwner: false))

        XCTAssertEqual(policy.stalePairings(now: start.addingTimeInterval(179)), [])
        XCTAssertEqual(policy.stalePairings(now: start.addingTimeInterval(AutoConnectPolicy.pairingSuppressionLimit)),
                       ["install:\(phoneID)"])

        policy.finishPairing(["install:\(phoneID)"])
        XCTAssertEqual(policy.stalePairings(now: start.addingTimeInterval(1_000)), [])
        XCTAssertNotNil(policy.beginAutomaticAttempt(logicalID: phoneID, identifiers: ["install:\(phoneID)"], hasSessionOwner: false))
    }

    func testBeginningTheSamePairingAgainKeepsItsFirstStart() {
        var policy = AutoConnectPolicy()
        let start = Date(timeIntervalSince1970: 1_000)
        policy.beginPairing(["install:a"], now: start)
        policy.beginPairing(["install:a"], now: start.addingTimeInterval(170))
        XCTAssertEqual(policy.stalePairings(now: start.addingTimeInterval(180)), ["install:a"])
    }

    // MARK: Recognizing an already-paired phone without a code

    func testOnlyAPeerPinnedWithThisExactKeyIsRecognized() {
        let phone = hello(key: "phone identity")
        XCTAssertTrue(PairingWithdrawal.peerIsPinned(phone, existingPin: TestSPKI.of("phone identity")))
        XCTAssertFalse(PairingWithdrawal.peerIsPinned(phone, existingPin: nil), "a new phone still pairs with a code")
        XCTAssertFalse(PairingWithdrawal.peerIsPinned(phone, existingPin: TestSPKI.of("someone else")),
                       "a changed key still goes through the ceremony, which refuses it")
        let malformed = PairingHello(version: phone.version, deviceID: "not-a-uuid", displayName: phone.displayName,
                                     identitySPKI: phone.identitySPKI, ephemeralPublicKey: phone.ephemeralPublicKey,
                                     nonce: phone.nonce)
        XCTAssertFalse(PairingWithdrawal.peerIsPinned(malformed, existingPin: TestSPKI.of("phone identity")))
    }

    func testTheResponderReadsAWithdrawalOnlyInPlaceOfTheReveal() throws {
        XCTAssertThrowsError(try PairingWithdrawal.revealedHello(PairingWithdrawal.envelope)) {
            XCTAssertEqual($0 as? PairingError, .withdrawnBeforeCode)
        }
        let mac = PairingHandshake(role: .initiator, deviceID: "22222222-2222-2222-2222-222222222222",
                                   displayName: "Mac", identitySPKI: TestSPKI.of("mac identity")).localHello
        XCTAssertEqual(try PairingWithdrawal.revealedHello(.helloReveal(mac)), mac)
        // An authenticated abort belongs to the later trust steps, and a plain hello isn't a reveal.
        XCTAssertThrowsError(try PairingWithdrawal.revealedHello(.step(.abort, Data([1, 2, 3])))) {
            XCTAssertEqual($0 as? PairingError, .malformedMessage)
        }
        XCTAssertThrowsError(try PairingWithdrawal.revealedHello(.hello(mac))) {
            XCTAssertEqual($0 as? PairingError, .malformedMessage)
        }
    }

    func testAWithdrawalReadsAsCancelledAndNeverAsASuccess() {
        XCTAssertEqual(RemotePairingFailure.classify(PairingError.withdrawnBeforeCode, cancelledByUser: false,
                                                     deadlineFired: false, handshakeReached: false),
                       .cancelledByPeer)
    }

    // MARK: The USB path finishes what accepting its code began

    func testTheUSBPairingPathFinishesItsPairingAndRecognizesKnownPhones() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Mac/OpenSidecarMacApp.swift"), encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "private func attemptUSBPairingIfNeeded("))
        let end = try XCTUnwrap(source.range(of: "\n    }\n", range: start.upperBound..<source.endIndex))
        let body = source[start.lowerBound..<end.upperBound]
        XCTAssertTrue(body.contains("withdrawIfPinned: true"), "a phone already pinned is recognized, not re-paired")
        XCTAssertTrue(body.contains("finishExplicitPairing(peerID: paired.peerID, success: true)"),
                      "success must end the pairing hold")
        XCTAssertTrue(body.contains("finishAllExplicitPairing(success: false)"), "failure must end the pairing hold")
        XCTAssertTrue(body.contains("catch let known as PairingAlreadyPinned"))
    }
}
