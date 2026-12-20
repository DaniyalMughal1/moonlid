import MoonlidRelayClient
import MoonlidRelayProtocol
import Network
import XCTest

/// Connect from Anywhere, app side: the enrollment message, the decisions
/// around it, the grant hand-off and how a relayed connection is classified.
/// The relay transport itself is proven end to end in Relay/Server's tests.
final class RelayConnectFromAnywhereTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func keys() -> (mac: RelaySoftwareSigner, phone: RelaySoftwareSigner) {
        (RelaySoftwareSigner(), RelaySoftwareSigner())
    }

    private func frame(_ message: RelayEnrollWire.Message) throws -> Data {
        try JSONSerialization.data(withJSONObject: RelayEnrollWire.message(message))
    }

    // MARK: - Wire

    func testEveryEnrollMessageRoundTrips() throws {
        let (mac, phone) = keys()
        let pair = RelayPairID.derive(mac: mac.publicKey, phone: phone.publicKey)
        let messages: [RelayEnrollWire.Message] = [
            .request(phoneKey: phone.publicKey), .pending,
            .grant(url: "wss://relay.example.net/moonlid", macKey: mac.publicKey, pair: pair),
            .declined, .unavailable, .disable, .status(pair: pair), .status(pair: nil),
        ]
        for message in messages {
            XCTAssertEqual(RelayEnrollWire.decode(frame: try frame(message)), message)
        }
    }

    func testMalformedEnrollMessagesAreDropped() throws {
        func decode(_ object: [String: Any]) throws -> RelayEnrollWire.Message? {
            RelayEnrollWire.decode(frame: try JSONSerialization.data(withJSONObject: object))
        }
        XCTAssertNil(try decode(["type": "relayEnroll", "op": "request", "phoneKey": "not-a-key"]))
        XCTAssertNil(try decode(["type": "relayEnroll", "op": "grant", "url": "wss://x", "macKey": "x", "pair": "y"]))
        XCTAssertNil(try decode(["type": "relayEnroll", "op": "status", "pair": 5]))
        XCTAssertNil(try decode(["type": "relayEnroll", "op": "reboot"]))
        XCTAssertNil(try decode(["type": "remoteEndpoints", "op": "disable"]))
        let huge = ["type": "relayEnroll", "op": "pending", "pad": String(repeating: "x", count: 4096)]
        XCTAssertNil(try decode(huge))
    }

    func testGrantMustHashToThisPhonesKeyAndNameAnAcceptedRelay() {
        let (mac, phone) = keys()
        let other = RelaySoftwareSigner()
        let pair = RelayPairID.derive(mac: mac.publicKey, phone: phone.publicKey)
        XCTAssertNotNil(RelayEnrollWire.acceptedGrant(url: "wss://relay.example.net", macKey: mac.publicKey,
                                                      pair: pair, ownPhoneKey: phone.publicKey))
        // A pair built from someone else's phone key is not this phone's pair.
        XCTAssertNil(RelayEnrollWire.acceptedGrant(url: "wss://relay.example.net", macKey: mac.publicKey,
                                                   pair: pair, ownPhoneKey: other.publicKey))
        // Plain WebSocket only to this machine, and only in debug builds.
        XCTAssertNil(RelayEnrollWire.acceptedGrant(url: "ws://relay.example.net", macKey: mac.publicKey,
                                                   pair: pair, ownPhoneKey: phone.publicKey))
        XCTAssertNil(RelayEnrollWire.acceptedGrant(url: "https://relay.example.net", macKey: mac.publicKey,
                                                   pair: pair, ownPhoneKey: phone.publicKey))
        XCTAssertNil(RelayEnrollWire.acceptedGrant(url: "wss://user:pw@relay.example.net", macKey: mac.publicKey,
                                                   pair: pair, ownPhoneKey: phone.publicKey))
    }

    func testEnrollMessagesAreRateLimitedPerConnection() {
        var gate = RelayEnrollRateGate()
        for i in 0..<RelayEnrollRateGate.limit { XCTAssertTrue(gate.admit(now: Double(i))) }
        XCTAssertFalse(gate.admit(now: 4))
        XCTAssertTrue(gate.admit(now: 10.5))
    }

    // MARK: - Decisions

    func testMacAsksOnlyForANewPhoneKeyAndRespectsTheLimit() {
        let (mac, phone) = keys()
        let existing = enrollment(role: .mac, mac: mac, phone: phone, own: mac)
        XCTAssertEqual(RelayEnrollmentRequestPolicy.decide(relayConfigured: false, existing: nil,
                                                           requestedKey: phone.publicKey, enrolledCount: 0), .unavailable)
        XCTAssertEqual(RelayEnrollmentRequestPolicy.decide(relayConfigured: true, existing: nil,
                                                           requestedKey: phone.publicKey, enrolledCount: 0), .ask)
        XCTAssertEqual(RelayEnrollmentRequestPolicy.decide(relayConfigured: true, existing: existing,
                                                           requestedKey: phone.publicKey, enrolledCount: 1), .regrant)
        // A new key for the same device (reinstalled) is asked again and replaces it.
        XCTAssertEqual(RelayEnrollmentRequestPolicy.decide(relayConfigured: true, existing: existing,
                                                           requestedKey: RelaySoftwareSigner().publicKey,
                                                           enrolledCount: 16), .ask)
        XCTAssertEqual(RelayEnrollmentRequestPolicy.decide(relayConfigured: true, existing: nil,
                                                           requestedKey: phone.publicKey, enrolledCount: 16), .unavailable)
    }

    func testPhoneAndMacReconcileHalfKeptPairs() {
        let (mac, phone) = keys()
        let a = RelayPairID.derive(mac: mac.publicKey, phone: phone.publicKey)
        let b = RelayPairID.derive(mac: RelaySoftwareSigner().publicKey, phone: phone.publicKey)
        XCTAssertEqual(RelayEnrollmentReconcile.decide(local: nil, mac: nil), .keep)
        XCTAssertEqual(RelayEnrollmentReconcile.decide(local: a, mac: a), .keep)
        XCTAssertEqual(RelayEnrollmentReconcile.decide(local: a, mac: nil), .dropLocal)
        XCTAssertEqual(RelayEnrollmentReconcile.decide(local: nil, mac: a), .disableOnMac)
        XCTAssertEqual(RelayEnrollmentReconcile.decide(local: a, mac: b), .dropLocalAndDisableOnMac)
    }

    func testRelayRequestNeverOverridesDisconnectAutoReconnectBlockOrRepair() {
        func decide(_ intent: RelayConnectRequest.Intent, auto: Bool = true, suppressed: Bool = false,
                    blocked: Bool = false, pin: Bool = true) -> RelayConnectRequestPolicy.Decision {
            RelayConnectRequestPolicy.decide(intent: intent, autoReconnectEnabled: auto, suppressed: suppressed,
                                             blocked: blocked, pinMatches: pin)
        }
        XCTAssertEqual(decide(.automatic), .dial)
        XCTAssertEqual(decide(.automatic, auto: false), .ignore("Auto-Reconnect off"))
        XCTAssertEqual(decide(.automatic, suppressed: true), .ignore("disconnected by the user"))
        // The person tapped Connect: Auto-Reconnect and an earlier Disconnect don't stop it…
        XCTAssertEqual(decide(.manual, auto: false, suppressed: true), .dial)
        // …but a block or a changed pairing always does.
        XCTAssertEqual(decide(.manual, blocked: true), .ignore("blocked"))
        XCTAssertEqual(decide(.manual, pin: false), .ignore("pairing changed"))
    }

    func testLocalReturnWaitsOutAStaleDiscoveryButNotTheDevice() {
        var policy = RelayLocalReturnPolicy()
        policy.relayStarted(now: t0)
        XCTAssertTrue(policy.allowsReturn(requestedByPeer: true, now: t0.addingTimeInterval(1)))
        XCTAssertFalse(policy.allowsReturn(requestedByPeer: false, now: t0.addingTimeInterval(5)))
        XCTAssertTrue(policy.allowsReturn(requestedByPeer: false, now: t0.addingTimeInterval(RelayLocalReturnPolicy.baseDwell)))
    }

    func testAFailedReturnDoublesTheDwellAndAStableOneResetsIt() {
        var policy = RelayLocalReturnPolicy()
        policy.relayStarted(now: t0)
        policy.leftRelay(now: t0.addingTimeInterval(25))
        // Back on the relay 10 s later: the local route didn't hold.
        policy.relayStarted(now: t0.addingTimeInterval(35))
        XCTAssertEqual(policy.dwell, RelayLocalReturnPolicy.baseDwell * 2)
        policy.leftRelay(now: t0.addingTimeInterval(100))
        policy.relayStarted(now: t0.addingTimeInterval(110))
        XCTAssertEqual(policy.dwell, RelayLocalReturnPolicy.baseDwell * 4)
        for _ in 0..<10 {
            policy.leftRelay(now: t0)
            policy.relayStarted(now: t0)
        }
        XCTAssertEqual(policy.dwell, RelayLocalReturnPolicy.maxDwell)
        // Much later: the last return held.
        policy.leftRelay(now: t0)
        policy.relayStarted(now: t0.addingTimeInterval(3600))
        XCTAssertEqual(policy.dwell, RelayLocalReturnPolicy.baseDwell)
    }

    func testRouteChoiceGivesAPrivateNetworkAHeadStart() {
        XCTAssertEqual(RelayRouteChoice.decide(knockEligible: true, relayEnrolled: true), .knockThenRelay)
        XCTAssertEqual(RelayRouteChoice.decide(knockEligible: false, relayEnrolled: true), .relay)
        XCTAssertEqual(RelayRouteChoice.decide(knockEligible: true, relayEnrolled: false), .knock)
        XCTAssertEqual(RelayRouteChoice.decide(knockEligible: false, relayEnrolled: false), .none)
        XCTAssertLessThan(RelayRouteChoice.knockHeadStart, 5)
    }

    func testAStaleSessionYieldsToTheRelayButAFreshWinnerKeepsItsRoute() {
        // Not admitted, or admitted long ago and gone quiet: the authenticated
        // request means the device has no working route; move.
        XCTAssertTrue(RelaySessionYield.movesToRelay(ownerAdmittedAgo: nil))
        XCTAssertTrue(RelaySessionYield.movesToRelay(ownerAdmittedAgo: 120))
        // Connected moments ago: a request sent before that must not undo it.
        XCTAssertFalse(RelaySessionYield.movesToRelay(ownerAdmittedAgo: 0.3))
        XCTAssertFalse(RelaySessionYield.movesToRelay(ownerAdmittedAgo: RelaySessionYield.freshWindow - 0.1))
    }

    func testRelayRanksBelowEveryOtherRoute() {
        XCTAssertGreaterThan(RoutePriority.relayTier, RoutePriority.tier(.remote))
        XCTAssertEqual(RouteArbitration.decide(ownerTier: RoutePriority.relayTier,
                                               targetTier: RoutePriority.tier(.remote)), .migrate)
        XCTAssertEqual(RouteArbitration.decide(ownerTier: RoutePriority.relayTier,
                                               targetTier: RoutePriority.tier(.lan)), .migrate)
        XCTAssertEqual(RouteArbitration.decide(ownerTier: RoutePriority.tier(.lan),
                                               targetTier: RoutePriority.relayTier), .ignore)
    }

    func testForegroundStartsARunOnlyWithARelayRoute() {
        var policy = ExhaustedRecoveryPolicy()
        XCTAssertFalse(policy.shouldStartRun(for: .foreground, now: t0))
        XCTAssertTrue(policy.shouldStartRun(for: .relayAvailable, now: t0))
        // Still backed off like any other evidence.
        XCTAssertFalse(policy.shouldStartRun(for: .relayAvailable, now: t0.addingTimeInterval(1)))
    }

    // MARK: - Grant hand-off

    private func grant(_ expires: TimeInterval = 20) throws -> RelayGrant {
        let (mac, phone) = keys()
        return RelayGrant(endpoint: try RelayEndpoint("wss://relay.example.net"),
                          pair: RelayPairID.derive(mac: mac.publicKey, phone: phone.publicKey), role: .mac,
                          attempt: RelayRandom.token(16), ticket: RelayRandom.token(32),
                          expiresAt: Date().addingTimeInterval(expires))
    }

    func testAGrantOfferedFirstGoesToTheNextDialOnce() throws {
        let broker = RelayGrantBroker()
        let queue = DispatchQueue(label: "test")
        let offered = try grant()
        XCTAssertFalse(broker.offer(offered, peerID: "p"))
        let got = expectation(description: "grant")
        _ = broker.take(peerID: "p", timeout: 5, queue: queue) { grant in
            XCTAssertEqual(grant, offered)
            got.fulfill()
        }
        wait(for: [got], timeout: 2)
        // Used once: the next dial waits.
        let none = expectation(description: "nothing left")
        _ = broker.take(peerID: "p", timeout: 0.2, queue: queue) { grant in
            XCTAssertNil(grant)
            none.fulfill()
        }
        wait(for: [none], timeout: 2)
    }

    func testAWaitingDialTakesTheGrantAndAnExpiredOneIsNeverHandedOut() throws {
        let broker = RelayGrantBroker()
        let queue = DispatchQueue(label: "test")
        let offered = try grant()
        let got = expectation(description: "grant")
        _ = broker.take(peerID: "p", timeout: 5, queue: queue) { grant in
            XCTAssertEqual(grant, offered)
            got.fulfill()
        }
        XCTAssertTrue(broker.hasWaiter(peerID: "p"))
        XCTAssertTrue(broker.offer(offered, peerID: "p"))
        wait(for: [got], timeout: 2)

        XCTAssertFalse(broker.offer(try grant(0.5), peerID: "q"))
        let stale = expectation(description: "expired grant not used")
        _ = broker.take(peerID: "q", timeout: 0.2, queue: queue) { grant in
            XCTAssertNil(grant)
            stale.fulfill()
        }
        wait(for: [stale], timeout: 2)
    }

    func testANewerWaitAndDiscardEndTheOldOne() throws {
        let broker = RelayGrantBroker()
        let queue = DispatchQueue(label: "test")
        let superseded = expectation(description: "superseded")
        _ = broker.take(peerID: "p", timeout: 5, queue: queue) { grant in
            XCTAssertNil(grant)
            superseded.fulfill()
        }
        let discarded = expectation(description: "discarded")
        _ = broker.take(peerID: "p", timeout: 5, queue: queue) { grant in
            XCTAssertNil(grant)
            discarded.fulfill()
        }
        wait(for: [superseded], timeout: 2)
        XCTAssertFalse(broker.offer(try grant(), peerID: "r"))
        broker.discard(peerID: "p")
        broker.discard(peerID: "r")
        wait(for: [discarded], timeout: 2)
        let nothing = expectation(description: "discarded grant gone")
        _ = broker.take(peerID: "r", timeout: 0.2, queue: queue) { grant in
            XCTAssertNil(grant)
            nothing.fulfill()
        }
        wait(for: [nothing], timeout: 2)
    }

    func testACancelledWaitIsNeverCalled() throws {
        let broker = RelayGrantBroker()
        let queue = DispatchQueue(label: "test")
        let wait = broker.take(peerID: "p", timeout: 0.2, queue: queue) { _ in XCTFail("cancelled wait ran") }
        wait.cancel()
        XCTAssertFalse(broker.hasWaiter(peerID: "p"))
        XCTAssertFalse(broker.offer(try grant(), peerID: "p"))
        let settle = expectation(description: "past the timeout")
        queue.asyncAfter(deadline: .now() + 0.4) { settle.fulfill() }
        self.wait(for: [settle], timeout: 2)
    }

    // MARK: - Credentials

    private func enrollment(role: RelayRole, mac: RelaySoftwareSigner, phone: RelaySoftwareSigner,
                            own: RelaySoftwareSigner, pin: Data = Data("pin".utf8)) -> RelayEnrollment {
        RelayEnrollment(peerID: "peer", pinDigest: RemoteEndpointsWire.pinDigest(pin),
                        endpoint: "wss://relay.example.net", role: role, macKey: mac.publicKey,
                        phoneKey: phone.publicKey, keyKind: .software, ownKey: own.rawRepresentation,
                        enrolledAt: t0)
    }

    func testAnEnrollmentSignsOnlyWithItsOwnRoleKey() throws {
        let (mac, phone) = keys()
        let good = enrollment(role: .phone, mac: mac, phone: phone, own: phone)
        let credential = try XCTUnwrap(good.credential())
        XCTAssertEqual(credential.pair, RelayPairID.derive(mac: mac.publicKey, phone: phone.publicKey))
        XCTAssertEqual(good.peerKey, mac.publicKey)
        // A key that isn't this role's public key is unusable.
        XCTAssertNil(enrollment(role: .phone, mac: mac, phone: phone, own: mac).credential())
        XCTAssertNil(enrollment(role: .mac, mac: mac, phone: phone, own: phone).credential())
    }

    func testAChangedPinVoidsTheEnrollment() {
        let (mac, phone) = keys()
        let store = InMemoryRelayEnrollmentStore()
        store.save(enrollment(role: .phone, mac: mac, phone: phone, own: phone, pin: Data("old".utf8)))
        XCTAssertNotNil(store.valid(peerID: "peer", pin: Data("old".utf8)))
        XCTAssertNil(store.valid(peerID: "peer", pin: Data("new".utf8)))
        // Deleted, not just hidden: the old pairing's credential is gone.
        XCTAssertNil(store.enrollment(peerID: "peer"))
        store.save(enrollment(role: .phone, mac: mac, phone: phone, own: phone))
        XCTAssertNil(store.valid(peerID: "peer", pin: nil))
        XCTAssertNil(store.enrollment(peerID: "peer"))
    }

    func testEnrollmentSurvivesCoding() throws {
        let (mac, phone) = keys()
        let record = enrollment(role: .mac, mac: mac, phone: phone, own: mac)
        let decoded = try JSONDecoder().decode(RelayEnrollment.self, from: JSONEncoder().encode(record))
        XCTAssertEqual(decoded, record)
        XCTAssertNotNil(decoded.credential())
    }

    // MARK: - Configuration

    func testNoRelayURLMeansNoRelay() {
        XCTAssertNil(RelayConfiguration.configuredEndpoint(info: [:], environment: [:]))
        XCTAssertNil(RelayConfiguration.configuredEndpoint(info: ["MoonlidRelayURL": ""], environment: [:]))
        XCTAssertNil(RelayConfiguration.configuredEndpoint(info: ["MoonlidRelayURL": "$(MOONLID_RELAY_URL)"], environment: [:]))
        XCTAssertNil(RelayConfiguration.configuredEndpoint(info: ["MoonlidRelayURL": "http://relay.example.net"], environment: [:]))
        XCTAssertEqual(RelayConfiguration.configuredEndpoint(info: ["MoonlidRelayURL": "wss://relay.example.net/m"],
                                                             environment: [:])?.host, "relay.example.net")
        #if DEBUG
        XCTAssertEqual(RelayConfiguration.configuredEndpoint(info: [:], environment: ["MOONLID_RELAY_URL": "ws://127.0.0.1:8787"])?
            .host, "127.0.0.1")
        #endif
    }

    // MARK: - Classification

    func testOnlyLoopbackEndpointsCanBeRelayAdapters() {
        let port = NWEndpoint.Port(rawValue: 50123)!
        XCTAssertEqual(RelayRouteRegistry.port(of: .hostPort(host: "127.0.0.1", port: port)), 50123)
        XCTAssertEqual(RelayRouteRegistry.port(of: .hostPort(host: "::1", port: port)), 50123)
        XCTAssertNil(RelayRouteRegistry.port(of: .hostPort(host: "192.168.1.20", port: port)))
        XCTAssertNil(RelayRouteRegistry.port(of: .hostPort(host: "100.64.1.2", port: port)))
        XCTAssertNil(RelayRouteRegistry.port(of: nil))
        XCTAssertNil(RelayRouteRegistry.shared.entry(port: 50123))
    }

    func testARelayedConnectionIsRemoteAndSaysRelay() {
        let path = ConnectionPathDescription.relayed
        XCTAssertEqual(path.route, .remote)
        XCTAssertFalse(path.isDirectCable)
        XCTAssertEqual(path.label, "Relay")
        XCTAssertEqual(ConnectionPathDescription.label(route: .remote, description: path), "Relay")
        XCTAssertNotEqual(ConnectionPathDescription(route: .remote), path)
        let status = ActiveConnectionStatus.route(path)
        XCTAssertEqual(status.label, "Relay")
        XCTAssertEqual(status.symbol, "globe")
        XCTAssertTrue(status.detail?.contains("relay") ?? false)
    }
}
