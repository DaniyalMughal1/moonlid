import AppKit
import Foundation
import MoonlidRelayClient
import MoonlidRelayProtocol
import SwiftUI

// Connect from Anywhere, Mac side (Relay/README.md). The Mac keeps one
// outbound, authenticated presence at the relay for its enrolled devices.
// When a device asks (a request it sealed with its own key, checked here
// against the key enrolled over the pinned session), the Mac dials it through
// a one-time relay stream with the same pinned TLS as any other route. The
// request only asks for a dial: the session is approved, admitted and granted
// input exactly as before.

@MainActor
final class RelayMacService: ObservableObject {
    static let shared = RelayMacService()

    @Published private(set) var endpoint: RelayEndpoint?
    @Published private(set) var presence: RelayPresence.State = .off
    /// Devices with Connect from Anywhere on (valid for their current pairing).
    @Published private(set) var enrolledPeerIDs: Set<String> = []
    /// The relay is online and its operator turned agent-alert push on.
    @Published private(set) var alertPushAvailable = false

    /// Set by `SenderController`: act on an authenticated relay request.
    var onConnectRequest: ((_ peerID: String, _ intent: SessionInvitationIntent, _ grant: RelayGrant) -> Void)?
    /// Set by `SenderController`: send `relayEnroll` to a connected, admitted device.
    var sendToPeer: ((_ peerID: String, _ message: RelayEnrollWire.Message) -> Void)?

    private let queue = DispatchQueue(label: "moonlid.relay.mac", qos: .userInitiated)
    private let store: RelayEnrollmentStoring
    private let trust: TrustStore
    private let relayPresence: RelayPresence
    private let verifier = RelayIncomingVerifier()
    private var wakeObserver: NSObjectProtocol?

    private init(store: RelayEnrollmentStoring = RelayEnrollmentStore.shared, trust: TrustStore = .shared) {
        self.store = store
        self.trust = trust
        relayPresence = RelayPresence(queue: queue)
        let verifier = self.verifier
        let trust = self.trust
        relayPresence.onState = { [weak self] state in
            Task { @MainActor in self?.presence = state }
        }
        relayPresence.onAlertsAvailable = { [weak self] available in
            Task { @MainActor in self?.alertPushAvailable = available }
        }
        relayPresence.onIncoming = { [weak self] incoming in
            // On `queue`: the seal, the replay window and the current pin.
            guard let verified = verifier.verify(incoming, currentPin: { trust.pin(peerID: $0) }) else { return }
            Task { @MainActor in self?.onConnectRequest?(verified.peerID, verified.intent, incoming.grant) }
        }
        relayPresence.onRevoked = { [weak self] pair in
            Task { @MainActor in self?.relayRevoked(pair) }
        }
        relayPresence.onRejected = { [weak self] rejection in
            Log.info("relay: presence refused a pair (\(rejection.reason))")
            guard rejection.reason == .revoked, let pair = RelayPairID(rawValue: rejection.pair) else { return }
            Task { @MainActor in self?.relayRevoked(pair) }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.relayPresence.kick(reason: "wake") }
        }
        refresh()
    }

    var isConfigured: Bool { endpoint != nil }

    func isEnrolled(peerID: String) -> Bool { enrolledPeerIDs.contains(peerID) }

    /// Re-reads the configuration and enrollments and updates the presence.
    /// A record whose pairing changed (re-paired, forgotten) is revoked.
    func refresh() {
        endpoint = RelayConfiguration.configuredEndpoint()
        var valid: [RelayEnrollment] = []
        for enrollment in store.all() where enrollment.role == .mac {
            guard enrollment.matches(pin: trust.pin(peerID: enrollment.peerID)), enrollment.pair != nil else {
                Log.info("relay: \(enrollment.peerID)'s pairing changed — Connect from Anywhere removed")
                revokeAtRelay(enrollment)
                store.remove(peerID: enrollment.peerID)
                continue
            }
            valid.append(enrollment)
        }
        enrolledPeerIDs = Set(valid.map(\.peerID))
        let active = valid.filter { endpoint != nil && $0.relayEndpoint == endpoint }
        verifier.set(active)
        let credentials = active.compactMap { $0.credential() }
        relayPresence.update(endpoint: endpoint, credentials: credentials, enabled: !credentials.isEmpty)
    }

    /// What this Mac holds for `peerID`, for the status it sends each admitted session.
    func statusPair(for peerID: String) -> RelayPairID? {
        guard let enrollment = store.enrollment(peerID: peerID), enrollment.relayEndpoint == endpoint,
              enrollment.matches(pin: trust.pin(peerID: peerID)) else { return nil }
        return enrollment.pair
    }

    // MARK: - Agent alert push (optional; the relay holds the APNs key)

    /// Sends one generic alert (opaque ID, kind, sound preset, short expiry) for
    /// an enrolled device's pair. Nothing else leaves this Mac.
    func sendAgentAlert(peerID: String, alert: RelayAlert) async -> RelayAlertResult {
        guard alertPushAvailable, let pair = statusPair(for: peerID) else { return .unavailable }
        return await withCheckedContinuation { continuation in
            relayPresence.sendAlert(alert, pair: pair) { continuation.resume(returning: $0) }
        }
    }

    func canPushAgentAlert(peerID: String) -> Bool { alertPushAvailable && statusPair(for: peerID) != nil }

    // MARK: - Enrollment (inside the admitted, pinned session)

    func handleEnroll(_ message: RelayEnrollWire.Message, fromPeer peerID: String, name: String) {
        switch message {
        case .request(let phoneKey):
            let existing = store.enrollment(peerID: peerID)
            switch RelayEnrollmentRequestPolicy.decide(relayConfigured: endpoint != nil, existing: existing,
                                                       requestedKey: phoneKey, enrolledCount: enrolledPeerIDs.count) {
            case .regrant:
                guard let existing, let pair = existing.pair, existing.relayEndpoint == endpoint else {
                    sendToPeer?(peerID, .unavailable)
                    return
                }
                sendToPeer?(peerID, .grant(url: existing.endpoint, macKey: existing.macKey, pair: pair))
            case .unavailable:
                sendToPeer?(peerID, .unavailable)
            case .ask:
                sendToPeer?(peerID, .pending)
                RelayAccessPanel.present(peerID: peerID, name: name, relayHost: endpoint?.host ?? "") { [weak self] allowed in
                    guard let self else { return }
                    if allowed {
                        self.approve(peerID: peerID, phoneKey: phoneKey)
                    } else {
                        Log.info("relay: Connect from Anywhere declined for \(peerID)")
                        self.sendToPeer?(peerID, .declined)
                    }
                }
            }
        case .disable:
            disable(peerID: peerID, notifyPeer: false, reason: "turned off on the device")
        case .pending, .grant, .declined, .unavailable, .status:
            break   // Mac → device only
        }
    }

    private func approve(peerID: String, phoneKey: RelayPublicKey) {
        guard let endpoint, let pin = trust.pin(peerID: peerID),
              let key = RelayRoleKey.generate(),
              let keys = try? RelayPairKeys(mac: key.publicKey, phone: phoneKey) else {
            sendToPeer?(peerID, .unavailable)
            return
        }
        if let previous = store.enrollment(peerID: peerID) { revokeAtRelay(previous) }
        let enrollment = RelayEnrollment(
            peerID: peerID, pinDigest: RemoteEndpointsWire.pinDigest(pin), endpoint: endpoint.description,
            role: .mac, macKey: key.publicKey, phoneKey: phoneKey, keyKind: key.kind, ownKey: key.data,
            enrolledAt: Date())
        guard store.save(enrollment) else {
            sendToPeer?(peerID, .unavailable)
            return
        }
        refresh()
        Log.info("relay: Connect from Anywhere on for \(peerID) \(keys.pairID) key=\(key.kind.rawValue)")
        sendToPeer?(peerID, .grant(url: endpoint.description, macKey: key.publicKey, pair: keys.pairID))
    }

    /// Turn off (from Settings, the device, Forget or Block): the relay drops
    /// the pair and any live stream, nothing waiting is used, and the record
    /// is deleted.
    func disable(peerID: String, notifyPeer: Bool, reason: String) {
        RelayGrantBroker.shared.discard(peerID: peerID)
        RelayAccessPanel.dismiss(peerID: peerID)
        guard let enrollment = store.enrollment(peerID: peerID) else { return }
        revokeAtRelay(enrollment)
        store.remove(peerID: peerID)
        refresh()
        if notifyPeer { sendToPeer?(peerID, .disable) }
        Log.info("relay: Connect from Anywhere off for \(peerID) (\(reason))")
    }

    private func revokeAtRelay(_ enrollment: RelayEnrollment) {
        guard let endpoint = enrollment.relayEndpoint, let credential = enrollment.credential() else { return }
        RelayOneShot.revoke(endpoint: endpoint, credential: credential, role: .mac, queue: queue) { confirmed in
            Log.info("relay: revocation \(confirmed ? "confirmed" : "not confirmed") for \(credential.pair)")
        }
    }

    private func relayRevoked(_ pair: RelayPairID) {
        guard let enrollment = store.all().first(where: { $0.pair == pair }) else { return }
        Log.info("relay: \(pair) revoked at the relay — removing it here")
        RelayGrantBroker.shared.discard(peerID: enrollment.peerID)
        store.remove(peerID: enrollment.peerID)
        refresh()
        sendToPeer?(enrollment.peerID, .status(pair: nil))
    }
}

// MARK: - "Allow <device> to connect from anywhere?"

/// The explicit grant on the Mac. One question at a time; a new request
/// never replaces the one on screen. Closing the panel is Not Now.
@MainActor
enum RelayAccessPanel {
    private struct Request {
        let peerID: String
        let name: String
        let relayHost: String
        let decide: (Bool) -> Void
    }

    private static var panel: NSPanel?
    private static var panelDelegate: RelayAccessPanelDelegate?
    private static var shown: Request?
    private static var queued: [Request] = []

    static func present(peerID: String, name: String, relayHost: String, decide: @escaping (Bool) -> Void) {
        if shown?.peerID == peerID { return }
        if let index = queued.firstIndex(where: { $0.peerID == peerID }) {
            queued[index] = Request(peerID: peerID, name: name, relayHost: relayHost, decide: decide)
            return
        }
        queued.append(Request(peerID: peerID, name: name, relayHost: relayHost, decide: decide))
        showNext()
    }

    static func dismiss(peerID: String) {
        queued.removeAll { $0.peerID == peerID }
        guard shown?.peerID == peerID else { return }
        shown = nil
        close()
        showNext()
    }

    fileprivate static func answer(_ allowed: Bool) {
        guard let request = shown else { return }
        shown = nil
        close()
        request.decide(allowed)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { showNext() }
    }

    private static func close() {
        guard let panel else { return }
        self.panel = nil
        panel.delegate = nil
        panelDelegate = nil
        panel.orderOut(nil)
        panel.close()
    }

    private static func showNext() {
        guard shown == nil, !queued.isEmpty else { return }
        let request = queued.removeFirst()
        shown = request
        let panel = SecurityPanelPlacement.makePanel(
            title: String(localized: "Connect from Anywhere"), contentRect: NSRect(x: 0, y: 0, width: 400, height: 1))
        self.panel = panel
        let delegate = RelayAccessPanelDelegate()
        panelDelegate = delegate
        panel.delegate = delegate
        let host = NSHostingController(rootView: RelayAccessPanelView(name: request.name, relayHost: request.relayHost) {
            answer($0)
        })
        host.sizingOptions = [.preferredContentSize]
        panel.contentViewController = host
        SecurityPanelPlacement.show(panel, avoiding: SecurityPresentationCoordinator.streamedDisplays())
    }
}

@MainActor
private final class RelayAccessPanelDelegate: NSObject, NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        RelayAccessPanel.answer(false)
    }
}

private struct RelayAccessPanelView: View {
    let name: String
    let relayHost: String
    let decide: (Bool) -> Void
    @State private var armed = false

    var body: some View {
        VStack(spacing: 18) {
            VStack(spacing: 6) {
                Text("Allow \(name) to connect from anywhere?")
                    .font(.headline).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Text("When \(name) can't reach this Mac directly, it can connect through your relay (\(relayHost)). The relay passes encrypted data it can't read. Connection approval, control, App Lock and the Mac's lock work exactly as they do nearby.")
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Text("This Mac must be awake, online and running Moonlid. Keep Mac Available helps. You can turn this off in Settings ▸ Remote Access at any time.")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Button("Not Now") { decide(false) }
                    .keyboardShortcut(.cancelAction)
                Button("Allow") { if ConsentGrant.allowed() { decide(true) } }
                    .disabled(!armed)
            }
        }
        .padding(24)
        .frame(width: 400)
        .onAppear { DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { armed = true } }
    }
}
