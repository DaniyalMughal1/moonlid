import XCTest
@testable import MoonlidRelayProtocol

final class RelayProtocolTests: XCTestCase {
    private func pair() throws -> (RelaySoftwareSigner, RelaySoftwareSigner, RelayPairKeys) {
        let mac = RelaySoftwareSigner()
        let phone = RelaySoftwareSigner()
        return (mac, phone, try RelayPairKeys(mac: mac.publicKey, phone: phone.publicKey))
    }

    func testPairIDIsSelfCertifyingAndOrderSensitive() throws {
        let (mac, phone, keys) = try pair()
        XCTAssertEqual(keys.pairID, RelayPairID.derive(mac: mac.publicKey, phone: phone.publicKey))
        XCTAssertNotEqual(keys.pairID, RelayPairID.derive(mac: phone.publicKey, phone: mac.publicKey))
        XCTAssertEqual(keys.pairID.rawValue.count, 22)
        // Fresh keys on either side make a different pair (re-pair, or off and on).
        XCTAssertNotEqual(keys.pairID, RelayPairID.derive(mac: RelaySoftwareSigner().publicKey, phone: phone.publicKey))
        XCTAssertThrowsError(try RelayPairKeys(mac: mac.publicKey, phone: mac.publicKey))
    }

    func testProofBindsNonceRoleAndKeys() throws {
        let (mac, phone, keys) = try pair()
        let nonce = RelayRandom.token(32)
        let proof = try RelayAuth.proof(nonce: nonce, role: .mac, keys: keys, signer: mac)
        XCTAssertTrue(RelayAuth.verify(proof, nonce: nonce, role: .mac))
        // Another connection's nonce, or the other role, fails.
        XCTAssertFalse(RelayAuth.verify(proof, nonce: RelayRandom.token(32), role: .mac))
        XCTAssertFalse(RelayAuth.verify(proof, nonce: nonce, role: .phone))
        // The iPhone's key can't prove the Mac role, and vice versa.
        XCTAssertThrowsError(try RelayAuth.proof(nonce: nonce, role: .mac, keys: keys, signer: phone))
        // A claimed pair ID that doesn't hash from the keys fails.
        var forged = proof
        forged.pair = RelayPairID.derive(mac: RelaySoftwareSigner().publicKey, phone: phone.publicKey)
        XCTAssertFalse(RelayAuth.verify(forged, nonce: nonce, role: .mac))
        // Swapping in an attacker key with its own signature fails the pair hash.
        let attacker = RelaySoftwareSigner()
        var swapped = try RelayAuth.proof(nonce: nonce, role: .mac,
                                          keys: RelayPairKeys(mac: attacker.publicKey, phone: phone.publicKey),
                                          signer: attacker)
        swapped.pair = keys.pairID
        XCTAssertFalse(RelayAuth.verify(swapped, nonce: nonce, role: .mac))
    }

    func testSealedRequestOpensOnceForTheRightKeyAndPair() throws {
        let (_, phone, keys) = try pair()
        var guardian = RelayReplayGuard()
        let request = RelayConnectRequest(pair: keys.pairID, intent: .manual, recovering: true)
        let sealed = try RelayRequestSeal.seal(request, signer: phone)
        let opened = RelayRequestSeal.open(sealed, phoneKey: keys.phone, expectedPair: keys.pairID, replay: &guardian)
        XCTAssertEqual(try opened.get(), request)
        // The relay replays it: refused.
        XCTAssertEqual(RelayRequestSeal.open(sealed, phoneKey: keys.phone, expectedPair: keys.pairID,
                                             replay: &guardian), .failure(.replayed))
        // Another key, another pair.
        XCTAssertEqual(RelayRequestSeal.open(sealed, phoneKey: RelaySoftwareSigner().publicKey,
                                             expectedPair: keys.pairID, replay: &guardian), .failure(.badSignature))
        let other = RelayPairID.derive(mac: RelaySoftwareSigner().publicKey, phone: phone.publicKey)
        var fresh = RelayReplayGuard()
        XCTAssertEqual(RelayRequestSeal.open(sealed, phoneKey: keys.phone, expectedPair: other, replay: &fresh),
                       .failure(.wrongPair))
    }

    func testSealedRequestOutsideClockWindowIsStale() throws {
        let (_, phone, keys) = try pair()
        var guardian = RelayReplayGuard()
        let old = RelayConnectRequest(pair: keys.pairID, intent: .automatic, recovering: false,
                                      issuedAt: Date().addingTimeInterval(-RelayLimits.requestClockSkew - 5))
        let sealed = try RelayRequestSeal.seal(old, signer: phone)
        XCTAssertEqual(RelayRequestSeal.open(sealed, phoneKey: keys.phone, expectedPair: keys.pairID, replay: &guardian),
                       .failure(.stale))
        XCTAssertEqual(guardian.count, 0)
    }

    func testTamperedRequestFailsSignature() throws {
        let (_, phone, keys) = try pair()
        var guardian = RelayReplayGuard()
        let sealed = try RelayRequestSeal.seal(RelayConnectRequest(pair: keys.pairID, intent: .automatic, recovering: false),
                                               signer: phone)
        // Flip the intent inside the body while keeping the signature.
        let outer = try JSONSerialization.jsonObject(with: RelayBase64URL.decode(sealed)!) as! [String: String]
        var body = String(decoding: RelayBase64URL.decode(outer["body"]!)!, as: UTF8.self)
        body = body.replacingOccurrences(of: "automatic", with: "manual")
        let tampered = RelayBase64URL.encode(try JSONSerialization.data(withJSONObject: [
            "body": RelayBase64URL.encode(Data(body.utf8)), "sig": outer["sig"]!]))
        XCTAssertEqual(RelayRequestSeal.open(tampered, phoneKey: keys.phone, expectedPair: keys.pairID, replay: &guardian),
                       .failure(.badSignature))
    }

    func testReplayGuardIsBoundedAndForgetsOnlyExpiredNonces() {
        var guardian = RelayReplayGuard(capacity: 8)
        let now = Date()
        for index in 0..<8 { XCTAssertTrue(guardian.admit("n\(index)", now: now)) }
        // Full of fresh nonces: refuse rather than evict one that could replay.
        XCTAssertFalse(guardian.admit("late", now: now))
        // Once the window passes, old ones go and new ones fit.
        let later = now.addingTimeInterval(2 * RelayLimits.requestClockSkew + 1)
        XCTAssertTrue(guardian.admit("late", now: later))
        XCTAssertTrue(guardian.admit("n0", now: later))
    }

    func testEndpointRequiresTLSExceptLocalDevelopment() throws {
        XCTAssertEqual(try RelayEndpoint("wss://relay.example.org").controlURL.absoluteString,
                       "wss://relay.example.org/v1/control")
        XCTAssertEqual(try RelayEndpoint("wss://example.org/moonlid/").streamURL.absoluteString,
                       "wss://example.org/moonlid/v1/stream")
        XCTAssertThrowsError(try RelayEndpoint("ws://relay.example.org"))
        XCTAssertThrowsError(try RelayEndpoint("ws://127.0.0.1:8787"))
        XCTAssertNoThrow(try RelayEndpoint("ws://127.0.0.1:8787", allowLoopbackPlaintext: true))
        XCTAssertThrowsError(try RelayEndpoint("ws://192.168.1.4:8787", allowLoopbackPlaintext: true))
        XCTAssertThrowsError(try RelayEndpoint("https://relay.example.org"))
        XCTAssertThrowsError(try RelayEndpoint("wss://user:pw@relay.example.org"))
        XCTAssertThrowsError(try RelayEndpoint("wss://relay.example.org/?token=1"))
        XCTAssertThrowsError(try RelayEndpoint("wss://relay.example.org:0"))
    }

    func testControlMessagesRoundTripAndRejectOversize() throws {
        var message = RelayControlMessage(.incoming)
        message.pair = RelayPairID.derive(mac: RelaySoftwareSigner().publicKey, phone: RelaySoftwareSigner().publicKey)
        message.attempt = RelayRandom.token(16)
        message.ticket = RelayRandom.token(32)
        message.expiresIn = 20
        XCTAssertEqual(try RelayControlMessage.decode(message.encoded()), message)
        // Unknown kinds and reasons from a newer service still decode.
        let future = try RelayControlMessage.decode(Data(#"{"t":"teleport","reason":"solar-flare"}"#.utf8))
        XCTAssertEqual(future.t, .unknown)
        XCTAssertEqual(future.reason?.rawValue, "solar-flare")
        message.request = String(repeating: "a", count: RelayLimits.maxControlMessageBytes)
        XCTAssertThrowsError(try message.encoded())
        XCTAssertThrowsError(try RelayControlMessage.decode(Data(repeating: 0x20, count: RelayLimits.maxControlMessageBytes + 1)))
    }

    func testBase64URLRejectsNonURLAlphabet() {
        let data = RelayRandom.bytes(33)
        XCTAssertEqual(RelayBase64URL.decode(RelayBase64URL.encode(data)), data)
        XCTAssertNil(RelayBase64URL.decode("ab+/"))
        XCTAssertNil(RelayBase64URL.decode("ab=="))
    }

    func testConstantTimeEqual() {
        XCTAssertTrue(relayConstantTimeEqual(Data([1, 2, 3]), Data([1, 2, 3])))
        XCTAssertFalse(relayConstantTimeEqual(Data([1, 2, 3]), Data([1, 2, 4])))
        XCTAssertFalse(relayConstantTimeEqual(Data([1, 2]), Data([1, 2, 3])))
    }
}
