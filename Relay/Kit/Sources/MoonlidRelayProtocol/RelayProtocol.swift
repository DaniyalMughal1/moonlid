// The relay's wire format, shared by the service and both apps.
//
// The relay is a rendezvous and byte forwarder for one paired Mac and iPhone.
// It never sees Moonlid's screen, input or voice: those stay inside the pinned
// mutual TLS 1.3 stream the two devices already use, which the relay carries as
// opaque binary WebSocket messages. What the relay does know is listed in
// Relay/README.md ("What the relay sees").
//
// Two WebSocket endpoints, both reached outbound by the devices:
// - /v1/control: JSON text messages. The server sends a fresh challenge; the
//   device answers with one signed proof per pair. A Mac keeps this open as its
//   presence; an iPhone opens it to ask for a connection.
// - /v1/stream: one per attempt and side. The first text message is a join with
//   a single-use ticket; after "open", only binary messages, forwarded as is.
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

public enum RelayRole: String, Codable, Sendable, CaseIterable {
    case mac
    case phone

    public var peer: RelayRole { self == .mac ? .phone : .mac }
}

public enum RelayWire {
    public static let version = 1
    public static let controlPath = "/v1/control"
    public static let streamPath = "/v1/stream"
    public static let healthPath = "/healthz"
}

/// Bounds the service enforces and the clients respect. One table, so a change
/// is reviewed in one place and both sides agree.
public enum RelayLimits {
    /// Largest JSON control message, either direction.
    public static let maxControlMessageBytes = 8 * 1024
    /// Largest binary stream message the service accepts.
    public static let maxStreamMessageBytes = 64 * 1024
    /// What the apps put in one binary message (half the cap, for headroom).
    public static let clientStreamChunkBytes = 32 * 1024
    /// A ticket is good for one join within this long of being issued.
    public static let ticketLifetime: TimeInterval = 20
    /// Both sides of an attempt must join within this long, or both are closed.
    public static let streamSetupTimeout: TimeInterval = 20
    /// A joined stream with no bytes in either direction this long is closed.
    /// Moonlid's own liveness messages keep a healthy session well inside it.
    public static let streamIdleTimeout: TimeInterval = 45
    /// A control connection must authenticate within this long.
    public static let authTimeout: TimeInterval = 10
    /// A control connection that sends nothing (not even a pong) this long is closed.
    public static let controlIdleTimeout: TimeInterval = 75
    /// The service pings every control and stream connection this often, which
    /// also keeps NAT mappings on the devices' side open.
    public static let pingInterval: TimeInterval = 20
    /// Pairs one control connection may prove (a Mac with several iPhones).
    public static let maxPairsPerControl = 16
    /// Connect requests per pair per rolling minute.
    public static let maxConnectRequestsPerMinute = 12
    /// Attempts per pair issued but not yet joined by both sides.
    public static let maxPendingAttemptsPerPair = 2
    /// Joined streams per pair (a migration briefly overlaps two).
    public static let maxLiveStreamsPerPair = 2
    /// Forwarded bytes per pair per second, both directions together
    /// (about 64 Mbit/s; Moonlid's own ceiling is 18 Mbit/s of video).
    public static let perPairBytesPerSecond = 8_000_000
    /// Burst allowance above the steady rate.
    public static let perPairBurstBytes = 4 * 1024 * 1024
    /// Per-connection outbound buffer: above high water the service stops
    /// reading from the other side until it drains below low water.
    public static let streamWriteHighWater = 1024 * 1024
    public static let streamWriteLowWater = 256 * 1024
    /// How far a request's timestamp may be from the Mac's clock.
    public static let requestClockSkew: TimeInterval = 120

    // Agent alert push (optional; only a service with an APNs provider).
    /// Alerts per pair per minute, steady rate, after a small burst.
    public static let maxAlertsPerMinute = 20
    public static let alertBurst = 5
    /// Push registrations and unregistrations per pair per rolling minute.
    public static let maxPushRegistrationChangesPerMinute = 10
    /// Registrations the service keeps in total (memory only).
    public static let maxPushRegistrations = 10_000
    /// APNs requests in flight at once, across all pairs.
    public static let maxPushInFlight = 64
    /// An alert's APNs expiry is clamped to this range, in seconds.
    public static let minAlertExpiry = 10
    public static let maxAlertExpiry = 900
    /// Highest reminder index (0 is the first notice for an event).
    public static let maxAlertReminder = 20
    /// How long the Mac waits for the service's result before "unavailable".
    public static let alertResultTimeout: TimeInterval = 15
}

// MARK: - Encoding

public enum RelayBase64URL {
    public static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func decode(_ string: String) -> Data? {
        guard string.count <= 4096,
              string.unicodeScalars.allSatisfy({ isURLSafe($0) }) else { return nil }
        var base = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base.count % 4 != 0 { base.append("=") }
        return Data(base64Encoded: base)
    }

    private static func isURLSafe(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "A"..."Z", "a"..."z", "0"..."9", "-", "_": return true
        default: return false
        }
    }
}

public enum RelayRandom {
    /// `byteCount` bytes from the system CSPRNG (SecRandom / getrandom).
    public static func bytes(_ byteCount: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        var data = Data(count: byteCount)
        for index in 0..<byteCount { data[index] = UInt8.random(in: .min ... .max, using: &generator) }
        return data
    }

    public static func token(_ byteCount: Int) -> String { RelayBase64URL.encode(bytes(byteCount)) }
}

/// SHA-256, from CryptoKit or swift-crypto, so the service needn't import either.
public func relaySHA256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

/// Constant-time comparison of two byte strings of equal length.
public func relayConstantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
    guard lhs.count == rhs.count else { return false }
    var difference: UInt8 = 0
    for (a, b) in zip(lhs, rhs) { difference |= a ^ b }
    return difference == 0
}

// MARK: - Keys and pairs

/// A P-256 ECDSA public key, carried as its uncompressed X9.63 point.
public struct RelayPublicKey: Hashable, Sendable, Codable, CustomStringConvertible {
    public let x963: Data

    public init(x963: Data) throws {
        guard x963.count == 65, (try? P256.Signing.PublicKey(x963Representation: x963)) != nil else {
            throw RelayError.invalidKey
        }
        self.x963 = x963
    }

    public init(base64URL: String) throws {
        guard let data = RelayBase64URL.decode(base64URL) else { throw RelayError.invalidKey }
        try self.init(x963: data)
    }

    public var base64URL: String { RelayBase64URL.encode(x963) }
    public var description: String { "RelayPublicKey(\(base64URL.prefix(10))…)" }

    public func isValidSignature(_ signature: Data, for message: Data) -> Bool {
        guard let key = try? P256.Signing.PublicKey(x963Representation: x963),
              let parsed = try? P256.Signing.ECDSASignature(rawRepresentation: signature) else { return false }
        return key.isValidSignature(parsed, for: message)
    }

    public init(from decoder: Decoder) throws {
        let string = try decoder.singleValueContainer().decode(String.self)
        try self.init(base64URL: string)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(base64URL)
    }
}

/// Something that can sign for one role of one pair. The apps keep the private
/// key in their own Keychain (this device only); tests use a software key.
public protocol RelaySigning: Sendable {
    var publicKey: RelayPublicKey { get }
    func signature(for message: Data) throws -> Data
}

public struct RelaySoftwareSigner: RelaySigning {
    private let key: P256.Signing.PrivateKey
    public let publicKey: RelayPublicKey

    public init() {
        self.init(key: P256.Signing.PrivateKey())
    }

    public init(rawRepresentation: Data) throws {
        guard let key = try? P256.Signing.PrivateKey(rawRepresentation: rawRepresentation) else {
            throw RelayError.invalidKey
        }
        self.init(key: key)
    }

    /// A PEM private key (PKCS#8, as in an APNs `.p8` file, or SEC1). The
    /// relay's optional APNs provider signs its ES256 tokens with this.
    public init(pemRepresentation: String) throws {
        guard let key = try? P256.Signing.PrivateKey(pemRepresentation: pemRepresentation) else {
            throw RelayError.invalidKey
        }
        self.init(key: key)
    }

    private init(key: P256.Signing.PrivateKey) {
        self.key = key
        // A freshly generated or parsed key always has a valid public point.
        self.publicKey = try! RelayPublicKey(x963: key.publicKey.x963Representation)
    }

    /// For the app's Keychain item. Never logged or sent anywhere.
    public var rawRepresentation: Data { key.rawRepresentation }

    /// PKCS#8 PEM (tests write a throwaway `.p8` with it). Never logged.
    public var pemRepresentation: String { key.pemRepresentation }

    public func signature(for message: Data) throws -> Data {
        try key.signature(for: message).rawRepresentation
    }
}

/// The relay's name for one Mac + iPhone pair: a hash of both role keys. It is
/// self-certifying (no one can claim an ID without the keys that hash to it),
/// so the service keeps no pair registry, and it changes whenever either side
/// enrolls fresh keys (re-pairing, or turning the feature off and on).
public struct RelayPairID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: String

    public init?(rawValue: String) {
        guard rawValue.count == 22, let data = RelayBase64URL.decode(rawValue), data.count == 16 else { return nil }
        self.rawValue = rawValue
    }

    public static func derive(mac: RelayPublicKey, phone: RelayPublicKey) -> RelayPairID {
        var input = Data("moonlid-relay-pair-v1".utf8)
        input.append(0)
        input.append(mac.x963)
        input.append(phone.x963)
        let digest = Data(SHA256.hash(data: input)).prefix(16)
        return RelayPairID(rawValue: RelayBase64URL.encode(digest))!
    }

    public var description: String { "pair:" + rawValue.prefix(6) }

    public init(from decoder: Decoder) throws {
        let string = try decoder.singleValueContainer().decode(String.self)
        guard let id = RelayPairID(rawValue: string) else { throw RelayError.malformed }
        self = id
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Both role keys of one pair. Each device stores this next to its own private
/// key, keyed by the peer's pinned TLS identity.
public struct RelayPairKeys: Hashable, Sendable, Codable {
    public let mac: RelayPublicKey
    public let phone: RelayPublicKey

    public init(mac: RelayPublicKey, phone: RelayPublicKey) throws {
        guard mac != phone else { throw RelayError.invalidKey }
        self.mac = mac
        self.phone = phone
    }

    public var pairID: RelayPairID { .derive(mac: mac, phone: phone) }

    public func key(for role: RelayRole) -> RelayPublicKey { role == .mac ? mac : phone }
}

public enum RelayError: Error, Equatable, Sendable {
    case invalidKey
    case malformed
    case tooLarge
    case invalidEndpoint
}

// MARK: - Control messages

/// Why the service refused something. Unknown reasons from a newer service
/// decode as themselves, so a client can still show and log them.
public struct RelayReason: RawRepresentable, Codable, Hashable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = String(rawValue.prefix(40)) }

    public static let offline = RelayReason(rawValue: "offline")
    public static let revoked = RelayReason(rawValue: "revoked")
    public static let badProof = RelayReason(rawValue: "bad-proof")
    public static let badTicket = RelayReason(rawValue: "bad-ticket")
    public static let expired = RelayReason(rawValue: "expired")
    public static let rateLimited = RelayReason(rawValue: "rate-limited")
    public static let busy = RelayReason(rawValue: "busy")
    public static let timeout = RelayReason(rawValue: "timeout")
    public static let protocolError = RelayReason(rawValue: "protocol")
    public static let tooLarge = RelayReason(rawValue: "too-large")
    public static let peerLeft = RelayReason(rawValue: "peer-left")
    public static let replaced = RelayReason(rawValue: "replaced")
    public static let shuttingDown = RelayReason(rawValue: "shutting-down")
    public static let notAuthenticated = RelayReason(rawValue: "not-authenticated")

    public var description: String { rawValue }
}

/// One pair's signed answer to the service's challenge.
public struct RelayPairProof: Codable, Sendable, Equatable {
    public var pair: RelayPairID
    public var mac: RelayPublicKey
    public var phone: RelayPublicKey
    public var sig: String

    public init(pair: RelayPairID, mac: RelayPublicKey, phone: RelayPublicKey, sig: String) {
        self.pair = pair
        self.mac = mac
        self.phone = phone
        self.sig = sig
    }
}

public struct RelayPairStatus: Codable, Sendable, Equatable {
    public var pair: RelayPairID
    /// Whether the other role of this pair currently holds an authenticated
    /// control connection (for an iPhone: whether its Mac is present).
    public var peerOnline: Bool

    public init(pair: RelayPairID, peerOnline: Bool) {
        self.pair = pair
        self.peerOnline = peerOnline
    }
}

public struct RelayPairRejection: Codable, Sendable, Equatable {
    public var pair: String
    public var reason: RelayReason

    public init(pair: String, reason: RelayReason) {
        self.pair = pair
        self.reason = reason
    }
}

/// Every control and join message. One flat shape with a `t` discriminator, so
/// the service and older or newer clients can ignore fields they don't know.
public struct RelayControlMessage: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        /// Service → device, first message on /v1/control: `nonce`, `v`.
        case challenge
        /// Device → service: `role`, `proofs`.
        case hello
        /// Service → device: `pairs` accepted (with peer presence), `rejected`.
        case ready
        /// iPhone → service: `pair`, `request` (sealed, opaque to the service).
        case connect
        /// Service → iPhone: `pair`, `attempt`, `ticket`, `expiresIn`.
        case attempt
        /// Service → Mac: `pair`, `attempt`, `ticket`, `request`, `expiresIn`.
        case incoming
        /// Service → iPhone: `pair`, `reason` (offline, rate-limited, busy).
        case unavailable
        /// Service → device: `pair`, `online` — the peer's presence changed.
        case presence
        /// Device → service: `pair`. Ends the pair for good on this service.
        case revoke
        /// Service → device: `pair` is revoked (by either side).
        case revoked
        /// Service → device: `reason`; the connection closes after it.
        case error
        /// Device → service, first message on /v1/stream: `attempt`, `ticket`, `role`.
        case join
        /// Service → device on /v1/stream: both sides joined; binary from here.
        case open
        // Agent alert push (optional). A service without an APNs provider
        // answers each request "unavailable"; an older one ignores them.
        /// iPhone → service: `pair`, `push` (APNs token, environment, tag).
        /// Replaces the pair's registration (token rotation).
        case pushRegister
        /// iPhone → service: `pair`. Drops the pair's registration.
        case pushUnregister
        /// Service → iPhone: `pair`, `registration` (the outcome).
        case pushRegistration
        /// Mac → service: `pair`, `alert`. Push one agent alert to the pair's iPhone.
        case alert
        /// Service → Mac: `pair`, `alert` (as the service read it), `result`.
        case alertResult
        case unknown

        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Kind(rawValue: raw) ?? .unknown
        }
    }

    public var t: Kind
    public var v: Int?
    public var nonce: String?
    public var role: RelayRole?
    public var proofs: [RelayPairProof]?
    public var pairs: [RelayPairStatus]?
    public var rejected: [RelayPairRejection]?
    public var pair: RelayPairID?
    public var attempt: String?
    public var ticket: String?
    public var request: String?
    public var online: Bool?
    public var reason: RelayReason?
    public var expiresIn: Int?
    /// On `ready`: true when this service delivers agent alerts (it has an
    /// APNs provider). Absent from a service without one, or an older one.
    public var alerts: Bool?
    public var push: RelayPushDevice?
    public var registration: RelayPushRegistrationResult?
    public var alert: RelayAlert?
    public var result: RelayAlertResult?

    public init(_ t: Kind) { self.t = t }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        guard data.count <= RelayLimits.maxControlMessageBytes else { throw RelayError.tooLarge }
        return data
    }

    public static func decode(_ data: Data) throws -> RelayControlMessage {
        guard data.count <= RelayLimits.maxControlMessageBytes else { throw RelayError.tooLarge }
        do {
            return try JSONDecoder().decode(RelayControlMessage.self, from: data)
        } catch {
            throw RelayError.malformed
        }
    }

    // Convenience builders, so call sites read like the protocol.
    public static func challenge(nonce: String) -> RelayControlMessage {
        var message = RelayControlMessage(.challenge)
        message.v = RelayWire.version
        message.nonce = nonce
        return message
    }

    public static func error(_ reason: RelayReason) -> RelayControlMessage {
        var message = RelayControlMessage(.error)
        message.reason = reason
        return message
    }

    public static func join(attempt: String, ticket: String, role: RelayRole) -> RelayControlMessage {
        var message = RelayControlMessage(.join)
        message.v = RelayWire.version
        message.attempt = attempt
        message.ticket = ticket
        message.role = role
        return message
    }
}

// MARK: - Authentication to the service

public enum RelayAuth {
    /// What a device signs for one pair: bound to this connection's fresh
    /// server nonce, so a captured proof can't be replayed on another one.
    public static func message(nonce: String, role: RelayRole, pair: RelayPairID) -> Data {
        Data("moonlid-relay-auth-v1\n\(nonce)\n\(role.rawValue)\n\(pair.rawValue)".utf8)
    }

    public static func proof(nonce: String, role: RelayRole, keys: RelayPairKeys,
                             signer: RelaySigning) throws -> RelayPairProof {
        guard signer.publicKey == keys.key(for: role) else { throw RelayError.invalidKey }
        let pair = keys.pairID
        let signature = try signer.signature(for: message(nonce: nonce, role: role, pair: pair))
        return RelayPairProof(pair: pair, mac: keys.mac, phone: keys.phone, sig: RelayBase64URL.encode(signature))
    }

    /// The service's check: the keys hash to the claimed pair, and the role's
    /// key signed this connection's nonce.
    public static func verify(_ proof: RelayPairProof, nonce: String, role: RelayRole) -> Bool {
        guard let keys = try? RelayPairKeys(mac: proof.mac, phone: proof.phone),
              keys.pairID == proof.pair,
              let signature = RelayBase64URL.decode(proof.sig) else { return false }
        return keys.key(for: role).isValidSignature(signature, for: message(nonce: nonce, role: role, pair: proof.pair))
    }
}

// MARK: - The iPhone's end-to-end request

/// What the iPhone asks its Mac for, signed with the iPhone's role key. The
/// service forwards it unopened; only the Mac verifies it, against the key it
/// enrolled over their pinned connection. A request authorizes nothing by
/// itself: it lets the Mac dial back through the relay, where Moonlid's pinned
/// TLS handshake, hello checks, connection approval and input grants apply
/// exactly as on Wi-Fi.
public struct RelayConnectRequest: Codable, Sendable, Equatable {
    public enum Intent: String, Codable, Sendable {
        /// The person tapped Connect.
        case manual
        /// Automatic recovery or reconnect, never a prompt on the Mac.
        case automatic
    }

    public var v: Int
    public var pair: RelayPairID
    public var intent: Intent
    /// The iPhone lost a live session with this Mac and wants it back. Lets
    /// the Mac retire a still-open but dead local session for the same peer.
    public var recovering: Bool
    /// Seconds since 1970 on the iPhone's clock.
    public var issuedAt: Double
    /// 16 random bytes; the Mac rejects one it has seen.
    public var nonce: String

    public init(pair: RelayPairID, intent: Intent, recovering: Bool, issuedAt: Date = Date(),
                nonce: String = RelayRandom.token(16)) {
        self.v = 1
        self.pair = pair
        self.intent = intent
        self.recovering = recovering
        self.issuedAt = issuedAt.timeIntervalSince1970
        self.nonce = nonce
    }
}

public enum RelayRequestRejection: Error, Equatable, Sendable {
    case malformed
    case badSignature
    case wrongPair
    case stale
    case replayed
}

public enum RelayRequestSeal {
    private struct Sealed: Codable {
        var body: String
        var sig: String
    }

    private static let domain = Data("moonlid-relay-request-v1\n".utf8)

    public static func seal(_ request: RelayConnectRequest, signer: RelaySigning) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let body = try encoder.encode(request)
        let signature = try signer.signature(for: domain + body)
        let sealed = try encoder.encode(Sealed(body: RelayBase64URL.encode(body), sig: RelayBase64URL.encode(signature)))
        return RelayBase64URL.encode(sealed)
    }

    /// The Mac's check. `replay` remembers nonces for twice the clock window.
    public static func open(_ sealedString: String, phoneKey: RelayPublicKey, expectedPair: RelayPairID,
                            now: Date = Date(), replay: inout RelayReplayGuard)
        -> Result<RelayConnectRequest, RelayRequestRejection> {
        guard sealedString.count <= 2048,
              let sealedData = RelayBase64URL.decode(sealedString),
              let sealed = try? JSONDecoder().decode(Sealed.self, from: sealedData),
              let body = RelayBase64URL.decode(sealed.body),
              let signature = RelayBase64URL.decode(sealed.sig) else { return .failure(.malformed) }
        guard phoneKey.isValidSignature(signature, for: domain + body) else { return .failure(.badSignature) }
        guard let request = try? JSONDecoder().decode(RelayConnectRequest.self, from: body),
              request.v == 1,
              let nonceBytes = RelayBase64URL.decode(request.nonce), nonceBytes.count == 16 else {
            return .failure(.malformed)
        }
        guard request.pair == expectedPair else { return .failure(.wrongPair) }
        let issued = Date(timeIntervalSince1970: request.issuedAt)
        guard abs(issued.timeIntervalSince(now)) <= RelayLimits.requestClockSkew else { return .failure(.stale) }
        guard replay.admit(request.nonce, now: now) else { return .failure(.replayed) }
        return .success(request)
    }
}

/// Nonces seen in the last `2 × requestClockSkew`, bounded in size. A request
/// older than the window is already refused as stale, so forgetting it is safe.
public struct RelayReplayGuard: Sendable {
    private var seen: [String: Date] = [:]
    public let capacity: Int

    public init(capacity: Int = 4096) { self.capacity = capacity }

    public mutating func admit(_ nonce: String, now: Date) -> Bool {
        let horizon = now.addingTimeInterval(-2 * RelayLimits.requestClockSkew)
        if seen.count >= capacity / 2 { seen = seen.filter { $0.value > horizon } }
        if let at = seen[nonce], at > horizon { return false }
        // Full of fresh nonces: refuse rather than forget one that could replay.
        guard seen.count < capacity else { return false }
        seen[nonce] = now
        return true
    }

    public var count: Int { seen.count }
}

// MARK: - Agent alert push (optional)
//
// When a coding agent on the Mac needs a decision or finished, the Mac can ask
// the service to show a visible notification on the pair's iPhone through
// APNs, for when the iPhone is locked, suspended or away. Every field is a
// fixed enum, a number or an opaque ID: the service builds the notification's
// text from a fixed table, so nothing about the agent's work ever reaches it.

/// Which APNs environment an iPhone's token belongs to: development-signed
/// builds get sandbox tokens; TestFlight and App Store builds production ones.
public enum RelayPushEnvironment: String, Codable, Sendable, CaseIterable {
    case sandbox
    case production
}

/// An iPhone's APNs registration for one pair: the device token (lowercase
/// hex, opaque), its environment, and an optional `tag` the iPhone picks at
/// random per Mac, echoed in each push so it can tell which Mac it came from.
/// Nothing else: no device, Mac or person names.
public struct RelayPushDevice: Codable, Sendable, Equatable {
    public var token: String
    public var environment: RelayPushEnvironment
    public var tag: String?

    /// `token` as `didRegisterForRemoteNotificationsWithDeviceToken` gives it.
    public init(token: Data, environment: RelayPushEnvironment, tag: String? = nil) {
        let digits = Array("0123456789abcdef".utf8)
        var hex: [UInt8] = []
        hex.reserveCapacity(token.count * 2)
        for byte in token {
            hex.append(digits[Int(byte >> 4)])
            hex.append(digits[Int(byte & 0x0f)])
        }
        self.init(tokenHex: String(decoding: hex, as: UTF8.self), environment: environment, tag: tag)
    }

    public init(tokenHex: String, environment: RelayPushEnvironment, tag: String? = nil) {
        self.token = tokenHex.lowercased()
        self.environment = environment
        self.tag = tag
    }

    /// A fresh random tag: 22 characters from [A-Za-z0-9_-].
    public static func makeTag() -> String { RelayRandom.token(16) }

    /// At most 32 characters, only [A-Za-z0-9_-], not empty.
    public static func isValidTag(_ tag: String) -> Bool {
        (1...32).contains(tag.unicodeScalars.count) && tag.unicodeScalars.allSatisfy {
            switch $0 {
            case "A"..."Z", "a"..."z", "0"..."9", "-", "_": return true
            default: return false
            }
        }
    }

    /// 8 to 100 bytes as lowercase hex (APNs tokens are 32 bytes today).
    public var hasValidToken: Bool {
        let scalars = token.unicodeScalars
        return scalars.count % 2 == 0 && (16...200).contains(scalars.count) && scalars.allSatisfy {
            switch $0 {
            case "0"..."9", "a"..."f": return true
            default: return false
            }
        }
    }

    public var isValid: Bool { hasValidToken && (tag.map(Self.isValidTag) ?? true) }
}

/// What an alert is about. The service maps each to one fixed, generic text.
public enum RelayAlertKind: String, Codable, Sendable {
    case needsYou
    case ready
    case failed
    case test
    /// A kind from a newer Mac that this side doesn't know; the service refuses it.
    case unknown

    public static let all: [RelayAlertKind] = [.needsYou, .ready, .failed, .test]

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = RelayAlertKind(rawValue: raw) ?? .unknown
    }
}

/// The notification sound: validated presets only, each a fixed file name the
/// iPhone app bundles (or keeps in Library/Sounds), or none.
public enum RelayAlertSound: String, Codable, Sendable {
    case needsYou
    case ready
    case customNeedsYou
    case customReady
    case none
    /// A preset from a newer Mac that this side doesn't know; the service refuses it.
    case unknown

    public static let all: [RelayAlertSound] = [.needsYou, .ready, .customNeedsYou, .customReady, .none]

    /// The sound file the push names; nil plays no sound.
    public var fileName: String? {
        switch self {
        case .needsYou: return "Moonlid-Needs-You.wav"
        case .ready: return "Moonlid-Ready.wav"
        case .customNeedsYou: return "Moonlid-Custom-Needs-You.wav"
        case .customReady: return "Moonlid-Custom-Ready.wav"
        case .none, .unknown: return nil
        }
    }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = RelayAlertSound(rawValue: raw) ?? .unknown
    }
}

/// One agent alert the Mac asks the service to push. No text fields at all.
public struct RelayAlert: Codable, Sendable, Equatable {
    /// Opaque event ID. Every reminder of one event keeps it, so a newer
    /// notice replaces the older one on the iPhone (the APNs collapse ID).
    public var id: UUID
    /// 0 for the first notice, then 1, 2… for reminders (at most `maxAlertReminder`).
    public var reminder: Int
    public var kind: RelayAlertKind
    public var sound: RelayAlertSound
    /// How long APNs may hold it for an iPhone that's off or out of coverage,
    /// in seconds; clamped to `minAlertExpiry…maxAlertExpiry`.
    public var expiresIn: Int

    public init(id: UUID, reminder: Int = 0, kind: RelayAlertKind, sound: RelayAlertSound, expiresIn: Int = 300) {
        self.id = id
        self.reminder = min(max(reminder, 0), RelayLimits.maxAlertReminder)
        self.kind = kind
        self.sound = sound
        self.expiresIn = Self.clampedExpiry(expiresIn)
    }

    public static func clampedExpiry(_ seconds: Int) -> Int {
        min(max(seconds, RelayLimits.minAlertExpiry), RelayLimits.maxAlertExpiry)
    }

    /// A known kind and sound and a reminder in range. (The service clamps the expiry.)
    public var isValid: Bool {
        kind != .unknown && sound != .unknown && (0...RelayLimits.maxAlertReminder).contains(reminder)
    }
}

/// The service's answer to one alert, so the Mac can say honestly whether push worked.
public enum RelayAlertResult: String, Codable, Sendable, CaseIterable {
    /// APNs accepted it for the iPhone (delivery itself is up to APNs).
    case sent
    /// The iPhone hasn't registered for this pair, or APNs said its token is dead.
    case noRegistration
    /// Too many alerts for this pair (or for APNs) right now.
    case rateLimited
    /// No push here: no APNs provider on this service, the service or APNs
    /// unreachable, or no answer in time.
    case unavailable
    /// Refused: an invalid alert, or a pair this connection didn't prove.
    case rejected

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = RelayAlertResult(rawValue: raw) ?? .unavailable
    }
}

/// The service's answer to a registration or unregistration.
public enum RelayPushRegistrationResult: String, Codable, Sendable, CaseIterable {
    case registered
    case unregistered
    case rateLimited
    /// No APNs provider on this service (or it's full).
    case unavailable
    /// Refused: an invalid token or tag, or a pair this connection didn't prove.
    case rejected

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = RelayPushRegistrationResult(rawValue: raw) ?? .unavailable
    }
}

// MARK: - Where the service is

/// A validated relay address. `wss` only, except plain `ws` to this device's
/// own loopback (a development relay) when the caller allows it.
public struct RelayEndpoint: Hashable, Sendable, Codable, CustomStringConvertible {
    public let base: URL

    public init(_ string: String, allowLoopbackPlaintext: Bool = false) throws {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= 512,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(), !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else { throw RelayError.invalidEndpoint }
        let loopback = ["127.0.0.1", "::1", "localhost"].contains(host)
        switch scheme {
        case "wss": break
        case "ws" where allowLoopbackPlaintext && loopback: break
        default: throw RelayError.invalidEndpoint
        }
        if let port = components.port, !(1...65535).contains(port) { throw RelayError.invalidEndpoint }
        var clean = URLComponents()
        clean.scheme = scheme
        clean.host = host
        clean.port = components.port
        let path = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        guard path.isEmpty || path.hasPrefix("/") else { throw RelayError.invalidEndpoint }
        clean.path = path
        guard let url = clean.url else { throw RelayError.invalidEndpoint }
        self.base = url
    }

    public var host: String { base.host ?? "" }
    public var controlURL: URL { base.appendingPathComponent(String(RelayWire.controlPath.dropFirst())) }
    public var streamURL: URL { base.appendingPathComponent(String(RelayWire.streamPath.dropFirst())) }
    public var description: String { base.absoluteString }
}
