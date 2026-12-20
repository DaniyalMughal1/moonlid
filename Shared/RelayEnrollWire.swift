import Foundation
import MoonlidRelayProtocol

/// `relayEnroll` (PROTOCOL.md 6.21): Connect from Anywhere is set up inside an
/// admitted, pinned session, never through the relay. Additive and gated both
/// ways: the Mac sends `welcome.relay: 1` only when it has a relay, a receiver
/// sends `hello.relay: 1`, and neither sends the message otherwise.
///
/// Each side makes its own role key and only ever sends the public half. The
/// relay later sees the two public keys (to check the pair ID they hash to)
/// and nothing else: not the pin, not the device names.
enum RelayEnrollWire {
    static let type = "relayEnroll"
    static let welcomeField = "relay"
    static let helloField = "relay"
    static let version = 1
    /// A larger frame is dropped whole.
    static let maxFrameBytes = 2048
    static let maxURLLength = 512

    enum Message: Equatable, Sendable {
        /// iPhone → Mac: please enroll this phone key (the user turned it on here).
        case request(phoneKey: RelayPublicKey)
        /// Mac → iPhone: waiting for someone at the Mac to allow it.
        case pending
        /// Mac → iPhone: allowed. `pair` must be the hash of both keys.
        case grant(url: String, macKey: RelayPublicKey, pair: RelayPairID)
        /// Mac → iPhone: someone at the Mac said no.
        case declined
        /// Mac → iPhone: this Mac can't offer it now (no relay, or too many devices).
        case unavailable
        /// Either way: turned off; forget this pair.
        case disable
        /// Mac → iPhone, on each admitted session: the pair this Mac holds for
        /// this iPhone, if any, so a half that only one side kept is cleared.
        case status(pair: RelayPairID?)
    }

    static func message(_ message: Message) -> [String: Any] {
        var out: [String: Any] = ["type": type]
        switch message {
        case .request(let phoneKey):
            out["op"] = "request"; out["phoneKey"] = phoneKey.base64URL
        case .pending:
            out["op"] = "pending"
        case .grant(let url, let macKey, let pair):
            out["op"] = "grant"; out["url"] = url; out["macKey"] = macKey.base64URL; out["pair"] = pair.rawValue
        case .declined:
            out["op"] = "declined"
        case .unavailable:
            out["op"] = "unavailable"
        case .disable:
            out["op"] = "disable"
        case .status(let pair):
            out["op"] = "status"
            if let pair { out["pair"] = pair.rawValue }
        }
        return out
    }

    static func decode(frame: Data) -> Message? {
        guard frame.count <= maxFrameBytes,
              let object = try? JSONSerialization.jsonObject(with: frame) as? [String: Any],
              object["type"] as? String == type,
              let op = object["op"] as? String else { return nil }
        switch op {
        case "request":
            guard let raw = object["phoneKey"] as? String, let key = try? RelayPublicKey(base64URL: raw) else { return nil }
            return .request(phoneKey: key)
        case "pending": return .pending
        case "grant":
            guard let url = object["url"] as? String, url.utf8.count <= maxURLLength,
                  let rawKey = object["macKey"] as? String, let macKey = try? RelayPublicKey(base64URL: rawKey),
                  let rawPair = object["pair"] as? String, let pair = RelayPairID(rawValue: rawPair) else { return nil }
            return .grant(url: url, macKey: macKey, pair: pair)
        case "declined": return .declined
        case "unavailable": return .unavailable
        case "disable": return .disable
        case "status":
            guard let rawPair = object["pair"] else { return .status(pair: nil) }
            guard let string = rawPair as? String, let pair = RelayPairID(rawValue: string) else { return nil }
            return .status(pair: pair)
        default: return nil
        }
    }

    /// iPhone: a grant is usable only if it names a relay this build accepts
    /// and its pair ID is the hash of the Mac's key and this phone's own key.
    static func acceptedGrant(url: String, macKey: RelayPublicKey, pair: RelayPairID,
                              ownPhoneKey: RelayPublicKey) -> RelayEndpoint? {
        guard macKey != ownPhoneKey, RelayPairID.derive(mac: macKey, phone: ownPhoneKey) == pair else { return nil }
        return RelayConfiguration.endpoint(grantedURL: url)
    }
}

/// What the Mac does with an enrollment request.
enum RelayEnrollmentRequestPolicy {
    enum Decision: Equatable {
        /// The same phone key is already enrolled: send the grant again.
        case regrant
        /// Ask someone at the Mac.
        case ask
        case unavailable
    }

    static func decide(relayConfigured: Bool, existing: RelayEnrollment?, requestedKey: RelayPublicKey,
                       enrolledCount: Int, limit: Int = RelayLimits.maxPairsPerControl) -> Decision {
        guard relayConfigured else { return .unavailable }
        if let existing, existing.phoneKey == requestedKey { return .regrant }
        // A replacement for this device doesn't add to the count.
        let others = enrolledCount - (existing == nil ? 0 : 1)
        return others < limit ? .ask : .unavailable
    }
}

/// iPhone: what to do when the Mac reports the pair it holds for this phone.
enum RelayEnrollmentReconcile {
    enum Action: Equatable {
        case keep
        /// This phone's record is unknown to the Mac: forget it here.
        case dropLocal
        /// The Mac holds a pair this phone has no key for: ask it to drop that.
        case disableOnMac
        case dropLocalAndDisableOnMac
    }

    static func decide(local: RelayPairID?, mac: RelayPairID?) -> Action {
        switch (local, mac) {
        case (nil, nil): return .keep
        case (nil, .some): return .disableOnMac
        case (.some, nil): return .dropLocal
        case let (.some(l), .some(m)): return l == m ? .keep : .dropLocalAndDisableOnMac
        }
    }
}

/// Mac: whether an authenticated relay request is acted on.
enum RelayConnectRequestPolicy {
    enum Decision: Equatable {
        case dial
        case ignore(String)
    }

    static func decide(intent: RelayConnectRequest.Intent, autoReconnectEnabled: Bool,
                       suppressed: Bool, blocked: Bool, pinMatches: Bool) -> Decision {
        guard pinMatches else { return .ignore("pairing changed") }
        guard !blocked else { return .ignore("blocked") }
        if intent == .automatic {
            guard autoReconnectEnabled else { return .ignore("Auto-Reconnect off") }
            guard !suppressed else { return .ignore("disconnected by the user") }
        }
        return .dial
    }
}

/// Mac: when a session on the relay may move back to a local route found by
/// this Mac's own discovery. A phone that asks over the local network (or a
/// cable) proves the local route works and moves it at once; a Bonjour result
/// alone can be stale, so it must wait out a dwell that grows each time a
/// return failed (the phone asked for the relay again soon after).
struct RelayLocalReturnPolicy: Equatable, Sendable {
    static let baseDwell: TimeInterval = 20
    static let maxDwell: TimeInterval = 300
    /// A relay request this soon after leaving the relay means the return failed.
    static let failureWindow: TimeInterval = 45

    private(set) var dwell: TimeInterval = baseDwell
    private(set) var relaySince: Date?
    private(set) var leftRelayAt: Date?

    mutating func relayStarted(now: Date) {
        if let leftRelayAt {
            // Back on the relay soon after leaving it: that return failed.
            // Much later: the local route held, so the next return is quick again.
            dwell = now.timeIntervalSince(leftRelayAt) < Self.failureWindow
                ? min(dwell * 2, Self.maxDwell) : Self.baseDwell
        }
        relaySince = now
        leftRelayAt = nil
    }

    mutating func leftRelay(now: Date) {
        relaySince = nil
        leftRelayAt = now
    }

    func allowsReturn(requestedByPeer: Bool, now: Date) -> Bool {
        if requestedByPeer { return true }
        guard let relaySince else { return true }
        return now.timeIntervalSince(relaySince) >= dwell
    }
}

/// iPhone: which remote route a recovery or a Connect tries.
/// The Mac moves a session to the relay on an authenticated request only
/// when the session is stale: one admitted less than `freshWindow` ago won
/// the race, and a request sent before it connected must not undo it.
enum RelaySessionYield {
    static let freshWindow: TimeInterval = 4

    static func movesToRelay(ownerAdmittedAgo: TimeInterval?) -> Bool {
        guard let ownerAdmittedAgo else { return true }
        return ownerAdmittedAgo >= freshWindow
    }
}

enum RelayRouteChoice {
    enum Choice: Equatable {
        /// Only the existing knock (a typed or Tailscale address).
        case knock
        /// Only the relay.
        case relay
        /// The knock first; the relay right after if no session arrives.
        case knockThenRelay
        case none
    }

    static func decide(knockEligible: Bool, relayEnrolled: Bool) -> Choice {
        switch (knockEligible, relayEnrolled) {
        case (true, true): return .knockThenRelay
        case (true, false): return .knock
        case (false, true): return .relay
        case (false, false): return .none
        }
    }

    /// How long the relay waits behind a knock: long enough for a working
    /// private-network route to win, short enough that a dead one isn't felt.
    static let knockHeadStart: TimeInterval = 2.5
}

/// At most a few `relayEnroll` messages per window from one connection; the rest are ignored.
struct RelayEnrollRateGate: Equatable {
    static let window: TimeInterval = 10
    static let limit = 4
    private(set) var stamps: [TimeInterval] = []

    mutating func admit(now: TimeInterval) -> Bool {
        stamps.removeAll { now - $0 >= Self.window || now < $0 }
        guard stamps.count < Self.limit else { return false }
        stamps.append(now)
        return true
    }
}
