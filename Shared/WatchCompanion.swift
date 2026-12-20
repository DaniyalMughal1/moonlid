import CoreGraphics
import Foundation

// Apple Watch companion (opt-in): Lock, Wake and Look, sent to the paired iPhone
// with WatchConnectivity while it is reachable. Each request is fresh and
// one-time; the iPhone checks it like its own buttons and does the work. Look
// returns one small still that the watch keeps only in memory, briefly. Nothing
// is queued, no credentials or desktop pictures are stored on the watch, and no
// complication shows desktop content. Shared by the iPhone app, the watch app
// and the macOS unit tests (WatchCompanionTests).

enum WatchCommand: String, Sendable, CaseIterable {
    case lock, wake, look
}

struct WatchRequest: Equatable, Sendable {
    let command: WatchCommand
    let peerID: String?
    let nonce: String
    let sentAt: Date

    init(command: WatchCommand, peerID: String?, nonce: String = UUID().uuidString, sentAt: Date = Date()) {
        self.command = command
        self.peerID = peerID
        self.nonce = nonce
        self.sentAt = sentAt
    }

    /// The WatchConnectivity message: these fields only.
    var message: [String: Any] {
        var out: [String: Any] = ["command": command.rawValue, "nonce": nonce, "sentAt": sentAt.timeIntervalSince1970]
        out["peerID"] = peerID ?? ""
        return out
    }

    init?(message: [String: Any]) {
        guard let raw = message["command"] as? String, let command = WatchCommand(rawValue: raw),
              let nonce = message["nonce"] as? String, !nonce.isEmpty, nonce.count <= 64,
              let sentAt = message["sentAt"] as? Double else { return nil }
        let peer = message["peerID"] as? String
        self.init(command: command, peerID: (peer?.isEmpty ?? true) ? nil : peer, nonce: nonce,
                  sentAt: Date(timeIntervalSince1970: sentAt))
    }
}

struct WatchStill: Equatable, Sendable {
    let jpeg: Data
    let capturedAt: Date
}

enum WatchPolicy {
    static let enabledKey = "watch.enabled"
    static let previewKey = "watch.previewAllowed"
    /// A request older than this (or from the future) is refused: nothing waits to run later.
    static let freshness: TimeInterval = 10
    static let stillMaxSide: CGFloat = 320
    static let stillMaxBytes = 60_000
    /// How long the watch may show a still, counted from when it was captured.
    static let stillLifetime: TimeInterval = 30

    struct Inputs: Equatable, Sendable {
        var watchEnabled: Bool
        var previewAllowed: Bool
        var appLocked: Bool
        /// Moonlid is in front on the iPhone showing an authorized session's picture.
        var streamVisible: Bool
        var connectedPeerID: String?
        var canLockMac: Bool
        var pairedPeerIDs: Set<String>
        var seenNonces: Set<String>
    }

    enum Refusal: String, Equatable, Sendable {
        case notEnabled, expired, replayed, appLocked, notConnected, otherMacConnected, notAllowedOnMac
        case noMacNamed, notPaired, alreadyConnected, previewNotAllowed, streamNotVisible, unavailable

        var text: String {
            switch self {
            case .notEnabled: String(localized: "Turn on Apple Watch in Moonlid's Settings on your iPhone.")
            case .expired: String(localized: "That request took too long. Try again.")
            case .replayed: String(localized: "That request was already handled.")
            case .appLocked: String(localized: "Unlock Moonlid on your iPhone, then try again.")
            case .notConnected: String(localized: "Open Moonlid on your iPhone and connect to the Mac first.")
            case .otherMacConnected: String(localized: "Your iPhone is connected to a different Mac.")
            case .notAllowedOnMac: String(localized: "The Mac doesn't allow this from your iPhone right now.")
            case .noMacNamed: String(localized: "Choose a Mac first.")
            case .notPaired: String(localized: "That Mac isn't paired with your iPhone.")
            case .alreadyConnected: String(localized: "Already connected.")
            case .previewNotAllowed: String(localized: "Turn on Look Previews in Moonlid's Settings on your iPhone.")
            case .streamNotVisible: String(localized: "Open the Mac's screen in Moonlid on your iPhone, then try Look.")
            case .unavailable: String(localized: "Look needs iOS 17.4 or later on your iPhone.")
            }
        }
    }

    enum Decision: Equatable, Sendable {
        case lockMac(String)
        case wake(String)
        case look
        case refuse(Refusal)
    }

    static func decide(_ request: WatchRequest, now: Date, inputs: Inputs) -> Decision {
        guard inputs.watchEnabled else { return .refuse(.notEnabled) }
        let age = now.timeIntervalSince(request.sentAt)
        guard age >= 0, age <= freshness else { return .refuse(.expired) }
        guard !inputs.seenNonces.contains(request.nonce) else { return .refuse(.replayed) }
        guard !inputs.appLocked else { return .refuse(.appLocked) }
        switch request.command {
        case .lock:
            guard let connected = inputs.connectedPeerID else { return .refuse(.notConnected) }
            if let named = request.peerID, named != connected { return .refuse(.otherMacConnected) }
            guard inputs.canLockMac else { return .refuse(.notAllowedOnMac) }
            return .lockMac(connected)
        case .wake:
            guard let named = request.peerID else { return .refuse(.noMacNamed) }
            guard inputs.pairedPeerIDs.contains(named) else { return .refuse(.notPaired) }
            guard inputs.connectedPeerID == nil else { return .refuse(.alreadyConnected) }
            return .wake(named)
        case .look:
            guard inputs.previewAllowed else { return .refuse(.previewNotAllowed) }
            guard inputs.streamVisible else { return .refuse(.streamNotVisible) }
            return .look
        }
    }

    /// Fits within `stillMaxSide`, never enlarged.
    static func stillSize(source: CGSize) -> CGSize {
        guard source.width > 0, source.height > 0 else { return .zero }
        let scale = min(1, stillMaxSide / max(source.width, source.height))
        return CGSize(width: (source.width * scale).rounded(), height: (source.height * scale).rounded())
    }
}

/// The watch's only copy of a still: in memory, gone on expiry, inactivity or when the iPhone says so.
struct WatchLookState: Equatable, Sendable {
    private(set) var still: WatchStill?

    mutating func received(_ still: WatchStill, now: Date) {
        self.still = still
        tick(now: now)
    }

    mutating func tick(now: Date) {
        guard let still else { return }
        if now.timeIntervalSince(still.capturedAt) > WatchPolicy.stillLifetime { self.still = nil }
    }

    mutating func inactive() { still = nil }
    mutating func cleared() { still = nil }
}
