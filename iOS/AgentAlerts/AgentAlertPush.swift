import Foundation
import MoonlidRelayClient
import MoonlidRelayProtocol
import SkydiveCore
import UIKit

/// Optional push for agent alerts (a build signed with the push entitlement,
/// `MOONLID_ALERT_PUSH=1`, and a relay whose operator turned APNs on). The
/// default build never asks iOS for a token and says "While connected".
///
/// The token goes only to the relay, for the pairs of Macs this phone enrolled
/// in Connect from Anywhere, with a random per-Mac tag so a tap can tell which
/// Mac sent it. Pushes carry an opaque event ID and a generic kind, nothing else.
@MainActor
final class AgentAlertPush {
    enum Status: Equatable {
        /// This build has no push entitlement (the default, Personal Team build).
        case notConfigured
        case waiting
        case registered
        case unavailable(String)

        var title: String {
            switch self {
            case .notConfigured: String(localized: "While connected")
            case .waiting: String(localized: "Setting up push…")
            case .registered: String(localized: "Connected or away (push)")
            case .unavailable(let why): String(localized: "While connected · push unavailable (\(why))")
            }
        }
    }

    static let shared = AgentAlertPush()
    var onStatus: ((Status) -> Void)?
    private(set) var status = Status.notConfigured { didSet { if status != oldValue { onStatus?(status) } } }
    private var token: Data?
    private var wanted = false
    private let queue = DispatchQueue(label: "moonlid.alert-push", qos: .utility)
    private static let tagsKey = "agentAlerts.phone.pushTags.v1"

    static var configured: Bool { (Bundle.main.object(forInfoDictionaryKey: "MoonlidAlertPush") as? String) == "1" }

    #if DEBUG
    static let environment = RelayPushEnvironment.sandbox
    #else
    static let environment = RelayPushEnvironment.production
    #endif

    func startIfConfigured() {
        guard Self.configured else { return status = .notConfigured }
        wanted = AgentAlertCenter.shared.preferences.level != .off
        guard wanted else { return }
        status = .waiting
        UIApplication.shared.registerForRemoteNotifications()
    }

    func preferencesChanged(_ preferences: AlertPreferences) {
        guard Self.configured else { return }
        let nowWanted = preferences.level != .off
        guard nowWanted != wanted else { return }
        wanted = nowWanted
        if nowWanted {
            status = .waiting
            UIApplication.shared.registerForRemoteNotifications()
        } else {
            unregisterAll()
        }
    }

    func tokenReceived(_ token: Data) {
        self.token = token
        registerAll()
    }

    func registrationFailed() {
        status = .unavailable(String(localized: "iOS gave no push token"))
    }

    /// A Mac's alert link came up: make sure that Mac's pair has this token.
    func macLinked(_ macID: String) {
        guard Self.configured, wanted, token != nil else { return }
        register(macID)
    }

    /// The Mac a push came from, by the random tag registered for it.
    func macID(forTag tag: String) -> String? {
        tags.first { $0.value == tag }?.key
    }

    private var tags: [String: String] {
        get { (UserDefaults.standard.dictionary(forKey: Self.tagsKey) as? [String: String]) ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: Self.tagsKey) }
    }

    private func tag(for macID: String) -> String {
        if let existing = tags[macID] { return existing }
        let fresh = RelayPushDevice.makeTag()
        tags[macID] = fresh
        return fresh
    }

    private func registerAll() {
        let enrolled = TrustStore.receiverRole.pinnedPeers().map(\.peerID).filter { RelayReceiverConnector.isEnrolled(peerID: $0) }
        guard !enrolled.isEmpty else {
            return status = .unavailable(String(localized: "turn on Connect from Anywhere for a Mac"))
        }
        for macID in enrolled { register(macID) }
    }

    private func register(_ macID: String) {
        guard let token, let enrollment = RelayReceiverConnector.enrollment(peerID: macID),
              let endpoint = enrollment.relayEndpoint, let credential = enrollment.credential() else { return }
        let device = RelayPushDevice(token: token, environment: Self.environment, tag: tag(for: macID))
        RelayOneShot.registerPush(endpoint: endpoint, credential: credential, device: device, queue: queue) { outcome in
            Task { @MainActor in
                switch outcome {
                case .answered(.registered): AgentAlertPush.shared.status = .registered
                case .answered(.unavailable): AgentAlertPush.shared.status = .unavailable(String(localized: "the relay has no push"))
                case .answered(let other): AgentAlertPush.shared.status = .unavailable(other.rawValue)
                case .revoked: AgentAlertPush.shared.status = .unavailable(String(localized: "Connect from Anywhere was turned off"))
                case .failed: AgentAlertPush.shared.status = .unavailable(String(localized: "relay unreachable"))
                }
            }
        }
    }

    private func unregisterAll() {
        for macID in tags.keys {
            guard let enrollment = RelayReceiverConnector.enrollment(peerID: macID),
                  let endpoint = enrollment.relayEndpoint, let credential = enrollment.credential() else { continue }
            RelayOneShot.unregisterPush(endpoint: endpoint, credential: credential, queue: queue) { _ in }
        }
        UIApplication.shared.unregisterForRemoteNotifications()
        token = nil
        status = .notConfigured
    }
}
