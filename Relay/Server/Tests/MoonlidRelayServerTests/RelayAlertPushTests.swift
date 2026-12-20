import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import XCTest
import MoonlidRelayProtocol
@testable import MoonlidRelayServer

/// The APNs provider's pieces on their own: provider token, payload, request,
/// answer handling, budgets, configuration, and the real URLSession transport
/// against a local stand-in for APNs. No network beyond 127.0.0.1; runs on
/// Linux too.
final class RelayAlertPushTests: XCTestCase {
    // MARK: - Provider token

    func testProviderTokenIsAnES256JWTThatVerifies() throws {
        let key = RelaySoftwareSigner()   // throwaway, like a .p8 from Apple
        let issued = Date(timeIntervalSince1970: 1_800_000_000)
        let jwt = try APNsProviderToken.make(keyID: "ABC123DEFG", teamID: "TEAM123456", issuedAt: issued, signer: key)
        let parts = jwt.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        XCTAssertEqual(parts.count, 3)
        let header = try JSONSerialization.jsonObject(with: XCTUnwrap(RelayBase64URL.decode(parts[0]))) as? [String: String]
        XCTAssertEqual(header, ["alg": "ES256", "kid": "ABC123DEFG"])
        let claims = try JSONSerialization.jsonObject(with: XCTUnwrap(RelayBase64URL.decode(parts[1]))) as? [String: Any]
        XCTAssertEqual(claims?.count, 2)
        XCTAssertEqual(claims?["iss"] as? String, "TEAM123456")
        XCTAssertEqual((claims?["iat"] as? NSNumber)?.intValue, 1_800_000_000)
        let signature = try XCTUnwrap(RelayBase64URL.decode(parts[2]))
        XCTAssertEqual(signature.count, 64, "JWS ES256 is raw r‖s")
        XCTAssertTrue(key.publicKey.isValidSignature(signature, for: Data((parts[0] + "." + parts[1]).utf8)))
        XCTAssertFalse(RelaySoftwareSigner().publicKey.isValidSignature(signature, for: Data((parts[0] + "." + parts[1]).utf8)))
        // The configured key signs it the same way, and is never printed.
        let configuration = try APNsTestKey.configuration(key: key)
        XCTAssertFalse(configuration.description.contains("PRIVATE"))
        XCTAssertFalse("\(configuration)".contains(key.pemRepresentation.split(separator: "\n")[1]))
    }

    func testProviderTokenIsCachedAndRefreshedBeforeAnHour() throws {
        var cache = APNsTokenCache(refreshInterval: 50 * 60)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var made = 0
        let make: (Date) -> String = { made += 1; return "token-\(Int($0.timeIntervalSince1970))" }
        XCTAssertEqual(cache.current(now: start, make: make), "token-1800000000")
        XCTAssertEqual(cache.current(now: start.addingTimeInterval(49 * 60), make: make), "token-1800000000")
        XCTAssertEqual(made, 1)
        XCTAssertEqual(cache.current(now: start.addingTimeInterval(50 * 60), make: make), "token-1800003000")
        XCTAssertEqual(made, 2)
        // A clock that steps back gets a fresh one too.
        _ = cache.current(now: start, make: make)
        XCTAssertEqual(made, 3)
        // ExpiredProviderToken: refreshed only for a token at least a minute old.
        XCTAssertFalse(cache.invalidate(now: start.addingTimeInterval(30)))
        XCTAssertTrue(cache.invalidate(now: start.addingTimeInterval(61)))
        XCTAssertEqual(cache.current(now: start.addingTimeInterval(61), make: make), "token-1800000061")
    }

    // MARK: - Payload and request

    func testPayloadCarriesOnlyTheAllowedKeys() throws {
        let id = UUID()
        for kind in RelayAlertKind.all {
            for sound in RelayAlertSound.all {
                let alert = RelayAlert(id: id, reminder: 3, kind: kind, sound: sound)
                let payload = try APNsAlertNotification.payload(for: alert, tag: nil)
                let object = try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: Any])
                XCTAssertEqual(Set(object.keys), ["aps", "e", "r", "k"])
                XCTAssertEqual(object["e"] as? String, id.uuidString)
                XCTAssertEqual((object["r"] as? NSNumber)?.intValue, 3)
                XCTAssertEqual(object["k"] as? String, kind.rawValue)
                let aps = try XCTUnwrap(object["aps"] as? [String: Any])
                XCTAssertEqual(Set(aps.keys), sound == .none ? ["alert", "thread-id", "category"]
                                                              : ["alert", "sound", "thread-id", "category"])
                XCTAssertEqual(aps["category"] as? String, "MOONLID_AGENT_ALERT")
                XCTAssertEqual(aps["sound"] as? String, sound.fileName)
                XCTAssertNotNil(aps["thread-id"] as? String)
                let text = try XCTUnwrap(aps["alert"] as? [String: String])
                XCTAssertEqual(text, ["title": "Moonlid", "body": APNsAlertNotification.body(for: kind)!])
                XCTAssertLessThan(payload.count, 400)
            }
        }
        XCTAssertEqual(APNsAlertNotification.body(for: .needsYou), "An agent needs you")
        XCTAssertEqual(APNsAlertNotification.body(for: .ready), "An agent is ready")
        XCTAssertEqual(APNsAlertNotification.body(for: .failed), "An agent stopped")
        XCTAssertEqual(APNsAlertNotification.body(for: .test), "Test notification")
        // Unknown kinds and sounds never become a push.
        XCTAssertThrowsError(try APNsAlertNotification.payload(for: RelayAlert(id: id, kind: .unknown, sound: .none), tag: nil))
        XCTAssertThrowsError(try APNsAlertNotification.payload(for: RelayAlert(id: id, kind: .ready, sound: .unknown), tag: nil))
    }

    func testPayloadCarriesTheTagAsMOnlyWhenOneWasRegistered() throws {
        let alert = RelayAlert(id: UUID(), kind: .ready, sound: .ready)
        let tag = RelayPushDevice.makeTag()
        let tagged = try XCTUnwrap(JSONSerialization.jsonObject(
            with: APNsAlertNotification.payload(for: alert, tag: tag)) as? [String: Any])
        XCTAssertEqual(Set(tagged.keys), ["aps", "e", "r", "k", "m"])
        XCTAssertEqual(tagged["m"] as? String, tag)
        let untagged = try XCTUnwrap(JSONSerialization.jsonObject(
            with: APNsAlertNotification.payload(for: alert, tag: nil)) as? [String: Any])
        XCTAssertNil(untagged["m"])
        XCTAssertThrowsError(try APNsAlertNotification.payload(for: alert, tag: "not a tag"))
    }

    func testRequestHeadersHostsAndClampedExpiry() throws {
        let configuration = try APNsTestKey.configuration()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let token = String(repeating: "ab", count: 32)
        let alert = RelayAlert(id: UUID(), reminder: 1, kind: .needsYou, sound: .needsYou, expiresIn: 300)

        let sandbox = try APNsAlertNotification.request(
            for: alert, device: RelayPushDevice(tokenHex: token, environment: .sandbox), configuration: configuration, now: now)
        XCTAssertEqual(sandbox.url.absoluteString, "https://api.sandbox.push.apple.com/3/device/\(token)")
        XCTAssertEqual(sandbox.headers, [
            "apns-push-type": "alert",
            "apns-priority": "10",
            "apns-topic": "com.example.moonlid",
            "apns-expiration": "1800000300",
            "apns-collapse-id": alert.id.uuidString,
            "content-type": "application/json",
        ])
        let production = try APNsAlertNotification.request(
            for: alert, device: RelayPushDevice(tokenHex: token, environment: .production), configuration: configuration, now: now)
        XCTAssertEqual(production.url.absoluteString, "https://api.push.apple.com/3/device/\(token)")

        var raw = alert
        raw.expiresIn = 1
        XCTAssertEqual(try APNsAlertNotification.request(
            for: raw, device: RelayPushDevice(tokenHex: token, environment: .sandbox), configuration: configuration,
            now: now).headers["apns-expiration"], "1800000010")
        raw.expiresIn = 1_000_000
        XCTAssertEqual(try APNsAlertNotification.request(
            for: raw, device: RelayPushDevice(tokenHex: token, environment: .sandbox), configuration: configuration,
            now: now).headers["apns-expiration"], "1800000900")
    }

    func testAPNsAnswersMapToResults() {
        func of(_ status: Int, _ reason: String? = nil) -> APNsDisposition { .of(APNsResponse(status: status, reason: reason)) }
        XCTAssertEqual(of(200), .sent)
        XCTAssertEqual(of(410, "Unregistered"), .dropRegistration)
        XCTAssertEqual(of(400, "BadDeviceToken"), .dropRegistration)
        XCTAssertEqual(of(403, "ExpiredProviderToken"), .refreshProviderToken)
        XCTAssertEqual(of(403, "InvalidProviderToken"), .result(.unavailable))
        XCTAssertEqual(of(429, "TooManyRequests"), .result(.rateLimited))
        XCTAssertEqual(of(400, "DeviceTokenNotForTopic"), .result(.unavailable))
        XCTAssertEqual(of(400, "BadCollapseId"), .result(.rejected))
        XCTAssertEqual(of(413, "PayloadTooLarge"), .result(.rejected))
        XCTAssertEqual(of(500, "InternalServerError"), .result(.unavailable))
        XCTAssertEqual(of(503, "ServiceUnavailable"), .result(.unavailable))
        // Apple's reason is kept only if it's a plain word (safe to log).
        XCTAssertEqual(APNsResponse(status: 400, body: Data(#"{"reason":"BadDeviceToken"}"#.utf8)).reason, "BadDeviceToken")
        XCTAssertNil(APNsResponse(status: 400, body: Data(#"{"reason":"ab12 cd\n"}"#.utf8)).reason)
        XCTAssertNil(APNsResponse(status: 500, body: Data("<html>".utf8)).reason)
    }

    func testEventBudgetAllowsABurstThenTheSteadyRate() {
        let start = NIODeadline.uptimeNanoseconds(1_000_000_000)
        var budget = RelayEventBudget(perMinute: 20, burst: 5, now: start)
        XCTAssertEqual((0..<6).map { _ in budget.take(now: start) }, [true, true, true, true, true, false])
        XCTAssertFalse(budget.take(now: start + .seconds(2)))
        XCTAssertTrue(budget.take(now: start + .seconds(3)), "one more every 3 s at 20 a minute")
        XCTAssertFalse(budget.take(now: start + .seconds(3)))
    }

    func testConfigurationIsValidated() throws {
        let pem = RelaySoftwareSigner().pemRepresentation
        XCTAssertNoThrow(try RelayAPNsConfiguration(keyPEM: pem, keyID: "ABC123DEFG", teamID: "TEAM123456", topic: "com.example.moonlid"))
        XCTAssertThrowsError(try RelayAPNsConfiguration(keyPEM: "nope", keyID: "ABC123DEFG", teamID: "TEAM123456",
                                                        topic: "com.example.moonlid")) {
            XCTAssertEqual($0 as? RelayAPNsError, .invalidKey)
        }
        XCTAssertThrowsError(try RelayAPNsConfiguration(keyPEM: pem, keyID: "abc", teamID: "TEAM123456", topic: "com.example.moonlid")) {
            XCTAssertEqual($0 as? RelayAPNsError, .invalidKeyID)
        }
        XCTAssertThrowsError(try RelayAPNsConfiguration(keyPEM: pem, keyID: "ABC123DEFG", teamID: "\"}", topic: "com.example.moonlid")) {
            XCTAssertEqual($0 as? RelayAPNsError, .invalidTeamID)
        }
        for topic in ["", "nodots", "com.example/../x", ".com.example", "com..example", "com.example moonlid"] {
            XCTAssertThrowsError(try RelayAPNsConfiguration(keyPEM: pem, keyID: "ABC123DEFG", teamID: "TEAM123456", topic: topic)) {
                XCTAssertEqual($0 as? RelayAPNsError, .invalidTopic)
            }
        }
        XCTAssertThrowsError(try RelayAPNsConfiguration(keyFile: URL(fileURLWithPath: "/nonexistent/key.p8"), keyID: "ABC123DEFG",
                                                        teamID: "TEAM123456", topic: "com.example.moonlid")) {
            XCTAssertEqual($0 as? RelayAPNsError, .unreadableKey)
        }
    }

    // MARK: - The real transport, against a local stand-in for APNs

    func testURLSessionTransportSendsTheRequestAndReadsApplesReason() throws {
        let apns = try LocalAPNs()
        defer { apns.stop() }
        apns.reply(status: 410, body: #"{"reason":"Unregistered","timestamp":1800000000000}"#)
        let transport = URLSessionAPNsTransport(timeout: 5)
        let token = String(repeating: "cd", count: 32)
        let request = APNsRequest(url: apns.origin.appendingPathComponent("3/device/\(token)"),
                                  headers: ["apns-topic": "com.example.moonlid", "apns-push-type": "alert",
                                            "authorization": "bearer test.jwt.sig", "content-type": "application/json"],
                                  body: Data(#"{"aps":{}}"#.utf8))
        let done = expectation(description: "answer")
        let answer = LockedBox<Result<APNsResponse, Error>?>(nil)
        transport.send(request) { result in
            answer.value = result
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
        XCTAssertEqual(try answer.value?.get(), APNsResponse(status: 410, reason: "Unregistered"))
        let received = try XCTUnwrap(apns.requests.first)
        XCTAssertEqual(received.method, "POST")
        XCTAssertEqual(received.path, "/3/device/\(token)")
        XCTAssertEqual(received.headers["apns-topic"], "com.example.moonlid")
        XCTAssertEqual(received.headers["apns-push-type"], "alert")
        XCTAssertEqual(received.headers["authorization"], "bearer test.jwt.sig")
        XCTAssertEqual(received.body, Data(#"{"aps":{}}"#.utf8))
    }

    func testURLSessionTransportReportsAnUnreachableServer() throws {
        let transport = URLSessionAPNsTransport(timeout: 3)
        let done = expectation(description: "answer")
        let failed = LockedBox(false)
        // Port 9 (discard) on loopback: nothing listens there.
        transport.send(APNsRequest(url: URL(string: "http://127.0.0.1:9/3/device/00")!, headers: [:], body: Data())) {
            if case .failure = $0 { failed.value = true }
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
        XCTAssertTrue(failed.value)
    }
}

// MARK: - Test support (all platforms)

enum APNsTestKey {
    /// A provider configuration with a throwaway key made in the test.
    static func configuration(key: RelaySoftwareSigner = RelaySoftwareSigner(),
                              origin: URL? = nil) throws -> RelayAPNsConfiguration {
        var configuration = try RelayAPNsConfiguration(keyPEM: key.pemRepresentation, keyID: "ABC123DEFG",
                                                       teamID: "TEAM123456", topic: "com.example.moonlid")
        if let origin { configuration.origins = [.sandbox: origin, .production: origin] }
        return configuration
    }
}

final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

/// Stands in for the APNs transport: records each request (with its
/// provider token) and answers from a script, 200 by default. With `hold`,
/// answers wait for `release()`.
final class FakeAPNs: APNsTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [APNsRequest] = []
    private var script: [APNsResponse] = []
    private var held: [(@Sendable (Result<APNsResponse, Error>) -> Void, APNsResponse)] = []
    var hold = false

    var requests: [APNsRequest] { lock.lock(); defer { lock.unlock() }; return recorded }

    func answer(_ responses: APNsResponse...) {
        lock.lock()
        script += responses
        lock.unlock()
    }

    func send(_ request: APNsRequest, completion: @escaping @Sendable (Result<APNsResponse, Error>) -> Void) {
        lock.lock()
        recorded.append(request)
        let response = script.isEmpty ? APNsResponse(status: 200) : script.removeFirst()
        let holding = hold
        if holding { held.append((completion, response)) }
        lock.unlock()
        if !holding { DispatchQueue.global().async { completion(.success(response)) } }
    }

    func release() {
        lock.lock()
        let waiting = held
        held.removeAll()
        hold = false
        lock.unlock()
        for (completion, response) in waiting { completion(.success(response)) }
    }
}

/// A plain HTTP/1.1 server on 127.0.0.1 playing APNs for URLSession: records
/// each request and answers with the scripted status and body.
final class LocalAPNs: @unchecked Sendable {
    struct Received: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private var channel: Channel?
    private let lock = NSLock()
    private var received: [Received] = []
    private var answers: [(Int, String)] = []
    let origin: URL

    init() throws {
        let box = LockedBox<LocalAPNs?>(nil)
        let channel = try ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline()
                    try channel.pipeline.syncOperations.addHandler(Handler(server: box))
                }
            }
            .bind(host: "127.0.0.1", port: 0).wait()
        self.channel = channel
        origin = URL(string: "http://127.0.0.1:\(channel.localAddress!.port!)")!
        box.value = self
    }

    var requests: [Received] { lock.lock(); defer { lock.unlock() }; return received }

    func reply(status: Int, body: String = "") {
        lock.lock()
        answers.append((status, body))
        lock.unlock()
    }

    func stop() {
        try? channel?.close().wait()
        try? group.syncShutdownGracefully()
    }

    fileprivate func handle(_ request: Received) -> (Int, String) {
        lock.lock()
        defer { lock.unlock() }
        received.append(request)
        return answers.isEmpty ? (200, "") : answers.removeFirst()
    }

    private final class Handler: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = HTTPServerRequestPart
        typealias OutboundOut = HTTPServerResponsePart
        let server: LockedBox<LocalAPNs?>
        private var head: HTTPRequestHead?
        private var body = Data()

        init(server: LockedBox<LocalAPNs?>) { self.server = server }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            switch unwrapInboundIn(data) {
            case .head(let head):
                self.head = head
                body = Data()
            case .body(var buffer):
                body.append(contentsOf: buffer.readBytes(length: buffer.readableBytes) ?? [])
            case .end:
                guard let head, let server = server.value else { return }
                var headers: [String: String] = [:]
                for (name, value) in head.headers { headers[name.lowercased()] = value }
                let (status, text) = server.handle(Received(method: "\(head.method)", path: head.uri,
                                                            headers: headers, body: body))
                var responseHeaders = HTTPHeaders()
                responseHeaders.add(name: "content-length", value: String(text.utf8.count))
                responseHeaders.add(name: "content-type", value: "application/json")
                responseHeaders.add(name: "apns-id", value: UUID().uuidString)
                let response = HTTPResponseHead(version: head.version, status: HTTPResponseStatus(statusCode: status),
                                                headers: responseHeaders)
                context.write(wrapOutboundOut(.head(response)), promise: nil)
                context.write(wrapOutboundOut(.body(.byteBuffer(context.channel.allocator.buffer(string: text)))), promise: nil)
                context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
            }
        }
    }
}
