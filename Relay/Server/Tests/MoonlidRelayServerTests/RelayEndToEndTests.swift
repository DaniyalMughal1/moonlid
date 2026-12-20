#if canImport(Network)
import Foundation
import Network
import XCTest
import MoonlidRelayProtocol
import MoonlidRelayClient
@testable import MoonlidRelayServer

/// End to end through a real relay on 127.0.0.1: the apps' own client
/// transport (presence, one-shot connect, loopback bridges), real pinned
/// mutual TLS 1.3 inside, synthetic payloads. No Moonlid app code: that is
/// covered by the app's own tests; this proves the transport and the service.
final class RelayEndToEndTests: XCTestCase {
    struct Session {
        let mac: NWConnection
        let phone: NWConnection
        let macBridge: RelayLoopbackBridge
        let phoneBridge: RelayLoopbackBridge
        let presence: RelayPresence
    }

    /// The Mac's side of an incoming request, exactly as the app does it:
    /// open the sealed request with the enrolled iPhone key first.
    final class MacSide: @unchecked Sendable {
        var replay = RelayReplayGuard()
        let lock = NSLock()
        let dialed = Collected<(RelayLoopbackBridge, NWConnection)>()
        let refused = Collected<RelayRequestRejection>()
    }

    func establish(_ h: RelayHarness, macIdentity: TestIdentity? = nil, phoneIdentity: TestIdentity? = nil,
                   presence existing: RelayPresence? = nil) async throws -> (Session, MacSide) {
        let macIdentity = macIdentity ?? h.mac
        let phoneIdentity = phoneIdentity ?? h.phone
        let side = MacSide()
        let onIncoming: (RelayIncoming) -> Void = { incoming in
            side.lock.lock()
            let opened = RelayRequestSeal.open(incoming.sealedRequest, phoneKey: h.keys.phone,
                                               expectedPair: h.keys.pairID, replay: &side.replay)
            side.lock.unlock()
            guard case .success = opened else {
                if case .failure(let rejection) = opened { side.refused.append(rejection) }
                return
            }
            let bridge = RelayLoopbackBridge(grant: incoming.grant, mode: .dialer, queue: h.queue)
            bridge.start { result in
                guard case .success(let port) = result else { return }
                let tls = pinnedTLS(macIdentity, expecting: h.phone, server: false, queue: h.queue)
                let connection = NWConnection(host: "127.0.0.1", port: port, using: NWParameters(tls: tls, tcp: .init()))
                side.dialed.append((bridge, connection))
            }
        }
        let presence: RelayPresence
        if let existing {
            existing.onIncoming = onIncoming
            presence = existing
        } else {
            presence = try await h.startPresence(onIncoming: onIncoming)
        }
        guard case .granted(let grant) = await h.requestGrant() else {
            throw XCTSkipIfTimeout("grant")
        }
        let accepted = Collected<NWConnection>()
        let serverTLS = pinnedTLS(phoneIdentity, expecting: h.mac, server: true, queue: h.queue)
        let phoneBridge = RelayLoopbackBridge(
            grant: grant,
            mode: .acceptor(tlsListenerParameters: NWParameters(tls: serverTLS, tcp: .init()),
                            onAccept: { accepted.append($0) }),
            queue: h.queue)
        phoneBridge.start { _ in }
        try await waitUntil("both loopback legs", timeout: 10) { !side.dialed.all.isEmpty && !accepted.all.isEmpty }
        let (macBridge, macConnection) = side.dialed.all[0]
        return (Session(mac: macConnection, phone: accepted.all[0], macBridge: macBridge,
                        phoneBridge: phoneBridge, presence: presence), side)
    }

    func handshake(_ session: Session, queue: DispatchQueue) async throws {
        async let mac: Void = session.mac.startAndWait(queue: queue)
        async let phone: Void = session.phone.startAndWait(queue: queue)
        _ = try await (mac, phone)
    }

    // MARK: - Success

    func testFramesAndAcksCrossTheRelayOnlyAsCiphertext() async throws {
        let h = try RelayHarness()
        defer { h.server.shutdown() }
        let (session, _) = try await establish(h)
        try await handshake(session, queue: h.queue)

        // Bidirectional synthetic frames: "video" down, "input" up.
        for index in 0..<20 {
            let frame = Data("Moonlid-synthetic-frame-\(index)-".utf8) + RelayRandom.bytes(1000)
            try await session.mac.sendAll(frame)
            let gotFrame = try await session.phone.read(exactly: frame.count)
            XCTAssertEqual(gotFrame, frame)
            let ack = Data("Moonlid-synthetic-ack-\(index)-".utf8) + RelayRandom.bytes(24)
            try await session.phone.sendAll(ack)
            let gotAck = try await session.mac.read(exactly: ack.count)
            XCTAssertEqual(gotAck, ack)
        }
        // One large frame spanning many TLS records and relay messages.
        let big = RelayRandom.bytes(256 * 1024)
        try await session.mac.sendAll(big)
        let gotBig = try await session.phone.read(exactly: big.count)
        XCTAssertEqual(gotBig, big)

        // The relay forwarded bytes, never the plaintext markers.
        let forwarded = h.tap.all.reduce(Data(), +)
        XCTAssertGreaterThan(forwarded.count, big.count)
        XCTAssertNil(forwarded.range(of: Data("Moonlid-synthetic".utf8)))
        XCTAssertNil(forwarded.range(of: big.prefix(64)))
        XCTAssertTrue(h.tap.all.allSatisfy { $0.count <= RelayLimits.maxStreamMessageBytes })

        let stats = try h.stats()
        XCTAssertEqual(stats.streamsOpened, 1)
        XCTAssertEqual(stats.liveStreams, 2)
        XCTAssertEqual(stats.pendingAttempts, 0)
        // The outer path is what cost decisions read, not the loopback leg.
        XCTAssertNotNil(session.phoneBridge.outerPath)
        session.mac.cancel()
        session.presence.stop()
    }

    // MARK: - Wrong peer

    func testWrongMacIdentityIsRefusedDespiteValidTickets() async throws {
        let h = try RelayHarness()
        defer { h.server.shutdown() }
        let (session, _) = try await establish(h, macIdentity: h.stranger)
        do {
            try await handshake(session, queue: h.queue)
            // TLS 1.3: the client may finish before the server rejects its
            // certificate; the phone side must never become usable.
            let ended = await session.mac.waitForEnd(timeout: 5)
            XCTAssertTrue(ended, "a stranger's connection must be closed by the iPhone")
            XCTFail("the iPhone accepted a stranger")
        } catch {
            // Expected: the pinned iPhone refused the stranger.
        }
        session.presence.stop()
    }

    func testWrongPhoneIdentityIsRefusedDespiteValidTickets() async throws {
        let h = try RelayHarness()
        defer { h.server.shutdown() }
        let (session, _) = try await establish(h, phoneIdentity: h.stranger)
        do {
            try await handshake(session, queue: h.queue)
            XCTFail("the Mac accepted a stranger as its iPhone")
        } catch {
            // Expected: the Mac's pin check failed.
        }
        session.presence.stop()
    }

    // MARK: - Tickets

    func testTicketsAreSingleUseRoleBoundAndExpire() async throws {
        let h = try RelayHarness { $0.ticketLifetime = .milliseconds(1500); $0.streamSetupTimeout = .seconds(3) }
        defer { h.server.shutdown() }
        let incoming = Collected<RelayIncoming>()
        let presence = try await h.startPresence { incoming.append($0) }
        defer { presence.stop() }
        guard case .granted(let phoneGrant) = await h.requestGrant() else { return XCTFail("no grant") }
        try await waitUntil("incoming", timeout: 5) { !incoming.all.isEmpty }
        let macGrant = incoming.all[0].grant

        // The iPhone's ticket presented as the Mac's: refused.
        var reply = await rawJoin(h, attempt: phoneGrant.attempt, ticket: phoneGrant.ticket, role: .mac)
        XCTAssertEqual(reply?.reason, .badTicket)
        // A made-up ticket: refused.
        reply = await rawJoin(h, attempt: phoneGrant.attempt, ticket: RelayRandom.token(32), role: .phone)
        XCTAssertEqual(reply?.reason, .badTicket)
        // The real one: accepted, waiting for the Mac (no reply yet).
        let first = RawStream(h)
        await first.join(attempt: phoneGrant.attempt, ticket: phoneGrant.ticket, role: .phone)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertNil(first.replies.all.first)
        // The same ticket again: spent.
        reply = await rawJoin(h, attempt: phoneGrant.attempt, ticket: phoneGrant.ticket, role: .phone)
        XCTAssertEqual(reply?.reason, .badTicket)
        // The Mac's ticket after it expired: refused, and the waiting side is closed at the setup deadline.
        try await Task.sleep(nanoseconds: 1_600_000_000)
        reply = await rawJoin(h, attempt: macGrant.attempt, ticket: macGrant.ticket, role: .mac)
        XCTAssertEqual(reply?.reason, .expired)
        try await waitUntil("expired attempt closed", timeout: 6) { first.closed.all.count == 1 }
        XCTAssertEqual(try h.stats().pendingAttempts, 0)
        XCTAssertGreaterThanOrEqual(try h.stats().ticketsRejected, 4)
    }

    func testAClientExpiredGrantNeverDials() async throws {
        let h = try RelayHarness()
        defer { h.server.shutdown() }
        let stale = RelayGrant(endpoint: h.endpoint, pair: h.keys.pairID, role: .phone,
                               attempt: RelayRandom.token(16), ticket: RelayRandom.token(32),
                               expiresAt: Date().addingTimeInterval(-1))
        let result = await withCheckedContinuation { continuation in
            RelayLoopbackBridge(grant: stale, mode: .dialer, queue: h.queue).start { continuation.resume(returning: $0) }
        }
        XCTAssertEqual(result, .failure(.expired))
    }

    // MARK: - Disconnect, relay failure, unpair

    func testExplicitDisconnectEndsBothSidesAndTheStream() async throws {
        let h = try RelayHarness()
        defer { h.server.shutdown() }
        let (session, _) = try await establish(h)
        try await handshake(session, queue: h.queue)
        let closed = Collected<RelaySocketClose>()
        h.queue.sync {
            session.phoneBridge.onClosed = { closed.append($0) }
            session.macBridge.onClosed = { closed.append($0) }
        }
        session.mac.cancel()   // the person pressed Disconnect on the Mac
        let ended = await session.phone.waitForEnd(timeout: 5)
        XCTAssertTrue(ended)
        try await waitUntil("bridges closed", timeout: 5) { closed.all.count == 2 }
        try await waitUntil("stream gone", timeout: 5) { (try? h.stats().liveStreams) == 0 }
        session.presence.stop()
    }

    func testRelayFailureEndsTheSessionAndPresenceComesBack() async throws {
        let h = try RelayHarness()
        let (session, _) = try await establish(h)
        try await handshake(session, queue: h.queue)
        let port = h.port
        h.server.shutdown()   // the relay host dies
        let ended = await session.phone.waitForEnd(timeout: 10)
        XCTAssertTrue(ended, "the iPhone must see the relayed session end")
        try await waitUntil("presence waiting", timeout: 10) {
            if case .waiting = session.presence.state { return true }
            return false
        }
        // The relay comes back on the same address: presence reconnects by itself.
        var configuration = RelayServerConfiguration()
        configuration.port = port
        configuration.log = nil
        let revived = RelayServer(configuration: configuration)
        defer { revived.shutdown() }
        try revived.start()
        try await waitUntil("presence online again", timeout: 20) {
            if case .online = session.presence.state { return true }
            return false
        }
        session.presence.stop()
    }

    func testRevokeEndsTheLiveSessionAndRetiresThePair() async throws {
        let h = try RelayHarness()
        defer { h.server.shutdown() }
        let (session, _) = try await establish(h)
        try await handshake(session, queue: h.queue)
        let revokedAtMac = Collected<RelayPairID>()
        h.queue.sync { session.presence.onRevoked = { revokedAtMac.append($0) } }

        // The iPhone turns Connect from Anywhere off (or forgets the Mac).
        let ok = await withCheckedContinuation { continuation in
            RelayOneShot.revoke(endpoint: h.endpoint, credential: h.phoneCredential, role: .phone,
                                queue: h.queue) { continuation.resume(returning: $0) }
        }
        XCTAssertTrue(ok)
        let ended = await session.phone.waitForEnd(timeout: 5)
        XCTAssertTrue(ended, "a revoked pair's live session ends at once")
        try await waitUntil("Mac told", timeout: 5) { revokedAtMac.all == [h.keys.pairID] }
        // Neither side can use the pair again.
        let outcome = await h.requestGrant()
        XCTAssertEqual(outcome, .revoked)
        let stats = try h.stats()
        XCTAssertEqual(stats.revokedPairs, 1)
        XCTAssertEqual(stats.presentPairs, 0)
        session.presence.stop()
    }

    func testRevocationsSurviveARestart() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("revoked-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        let h = try RelayHarness { $0.revocationFile = file }
        let ok = await withCheckedContinuation { continuation in
            RelayOneShot.revoke(endpoint: h.endpoint, credential: h.macCredential, role: .mac,
                                queue: h.queue) { continuation.resume(returning: $0) }
        }
        XCTAssertTrue(ok)
        h.server.shutdown()
        var configuration = RelayServerConfiguration()
        configuration.revocationFile = file
        configuration.port = 0
        configuration.log = nil
        let restarted = RelayServer(configuration: configuration)
        defer { restarted.shutdown() }
        let port = try restarted.start()
        let endpoint = try RelayEndpoint("ws://127.0.0.1:\(port)", allowLoopbackPlaintext: true)
        let outcome = await withCheckedContinuation { continuation in
            _ = RelayOneShot.connect(endpoint: endpoint, credential: h.phoneCredential, queue: h.queue,
                                     makeRequest: { h.sealed() }) { continuation.resume(returning: $0) }
        }
        XCTAssertEqual(outcome, .revoked)
    }

    // MARK: - Availability

    func testAnOfflineMacIsReportedThenAWaitingIPhoneConnectsWhenItAppears() async throws {
        let h = try RelayHarness()
        defer { h.server.shutdown() }
        let offline = await h.requestGrant()
        XCTAssertEqual(offline, .unavailable(.offline))

        let incoming = Collected<RelayIncoming>()
        let waiting = Task { await h.requestGrant(waitForPresence: 10) }
        try await Task.sleep(nanoseconds: 500_000_000)
        let presence = try await h.startPresence { incoming.append($0) }
        defer { presence.stop() }
        guard case .granted = await waiting.value else { return XCTFail("no grant after the Mac appeared") }
        try await waitUntil("Mac got the request", timeout: 5) { incoming.all.count == 1 }
    }

    func testConnectRequestsAreRateLimitedPerPair() async throws {
        let h = try RelayHarness { $0.maxConnectRequestsPerMinute = 3 }
        defer { h.server.shutdown() }
        let presence = try await h.startPresence { _ in }
        defer { presence.stop() }
        var outcomes: [RelayOneShot.ConnectOutcome] = []
        for _ in 0..<4 { outcomes.append(await h.requestGrant()) }
        XCTAssertEqual(outcomes.filter { if case .granted = $0 { return true }; return false }.count, 2,
                       "two pending attempts per pair, then busy")
        XCTAssertEqual(outcomes.last, .unavailable(.rateLimited))
    }

    func testBadProofsAndSilentClientsAreRefused() async throws {
        let h = try RelayHarness { $0.authTimeout = .seconds(1) }
        defer { h.server.shutdown() }
        // Proving the Mac role with the iPhone's key: refused, not accepted.
        let wrongRole = RelayCredential(keys: h.keys, signer: h.phoneSigner)
        let refused = await withCheckedContinuation { continuation in
            RelayOneShot.revoke(endpoint: h.endpoint, credential: wrongRole, role: .mac, queue: h.queue) {
                continuation.resume(returning: $0)
            }
        }
        XCTAssertFalse(refused)
        XCTAssertEqual(try h.stats().revokedPairs, 0)
        // A connection that never authenticates is closed.
        let silent = RelayWebSocket(url: h.endpoint.controlURL, queue: h.queue, maximumMessageSize: 8192)
        let closed = Collected<RelaySocketClose>()
        silent.start { if case .closed(let reason) = $0 { closed.append(reason) } }
        try await waitUntil("silent client closed", timeout: 5) { !closed.all.isEmpty }
    }

    // MARK: - Backpressure and budget

    func testASlowIPhoneStallsTheMacInsteadOfFillingTheRelay() async throws {
        let h = try RelayHarness()
        defer { h.server.shutdown() }
        let (session, _) = try await establish(h)
        try await handshake(session, queue: h.queue)
        // The iPhone stops reading; the Mac keeps writing.
        let accepted = Counter()
        let chunk = RelayRandom.bytes(256 * 1024)
        let writer = Task {
            while !Task.isCancelled {
                try await session.mac.sendAll(chunk)
                accepted.add(chunk.count)
            }
        }
        try await Task.sleep(nanoseconds: 3_000_000_000)
        let early = accepted.value
        try await Task.sleep(nanoseconds: 2_000_000_000)
        let late = accepted.value
        writer.cancel()
        XCTAssertLessThan(late - early, 1024 * 1024, "the Mac's writes must stall, not keep queueing")
        XCTAssertLessThan(late, 64 * 1024 * 1024, "everything in flight stays bounded")
        // Draining resumes the flow, in order and intact.
        var received = 0
        while received < 4 * chunk.count {
            let data = try await session.phone.read(exactly: chunk.count)
            XCTAssertEqual(data, chunk)
            received += data.count
        }
        session.mac.cancel()
        session.presence.stop()
    }

    func testThePairBudgetPacesTheStream() async throws {
        let h = try RelayHarness {
            $0.perPairBytesPerSecond = 2_000_000
            $0.perPairBurstBytes = 256 * 1024
        }
        defer { h.server.shutdown() }
        let (session, _) = try await establish(h)
        try await handshake(session, queue: h.queue)
        let payload = RelayRandom.bytes(4 * 1024 * 1024)
        let started = Date()
        async let sent: Void = session.mac.sendAll(payload)
        let received = try await session.phone.read(exactly: payload.count)
        try await sent
        let seconds = Date().timeIntervalSince(started)
        XCTAssertEqual(received, payload)
        XCTAssertGreaterThan(seconds, 1.5, "4 MiB at 2 MB/s after a 256 KiB burst")
        session.mac.cancel()
        session.presence.stop()
    }

    // MARK: - HTTP

    func testHealthCheck() async throws {
        let h = try RelayHarness()
        defer { h.server.shutdown() }
        let (data, response) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(h.port)/healthz")!)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "ok\n")
        let (_, missing) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(h.port)/peers")!)
        XCTAssertEqual((missing as? HTTPURLResponse)?.statusCode, 404)
    }

    // MARK: - Raw stream joins

    final class RawStream: @unchecked Sendable {
        let socket: RelayWebSocket
        let replies = Collected<RelayControlMessage>()
        let closed = Collected<RelaySocketClose>()

        init(_ h: RelayHarness, endpoint: RelayEndpoint? = nil) {
            socket = RelayWebSocket(url: (endpoint ?? h.endpoint).streamURL, queue: h.queue, maximumMessageSize: 65536)
        }

        func join(attempt: String, ticket: String, role: RelayRole) async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let once = Once()
                socket.start { [replies, closed, socket] event in
                    switch event {
                    case .ready:
                        let join = try! RelayControlMessage.join(attempt: attempt, ticket: ticket, role: role).encoded()
                        socket.sendText(join) { _ in once.run { continuation.resume() } }
                    case .text(let data):
                        if let message = try? RelayControlMessage.decode(data) { replies.append(message) }
                    case .closed(let reason):
                        closed.append(reason)
                        once.run { continuation.resume() }
                    default:
                        break
                    }
                }
            }
        }
    }

    func testAWaitingSideThatLeavesFreesTheAttempt() async throws {
        let h = try RelayHarness()
        defer { h.server.shutdown() }
        let incoming = Collected<RelayIncoming>()
        let presence = try await h.startPresence { incoming.append($0) }
        defer { presence.stop() }
        // Fill the pair's pending attempts with iPhones that joined and gave up.
        for _ in 0..<RelayLimits.maxPendingAttemptsPerPair {
            guard case .granted(let grant) = await h.requestGrant() else { return XCTFail("no grant") }
            let waiting = RawStream(h)
            await waiting.join(attempt: grant.attempt, ticket: grant.ticket, role: .phone)
            try await Task.sleep(nanoseconds: 100_000_000)
            waiting.socket.close()
        }
        try await waitUntil("attempts freed", timeout: 3) { (try? h.stats().pendingAttempts) == 0 }
        // The next request isn't "busy".
        guard case .granted = await h.requestGrant() else { return XCTFail("a left attempt still counted") }
        // And the Mac's ticket for an abandoned attempt is refused.
        try await waitUntil("incoming", timeout: 5) { !incoming.all.isEmpty }
        let abandoned = incoming.all[0].grant
        let reply = await rawJoin(h, attempt: abandoned.attempt, ticket: abandoned.ticket, role: .mac)
        XCTAssertEqual(reply?.reason, .badTicket)
    }

    /// Through a proxy that doesn't pass on a TCP close (as an edge proxy
    /// may), a side that leaves still frees its attempt at once: its
    /// WebSocket close frame goes out before the socket closes.
    func testALeavingSideIsSeenThroughAProxyThatHoldsTheConnection() async throws {
        let h = try RelayHarness()
        defer { h.server.shutdown() }
        let proxy = try CloseHoldingProxy(upstreamPort: h.port)
        defer { proxy.stop() }
        let presence = try await h.startPresence { _ in }
        defer { presence.stop() }
        guard case .granted(let grant) = await h.requestGrant() else { return XCTFail("no grant") }
        let waiting = RawStream(h, endpoint: proxy.endpoint)
        await waiting.join(attempt: grant.attempt, ticket: grant.ticket, role: .phone)
        try await waitUntil("joined", timeout: 3) { (try? h.stats().pendingAttempts) == 1 }
        try await Task.sleep(nanoseconds: 100_000_000)
        waiting.socket.close()
        // Well inside the 20 s setup deadline that would otherwise free it.
        try await waitUntil("attempt freed", timeout: 2) { (try? h.stats().pendingAttempts) == 0 }
    }

    func rawJoin(_ h: RelayHarness, attempt: String, ticket: String, role: RelayRole) async -> RelayControlMessage? {
        let stream = RawStream(h)
        await stream.join(attempt: attempt, ticket: ticket, role: role)
        for _ in 0..<50 where stream.replies.all.isEmpty && stream.closed.all.isEmpty {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return stream.replies.all.first
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var total = 0
    func add(_ value: Int) { lock.lock(); total += value; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return total }
}
#endif
