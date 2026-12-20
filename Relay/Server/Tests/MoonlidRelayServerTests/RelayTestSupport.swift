#if canImport(Network)
import Foundation
import Network
import Security
import XCTest
import MoonlidRelayProtocol
import MoonlidRelayClient
@testable import MoonlidRelayServer

/// A throwaway P-256 TLS identity, kept in memory only (never in a keychain).
struct TestIdentity {
    let identity: SecIdentity
    let certificateDER: Data

    static func make(_ name: String) throws -> TestIdentity {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("relay-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let key = folder.appendingPathComponent("k.pem").path
        let cert = folder.appendingPathComponent("c.pem").path
        let p12 = folder.appendingPathComponent("i.p12").path
        try run(["req", "-new", "-x509", "-nodes", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1",
                 "-days", "1", "-subj", "/CN=\(name)", "-keyout", key, "-out", cert])
        try run(["pkcs12", "-export", "-inkey", key, "-in", cert, "-out", p12, "-passout", "pass:test",
                 "-keypbe", "PBE-SHA1-3DES", "-certpbe", "PBE-SHA1-3DES", "-macalg", "sha1"])
        let data = try Data(contentsOf: URL(fileURLWithPath: p12))
        var items: CFArray?
        guard #available(macOS 15.0, *) else { throw NSError(domain: "TestIdentity", code: -1) }
        let options: [String: Any] = [kSecImportExportPassphrase as String: "test",
                                      kSecImportToMemoryOnly as String: true]
        let status = SecPKCS12Import(data as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess, let first = (items as? [[String: Any]])?.first,
              let identityRef = first[kSecImportItemIdentity as String] else {
            throw NSError(domain: "TestIdentity", code: Int(status))
        }
        let identity = identityRef as! SecIdentity
        var certificate: SecCertificate?
        SecIdentityCopyCertificate(identity, &certificate)
        return TestIdentity(identity: identity, certificateDER: SecCertificateCopyData(certificate!) as Data)
    }

    private static func run(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["openssl"] + arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw NSError(domain: "openssl", code: Int(process.terminationStatus)) }
    }
}

/// Moonlid's inner TLS shape: TLS 1.3 only, mutual, the peer pinned by its
/// exact certificate (the app pins the SPKI; same idea), no CA chain.
func pinnedTLS(_ own: TestIdentity, expecting peer: TestIdentity, server: Bool, queue: DispatchQueue) -> NWProtocolTLS.Options {
    let options = NWProtocolTLS.Options()
    let security = options.securityProtocolOptions
    sec_protocol_options_set_min_tls_protocol_version(security, .TLSv13)
    sec_protocol_options_set_max_tls_protocol_version(security, .TLSv13)
    sec_protocol_options_set_local_identity(security, sec_identity_create(own.identity)!)
    if server { sec_protocol_options_set_peer_authentication_required(security, true) }
    let expected = peer.certificateDER
    sec_protocol_options_set_verify_block(security, { _, trust, complete in
        let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
        let leaf = (SecTrustCopyCertificateChain(secTrust) as? [SecCertificate])?.first
        complete(leaf.map { SecCertificateCopyData($0) as Data == expected } ?? false)
    }, queue)
    return options
}

final class Collected<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    func append(_ item: T) { lock.lock(); items.append(item); lock.unlock() }
    var all: [T] { lock.lock(); defer { lock.unlock() }; return items }
}

/// A relay on 127.0.0.1 plus one paired Mac and iPhone (relay keys and TLS identities).
final class RelayHarness {
    let server: RelayServer
    let port: Int
    let endpoint: RelayEndpoint
    let mac = try! TestIdentity.make("mac")
    let phone = try! TestIdentity.make("phone")
    let stranger = try! TestIdentity.make("stranger")
    let macSigner = RelaySoftwareSigner()
    let phoneSigner = RelaySoftwareSigner()
    let keys: RelayPairKeys
    let tap = Collected<Data>()
    let queue = DispatchQueue(label: "relay.test")

    init(configure: (inout RelayServerConfiguration) -> Void = { _ in }, port: Int = 0) throws {
        var configuration = RelayServerConfiguration()
        configuration.port = port
        configuration.log = nil
        let tap = self.tap
        configuration.forwardTap = { tap.append($0) }
        configure(&configuration)
        server = RelayServer(configuration: configuration)
        self.port = try server.start()
        endpoint = try RelayEndpoint("ws://127.0.0.1:\(self.port)", allowLoopbackPlaintext: true)
        keys = try RelayPairKeys(mac: macSigner.publicKey, phone: phoneSigner.publicKey)
    }

    var macCredential: RelayCredential { RelayCredential(keys: keys, signer: macSigner) }
    var phoneCredential: RelayCredential { RelayCredential(keys: keys, signer: phoneSigner) }

    func sealed(intent: RelayConnectRequest.Intent = .manual, recovering: Bool = false) -> String {
        try! RelayRequestSeal.seal(RelayConnectRequest(pair: keys.pairID, intent: intent, recovering: recovering),
                                   signer: phoneSigner)
    }

    /// The Mac's presence, waiting until the service accepted it.
    func startPresence(onIncoming: @escaping (RelayIncoming) -> Void) async throws -> RelayPresence {
        let presence = RelayPresence(queue: queue, pingInterval: 2)
        presence.onIncoming = onIncoming
        try await waitUntil("presence online", timeout: 10) {
            if case .online = presence.state { return true }
            return false
        } start: {
            presence.update(endpoint: self.endpoint, credentials: [self.macCredential], enabled: true)
        }
        return presence
    }

    func requestGrant(waitForPresence: TimeInterval = 0) async -> RelayOneShot.ConnectOutcome {
        await withCheckedContinuation { continuation in
            _ = RelayOneShot.connect(endpoint: endpoint, credential: phoneCredential, queue: queue,
                                     waitForPresence: waitForPresence,
                                     makeRequest: { self.sealed() }) { outcome in
                continuation.resume(returning: outcome)
            }
        }
    }

    func stats() throws -> RelayStats { try server.stats() }
}

func waitUntil(_ what: String, timeout: TimeInterval, poll: TimeInterval = 0.02,
               _ condition: @escaping () -> Bool, start: () -> Void = {}) async throws {
    start()
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        guard Date() < deadline else { throw XCTSkipIfTimeout(what) }
        try await Task.sleep(nanoseconds: UInt64(poll * 1e9))
    }
}

struct XCTSkipIfTimeout: Error, CustomStringConvertible {
    let what: String
    init(_ what: String) { self.what = what }
    var description: String { "timed out waiting for \(what)" }
}

// MARK: - NWConnection helpers

extension NWConnection {
    func startAndWait(queue: DispatchQueue, timeout: TimeInterval = 10) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = Once()
            stateUpdateHandler = { state in
                switch state {
                case .ready: once.run { continuation.resume() }
                case .failed(let error), .waiting(let error): once.run { continuation.resume(throwing: error) }
                case .cancelled: once.run { continuation.resume(throwing: NWError.posix(.ECANCELED)) }
                default: break
                }
            }
            start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { once.run { continuation.resume(throwing: NWError.posix(.ETIMEDOUT)) } }
        }
    }

    func sendAll(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    func read(exactly count: Int) async throws -> Data {
        var collected = Data()
        while collected.count < count {
            let chunk: Data = try await withCheckedThrowingContinuation { continuation in
                receive(minimumIncompleteLength: 1, maximumLength: count - collected.count) { data, _, isComplete, error in
                    if let data, !data.isEmpty { continuation.resume(returning: data) }
                    else if let error { continuation.resume(throwing: error) }
                    else if isComplete { continuation.resume(throwing: NWError.posix(.ECONNRESET)) }
                    else { continuation.resume(returning: Data()) }
                }
            }
            collected.append(chunk)
        }
        return collected
    }

    /// Resolves when the far side closes (EOF or error).
    func waitForEnd(timeout: TimeInterval) async -> Bool {
        await withCheckedContinuation { continuation in
            let once = Once()
            func next() {
                receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                    if isComplete || error != nil { once.run { continuation.resume(returning: true) } } else { next() }
                }
            }
            next()
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { once.run { continuation.resume(returning: false) } }
        }
    }
}

final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func run(_ body: () -> Void) {
        lock.lock()
        let first = !done
        done = true
        lock.unlock()
        if first { body() }
    }
}
/// A TCP proxy in front of the relay that passes bytes but not a client's TCP
/// close, as an edge proxy may (seen through Fly.io's: a client's close
/// reached the relay seconds late, or only when the test ended). Behind it,
/// the relay can only learn that a client left from the WebSocket close frame.
final class CloseHoldingProxy: @unchecked Sendable {
    private(set) var port = 0
    private let listener: NWListener
    private let upstreamPort: NWEndpoint.Port
    private let queue = DispatchQueue(label: "relay.test.proxy")
    private var connections: [NWConnection] = []

    init(upstreamPort: Int) throws {
        self.upstreamPort = NWEndpoint.Port(integerLiteral: UInt16(upstreamPort))
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: 0)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        let listener = self.listener
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
        }
        listener.newConnectionHandler = { [weak self] inbound in self?.accept(inbound) }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success, let bound = listener.port else {
            throw RelayError.invalidEndpoint
        }
        port = Int(bound.rawValue)
    }

    var endpoint: RelayEndpoint { try! RelayEndpoint("ws://127.0.0.1:\(port)", allowLoopbackPlaintext: true) }

    private func accept(_ inbound: NWConnection) {
        let upstream = NWConnection(host: "127.0.0.1", port: upstreamPort, using: .tcp)
        connections += [inbound, upstream]
        inbound.start(queue: queue)
        upstream.start(queue: queue)
        pump(from: inbound, to: upstream, passClose: false)
        pump(from: upstream, to: inbound, passClose: true)
    }

    private func pump(from source: NWConnection, to destination: NWConnection, passClose: Bool) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            if let data, !data.isEmpty { destination.send(content: data, completion: .idempotent) }
            if isComplete || error != nil {
                // The client's close stops here: the upstream stays open.
                if passClose { destination.cancel() }
                return
            }
            self?.pump(from: source, to: destination, passClose: passClose)
        }
    }

    func stop() {
        queue.sync {
            listener.cancel()
            for connection in connections { connection.cancel() }
            connections.removeAll()
        }
    }
}

#endif
