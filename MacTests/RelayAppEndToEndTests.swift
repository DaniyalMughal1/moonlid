import MoonlidRelayClient
import MoonlidRelayProtocol
import Network
import Security
import XCTest

/// Connect from Anywhere end to end through a real `moonlid-relay` process
/// on loopback, with the app's own pieces: the iPhone's sealed request and
/// one-stream pinned TLS listener (`RelayReceiverConnector`), the Mac's
/// request check (`RelayIncomingVerifier`, `RelayConnectRequestPolicy`), the
/// grant hand-off to the dial (`RelayGrantBroker`), the Mac's pinned TLS
/// client (`TLSConfigurator`), and the loopback-port classification both
/// sides use to call the route Relay instead of USB (`RelayRouteRegistry`).
///
/// Needs the relay binary: build it with
/// `swift build --package-path Relay/Server --scratch-path <dir>` and run the
/// tests with `TEST_RUNNER_MOONLID_RELAY_BINARY=<dir>/debug/moonlid-relay`.
/// Or point them at a deployed relay with
/// `TEST_RUNNER_MOONLID_RELAY_URL=wss://relay.example.net` (staging smoke
/// test: every test but the one that stops the relay runs over the
/// internet). Skipped without either. TLS identities live in memory
/// (macOS 15+), never in a keychain.
final class RelayAppEndToEndTests: XCTestCase {
    /// The local relay process, or nil when testing a deployed relay.
    private var relay: LocalRelayProcess?
    private var endpoint: RelayEndpoint!
    private let queue = DispatchQueue(label: "relay.e2e")

    override func setUp() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard #available(macOS 15.0, *) else { throw XCTSkip("In-memory TLS identities need macOS 15.") }
        if let url = environment["MOONLID_RELAY_URL"], !url.isEmpty {
            endpoint = try RelayEndpoint(url, allowLoopbackPlaintext: true)
            return
        }
        guard let binary = environment["MOONLID_RELAY_BINARY"], !binary.isEmpty else {
            throw XCTSkip("Set TEST_RUNNER_MOONLID_RELAY_BINARY to a built moonlid-relay (or"
                + " TEST_RUNNER_MOONLID_RELAY_URL to a deployed relay) to run the relay end-to-end tests.")
        }
        let local = try await LocalRelayProcess.start(binary: binary)
        relay = local
        endpoint = local.endpoint
    }

    override func tearDown() async throws {
        relay?.stop()
    }

    // MARK: - Proof

    func testAppTransportConnectsThroughTheRelayIsClassifiedRelayAndEndsOnDisconnect() async throws {
        let pair = try RelayTestPair(endpoint: endpoint)
        let mac = MacSide(pair: pair, queue: queue)
        defer { mac.stop() }
        try await mac.online()

        let started = Date()
        let dial = mac.dial(pinning: pair.phoneSPKI)
        let phone = PhoneSide(pair: pair, queue: queue)
        defer { phone.stop() }
        let outcome = await phone.request(sealed: pair.sealed(.manual))
        guard case .granted = outcome else { return XCTFail("relay refused the request: \(outcome)") }
        let macConnection = try await dial.value
        let requestToTLS = Date().timeIntervalSince(started)

        // Both ends know the loopback leg is the relay, not a cable.
        let macPort = RelayRouteRegistry.port(of: macConnection.currentPath?.remoteEndpoint)
        XCTAssertEqual(RelayRouteRegistry.shared.entry(port: macPort)?.peerID, pair.phonePeerID)
        let phoneConnection = try await phone.accepted.next(timeout: 5)
        let phonePort = RelayRouteRegistry.port(of: phoneConnection.currentPath?.localEndpoint)
        XCTAssertEqual(RelayRouteRegistry.shared.entry(port: phonePort)?.peerID, pair.macPeerID)
        XCTAssertNotNil(RelayRouteRegistry.shared.entry(port: phonePort)?.bridge?.outerPath)

        // Bytes both ways over the inner pinned TLS: the phone echoes.
        let phoneEnded = phone.echo(phoneConnection)
        let payload = Data((0..<65_536).map { _ in UInt8.random(in: 0...255) })
        let firstByteStart = Date()
        try await macConnection.sendAll(Data(payload.prefix(1)))
        _ = try await macConnection.read(exactly: 1)
        let firstByteRoundTrip = Date().timeIntervalSince(firstByteStart)
        try await macConnection.sendAll(payload.dropFirst())
        let echoed = try await macConnection.read(exactly: payload.count - 1)
        XCTAssertEqual(echoed, payload.dropFirst())
        print("relay-e2e: request→pinned TLS \(Int(requestToTLS * 1000)) ms,"
            + " first byte round trip \(Int(firstByteRoundTrip * 1000)) ms, 64 KiB echoed")

        // Disconnect on the Mac: the iPhone's end of the stream closes too.
        mac.disconnect()
        try await waitUntil("the iPhone's end closed", timeout: 5) { phoneEnded.value }
        try await waitUntil("registry emptied", timeout: 5) {
            RelayRouteRegistry.shared.entry(port: macPort) == nil && RelayRouteRegistry.shared.entry(port: phonePort) == nil
        }
    }

    func testAWrongPeerNeverGetsASession() async throws {
        let pair = try RelayTestPair(endpoint: endpoint)
        let stranger = try TestTLSIdentity.make("Stranger")
        let mac = MacSide(pair: pair, queue: queue)
        defer { mac.stop() }
        try await mac.online()

        // The Mac dials through a ticket the relay issued in good faith, but
        // the iPhone's listener only accepts its own Mac's pin.
        let dial = mac.dial(pinning: pair.phoneSPKI)
        let phone = PhoneSide(pair: pair, queue: queue, acceptPin: stranger.spki)
        defer { phone.stop() }
        guard case .granted = await phone.request(sealed: pair.sealed(.manual)) else { return XCTFail("no grant") }
        // TLS 1.3: the Mac (client) may call it ready before the iPhone has
        // checked the Mac's certificate. What matters is that the iPhone
        // refuses it, so the connection dies and nothing reaches a session.
        if let connection = try? await dial.value {
            let ended = await connection.waitForEnd(timeout: 5)
            XCTAssertTrue(ended, "the refused connection stayed open")
        }
        let admitted = try? await phone.ready.next(timeout: 1)
        XCTAssertNil(admitted, "the iPhone admitted a connection from the wrong Mac")
    }

    func testReplayedOrRePairedRequestsAreNeverDialed() async throws {
        let pair = try RelayTestPair(endpoint: endpoint)
        let mac = MacSide(pair: pair, queue: queue)
        defer { mac.stop() }
        try await mac.online()
        let phone = PhoneSide(pair: pair, queue: queue)
        defer { phone.stop() }

        let sealed = pair.sealed(.automatic)
        guard case .granted = await phone.request(sealed: sealed) else { return XCTFail("no grant") }
        let first = await mac.nextGrant(timeout: 5)
        XCTAssertNotNil(first, "a fresh, sealed request wasn't offered to the dial")

        // The same sealed request again (a captured message): the relay
        // issues tickets, but the Mac never dials.
        _ = await phone.request(sealed: sealed)
        let replayed = await mac.nextGrant(timeout: 2)
        XCTAssertNil(replayed, "a replayed request reached the dial")

        // A request from the old pairing after a re-pair (the pin changed).
        mac.currentPhonePin.set(Data("re-paired".utf8))
        _ = await phone.request(sealed: pair.sealed(.manual))
        let stale = await mac.nextGrant(timeout: 2)
        XCTAssertNil(stale, "a request from a replaced pairing reached the dial")

        // Auto-Reconnect off ignores automatic requests but not a tap.
        mac.currentPhonePin.set(pair.phoneSPKI)
        mac.autoReconnect.set(false)
        _ = await phone.request(sealed: pair.sealed(.automatic))
        let automatic = await mac.nextGrant(timeout: 2)
        XCTAssertNil(automatic, "Auto-Reconnect off still dialed an automatic request")
        _ = await phone.request(sealed: pair.sealed(.manual))
        let tapped = await mac.nextGrant(timeout: 5)
        XCTAssertNotNil(tapped, "a tapped Connect was ignored")
    }

    func testRelayLossEndsBothSidesAndTheRouteComesBack() async throws {
        guard let local = relay else { throw XCTSkip("Stops the relay: local relay only.") }
        let pair = try RelayTestPair(endpoint: endpoint)
        let mac = MacSide(pair: pair, queue: queue)
        defer { mac.stop() }
        try await mac.online()
        let dial = mac.dial(pinning: pair.phoneSPKI)
        let phone = PhoneSide(pair: pair, queue: queue)
        defer { phone.stop() }
        guard case .granted = await phone.request(sealed: pair.sealed(.manual)) else { return XCTFail("no grant") }
        let macConnection = try await dial.value
        let phoneConnection = try await phone.accepted.next(timeout: 5)
        let phoneEnded = phone.echo(phoneConnection)

        local.stop()
        let macEnded = await macConnection.waitForEnd(timeout: 5)
        XCTAssertTrue(macEnded, "the Mac's side outlived the relay")
        try await waitUntil("the iPhone's end closed", timeout: 5) { phoneEnded.value }
        try await waitUntil("presence noticed", timeout: 5) { mac.presenceState.isWaiting }

        // Back: presence returns by itself and a new request connects.
        relay = try await LocalRelayProcess.start(binary: local.binary, port: local.port)
        try await waitUntil("presence back", timeout: 20) { mac.presenceState.isOnline }
        let redial = mac.dial(pinning: pair.phoneSPKI)
        guard case .granted = await phone.request(sealed: pair.sealed(.automatic, recovering: true)) else {
            return XCTFail("no grant after the relay came back")
        }
        _ = try await redial.value
    }

    /// Opt-in (`TEST_RUNNER_MOONLID_RELAY_BENCH=1`): pushes 160 MiB from the
    /// Mac to the iPhone through the relay process and reports throughput,
    /// the relay's CPU time and memory. For sizing a relay host.
    func testRelayThroughputBenchmark() async throws {
        guard ProcessInfo.processInfo.environment["MOONLID_RELAY_BENCH"] == "1" else {
            throw XCTSkip("Set TEST_RUNNER_MOONLID_RELAY_BENCH=1 to run the relay benchmark.")
        }
        let pair = try RelayTestPair(endpoint: endpoint)
        let mac = MacSide(pair: pair, queue: queue)
        defer { mac.stop() }
        try await mac.online()
        let dial = mac.dial(pinning: pair.phoneSPKI)
        let phone = PhoneSide(pair: pair, queue: queue)
        defer { phone.stop() }
        guard case .granted = await phone.request(sealed: pair.sealed(.manual)) else { return XCTFail("no grant") }
        let macConnection = try await dial.value
        let phoneConnection = try await phone.accepted.next(timeout: 5)
        let received = phone.drain(phoneConnection)

        // TEST_RUNNER_MOONLID_RELAY_BENCH_MIB sets the size (default 160): keep it
        // small against a deployed relay, where it crosses your uplink twice.
        let mebibytes = Int(ProcessInfo.processInfo.environment["MOONLID_RELAY_BENCH_MIB"] ?? "") ?? 160
        let total = max(1, mebibytes) * 1024 * 1024
        let chunk = Data((0..<(1024 * 1024)).map { _ in UInt8.random(in: 0...255) })
        let cpuBefore = relay?.cpuSeconds()
        let started = Date()
        for _ in 0..<(total / chunk.count) { try await macConnection.sendAll(chunk) }
        try await waitUntil("all received", timeout: 600) { received.value >= total }
        let elapsed = Date().timeIntervalSince(started)
        let mbits = Double(total) * 8 / elapsed / 1_000_000
        guard let relay, let cpuBefore else {
            return print(String(format: "relay-bench: %d MiB in %.1f s = %.1f Mbit/s through %@",
                                total / 1_048_576, elapsed, mbits, endpoint.description))
        }
        let cpu = relay.cpuSeconds() - cpuBefore
        print(String(format: "relay-bench: %d MiB in %.1f s = %.1f Mbit/s; relay CPU %.2f s (%.0f%% of one core);"
            + " %.2f CPU-s per GB; RSS %d MB", total / 1_048_576, elapsed, mbits, cpu, cpu / elapsed * 100,
            cpu / (Double(total) / 1_000_000_000), relay.residentMB()))
    }

    func testTurningItOffRevokesThePairAtTheRelay() async throws {
        let pair = try RelayTestPair(endpoint: endpoint)
        let mac = MacSide(pair: pair, queue: queue)
        defer { mac.stop() }
        try await mac.online()
        let confirmed = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            RelayOneShot.revoke(endpoint: pair.endpoint, credential: pair.phoneCredential, role: .phone,
                                queue: queue) { done.resume(returning: $0) }
        }
        XCTAssertTrue(confirmed)
        try await waitUntil("Mac told", timeout: 5) { mac.revoked.value }
        let phone = PhoneSide(pair: pair, queue: queue)
        defer { phone.stop() }
        let outcome = await phone.request(sealed: pair.sealed(.manual))
        XCTAssertEqual(outcome, .revoked)
    }
}

// MARK: - The two ends, built from the app's pieces

/// One paired Mac and iPhone with Connect from Anywhere on: their TLS
/// identities (pins) and relay role keys.
private struct RelayTestPair {
    let endpoint: RelayEndpoint
    let macPeerID = "e2e-mac"
    let phonePeerID = "e2e-phone"
    let macTLS: TestTLSIdentity
    let phoneTLS: TestTLSIdentity
    let macCredential: RelayCredential
    let phoneCredential: RelayCredential
    let macEnrollment: RelayEnrollment
    let phoneEnrollment: RelayEnrollment

    var macSPKI: Data { macTLS.spki }
    var phoneSPKI: Data { phoneTLS.spki }

    init(endpoint: RelayEndpoint) throws {
        self.endpoint = endpoint
        macTLS = try TestTLSIdentity.make("Mac")
        phoneTLS = try TestTLSIdentity.make("iPhone")
        let macKey = RelaySoftwareSigner()
        let phoneKey = RelaySoftwareSigner()
        let keys = try RelayPairKeys(mac: macKey.publicKey, phone: phoneKey.publicKey)
        macCredential = RelayCredential(keys: keys, signer: macKey)
        phoneCredential = RelayCredential(keys: keys, signer: phoneKey)
        macEnrollment = RelayEnrollment(
            peerID: phonePeerID, pinDigest: RemoteEndpointsWire.pinDigest(phoneTLS.spki), endpoint: endpoint.description,
            role: .mac, macKey: macKey.publicKey, phoneKey: phoneKey.publicKey, keyKind: .software,
            ownKey: macKey.rawRepresentation, enrolledAt: Date())
        phoneEnrollment = RelayEnrollment(
            peerID: macPeerID, pinDigest: RemoteEndpointsWire.pinDigest(macTLS.spki), endpoint: endpoint.description,
            role: .phone, macKey: macKey.publicKey, phoneKey: phoneKey.publicKey, keyKind: .software,
            ownKey: phoneKey.rawRepresentation, enrolledAt: Date())
    }

    func sealed(_ intent: RelayConnectRequest.Intent, recovering: Bool = false) -> String {
        try! RelayRequestSeal.seal(RelayConnectRequest(pair: phoneCredential.pair, intent: intent, recovering: recovering),
                                   signer: phoneCredential.signer)
    }
}

/// The Mac: presence with its enrolled credential, the request check, and a
/// dial that waits on the broker like `MacSender.connectRelay`.
private final class MacSide: @unchecked Sendable {
    let pair: RelayTestPair
    let queue: DispatchQueue
    let presence: RelayPresence
    let verifier = RelayIncomingVerifier()
    let broker = RelayGrantBroker()
    let currentPhonePin: Locked<Data?>
    let autoReconnect = Locked(true)
    let revoked = Locked(false)
    private let state = Locked<RelayPresence.State>(.off)
    private let live = Locked<[(NWConnection, RelayLoopbackBridge)]>([])

    var presenceState: RelayPresence.State { state.value }

    init(pair: RelayTestPair, queue: DispatchQueue) {
        self.pair = pair
        self.queue = queue
        currentPhonePin = Locked(pair.phoneSPKI)
        presence = RelayPresence(queue: queue)
        verifier.set([pair.macEnrollment])
        let verifier = verifier, broker = broker, pin = currentPhonePin, auto = autoReconnect
        let state = state, revoked = revoked
        presence.onState = { state.set($0) }
        presence.onRevoked = { _ in revoked.set(true) }
        presence.onRejected = { if $0.reason == .revoked { revoked.set(true) } }
        presence.onIncoming = { incoming in
            guard let verified = verifier.verify(incoming, currentPin: { _ in pin.value }) else { return }
            let decision = RelayConnectRequestPolicy.decide(
                intent: verified.intent == .manual ? .manual : .automatic, autoReconnectEnabled: auto.value,
                suppressed: false, blocked: false, pinMatches: true)
            guard decision == .dial else { return }
            _ = broker.offer(incoming.grant, peerID: verified.peerID)
        }
    }

    func online() async throws {
        presence.update(endpoint: pair.endpoint, credentials: [pair.macCredential], enabled: true)
        try await waitUntil("Mac online at the relay", timeout: 10) { self.state.value.isOnline }
    }

    /// The next grant offered for the iPhone, or nil after `timeout`.
    func nextGrant(timeout: TimeInterval) async -> RelayGrant? {
        await withCheckedContinuation { (done: CheckedContinuation<RelayGrant?, Never>) in
            _ = broker.take(peerID: pair.phonePeerID, timeout: timeout, queue: queue) { done.resume(returning: $0) }
        }
    }

    /// Waits for a grant, opens the dialer bridge and dials pinned TLS
    /// through it; returns the ready connection or throws.
    func dial(pinning peerSPKI: Data) -> Task<NWConnection, Error> {
        Task {
            guard let grant = await nextGrant(timeout: 15) else { throw E2EError("no grant reached the dial") }
            let bridge = RelayLoopbackBridge(grant: grant, mode: .dialer, queue: queue)
            let port: NWEndpoint.Port = try await withCheckedThrowingContinuation { done in
                bridge.start { done.resume(with: $0.mapError { E2EError("bridge: \($0)") }) }
            }
            RelayRouteRegistry.shared.register(port: port.rawValue, peerID: pair.phonePeerID, bridge: bridge)
            bridge.onClosed = { _ in RelayRouteRegistry.shared.unregister(port: port.rawValue) }
            guard let tls = TLSConfigurator.mutualTLSOptions(identity: pair.macTLS.identity, pinnedSPKIs: { [peerSPKI] },
                                                             isListener: false, queue: queue) else {
                throw E2EError("no TLS options")
            }
            let connection = NWConnection(host: "127.0.0.1", port: port, using: NWParameters(tls: tls))
            live.mutate { $0.append((connection, bridge)) }
            try await connection.startAndWait(queue: queue, timeout: 10)
            return connection
        }
    }

    /// Disconnect: the session's connection and its stream end.
    func disconnect() {
        for (connection, bridge) in live.value {
            connection.cancel()
            bridge.cancel()
        }
    }

    func stop() {
        disconnect()
        presence.stop()
    }
}

/// The iPhone: the sealed request over the relay, then the one-stream
/// listener with `RelayReceiverConnector.acceptorParameters`.
private final class PhoneSide: @unchecked Sendable {
    let pair: RelayTestPair
    let queue: DispatchQueue
    let acceptPin: Data
    /// Connections the listener accepted (pinned TLS not yet complete).
    let accepted = AsyncQueue<NWConnection>()
    /// Connections whose pinned TLS completed: what the session would admit.
    let ready = AsyncQueue<NWConnection>()
    init(pair: RelayTestPair, queue: DispatchQueue, acceptPin: Data? = nil) {
        self.pair = pair
        self.queue = queue
        self.acceptPin = acceptPin ?? pair.macSPKI
    }

    func request(sealed: String) async -> RelayOneShot.ConnectOutcome {
        let outcome = await withCheckedContinuation { (done: CheckedContinuation<RelayOneShot.ConnectOutcome, Never>) in
            _ = RelayOneShot.connect(endpoint: pair.endpoint, credential: pair.phoneCredential, queue: queue,
                                     timeout: 10, makeRequest: { sealed }) { done.resume(returning: $0) }
        }
        if case .granted(let grant) = outcome { startAcceptor(grant) }
        return outcome
    }

    /// The app's own acceptor (`RelayReceiverConnector.startAcceptor`):
    /// pinned listener, route registration, one waiting stream per Mac.
    private func startAcceptor(_ grant: RelayGrant) {
        let pin = acceptPin
        let accepted = accepted, ready = ready, queue = queue
        RelayReceiverConnector.startAcceptor(
            grant: grant, peerID: pair.macPeerID, identity: pair.phoneTLS.identity, pin: { pin }, queue: queue,
            adopt: { connection in
                // What the pipeline does with an adopted connection: start it.
                connection.stateUpdateHandler = { state in
                    if case .ready = state { ready.push(connection) }
                }
                connection.start(queue: queue)
                accepted.push(connection)
            },
            done: { _ in })
    }

    /// Reads and discards; counts the bytes.
    func drain(_ connection: NWConnection) -> Locked<Int> {
        let count = Locked(0)
        func next() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, complete, error in
                if let data { count.mutate { $0 += data.count } }
                if error == nil, !complete { next() }
            }
        }
        next()
        return count
    }

    /// Echoes everything back; the flag turns true when the stream ends.
    func echo(_ connection: NWConnection) -> Locked<Bool> {
        let ended = Locked(false)
        func next() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, complete, error in
                if let data, !data.isEmpty {
                    connection.send(content: data, completion: .contentProcessed { _ in })
                }
                if error != nil || complete { ended.set(true) } else { next() }
            }
        }
        next()
        return ended
    }

    func stop() {
        RelayReceiverConnector.endStreams(pair: pair.phoneCredential.pair)
    }
}

// MARK: - Plumbing

private struct E2EError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private extension RelayPresence.State {
    var isOnline: Bool { if case .online = self { return true } else { return false } }
    var isWaiting: Bool { if case .waiting = self { return true } else { return false } }
}

/// `moonlid-relay` on a free loopback port, until `stop()`.
private final class LocalRelayProcess {
    let binary: String
    let port: Int
    let endpoint: RelayEndpoint
    private let process: Process

    private init(binary: String, port: Int, process: Process) throws {
        self.binary = binary
        self.port = port
        self.process = process
        endpoint = try RelayEndpoint("ws://127.0.0.1:\(port)", allowLoopbackPlaintext: true)
    }

    static func start(binary: String, port: Int? = nil) async throws -> LocalRelayProcess {
        let port = try port ?? freePort()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["--host", "127.0.0.1", "--port", "\(port)", "--quiet"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let relay = try LocalRelayProcess(binary: binary, port: port, process: process)
        let health = URL(string: "http://127.0.0.1:\(port)\(RelayWire.healthPath)")!
        // Short requests and an overall deadline: a relay that never comes up
        // fails the test in seconds instead of waiting out URLSession's
        // 60-second default on every try.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 1
        configuration.timeoutIntervalForResource = 2
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline, process.isRunning {
            if let (_, response) = try? await session.data(from: health),
               (response as? HTTPURLResponse)?.statusCode == 200 { return relay }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let exited = process.isRunning ? "" : " (it exited with status \(process.terminationStatus))"
        relay.stop()
        throw E2EError("moonlid-relay didn't answer \(RelayWire.healthPath) on port \(port)\(exited)")
    }

    /// CPU time the relay process has used (user + system), from `ps`.
    func cpuSeconds() -> Double {
        let parts = ps("time").split(separator: ":").compactMap { Double($0) }
        return parts.reduce(0) { $0 * 60 + $1 }
    }

    func residentMB() -> Int { (Int(ps("rss")) ?? 0) / 1024 }

    private func ps(_ field: String) -> String {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-p", "\(process.processIdentifier)", "-o", "\(field)="]
        let pipe = Pipe()
        task.standardOutput = pipe
        try? task.run()
        task.waitUntilExit()
        return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func stop() {
        guard process.isRunning else { return }
        process.terminate()
        process.waitUntilExit()
    }

    private static func freePort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw E2EError("socket") }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        guard bound else { throw E2EError("bind") }
        return Int(UInt16(bigEndian: address.sin_port))
    }
}

/// A throwaway P-256 TLS identity in memory only (never in a keychain).
private struct TestTLSIdentity {
    let identity: SecIdentity
    let spki: Data

    static func make(_ name: String) throws -> TestTLSIdentity {
        guard #available(macOS 15.0, *) else { throw XCTSkip("needs macOS 15") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("relay-e2e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let key = folder.appendingPathComponent("k.pem").path
        let cert = folder.appendingPathComponent("c.pem").path
        let p12 = folder.appendingPathComponent("i.p12").path
        try openssl(["req", "-new", "-x509", "-nodes", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1",
                     "-days", "1", "-subj", "/CN=\(name)", "-keyout", key, "-out", cert])
        try openssl(["pkcs12", "-export", "-inkey", key, "-in", cert, "-out", p12, "-passout", "pass:test",
                     "-keypbe", "PBE-SHA1-3DES", "-certpbe", "PBE-SHA1-3DES", "-macalg", "sha1"])
        var items: CFArray?
        let options: [String: Any] = [kSecImportExportPassphrase as String: "test", kSecImportToMemoryOnly as String: true]
        let status = SecPKCS12Import(try Data(contentsOf: URL(fileURLWithPath: p12)) as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess, let first = (items as? [[String: Any]])?.first,
              let identityRef = first[kSecImportItemIdentity as String] else {
            throw E2EError("PKCS12 import \(status)")
        }
        let identity = identityRef as! SecIdentity
        var certificate: SecCertificate?
        SecIdentityCopyCertificate(identity, &certificate)
        guard let certificate, let spki = TLSConfigurator.spkiDER(of: certificate) else { throw E2EError("no SPKI") }
        return TestTLSIdentity(identity: identity, spki: spki)
    }

    private static func openssl(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["openssl"] + arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw E2EError("openssl \(arguments[0]) failed") }
    }
}

private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.lock(); defer { lock.unlock() }; return stored }
    func set(_ value: Value) { lock.lock(); stored = value; lock.unlock() }
    func mutate(_ body: (inout Value) -> Void) { lock.lock(); body(&stored); lock.unlock() }
}

/// Items pushed from callbacks, awaited in order.
private final class AsyncQueue<Item>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Item] = []

    func push(_ item: Item) { lock.withLock { items.append(item) } }

    private func pop() -> Item? {
        lock.withLock { items.isEmpty ? nil : items.removeFirst() }
    }

    func next(timeout: TimeInterval) async throws -> Item {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let item = pop() { return item }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw E2EError("nothing within \(timeout) s")
    }
}

private func waitUntil(_ what: String, timeout: TimeInterval, _ condition: @escaping () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        guard Date() < deadline else { throw E2EError("timed out waiting for \(what)") }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
}

private extension NWConnection {
    func startAndWait(queue: DispatchQueue, timeout: TimeInterval) async throws {
        let once = Locked(false)
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            @Sendable func finish(_ result: Result<Void, Error>) -> Bool {
                var first = false
                once.mutate { if !$0 { $0 = true; first = true } }
                if first { done.resume(with: result) }
                return first
            }
            stateUpdateHandler = { state in
                switch state {
                case .ready: _ = finish(.success(()))
                case .failed(let error): _ = finish(.failure(error))
                case .waiting(let error): _ = finish(.failure(error))
                case .cancelled: _ = finish(.failure(E2EError("cancelled")))
                default: break
                }
            }
            start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                // Only a connection that never got ready is given up on.
                if finish(.failure(E2EError("not ready within \(timeout) s"))) { self.cancel() }
            }
        }
    }

    func sendAll(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            send(content: data, completion: .contentProcessed { error in
                if let error { done.resume(throwing: error) } else { done.resume() }
            })
        }
    }

    func read(exactly count: Int) async throws -> Data {
        var buffer = Data()
        while buffer.count < count {
            let chunk: Data = try await withCheckedThrowingContinuation { done in
                receive(minimumIncompleteLength: 1, maximumLength: count - buffer.count) { data, _, complete, error in
                    if let error { done.resume(throwing: error) }
                    else if let data, !data.isEmpty { done.resume(returning: data) }
                    else if complete { done.resume(throwing: E2EError("ended after \(buffer.count) bytes")) }
                    else { done.resume(returning: Data()) }
                }
            }
            buffer.append(chunk)
        }
        return buffer
    }

    /// True once the connection is failed, cancelled, or the peer closed it.
    func waitForEnd(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        let ended = Locked(false)
        func poll() {
            receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, complete, error in
                if error != nil || complete { ended.set(true) } else if data != nil { poll() }
            }
        }
        if case .failed = state { return true }
        if case .cancelled = state { return true }
        poll()
        while Date() < deadline {
            if ended.value { return true }
            switch state {
            case .failed, .cancelled: return true
            default: break
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return false
    }
}
