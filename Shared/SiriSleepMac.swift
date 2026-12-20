import Foundation

// Sleep Mac from Siri or Shortcuts. The intent only names a paired Mac and opens
// Moonlid; everything else happens in the app, in the open: App Lock, a fresh
// Face ID / Touch ID / passcode check, a live session with that Mac (whose own
// opt-in and checks decide), then the same Sleep Mac confirmation as the button.
// Nothing runs in the background, nothing is kept for later, no "first Mac".
// Pure values, unit-tested on macOS (SiriSleepMacTests).

struct SiriSleepRequest: Equatable, Sendable {
    let peerID: String
    let name: String
    let madeAt: Date
}

enum SiriSleepMacPolicy {
    /// A request older than this is dropped, never acted on later.
    static let freshness: TimeInterval = 60

    enum Step: Equatable, Sendable {
        /// Connected to that Mac and it allows it: authenticate, then the usual confirmation.
        case authenticateThenConfirm(String)
        case notPaired
        case expired
        case unlockFirst
        /// Not connected: Moonlid offers to connect that Mac (and only that one).
        case connectFirst(String)
        /// Connected to a different Mac: Switch Macs first; nothing switches by itself.
        case otherMacConnected(String)
        /// The Mac's own setting is off, or it's too old for Sleep Mac.
        case notAllowedOnMac
    }

    static func next(request: SiriSleepRequest, now: Date, pairedPeerIDs: Set<String>, connectedPeerID: String?,
                     canSleepMac: Bool, appLocked: Bool) -> Step {
        let age = now.timeIntervalSince(request.madeAt)
        guard age >= 0, age <= freshness else { return .expired }
        guard pairedPeerIDs.contains(request.peerID) else { return .notPaired }
        guard !appLocked else { return .unlockFirst }
        guard let connectedPeerID else { return .connectFirst(request.peerID) }
        guard connectedPeerID == request.peerID else { return .otherMacConnected(request.peerID) }
        guard canSleepMac else { return .notAllowedOnMac }
        return .authenticateThenConfirm(request.peerID)
    }

    static func text(_ step: Step, macName: String) -> String {
        switch step {
        case .authenticateThenConfirm: String(localized: "Confirm to put \(macName) to sleep.")
        case .notPaired: String(localized: "That Mac isn't paired with this iPhone.")
        case .expired: String(localized: "That request is too old. Ask again.")
        case .unlockFirst: String(localized: "Unlock Moonlid, then ask again.")
        case .connectFirst: String(localized: "Connect to \(macName) first, then ask again or use Sleep Mac in Session Actions.")
        case .otherMacConnected: String(localized: "Moonlid is connected to another Mac. Switch to \(macName) first.")
        case .notAllowedOnMac: String(localized: "\(macName) doesn't allow it: on the Mac, turn on Allow Paired Devices to Sleep This Mac (Moonlid 0.3 or later).")
        }
    }
}
