// The relay's optional APNs provider for agent alerts: its credentials, the
// ES256 provider token, the one fixed notification it builds, and the HTTP/2
// transport to Apple. The service state around it (registrations, budgets,
// results to the Mac) is in RelayAlertPush.swift.
//
// What a push carries: the title "Moonlid", one of four fixed bodies, a preset
// sound file name, a fixed thread ID per kind, and the custom keys `e` (opaque
// event ID), `r` (reminder index), `k` (kind) and, when the iPhone registered
// one, `m` (its random per-Mac tag). Never a prompt, path, command, tool name,
// transcript, device or Mac name, or credential: no field that could hold one
// reaches the service.
import Foundation
#if canImport(FoundationNetworking)
// Linux: URLSession comes from FoundationNetworking, which is built on
// libcurl. APNs speaks only HTTP/2, so the host's libcurl must be built with
// nghttp2 (Ubuntu's libcurl4t64 is, and curl 7.62 or later negotiates h2 over
// TLS by itself), and the CA certificates must be installed to verify Apple's
// servers. deploy/Dockerfile installs both. Apple platforms negotiate HTTP/2
// automatically.
import FoundationNetworking
#endif
import MoonlidRelayProtocol

// MARK: - Configuration

public enum RelayAPNsError: Error, Equatable, CustomStringConvertible {
    case unreadableKey
    case invalidKey
    case invalidKeyID
    case invalidTeamID
    case invalidTopic
    case incomplete(missing: [String])

    public var description: String {
        switch self {
        case .unreadableKey: return "the APNs key file can't be read"
        case .invalidKey: return "the APNs key file isn't a P-256 private key in PEM (.p8)"
        case .invalidKeyID: return "the APNs key ID must be 10 characters, A-Z and 0-9"
        case .invalidTeamID: return "the APNs team ID must be 10 characters, A-Z and 0-9"
        case .invalidTopic: return "the APNs topic must be the iPhone app's bundle ID"
        case .incomplete(let missing): return "APNs needs all four settings; missing: " + missing.joined(separator: ", ")
        }
    }
}

/// Everything the provider needs. The private key stays inside this value
/// (it signs provider tokens and is never logged, sent or written anywhere).
public struct RelayAPNsConfiguration: Sendable, CustomStringConvertible {
    public static let productionOrigin = URL(string: "https://api.push.apple.com")!
    public static let sandboxOrigin = URL(string: "https://api.sandbox.push.apple.com")!

    public let keyID: String
    public let teamID: String
    /// The iPhone app's bundle ID, sent as `apns-topic`.
    public let topic: String
    let signer: RelaySoftwareSigner
    /// Where each environment's requests go. Tests point them at a local server.
    var origins: [RelayPushEnvironment: URL] = [.sandbox: sandboxOrigin, .production: productionOrigin]
    /// Per APNs request, connection included.
    public var requestTimeout: TimeInterval = 10
    /// Apple accepts a provider token for an hour and refuses refreshes more
    /// often than every 20 minutes; 50 keeps well inside both.
    public var tokenRefreshInterval: TimeInterval = 50 * 60

    public init(keyPEM: String, keyID: String, teamID: String, topic: String) throws {
        guard Self.isAppleID(keyID) else { throw RelayAPNsError.invalidKeyID }
        guard Self.isAppleID(teamID) else { throw RelayAPNsError.invalidTeamID }
        guard Self.isBundleID(topic) else { throw RelayAPNsError.invalidTopic }
        guard let signer = try? RelaySoftwareSigner(pemRepresentation: keyPEM) else { throw RelayAPNsError.invalidKey }
        self.keyID = keyID
        self.teamID = teamID
        self.topic = topic
        self.signer = signer
    }

    /// Reads the `.p8` file Apple's developer site gives for an APNs key.
    public init(keyFile: URL, keyID: String, teamID: String, topic: String) throws {
        guard let pem = try? String(contentsOf: keyFile, encoding: .utf8) else { throw RelayAPNsError.unreadableKey }
        try self.init(keyPEM: pem, keyID: keyID, teamID: teamID, topic: topic)
    }

    public var description: String { "RelayAPNsConfiguration(key: redacted)" }

    func origin(for environment: RelayPushEnvironment) -> URL {
        origins[environment] ?? (environment == .sandbox ? Self.sandboxOrigin : Self.productionOrigin)
    }

    static func isAppleID(_ value: String) -> Bool {
        value.unicodeScalars.count == 10 && value.unicodeScalars.allSatisfy {
            ("A"..."Z").contains($0) || ("0"..."9").contains($0)
        }
    }

    static func isBundleID(_ value: String) -> Bool {
        let scalars = value.unicodeScalars
        guard (3...155).contains(scalars.count), value.contains("."),
              !value.hasPrefix("."), !value.hasSuffix("."), !value.contains("..") else { return false }
        return scalars.allSatisfy {
            ("A"..."Z").contains($0) || ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "." || $0 == "-"
        }
    }
}

// MARK: - Provider token (ES256 JWT)

enum APNsProviderToken {
    /// `{"alg":"ES256","kid":…}.{"iss":…,"iat":…}` signed with the APNs key.
    static func make(keyID: String, teamID: String, issuedAt: Date, signer: RelaySigning) throws -> String {
        struct Header: Encodable { let alg: String; let kid: String }
        struct Claims: Encodable { let iss: String; let iat: Int }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let header = try encoder.encode(Header(alg: "ES256", kid: keyID))
        let claims = try encoder.encode(Claims(iss: teamID, iat: Int(issuedAt.timeIntervalSince1970)))
        let signingInput = RelayBase64URL.encode(header) + "." + RelayBase64URL.encode(claims)
        // ECDSA P-256 over SHA-256, raw r‖s: exactly JWS ES256.
        let signature = try signer.signature(for: Data(signingInput.utf8))
        return signingInput + "." + RelayBase64URL.encode(signature)
    }
}

/// One provider token, reused until it's `refreshInterval` old.
struct APNsTokenCache {
    let refreshInterval: TimeInterval
    private(set) var token: String?
    private(set) var issuedAt: Date?

    init(refreshInterval: TimeInterval) { self.refreshInterval = refreshInterval }

    mutating func current(now: Date, make: (Date) throws -> String) rethrows -> String {
        if let token, let issuedAt {
            let age = now.timeIntervalSince(issuedAt)
            // A clock that stepped backwards also gets a fresh one.
            if age >= 0, age < refreshInterval { return token }
        }
        let fresh = try make(now)
        token = fresh
        issuedAt = now
        return fresh
    }

    /// After APNs answers 403 ExpiredProviderToken. Refuses (false) for a
    /// token under a minute old: a new one wouldn't fare better (the clock is
    /// off), and Apple throttles refreshes.
    mutating func invalidate(now: Date) -> Bool {
        guard let issuedAt, now.timeIntervalSince(issuedAt) >= 60 else { return false }
        token = nil
        self.issuedAt = nil
        return true
    }
}

// MARK: - The notification

public struct APNsRequest: Sendable, Equatable {
    public var url: URL
    /// Lowercase header names (HTTP/2).
    public var headers: [String: String]
    public var body: Data

    public init(url: URL, headers: [String: String], body: Data) {
        self.url = url
        self.headers = headers
        self.body = body
    }
}

public struct APNsResponse: Sendable, Equatable {
    public var status: Int
    /// Apple's reason word ("BadDeviceToken"…), when it sent one: letters
    /// only and short, so it is safe to log.
    public var reason: String?

    public init(status: Int, reason: String? = nil) {
        self.status = status
        self.reason = reason.flatMap(Self.sanitized)
    }

    /// From an APNs error body, `{"reason":"…"}`.
    public init(status: Int, body: Data) {
        struct ErrorBody: Decodable { let reason: String? }
        let reason = body.count <= 4096 ? (try? JSONDecoder().decode(ErrorBody.self, from: body))?.reason : nil
        self.init(status: status, reason: reason)
    }

    private static func sanitized(_ reason: String) -> String? {
        guard (1...40).contains(reason.unicodeScalars.count),
              reason.unicodeScalars.allSatisfy({ ("A"..."Z").contains($0) || ("a"..."z").contains($0) }) else { return nil }
        return reason
    }
}

enum APNsAlertNotification {
    static let title = "Moonlid"
    /// The app's notification category: its "Got It" action and the
    /// placeholder shown when previews are hidden.
    static let category = "MOONLID_AGENT_ALERT"

    static func body(for kind: RelayAlertKind) -> String? {
        switch kind {
        case .needsYou: return "An agent needs you"
        case .ready: return "An agent is ready"
        case .failed: return "An agent stopped"
        case .test: return "Test notification"
        case .unknown: return nil
        }
    }

    static func threadID(for kind: RelayAlertKind) -> String? {
        switch kind {
        case .needsYou: return "moonlid-agent-needs-you"
        case .ready: return "moonlid-agent-ready"
        case .failed: return "moonlid-agent-stopped"
        case .test: return "moonlid-test"
        case .unknown: return nil
        }
    }

    private struct Payload: Encodable {
        struct APS: Encodable {
            struct Alert: Encodable {
                let title: String
                let body: String
            }
            let alert: Alert
            let sound: String?
            let threadID: String?
            let category: String

            enum CodingKeys: String, CodingKey {
                case alert
                case sound
                case threadID = "thread-id"
                case category
            }
        }
        let aps: APS
        let e: String
        let r: Int
        let k: String
        let m: String?
    }

    /// The JSON body: only `aps` (alert title and body, sound, thread-id) and
    /// the custom keys `e`, `r`, `k`, and `m` when there is a tag.
    static func payload(for alert: RelayAlert, tag: String?) throws -> Data {
        guard alert.isValid, let body = body(for: alert.kind) else { throw RelayError.malformed }
        if let tag, !RelayPushDevice.isValidTag(tag) { throw RelayError.malformed }
        let payload = Payload(aps: .init(alert: .init(title: title, body: body),
                                         sound: alert.sound.fileName,
                                         threadID: threadID(for: alert.kind), category: category),
                              e: alert.id.uuidString, r: alert.reminder, k: alert.kind.rawValue, m: tag)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(payload)
    }

    /// The request for one registered device, without `authorization` (the
    /// provider adds its current token when it sends).
    static func request(for alert: RelayAlert, device: RelayPushDevice, configuration: RelayAPNsConfiguration,
                        now: Date) throws -> APNsRequest {
        guard device.isValid else { throw RelayError.malformed }
        let url = configuration.origin(for: device.environment)
            .appendingPathComponent("3").appendingPathComponent("device").appendingPathComponent(device.token)
        let expiry = Int(now.timeIntervalSince1970) + RelayAlert.clampedExpiry(alert.expiresIn)
        let headers = [
            "apns-push-type": "alert",
            "apns-priority": "10",
            "apns-topic": configuration.topic,
            "apns-expiration": String(expiry),
            "apns-collapse-id": alert.id.uuidString,
            "content-type": "application/json",
        ]
        return APNsRequest(url: url, headers: headers, body: try payload(for: alert, tag: device.tag))
    }
}

/// What one APNs answer means for the alert and the registration.
enum APNsDisposition: Equatable {
    case sent
    /// The token is dead (410 Unregistered, 400 BadDeviceToken): forget it.
    case dropRegistration
    /// 403 ExpiredProviderToken: make a new provider token and try once more.
    case refreshProviderToken
    case result(RelayAlertResult)

    static func of(_ response: APNsResponse) -> APNsDisposition {
        switch (response.status, response.reason) {
        case (200, _):
            return .sent
        case (410, _), (400, "BadDeviceToken"):
            return .dropRegistration
        case (403, "ExpiredProviderToken"):
            return .refreshProviderToken
        case (429, _):
            return .result(.rateLimited)
        case (400, "BadTopic"), (400, "TopicDisallowed"), (400, "MissingTopic"), (400, "DeviceTokenNotForTopic"):
            // The provider's topic doesn't match the app: a setup problem, not the alert's.
            return .result(.unavailable)
        case (400, _), (413, _):
            return .result(.rejected)
        default:
            // 403 (credentials refused), 404, 405, 5xx and anything unexpected.
            return .result(.unavailable)
        }
    }
}

// MARK: - Transport

/// Sends one request to APNs. `completion` runs exactly once, on any thread.
public protocol APNsTransport: AnyObject, Sendable {
    func send(_ request: APNsRequest, completion: @escaping @Sendable (Result<APNsResponse, Error>) -> Void)
}

/// The real transport: Foundation's URLSession, which negotiates HTTP/2 with
/// APNs by itself (see the note on Linux at the top of this file). It runs on
/// URLSession's own queue; the provider hops back to the relay's event loop
/// with each answer, so nothing here blocks or touches the loop.
public final class URLSessionAPNsTransport: APNsTransport, @unchecked Sendable {
    private let session: URLSession

    public init(timeout: TimeInterval = 10) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpMaximumConnectionsPerHost = 4
        session = URLSession(configuration: configuration)
    }

    deinit { session.finishTasksAndInvalidate() }

    public func send(_ request: APNsRequest, completion: @escaping @Sendable (Result<APNsResponse, Error>) -> Void) {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = "POST"
        urlRequest.httpBody = request.body
        for (name, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: name) }
        session.dataTask(with: urlRequest) { data, response, error in
            if let error {
                completion(.failure(error))
            } else if let http = response as? HTTPURLResponse {
                completion(.success(APNsResponse(status: http.statusCode, body: data ?? Data())))
            } else {
                completion(.failure(URLError(.badServerResponse)))
            }
        }.resume()
    }
}
