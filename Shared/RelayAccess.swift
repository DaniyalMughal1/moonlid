import CryptoKit
import Foundation
import MoonlidRelayClient
import MoonlidRelayProtocol
import Network
import Security

// Connect from Anywhere (Relay/README.md): when no local, cable or private
// network route works, a paired Mac and iPhone can meet through a small relay
// both reach outbound. The relay carries the same pinned mutual-TLS stream
// every other route carries and can't read it. Nothing here authorizes
// anything: a relay request only asks the Mac to dial, and the dial is
// admitted exactly like any other.

/// Which relay this build uses. Builds without one behave exactly as before.
enum RelayConfiguration {
    /// Info.plist key, from the `MOONLID_RELAY_URL` build setting (empty by default).
    static let infoPlistKey = "MoonlidRelayURL"

    /// Plain `ws://` to this machine only, for the local relay in debug builds.
    static var allowsLoopbackPlaintext: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    /// This build's relay, or nil (the feature is then absent). Debug builds
    /// also take `MOONLID_RELAY_URL` from the environment, for local tests.
    static func configuredEndpoint(info: [String: Any]? = Bundle.main.infoDictionary,
                                   environment: [String: String] = ProcessInfo.processInfo.environment) -> RelayEndpoint? {
        #if DEBUG
        if let raw = environment["MOONLID_RELAY_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return try? RelayEndpoint(raw, allowLoopbackPlaintext: true)
        }
        #endif
        guard let raw = (info?[infoPlistKey] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty, !raw.hasPrefix("$(") else { return nil }
        return try? RelayEndpoint(raw, allowLoopbackPlaintext: allowsLoopbackPlaintext)
    }

    /// A relay the paired Mac named inside the pinned session (iPhone side).
    static func endpoint(grantedURL: String) -> RelayEndpoint? {
        try? RelayEndpoint(grantedURL, allowLoopbackPlaintext: allowsLoopbackPlaintext)
    }

    #if DEBUG
    /// Debug only: `MOONLID_RELAY_ONLY=1` refuses every other route, so a test
    /// on one machine proves the relay path and nothing else.
    static var relayOnlyForTesting: Bool {
        ProcessInfo.processInfo.environment["MOONLID_RELAY_ONLY"] == "1"
    }
    #else
    static var relayOnlyForTesting: Bool { false }
    #endif
}

// MARK: - Per-pair credentials

/// This device's half of one pair's relay credential. Kept in this device's
/// Keychain only (never synced, never backed up to another device), bound to
/// the peer's pinned identity at the time it was enrolled.
struct RelayEnrollment: Codable, Equatable, Sendable {
    enum KeyKind: String, Codable, Sendable {
        /// A Secure Enclave key: `ownKey` is an opaque blob only this device can use.
        case secureEnclave
        /// A P-256 key kept as Keychain data (simulators, Macs without an enclave).
        case software
    }

    var v = 1
    /// The paired peer's install ID (the TrustStore account).
    var peerID: String
    /// SHA-256 (hex) of the peer's pinned SPKI when this was enrolled. Any
    /// other pin (re-paired, replaced, forgotten) makes the record void.
    var pinDigest: String
    /// The relay the Mac granted, as a base URL.
    var endpoint: String
    /// This device's relay role.
    var role: RelayRole
    var macKey: RelayPublicKey
    var phoneKey: RelayPublicKey
    var keyKind: KeyKind
    var ownKey: Data
    var enrolledAt: Date

    var keys: RelayPairKeys? { try? RelayPairKeys(mac: macKey, phone: phoneKey) }
    var pair: RelayPairID? { keys?.pairID }
    var relayEndpoint: RelayEndpoint? { RelayConfiguration.endpoint(grantedURL: endpoint) }
    var peerKey: RelayPublicKey { role == .mac ? phoneKey : macKey }

    func matches(pin: Data?) -> Bool {
        guard let pin else { return false }
        return RemoteEndpointsWire.pinDigest(pin) == pinDigest
    }

    /// The signer for this device's role, or nil if the key can't be used here
    /// (or doesn't match the public key the pair was built from).
    func signer() -> RelaySigning? {
        let signer: RelaySigning?
        switch keyKind {
        case .software: signer = try? RelaySoftwareSigner(rawRepresentation: ownKey)
        case .secureEnclave: signer = RelayEnclaveSigner(dataRepresentation: ownKey)
        }
        guard let signer, signer.publicKey == (role == .mac ? macKey : phoneKey) else { return nil }
        return signer
    }

    func credential() -> RelayCredential? {
        guard let keys, let signer = signer() else { return nil }
        return RelayCredential(keys: keys, signer: signer)
    }
}

/// A role key in the Secure Enclave, when this device has one.
struct RelayEnclaveSigner: RelaySigning {
    private let key: SecureEnclave.P256.Signing.PrivateKey
    let publicKey: RelayPublicKey

    init?(dataRepresentation: Data) {
        guard let key = try? SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: dataRepresentation),
              let publicKey = try? RelayPublicKey(x963: key.publicKey.x963Representation) else { return nil }
        self.key = key
        self.publicKey = publicKey
    }

    func signature(for message: Data) throws -> Data {
        try key.signature(for: message).rawRepresentation
    }
}

/// A fresh role key for a new enrollment: in the Secure Enclave when there
/// is one, otherwise a software key.
enum RelayRoleKey {
    static func generate() -> (kind: RelayEnrollment.KeyKind, data: Data, publicKey: RelayPublicKey)? {
        if SecureEnclave.isAvailable,
           let key = try? SecureEnclave.P256.Signing.PrivateKey(),
           let publicKey = try? RelayPublicKey(x963: key.publicKey.x963Representation) {
            return (.secureEnclave, key.dataRepresentation, publicKey)
        }
        let signer = RelaySoftwareSigner()
        return (.software, signer.rawRepresentation, signer.publicKey)
    }
}

protocol RelayEnrollmentStoring: AnyObject, Sendable {
    func enrollment(peerID: String) -> RelayEnrollment?
    func all() -> [RelayEnrollment]
    @discardableResult func save(_ enrollment: RelayEnrollment) -> Bool
    func remove(peerID: String)
}

extension Notification.Name {
    /// Posted (any thread) after a relay enrollment is saved or removed.
    static let relayEnrollmentsChanged = Notification.Name("MoonlidRelayEnrollmentsChanged")
}

/// The Keychain store, one generic-password item per peer, in the same
/// namespace as the pins it's bound to (debug end-to-end tests get their own).
final class RelayEnrollmentStore: RelayEnrollmentStoring, @unchecked Sendable {
    static let shared = RelayEnrollmentStore(service: TrustStore.shared.namespace.pinService + ".relay")

    private let service: String
    private let lock = NSLock()
    private var cache: [String: RelayEnrollment]?

    init(service: String) {
        self.service = service
    }

    func enrollment(peerID: String) -> RelayEnrollment? {
        loaded()[peerID]
    }

    func all() -> [RelayEnrollment] {
        loaded().values.sorted { $0.enrolledAt < $1.enrolledAt }
    }

    @discardableResult
    func save(_ enrollment: RelayEnrollment) -> Bool {
        guard let data = try? JSONEncoder().encode(enrollment) else { return false }
        lock.lock()
        let base: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: enrollment.peerID,
            kSecUseDataProtectionKeychain: true,
        ]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData] = data
        add[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        add[kSecAttrSynchronizable] = false
        let status = SecItemAdd(add as CFDictionary, nil)
        if status == errSecSuccess { cache?[enrollment.peerID] = enrollment }
        lock.unlock()
        if status != errSecSuccess { Log.info("relay: enrollment save failed (status \(status))") }
        NotificationCenter.default.post(name: .relayEnrollmentsChanged, object: nil)
        return status == errSecSuccess
    }

    func remove(peerID: String) {
        lock.lock()
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: peerID,
            kSecUseDataProtectionKeychain: true,
        ]
        SecItemDelete(query as CFDictionary)
        let removed = cache?.removeValue(forKey: peerID) != nil
        lock.unlock()
        if removed { NotificationCenter.default.post(name: .relayEnrollmentsChanged, object: nil) }
    }

    private func loaded() -> [String: RelayEnrollment] {
        lock.lock()
        defer { lock.unlock() }
        if let cache { return cache }
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecReturnData: true,
            kSecReturnAttributes: true,
            kSecMatchLimit: kSecMatchLimitAll,
            kSecUseDataProtectionKeychain: true,
        ]
        var out: CFTypeRef?
        var result: [String: RelayEnrollment] = [:]
        if SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let items = out as? [[CFString: Any]] {
            for item in items {
                guard let data = item[kSecValueData] as? Data,
                      let enrollment = try? JSONDecoder().decode(RelayEnrollment.self, from: data),
                      enrollment.peerID == item[kSecAttrAccount] as? String else { continue }
                result[enrollment.peerID] = enrollment
            }
        }
        cache = result
        return result
    }
}

/// For tests.
final class InMemoryRelayEnrollmentStore: RelayEnrollmentStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: RelayEnrollment] = [:]

    func enrollment(peerID: String) -> RelayEnrollment? {
        lock.lock(); defer { lock.unlock() }
        return items[peerID]
    }

    func all() -> [RelayEnrollment] {
        lock.lock(); defer { lock.unlock() }
        return items.values.sorted { $0.enrolledAt < $1.enrolledAt }
    }

    func save(_ enrollment: RelayEnrollment) -> Bool {
        lock.lock(); defer { lock.unlock() }
        items[enrollment.peerID] = enrollment
        return true
    }

    func remove(peerID: String) {
        lock.lock(); defer { lock.unlock() }
        items[peerID] = nil
    }
}

extension RelayEnrollmentStoring {
    /// The enrollment for `peerID` if it is still bound to `pin`; a record
    /// bound to any other pin is deleted (the pairing it belonged to is gone).
    func valid(peerID: String, pin: Data?) -> RelayEnrollment? {
        guard let enrollment = enrollment(peerID: peerID) else { return nil }
        guard enrollment.matches(pin: pin), enrollment.pair != nil else {
            Log.info("relay: enrollment for \(peerID) no longer matches its pairing — removed")
            remove(peerID: peerID)
            return nil
        }
        return enrollment
    }
}

// MARK: - Which loopback connections are relayed

/// The relay's loopback adapters, by their listener port. A connection whose
/// far end (Mac) or near end (iPhone) is one of these ports is the relay
/// route: remote for privacy, costed by the outer path, never USB.
final class RelayRouteRegistry: @unchecked Sendable {
    static let shared = RelayRouteRegistry()

    struct Entry {
        let peerID: String
        weak var bridge: RelayLoopbackBridge?
    }

    private let lock = NSLock()
    private var entries: [UInt16: Entry] = [:]

    func register(port: UInt16, peerID: String, bridge: RelayLoopbackBridge) {
        lock.lock(); defer { lock.unlock() }
        entries[port] = Entry(peerID: peerID, bridge: bridge)
    }

    func unregister(port: UInt16) {
        lock.lock(); defer { lock.unlock() }
        entries[port] = nil
    }

    func entry(port: UInt16?) -> Entry? {
        guard let port else { return nil }
        lock.lock(); defer { lock.unlock() }
        return entries[port]
    }

    /// The outer WebSocket's path for the bridge behind `port`.
    func outerPath(port: UInt16?) -> NWPath? {
        entry(port: port)?.bridge?.outerPath
    }

    static func port(of endpoint: NWEndpoint?) -> UInt16? {
        guard case .hostPort(let host, let port)? = endpoint else { return nil }
        switch host {
        case .ipv4(let address) where address == .loopback: return port.rawValue
        case .ipv6(let address) where address == .loopback: return port.rawValue
        case .name(let name, _) where name == "localhost": return port.rawValue
        default: return nil
        }
    }
}

extension ConnectionPathEvidence {
    /// Evidence for a relayed connection: the outer path's interfaces, so
    /// labels and cost describe Wi-Fi or cellular, never the loopback leg.
    static func relayed(outer: NWPath?) -> ConnectionPathEvidence {
        ConnectionPathEvidence(
            interfaceNames: outer?.availableInterfaces.map(\.name) ?? [],
            usesWiFi: outer?.usesInterfaceType(.wifi) ?? false,
            usesCellular: outer?.usesInterfaceType(.cellular) ?? false,
            usesLoopback: false, remoteIsLinkLocal: false, remoteScopeInterface: nil, peerIsMac: false)
    }
}
