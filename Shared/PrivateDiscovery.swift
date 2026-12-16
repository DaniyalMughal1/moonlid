import CryptoKit
import Foundation
import Network

// Private discovery (PROTOCOL.md "Private discovery").
//
// Bonjour on a shared Wi-Fi is read by everyone on it. A Mac or a device
// used to advertise its own name and its permanent install id there, so
// anyone running Moonlid nearby could list it, and a Mac's always-open
// pairing listener let any of them start a pairing that showed a code on
// the owner's screen.
//
// Now an advertisement names nobody:
//   * The Bonjour instance name is a random label made at launch.
//   * Instead of `id`, the TXT key `t` lists one short token per paired
//     peer. A token is an HMAC of a ten-minute epoch under a key derived
//     from BOTH devices' pinned identity keys, so only the paired peer can
//     recognise it, and it changes every epoch.
//   * A Mac advertises its pairing service only while its owner has
//     Pair New Device open; the window's label is random too.
//
// Tokens are discovery hints, never trust: a matched token only decides
// which pinned peer a result may be. Pinned mutual TLS and the hello still
// decide who answered, exactly as before.

enum PrivateDiscovery {
    /// Which side published the advertisement. Part of the token input, so a
    /// Mac's token can't be replayed as its device's and the other way round.
    enum Advertiser: UInt8, Sendable {
        case mac = 1
        case device = 2
    }

    /// TXT key holding the comma-separated tokens.
    static let tokensKey = "t"
    /// TXT key a Mac sets on its pairing service while Pair New Device is open.
    static let pairingWindowKey = "pw"
    /// A Mac's presence for the devices it is paired with. Kept apart from
    /// the pairing service, so an older device (which lists every pairing
    /// service it sees) never lists a Mac that isn't open for pairing.
    static let macPresenceServiceType = "_moonlid-mac._tcp"

    static let epochLength: TimeInterval = 600
    static let tokenByteCount = 6
    /// 16 tokens of 12 hex characters and their commas fit one 255-byte TXT string.
    static let maximumTokens = 16

    static func epoch(at date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 / epochLength).rounded(.down))
    }

    /// The pair key: the same on both devices, whichever one computes it.
    static func pairKey(_ first: Data, _ second: Data) -> SymmetricKey {
        let (low, high) = first.lexicographicallyPrecedes(second) ? (first, second) : (second, first)
        var hasher = SHA256()
        hasher.update(data: Data("moonlid.private-discovery.v1".utf8))
        for part in [low, high] {
            var length = UInt32(part.count).bigEndian
            hasher.update(data: Data(bytes: &length, count: 4))
            hasher.update(data: part)
        }
        return SymmetricKey(data: Data(hasher.finalize()))
    }

    static func token(ownSPKI: Data, peerSPKI: Data, advertiser: Advertiser, epoch: Int64) -> String {
        var message = Data([advertiser.rawValue])
        var bigEndianEpoch = epoch.bigEndian
        message.append(Data(bytes: &bigEndianEpoch, count: 8))
        let code = HMAC<SHA256>.authenticationCode(for: message, using: pairKey(ownSPKI, peerSPKI))
        return Data(code).prefix(tokenByteCount).map { String(format: "%02x", $0) }.joined()
    }

    /// The `t` value an advertiser publishes for its pinned peers: sorted, so
    /// the order says nothing about when each peer was paired.
    static func tokensValue(ownSPKI: Data?, peerSPKIs: [Data], advertiser: Advertiser, at date: Date) -> String {
        guard let ownSPKI else { return "" }
        let current = epoch(at: date)
        return peerSPKIs.prefix(maximumTokens)
            .map { token(ownSPKI: ownSPKI, peerSPKI: $0, advertiser: advertiser, epoch: current) }
            .sorted()
            .joined(separator: ",")
    }

    /// Well-formed tokens in a `t` value; anything else is ignored.
    static func tokens(in value: String?) -> Set<String> {
        guard let value else { return [] }
        let hex = CharacterSet(charactersIn: "0123456789abcdef")
        return Set(value.split(separator: ",").prefix(maximumTokens).map(String.init).filter {
            $0.count == tokenByteCount * 2 && $0.unicodeScalars.allSatisfy(hex.contains)
        })
    }

    /// The pinned peer whose token the advertisement carries, if any. Accepts
    /// the epochs either side of now, so clocks a few minutes apart still match.
    static func resolve(tokensValue: String?, ownSPKI: Data?, pins: [(peerID: String, spki: Data)],
                        advertiser: Advertiser, at date: Date) -> String? {
        let advertised = tokens(in: tokensValue)
        guard !advertised.isEmpty, let ownSPKI else { return nil }
        let now = epoch(at: date)
        for pin in pins {
            for epoch in [now, now - 1, now + 1]
            where advertised.contains(token(ownSPKI: ownSPKI, peerSPKI: pin.spki, advertiser: advertiser, epoch: epoch)) {
                return pin.peerID
            }
        }
        return nil
    }

    /// A random label for an advertisement's instance name: "Moonlid 7K3P".
    /// Four characters from an alphabet without look-alikes (no 0/O, 1/I/L).
    static func randomLabel(using generator: inout some RandomNumberGenerator) -> String {
        let alphabet = Array("23456789ABCDEFGHJKMNPQRSTUVWXYZ")
        let code = String((0..<4).map { _ in alphabet.randomElement(using: &generator)! })
        return "Moonlid \(code)"
    }

    static func randomLabel() -> String {
        var generator = SystemRandomNumberGenerator()
        return randomLabel(using: &generator)
    }
}

/// Reads private-discovery tokens against one trust store's pins. Caches the
/// expected tokens per epoch and pin set, so a lookup per browse result per
/// view refresh is a dictionary read, not a round of HMACs.
final class PrivateDiscoveryDirectory: @unchecked Sendable {
    typealias Pins = @Sendable () -> [(peerID: String, spki: Data)]
    typealias OwnKey = @Sendable () -> Data?

    private let advertiser: PrivateDiscovery.Advertiser
    private let pins: Pins
    private let ownKey: OwnKey
    private let lock = NSLock()
    private var own: Data?
    private var cachedEpoch: Int64?
    private var cachedPins: [Data] = []
    private var table: [String: String] = [:]

    /// `advertiser` is who publishes the advertisements this directory reads.
    /// `ownKey` is read once (it can touch the Keychain) and kept.
    init(reading advertiser: PrivateDiscovery.Advertiser, ownKey: @escaping OwnKey, pins: @escaping Pins) {
        self.advertiser = advertiser
        self.ownKey = ownKey
        self.pins = pins
    }

    /// From a trust store's own key and in-memory pin snapshot.
    convenience init(reading advertiser: PrivateDiscovery.Advertiser, store: TrustStore) {
        self.init(reading: advertiser, ownKey: { store.ownSPKI() }, pins: { Self.pins(of: store) })
    }

    static func pins(of store: TrustStore) -> [(peerID: String, spki: Data)] {
        store.allPinnedPeerSPKIs().compactMap { spki in store.peerID(forSPKI: spki).map { (peerID: $0, spki: spki) } }
    }

    func peerID(tokensValue: String?, at date: Date = Date()) -> String? {
        let advertised = PrivateDiscovery.tokens(in: tokensValue)
        guard !advertised.isEmpty else { return nil }
        let current = currentTable(at: date)
        return advertised.lazy.compactMap { current[$0] }.first
    }

    private func currentTable(at date: Date) -> [String: String] {
        let pinned = pins()
        let epoch = PrivateDiscovery.epoch(at: date)
        let pinKeys = pinned.map(\.spki)
        lock.lock()
        let knownOwn = own
        lock.unlock()
        let ownSPKI = knownOwn ?? ownKey()
        lock.lock(); defer { lock.unlock() }
        if own == nil { own = ownSPKI }
        if cachedEpoch == epoch, cachedPins == pinKeys, knownOwn != nil { return table }
        var built: [String: String] = [:]
        if let ownSPKI {
            for pin in pinned {
                for e in [epoch - 1, epoch, epoch + 1] {
                    built[PrivateDiscovery.token(ownSPKI: ownSPKI, peerSPKI: pin.spki, advertiser: advertiser, epoch: e)] = pin.peerID
                }
            }
        }
        cachedEpoch = epoch
        cachedPins = pinKeys
        table = built
        return built
    }
}

/// Which pairing connections a device (the receiver side) answers. A device
/// never advertises pairing on the network: a Mac pairs it over the cable
/// (usbmux, which reaches the listener over loopback), or the device itself
/// starts pairing with a Mac whose owner opened Pair New Device. A network
/// connection to the device's pairing port is closed without a word.
enum DevicePairingAdmission {
    static func admits(_ remote: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = remote else { return false }
        switch host {
        case .ipv4(let address):
            return address.isLoopback
        case .ipv6(let address):
            return address.isLoopback || (address.asIPv4?.isLoopback ?? false)
        case .name(let name, _):
            return name == "localhost"
        @unknown default:
            return false
        }
    }
}

/// An identity key read from the Keychain once and kept; retried while unread.
final class OwnDiscoveryKey: @unchecked Sendable {
    private let lock = NSLock()
    private var cached: Data?
    private let read: @Sendable () -> Data?

    init(read: @escaping @Sendable () -> Data?) { self.read = read }

    var value: Data? {
        lock.lock()
        if let cached { lock.unlock(); return cached }
        lock.unlock()
        let fresh = read()
        lock.lock(); defer { lock.unlock() }
        if cached == nil { cached = fresh }
        return cached
    }
}

/// The labels of this process's own Pair New Device windows. In the unified
/// Mac app the "Use This Mac as a Display" role must never list its own
/// sender's window as a Mac to pair with.
enum LocalPairingWindowRegistry {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var labels: Set<String> = []

    static func opened(_ label: String) { lock.lock(); labels.insert(label); lock.unlock() }
    static func closed(_ label: String) { lock.lock(); labels.remove(label); lock.unlock() }
    static func isOwn(serviceName: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return labels.contains(serviceName)
    }
}

/// The Macs a device's Home lists: the ones it is paired with, by name. A Mac
/// seen on the network that isn't pinned never becomes a row, whatever it
/// advertises; pairing a new one happens in Add Mac.
enum PairedMacList {
    struct Row: Equatable, Sendable {
        let peerID: String
        let name: String
    }

    static func rows(pinned: [(peerID: String, displayName: String)]) -> [Row] {
        var seen = Set<String>()
        return pinned.filter { seen.insert($0.peerID).inserted }
            .map { Row(peerID: $0.peerID, name: $0.displayName) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

/// What a Mac publishes, as pure values (`PrivateDiscovery`).
enum MacDiscoveryAdvertisement {
    static let pairingServiceType = "_opendisplay-mac-pair._tcp"

    /// Pair New Device: the window's random label and version hints. No
    /// computer name, no person's name, no install id.
    static func pairingWindow(label: String, wireVersion: Int, pairingVersion: Int,
                              localNetworkDenied: Bool) -> NWListener.Service {
        var txt = NWTXTRecord()
        txt["pv"] = String(wireVersion)
        // `pp`: unauthenticated pairing-protocol hint for early "update
        // required" UX only; the in-band ceremony decides compatibility.
        txt["pp"] = String(pairingVersion)
        txt[PrivateDiscovery.pairingWindowKey] = "1"
        if localNetworkDenied { txt["lnd"] = "1" }
        return NWListener.Service(name: label, type: pairingServiceType, txtRecord: txt)
    }

    /// Presence for paired devices: a random name, their tokens, and two
    /// display-only hints only they can attribute to this Mac.
    static func presence(name: String, tokens: String, wireVersion: Int,
                         localNetworkDenied: Bool, switchedOut: Bool) -> NWListener.Service {
        var txt = NWTXTRecord()
        txt["pv"] = String(wireVersion)
        txt[PrivateDiscovery.tokensKey] = tokens
        if localNetworkDenied { txt["lnd"] = "1" }
        if switchedOut { txt[SessionDiscoveryTXT.sessionState] = MacLoginSessionAvailability.switchedOut.rawValue }
        return NWListener.Service(name: name, type: PrivateDiscovery.macPresenceServiceType, txtRecord: txt)
    }
}
