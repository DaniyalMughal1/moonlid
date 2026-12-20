#if canImport(Network)
import Foundation
import Network
import XCTest
import MoonlidRelayProtocol
import MoonlidRelayClient
@testable import MoonlidRelayServer

/// Agent alert push end to end through a real relay on 127.0.0.1: the apps'
/// own client (presence, one-shot registration) and raw control connections
/// for what a well-behaved client never sends. APNs is a fake transport, or
/// the real URLSession transport against a local stand-in; never Apple.
final class RelayAlertEndToEndTests: XCTestCase {
    private let token = String(repeating: "ab", count: 32)

    private func harness(_ fake: FakeAPNs? = FakeAPNs(), log: Collected<String>? = nil,
                         configure: @escaping (inout RelayServerConfiguration) -> Void = { _ in }) throws -> RelayHarness {
        try RelayHarness { configuration in
            if let fake {
                configuration.apns = try! APNsTestKey.configuration()
                configuration.apnsTransport = fake
            }
            if let log { configuration.log = { log.append($0) } }
            configure(&configuration)
        }
    }

    private func register(_ h: RelayHarness, _ device: RelayPushDevice,
                          credential: RelayCredential? = nil) async -> RelayOneShot.PushRegistrationOutcome {
        await withCheckedContinuation { continuation in
            RelayOneShot.registerPush(endpoint: h.endpoint, credential: credential ?? h.phoneCredential, device: device,
                                      queue: h.queue) { continuation.resume(returning: $0) }
        }
    }

    private func unregister(_ h: RelayHarness) async -> RelayOneShot.PushRegistrationOutcome {
        await withCheckedContinuation { continuation in
            RelayOneShot.unregisterPush(endpoint: h.endpoint, credential: h.phoneCredential, queue: h.queue) {
                continuation.resume(returning: $0)
            }
        }
    }

    private func send(_ presence: RelayPresence, _ alert: RelayAlert, pair: RelayPairID) async -> RelayAlertResult {
        await withCheckedContinuation { continuation in
            presence.sendAlert(alert, pair: pair) { continuation.resume(returning: $0) }
        }
    }

    private func alert(_ kind: RelayAlertKind = .needsYou, sound: RelayAlertSound = .needsYou) -> RelayAlert {
        RelayAlert(id: UUID(), kind: kind, sound: sound, expiresIn: 300)
    }

    // MARK: - Without APNs

    func testAnUnconfiguredRelayRefusesCleanlyAndAnswersAsBefore() async throws {
        let h = try harness(nil)
        defer { h.server.shutdown() }
        // The apps' client: no push here, said at once.
        let registered = await register(h, RelayPushDevice(tokenHex: token, environment: .sandbox))
        XCTAssertEqual(registered, .answered(.unavailable))
        let presence = try await h.startPresence { _ in }
        defer { presence.stop() }
        XCTAssertFalse(h.queue.sync { presence.alertsAvailable })
        let sent = await send(presence, alert(), pair: h.keys.pairID)
        XCTAssertEqual(sent, .unavailable)

        // On the wire: `ready` has no alerts field, and each request gets a
        // clear "unavailable" without closing the connection.
        let phone = RawControl(h, role: .phone, credentials: [h.phoneCredential])
        let ready = try await phone.start()
        XCTAssertNil(ready.alerts)
        var request = RelayControlMessage(.pushRegister)
        request.pair = h.keys.pairID
        request.push = RelayPushDevice(tokenHex: token, environment: .sandbox)
        try await assertEqual(try await phone.exchange(request, expecting: .pushRegistration).registration, .unavailable)
        let mac = RawControl(h, role: .mac, credentials: [RelayCredential(keys: h.keys, signer: h.macSigner)])
        _ = try await mac.start()
        var raw = RelayControlMessage(.alert)
        raw.pair = h.keys.pairID
        raw.alert = alert()
        try await assertEqual(try await mac.exchange(raw, expecting: .alertResult).result, .unavailable)
        XCTAssertTrue(phone.closed.all.isEmpty && mac.closed.all.isEmpty)
        XCTAssertEqual(try h.stats().pushRegistrations, 0)
        phone.socket.close()
        mac.socket.close()
    }

    // MARK: - Success

    func testARegisteredIPhoneGetsTheMacsAlert() async throws {
        let fake = FakeAPNs()
        let log = Collected<String>()
        let h = try harness(fake, log: log)
        defer { h.server.shutdown() }
        let tag = RelayPushDevice.makeTag()
        let registered = await register(h, RelayPushDevice(tokenHex: token, environment: .sandbox, tag: tag))
        XCTAssertEqual(registered, .answered(.registered))
        let presence = try await h.startPresence { _ in }
        defer { presence.stop() }
        XCTAssertTrue(h.queue.sync { presence.alertsAvailable })

        let sent = alert(.needsYou, sound: .customNeedsYou)
        let result = await send(presence, sent, pair: h.keys.pairID)
        XCTAssertEqual(result, .sent)
        let request = try XCTUnwrap(fake.requests.first)
        XCTAssertEqual(request.url.absoluteString, "https://api.sandbox.push.apple.com/3/device/\(token)")
        XCTAssertEqual(request.headers["apns-collapse-id"], sent.id.uuidString)
        XCTAssertEqual(request.headers["apns-topic"], "com.example.moonlid")
        XCTAssertTrue(request.headers["authorization"]?.hasPrefix("bearer ") == true)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        XCTAssertEqual(Set(payload.keys), ["aps", "e", "r", "k", "m"])
        XCTAssertEqual(payload["m"] as? String, tag)
        XCTAssertEqual((payload["aps"] as? [String: Any])?["sound"] as? String, "Moonlid-Custom-Needs-You.wav")
        XCTAssertEqual(try h.stats().pushesSent, 1)

        // The log names the pair's short ID and the status, nothing else.
        let lines = log.all.filter { $0.hasPrefix("push") }
        XCTAssertTrue(lines.contains("push registered \(h.keys.pairID) sandbox"), "\(lines)")
        XCTAssertTrue(lines.contains("push sent \(h.keys.pairID) 200"), "\(lines)")
        for line in log.all {
            XCTAssertFalse(line.contains(token) || line.contains(tag) || line.contains("bearer")
                           || line.contains(sent.id.uuidString) || line.contains("An agent"), line)
        }
    }

    func testThePayloadCarriesMOnlyWhenATagWasRegistered() async throws {
        let fake = FakeAPNs()
        let h = try harness(fake)
        defer { h.server.shutdown() }
        _ = await register(h, RelayPushDevice(tokenHex: token, environment: .production))
        let presence = try await h.startPresence { _ in }
        defer { presence.stop() }
        let result = await send(presence, alert(.ready, sound: .none), pair: h.keys.pairID)
        XCTAssertEqual(result, .sent)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(fake.requests.first).body) as? [String: Any])
        XCTAssertEqual(Set(payload.keys), ["aps", "e", "r", "k"])
        XCTAssertNil((payload["aps"] as? [String: Any])?["sound"])
    }

    func testTheRealTransportReachesALocalAPNs() async throws {
        let apns = try LocalAPNs()
        defer { apns.stop() }
        let h = try RelayHarness { $0.apns = try! APNsTestKey.configuration(origin: apns.origin) }
        defer { h.server.shutdown() }
        let registered = await register(h, RelayPushDevice(tokenHex: token, environment: .production))
        XCTAssertEqual(registered, .answered(.registered))
        let presence = try await h.startPresence { _ in }
        defer { presence.stop() }
        let first = await send(presence, alert(), pair: h.keys.pairID)
        XCTAssertEqual(first, .sent)
        let received = try XCTUnwrap(apns.requests.first)
        XCTAssertEqual(received.path, "/3/device/\(token)")
        XCTAssertEqual(received.headers["apns-push-type"], "alert")
        XCTAssertEqual(received.headers["apns-priority"], "10")
        XCTAssertTrue(received.headers["authorization"]?.hasPrefix("bearer ") == true)
        // Apple says the token is gone: the relay forgets it.
        apns.reply(status: 410, body: #"{"reason":"Unregistered"}"#)
        let second = await send(presence, alert(), pair: h.keys.pairID)
        XCTAssertEqual(second, .noRegistration)
        XCTAssertEqual(try h.stats().pushRegistrations, 0)
    }

    // MARK: - Bound to the pair

    func testRegistrationsAndAlertsNeverCrossPairs() async throws {
        let fake = FakeAPNs()
        let h = try harness(fake)
        defer { h.server.shutdown() }
        await assertEqual(await register(h, RelayPushDevice(tokenHex: token, environment: .sandbox)), .answered(.registered))

        // Another Mac paired with the same iPhone: its own pair has no registration…
        let otherMac = RelaySoftwareSigner()
        let otherKeys = try RelayPairKeys(mac: otherMac.publicKey, phone: h.phoneSigner.publicKey)
        let other = RawControl(h, role: .mac, credentials: [RelayCredential(keys: otherKeys, signer: otherMac)])
        _ = try await other.start()
        var own = RelayControlMessage(.alert)
        own.pair = otherKeys.pairID
        own.alert = alert()
        try await assertEqual(try await other.exchange(own, expecting: .alertResult).result, .noRegistration)
        // …and it can't send for the pair it didn't prove.
        var foreign = own
        foreign.pair = h.keys.pairID
        try await assertEqual(try await other.exchange(foreign, expecting: .alertResult).result, .rejected)
        XCTAssertTrue(fake.requests.isEmpty)

        // An iPhone of another pair can't register (or unregister) for this one.
        let strangerPhone = RelaySoftwareSigner()
        let strangerKeys = try RelayPairKeys(mac: otherMac.publicKey, phone: strangerPhone.publicKey)
        let stranger = RawControl(h, role: .phone, credentials: [RelayCredential(keys: strangerKeys, signer: strangerPhone)])
        _ = try await stranger.start()
        var hijack = RelayControlMessage(.pushRegister)
        hijack.pair = h.keys.pairID
        hijack.push = RelayPushDevice(tokenHex: String(repeating: "ef", count: 32), environment: .sandbox)
        try await assertEqual(try await stranger.exchange(hijack, expecting: .pushRegistration).registration, .rejected)
        var drop = RelayControlMessage(.pushUnregister)
        drop.pair = h.keys.pairID
        try await assertEqual(try await stranger.exchange(drop, expecting: .pushRegistration).registration, .rejected)
        // Nor can this pair's Mac register, or its iPhone send an alert.
        let mac = RawControl(h, role: .mac, credentials: [h.macCredential])
        _ = try await mac.start()
        try await assertEqual(try await mac.exchange(hijack, expecting: .pushRegistration).registration, .rejected)
        let phone = RawControl(h, role: .phone, credentials: [h.phoneCredential])
        _ = try await phone.start()
        try await assertEqual(try await phone.exchange(foreign, expecting: .alertResult).result, .rejected)

        // The pair's registration is untouched: its own Mac reaches the right token.
        try await assertEqual(try await mac.exchange(foreign, expecting: .alertResult).result, .sent)
        XCTAssertEqual(fake.requests.map { $0.url.lastPathComponent }, [token])
        for raw in [other, stranger, mac, phone] { raw.socket.close() }
    }

    // MARK: - Lifecycle

    func testANewTokenReplacesTheOldOneAndEnvironmentPicksTheHost() async throws {
        let fake = FakeAPNs()
        let h = try harness(fake)
        defer { h.server.shutdown() }
        let presence = try await h.startPresence { _ in }
        defer { presence.stop() }
        await assertEqual(await register(h, RelayPushDevice(tokenHex: token, environment: .sandbox)), .answered(.registered))
        await assertEqual(await send(presence, alert(), pair: h.keys.pairID), .sent)
        let rotated = String(repeating: "cd", count: 32)
        await assertEqual(await register(h, RelayPushDevice(tokenHex: rotated, environment: .production)), .answered(.registered))
        await assertEqual(await send(presence, alert(), pair: h.keys.pairID), .sent)
        XCTAssertEqual(fake.requests.map(\.url.absoluteString), [
            "https://api.sandbox.push.apple.com/3/device/\(token)",
            "https://api.push.apple.com/3/device/\(rotated)",
        ])
        XCTAssertEqual(try h.stats().pushRegistrations, 1)
        // Unregistering drops it.
        await assertEqual(await unregister(h), .answered(.unregistered))
        await assertEqual(await send(presence, alert(), pair: h.keys.pairID), .noRegistration)
        XCTAssertEqual(fake.requests.count, 2)
    }

    func testRevokingThePairDropsItsRegistration() async throws {
        let h = try harness()
        defer { h.server.shutdown() }
        await assertEqual(await register(h, RelayPushDevice(tokenHex: token, environment: .sandbox)), .answered(.registered))
        XCTAssertEqual(try h.stats().pushRegistrations, 1)
        let ok = await withCheckedContinuation { continuation in
            RelayOneShot.revoke(endpoint: h.endpoint, credential: h.macCredential, role: .mac, queue: h.queue) {
                continuation.resume(returning: $0)
            }
        }
        XCTAssertTrue(ok)
        XCTAssertEqual(try h.stats().pushRegistrations, 0)
        // And it can't come back: the pair can't authenticate any more.
        await assertEqual(await register(h, RelayPushDevice(tokenHex: token, environment: .sandbox)), .revoked)
        XCTAssertEqual(try h.stats().pushRegistrations, 0)
    }

    func testADeadTokenIsDropped() async throws {
        for (status, reason) in [(410, "Unregistered"), (400, "BadDeviceToken")] {
            let fake = FakeAPNs()
            let h = try harness(fake)
            defer { h.server.shutdown() }
            await assertEqual(await register(h, RelayPushDevice(tokenHex: token, environment: .sandbox)), .answered(.registered))
            let presence = try await h.startPresence { _ in }
            defer { presence.stop() }
            fake.answer(APNsResponse(status: status, reason: reason))
            await assertEqual(await send(presence, alert(), pair: h.keys.pairID), .noRegistration, "\(status)")
            XCTAssertEqual(try h.stats().pushRegistrations, 0)
            // The next one isn't even attempted.
            await assertEqual(await send(presence, alert(), pair: h.keys.pairID), .noRegistration)
            XCTAssertEqual(fake.requests.count, 1)
        }
    }

    func testATokenReplacedWhileItsPushWasInFlightSurvivesTheOldOnesDeath() async throws {
        let fake = FakeAPNs()
        fake.hold = true
        fake.answer(APNsResponse(status: 410, reason: "Unregistered"))
        let h = try harness(fake)
        defer { h.server.shutdown() }
        await assertEqual(await register(h, RelayPushDevice(tokenHex: token, environment: .sandbox)), .answered(.registered))
        let presence = try await h.startPresence { _ in }
        defer { presence.stop() }
        let pending = Task { await send(presence, alert(), pair: h.keys.pairID) }
        try await waitUntil("in flight", timeout: 5) { fake.requests.count == 1 }
        let rotated = String(repeating: "cd", count: 32)
        await assertEqual(await register(h, RelayPushDevice(tokenHex: rotated, environment: .sandbox)), .answered(.registered))
        fake.release()
        let result = await pending.value
        XCTAssertEqual(result, .noRegistration)
        XCTAssertEqual(try h.stats().pushRegistrations, 1, "the new token stays")
        await assertEqual(await send(presence, alert(), pair: h.keys.pairID), .sent)
        XCTAssertEqual(fake.requests.last?.url.lastPathComponent, rotated)
    }

    func testAnExpiredProviderTokenIsRefreshedOnce() async throws {
        let fake = FakeAPNs()
        let clock = LockedBox(Date(timeIntervalSince1970: 1_800_000_000))
        let h = try harness(fake) { $0.apnsClock = { clock.value } }
        defer { h.server.shutdown() }
        await assertEqual(await register(h, RelayPushDevice(tokenHex: token, environment: .sandbox)), .answered(.registered))
        let presence = try await h.startPresence { _ in }
        defer { presence.stop() }
        await assertEqual(await send(presence, alert(), pair: h.keys.pairID), .sent)
        // Two minutes on, APNs calls the cached token expired: a new one, one retry.
        clock.value = clock.value.addingTimeInterval(120)
        fake.answer(APNsResponse(status: 403, reason: "ExpiredProviderToken"))
        await assertEqual(await send(presence, alert(), pair: h.keys.pairID), .sent)
        let tokens = fake.requests.compactMap { $0.headers["authorization"] }
        XCTAssertEqual(tokens.count, 3)
        XCTAssertEqual(tokens[0], tokens[1], "cached")
        XCTAssertNotEqual(tokens[1], tokens[2], "refreshed")
        XCTAssertEqual(try issuedAt(tokens[2]), 1_800_000_120)
        // A brand-new token called expired isn't refreshed again (clock trouble): unavailable.
        fake.answer(APNsResponse(status: 403, reason: "ExpiredProviderToken"))
        await assertEqual(await send(presence, alert(), pair: h.keys.pairID), .unavailable)
        XCTAssertEqual(fake.requests.count, 4)
    }

    private func issuedAt(_ authorization: String) throws -> Int? {
        let jwt = authorization.replacingOccurrences(of: "bearer ", with: "")
        let claims = try XCTUnwrap(RelayBase64URL.decode(String(jwt.split(separator: ".")[1])))
        return ((try JSONSerialization.jsonObject(with: claims) as? [String: Any])?["iat"] as? NSNumber)?.intValue
    }

    // MARK: - Limits and validation

    func testAlertsAreRateLimitedPerPairAndByAPNs() async throws {
        let fake = FakeAPNs()
        let h = try harness(fake) { $0.maxAlertsPerMinute = 1; $0.alertBurst = 2 }
        defer { h.server.shutdown() }
        await assertEqual(await register(h, RelayPushDevice(tokenHex: token, environment: .sandbox)), .answered(.registered))
        let presence = try await h.startPresence { _ in }
        defer { presence.stop() }
        fake.answer(APNsResponse(status: 200), APNsResponse(status: 429, reason: "TooManyRequests"))
        var results: [RelayAlertResult] = []
        for _ in 0..<3 { results.append(await send(presence, alert(), pair: h.keys.pairID)) }
        XCTAssertEqual(results, [.sent, .rateLimited, .rateLimited])
        XCTAssertEqual(fake.requests.count, 2, "the third never reached APNs")
    }

    func testAlertsInFlightAreBounded() async throws {
        let fake = FakeAPNs()
        fake.hold = true
        let h = try harness(fake) { $0.maxPushInFlight = 1 }
        defer { h.server.shutdown() }
        await assertEqual(await register(h, RelayPushDevice(tokenHex: token, environment: .sandbox)), .answered(.registered))
        let presence = try await h.startPresence { _ in }
        defer { presence.stop() }
        let first = Task { await send(presence, alert(), pair: h.keys.pairID) }
        try await waitUntil("in flight", timeout: 5) { fake.requests.count == 1 }
        await assertEqual(await send(presence, alert(), pair: h.keys.pairID), .rateLimited)
        fake.release()
        let firstResult = await first.value
        XCTAssertEqual(firstResult, .sent)
    }

    func testRegistrationChangesAreRateLimited() async throws {
        let h = try harness { $0.maxPushRegistrationChangesPerMinute = 2 }
        defer { h.server.shutdown() }
        let device = RelayPushDevice(tokenHex: token, environment: .sandbox)
        await assertEqual(await register(h, device), .answered(.registered))
        await assertEqual(await unregister(h), .answered(.unregistered))
        await assertEqual(await register(h, device), .answered(.rateLimited))
    }

    func testInvalidRegistrationsAndAlertsAreRejectedAndExpiryIsClamped() async throws {
        let fake = FakeAPNs()
        let clock = LockedBox(Date(timeIntervalSince1970: 1_800_000_000))
        let h = try harness(fake) { $0.apnsClock = { clock.value } }
        defer { h.server.shutdown() }
        for bad in [RelayPushDevice(tokenHex: token, environment: .sandbox, tag: "Mac’s iPhone"),
                    RelayPushDevice(tokenHex: token, environment: .sandbox, tag: String(repeating: "a", count: 33)),
                    RelayPushDevice(tokenHex: "abc", environment: .sandbox)] {
            await assertEqual(await register(h, bad), .answered(.rejected))
        }
        XCTAssertEqual(try h.stats().pushRegistrations, 0)
        await assertEqual(await register(h, RelayPushDevice(tokenHex: token, environment: .sandbox, tag: "a-Z_9")),
                       .answered(.registered))

        let mac = RawControl(h, role: .mac, credentials: [h.macCredential])
        let ready = try await mac.start()
        XCTAssertEqual(ready.alerts, true)
        // Out of range on the wire (the app's own initializer clamps).
        var message = RelayControlMessage(.alert)
        message.pair = h.keys.pairID
        message.alert = alert()
        message.alert?.expiresIn = 5
        var reply = try await mac.exchange(message, expecting: .alertResult)
        XCTAssertEqual(reply.result, .sent)
        XCTAssertEqual(reply.alert?.expiresIn, 10)
        XCTAssertEqual(fake.requests.last?.headers["apns-expiration"], "1800000010")
        message.alert?.expiresIn = 86_400
        reply = try await mac.exchange(message, expecting: .alertResult)
        XCTAssertEqual(fake.requests.last?.headers["apns-expiration"], "1800000900")
        // Unknown kinds or sounds, or a reminder out of range: rejected, never sent.
        let sentSoFar = fake.requests.count
        for json in [#""kind":"teleport","sound":"ready""#, #""kind":"ready","sound":"kazoo""#] {
            let text = #"{"t":"alert","pair":"\#(h.keys.pairID.rawValue)","alert":{"id":"\#(UUID().uuidString)","reminder":0,\#(json),"expiresIn":60}}"#
            try await assertEqual(try await mac.exchange(raw: Data(text.utf8), expecting: .alertResult).result, .rejected)
        }
        message.alert?.reminder = RelayLimits.maxAlertReminder + 1
        try await assertEqual(try await mac.exchange(message, expecting: .alertResult).result, .rejected)
        XCTAssertEqual(fake.requests.count, sentSoFar)
        XCTAssertTrue(mac.closed.all.isEmpty)
        mac.socket.close()
    }
}

/// XCTAssertEqual for a value that needs `await`.
func assertEqual<T: Equatable>(_ value: @autoclosure () async throws -> T, _ expected: T, _ message: String = "",
                               file: StaticString = #filePath, line: UInt = #line) async rethrows {
    let actual = try await value()
    XCTAssertEqual(actual, expected, message, file: file, line: line)
}

/// A control connection that authenticates like the apps do, then sends
/// whatever the test says: for what a well-behaved client never sends.
final class RawControl: @unchecked Sendable {
    let socket: RelayWebSocket
    let messages = Collected<RelayControlMessage>()
    let closed = Collected<RelaySocketClose>()
    private let role: RelayRole
    private let credentials: [RelayCredential]

    init(_ h: RelayHarness, role: RelayRole, credentials: [RelayCredential]) {
        socket = RelayWebSocket(url: h.endpoint.controlURL, queue: h.queue,
                                maximumMessageSize: RelayLimits.maxControlMessageBytes)
        self.role = role
        self.credentials = credentials
    }

    /// Authenticates; returns the service's `ready`.
    func start() async throws -> RelayControlMessage {
        socket.start { [self] event in
            switch event {
            case .text(let data):
                guard let message = try? RelayControlMessage.decode(data) else { return }
                if message.t == .challenge, let nonce = message.nonce {
                    var hello = RelayControlMessage(.hello)
                    hello.v = RelayWire.version
                    hello.role = role
                    hello.proofs = credentials.map {
                        try! RelayAuth.proof(nonce: nonce, role: role, keys: $0.keys, signer: $0.signer)
                    }
                    socket.sendText(try! hello.encoded())
                } else {
                    messages.append(message)
                }
            case .closed(let reason):
                closed.append(reason)
            default:
                break
            }
        }
        try await waitUntil("ready", timeout: 5) { self.messages.all.contains { $0.t == .ready } }
        return messages.all.first { $0.t == .ready }!
    }

    func exchange(_ message: RelayControlMessage, expecting kind: RelayControlMessage.Kind) async throws -> RelayControlMessage {
        try await exchange(raw: message.encoded(), expecting: kind)
    }

    func exchange(raw: Data, expecting kind: RelayControlMessage.Kind) async throws -> RelayControlMessage {
        let before = messages.all.filter { $0.t == kind }.count
        socket.sendText(raw)
        try await waitUntil("\(kind)", timeout: 5) { self.messages.all.filter { $0.t == kind }.count > before }
        return messages.all.filter { $0.t == kind }[before]
    }
}
#endif
