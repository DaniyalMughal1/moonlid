import Combine
import Foundation
import MoonlidRelayClient
import MoonlidRelayProtocol
import Network

// Connect from Anywhere, receiver side (iPhone, iPad, and the Mac's display
// role). The receiver asks through the relay with a request sealed by its own
// enrolled key; the Mac checks it and dials through a one-time stream. This
// side runs the pinned TLS listener for that one stream on loopback and hands
// the connection to the pipeline, which admits it like any other dial.

extension RelayEnrollmentStore {
    /// The receiver role's store, in the receiver role's trust namespace.
    static let receiverRole: RelayEnrollmentStore = TrustStore.receiverRole === TrustStore.shared
        ? shared : RelayEnrollmentStore(service: TrustStore.receiverRole.namespace.pinService + ".relay")
}

enum RelayReceiverConnector {
    static var store: RelayEnrollmentStoring { RelayEnrollmentStore.receiverRole }

    /// The usable enrollment for `peerID` (bound to its current pin), or nil.
    static func enrollment(peerID: String) -> RelayEnrollment? {
        guard let enrollment = store.valid(peerID: peerID, pin: TrustStore.receiverRole.pin(peerID: peerID)),
              enrollment.role == .phone, enrollment.relayEndpoint != nil else { return nil }
        return enrollment
    }

    static func isEnrolled(peerID: String) -> Bool { enrollment(peerID: peerID) != nil }

    private static let inFlight = InFlightPeers()
    private static let bridges = LiveBridges()

    /// Asks `peerID` to dial through the relay. `stillNeeded` is checked
    /// first, so a route that won meanwhile is never undercut. `adopt` gets
    /// the one accepted, pinned connection (unstarted). `completion` gets a
    /// knock-shaped result for the existing recovery and status code.
    static func connect(peerID: String, intent: SessionInvitationIntent, recovering: Bool, queue: DispatchQueue,
                        stillNeeded: @escaping @Sendable () async -> Bool,
                        adopt: @escaping @Sendable (NWConnection) -> Void,
                        completion: (@Sendable (RemoteKnockResult) -> Void)? = nil) {
        guard let enrollment = enrollment(peerID: peerID), let endpoint = enrollment.relayEndpoint,
              let credential = enrollment.credential(), let pair = enrollment.pair,
              TrustStore.receiverRole.pin(peerID: peerID) != nil,
              let identity = TrustStore.receiverRole.ownIdentity() else {
            completion?(.failed)
            return
        }
        guard inFlight.begin(peerID) else {
            Log.info("relay: a request to \(peerID) is already on its way")
            completion?(.failed)
            return
        }
        Task {
            guard await stillNeeded() else {
                inFlight.end(peerID)
                Log.info("relay: request to \(peerID) not sent — another route connected first")
                completion?(.delivered)
                return
            }
            let started = Date()
            RelayReachability.record(peerID: peerID, .contacting)
            let relayIntent: RelayConnectRequest.Intent = intent == .manual ? .manual : .automatic
            // A Connect the person tapped waits a little for a Mac that is
            // just coming online; recovery has its own schedule.
            _ = RelayOneShot.connect(
                endpoint: endpoint, credential: credential, queue: queue, timeout: 12,
                waitForPresence: intent == .manual ? 20 : 0,
                makeRequest: {
                    try? RelayRequestSeal.seal(RelayConnectRequest(pair: pair, intent: relayIntent, recovering: recovering),
                                               signer: credential.signer)
                },
                completion: { outcome in
                    let elapsed = Int(Date().timeIntervalSince(started) * 1000)
                    switch outcome {
                    case .granted(let grant):
                        Log.info("relay: \(peerID) accepted the request in \(elapsed) ms — opening the stream")
                        RelayReachability.record(peerID: peerID, .macOnline)
                        startAcceptor(grant: grant, peerID: peerID, identity: identity,
                                      pin: { TrustStore.receiverRole.pin(peerID: peerID) },
                                      queue: queue, adopt: adopt) { ok in
                            inFlight.end(peerID)
                            completion?(ok ? .delivered : .failed)
                        }
                    case .unavailable(let reason):
                        inFlight.end(peerID)
                        Log.info("relay: \(peerID) unavailable (\(reason)) after \(elapsed) ms")
                        RelayReachability.record(peerID: peerID, reason == .offline ? .macOffline : .relayProblem)
                        completion?(reason == .offline ? .refused : .timedOut)
                    case .revoked:
                        inFlight.end(peerID)
                        Log.info("relay: \(peerID)'s pair was revoked — removing it here")
                        store.remove(peerID: peerID)
                        RelayReachability.record(peerID: peerID, .off)
                        completion?(.notAccepted)
                    case .failed(let close):
                        inFlight.end(peerID)
                        Log.info("relay: request to \(peerID) failed (\(close)) after \(elapsed) ms")
                        RelayReachability.record(peerID: peerID, .relayProblem)
                        completion?(.unreachable)
                    }
                })
        }
    }

    /// This side of the one-time stream: a TLS listener on loopback, pinned
    /// to exactly this Mac's current key (`pin`, read again at handshake
    /// time, so a Forget in between refuses it), fed by the relay.
    static func startAcceptor(grant: RelayGrant, peerID: String, identity: SecIdentity,
                              pin: @escaping @Sendable () -> Data?, queue: DispatchQueue,
                              adopt: @escaping @Sendable (NWConnection) -> Void,
                              done: @escaping @Sendable (Bool) -> Void) {
        guard let parameters = acceptorParameters(identity: identity, queue: queue, pin: pin) else {
            done(false)
            return
        }
        // One attempt per Mac: an earlier stream still waiting for it is
        // abandoned (the relay frees it at once) for this fresh one.
        bridges.cancelWaiting(pair: grant.pair)
        let handle = BridgeHandle()
        let bridge = RelayLoopbackBridge(
            grant: grant,
            mode: .acceptor(tlsListenerParameters: parameters, onAccept: { connection in
                Log.info("relay: stream from \(peerID) open — handing the pinned connection to the session")
                if let bridge = handle.bridge { bridges.markAdopted(bridge) }
                adopt(connection)
            }),
            queue: queue)
        handle.bridge = bridge
        bridges.insert(bridge)
        let registeredPort = PortBox()
        bridge.onOuterPath = { path in
            // Cost follows the outer path: Wi-Fi to cellular re-decides quality.
            ReceiverAdaptiveState.shared.setPath(NetworkCost.endpointReport(
                NetworkCost.PathFlags(path: path), reachability: .remote))
        }
        bridge.onClosed = { [weak bridge] close in
            guard let bridge else { return }
            Log.info("relay: stream from \(peerID) ended (\(close)) up=\(bridge.bytesUp) down=\(bridge.bytesDown)")
            if let port = registeredPort.value { RelayRouteRegistry.shared.unregister(port: port) }
            bridges.remove(bridge)
        }
        bridge.start { result in
            switch result {
            case .success(let port):
                registeredPort.value = port.rawValue
                RelayRouteRegistry.shared.register(port: port.rawValue, peerID: peerID, bridge: bridge)
                done(true)
            case .failure(let failure):
                Log.info("relay: stream from \(peerID) failed: \(failure)")
                bridges.remove(bridge)
                done(false)
            }
        }
    }

    /// The one-stream listener's parameters: this device's identity, the
    /// receiver's pinned mutual TLS, and only `pin()` (read at handshake
    /// time) accepted as the dialer.
    static func acceptorParameters(identity: SecIdentity, queue: DispatchQueue,
                                   pin: @escaping @Sendable () -> Data?) -> NWParameters? {
        guard let tls = TLSConfigurator.mutualTLSOptions(identity: identity, pinnedSPKIs: { pin().map { [$0] } ?? [] },
                                                         isListener: true, queue: queue) else { return nil }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.serviceClass = .interactiveVideo
        return parameters
    }

    /// Ends `pair`'s relay streams on this device, waiting or carrying a session.
    static func endStreams(pair: RelayPairID) {
        bridges.cancel { $0.grant.pair == pair }
    }

    /// Off: the relay forgets the pair and closes its streams, then the key goes.
    static func revokeAndRemove(peerID: String, queue: DispatchQueue = .global(qos: .utility)) {
        guard let enrollment = store.enrollment(peerID: peerID) else { return }
        if let pair = enrollment.pair { endStreams(pair: pair) }
        if let endpoint = enrollment.relayEndpoint, let credential = enrollment.credential() {
            RelayOneShot.revoke(endpoint: endpoint, credential: credential, role: .phone, queue: queue) { confirmed in
                Log.info("relay: revocation \(confirmed ? "confirmed" : "not confirmed") for \(credential.pair)")
            }
        }
        store.remove(peerID: peerID)
    }
}

private final class PortBox: @unchecked Sendable {
    var value: UInt16?
}

private final class InFlightPeers: @unchecked Sendable {
    private let lock = NSLock()
    private var peers: Set<String> = []

    func begin(_ peerID: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return peers.insert(peerID).inserted
    }

    func end(_ peerID: String) {
        lock.lock(); defer { lock.unlock() }
        peers.remove(peerID)
    }
}

private final class BridgeHandle: @unchecked Sendable {
    weak var bridge: RelayLoopbackBridge?
}

/// Keeps each live bridge alive until it ends (the route registry holds them
/// weakly), and which of them carry a session already.
private final class LiveBridges: @unchecked Sendable {
    private let lock = NSLock()
    private var bridges: [ObjectIdentifier: RelayLoopbackBridge] = [:]
    private var adopted: Set<ObjectIdentifier> = []

    func insert(_ bridge: RelayLoopbackBridge) {
        lock.lock(); defer { lock.unlock() }
        bridges[ObjectIdentifier(bridge)] = bridge
    }

    func remove(_ bridge: RelayLoopbackBridge) {
        lock.lock(); defer { lock.unlock() }
        bridges[ObjectIdentifier(bridge)] = nil
        adopted.remove(ObjectIdentifier(bridge))
    }

    func markAdopted(_ bridge: RelayLoopbackBridge) {
        lock.lock(); defer { lock.unlock() }
        adopted.insert(ObjectIdentifier(bridge))
    }

    /// Cancels `pair`'s streams that no session took yet.
    func cancelWaiting(pair: RelayPairID) {
        cancel { [adopted = lock.withLock { adopted }] in $0.grant.pair == pair && !adopted.contains(ObjectIdentifier($0)) }
    }

    func cancel(where match: (RelayLoopbackBridge) -> Bool) {
        lock.lock()
        let matching = bridges.values.filter(match)
        lock.unlock()
        matching.forEach { $0.cancel() }
    }
}

// MARK: - What Home says about the relay route

/// The last thing the relay said about each Mac: Home's "Mac unreachable"
/// comes from here, never from a guess.
@MainActor
final class RelayReachability: ObservableObject {
    static let shared = RelayReachability()

    enum State: Equatable, Sendable {
        case contacting
        case macOnline
        /// The relay has no presence from the Mac: asleep, offline or Moonlid not running.
        case macOffline
        /// The relay itself couldn't be reached or refused the request.
        case relayProblem
        case off
    }

    @Published private(set) var latest: [String: State] = [:]

    nonisolated static func record(peerID: String, _ state: State) {
        Task { @MainActor in shared.latest[peerID] = state }
    }

    func state(peerID: String) -> State? { latest[peerID] }
}

// MARK: - Turning it on and off (inside the pinned session)

/// Per-Mac Connect from Anywhere state on this device, and the enrollment
/// exchange with the connected Mac (`RelayEnrollWire`).
@MainActor
final class RelayReceiverEnrollment: ObservableObject {
    static let shared = RelayReceiverEnrollment()

    enum Status: Equatable {
        /// The connected Mac has no relay.
        case unavailable
        case off
        /// Asked; waiting for someone at the Mac.
        case waitingForMac
        case on
        case declined
    }

    /// Macs (by peer ID) whose current session offers Connect from Anywhere.
    @Published private(set) var macOffers: Set<String> = []
    @Published private(set) var waiting: Set<String> = []
    @Published private(set) var declined: Set<String> = []
    @Published private(set) var revision = 0

    /// Set by the receiver: send to `peerID` if it is the admitted, connected Mac.
    var send: ((_ peerID: String, _ message: RelayEnrollWire.Message) -> Void)?

    /// The phone's half of a request in flight, until the Mac answers.
    private var pendingKeys: [String: (kind: RelayEnrollment.KeyKind, data: Data, publicKey: RelayPublicKey)] = [:]
    private static let offerDismissedKey = "relay.offerDismissed"
    private var observer: NSObjectProtocol?

    private init() {
        observer = NotificationCenter.default.addObserver(forName: .relayEnrollmentsChanged, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { RelayReceiverEnrollment.shared.revision += 1 }
        }
    }

    func status(peerID: String) -> Status {
        _ = revision
        if RelayReceiverConnector.isEnrolled(peerID: peerID) { return .on }
        if waiting.contains(peerID) { return .waitingForMac }
        if declined.contains(peerID) { return .declined }
        return macOffers.contains(peerID) ? .off : .unavailable
    }

    /// The next-connection offer: shown once per Mac until answered.
    func shouldOffer(peerID: String) -> Bool {
        status(peerID: peerID) == .off && !offerDismissed(peerID)
    }

    func dismissOffer(peerID: String) {
        var dismissed = UserDefaults.standard.stringArray(forKey: Self.offerDismissedKey) ?? []
        if !dismissed.contains(peerID) { dismissed.append(peerID) }
        UserDefaults.standard.set(dismissed, forKey: Self.offerDismissedKey)
        revision += 1
    }

    private func offerDismissed(_ peerID: String) -> Bool {
        (UserDefaults.standard.stringArray(forKey: Self.offerDismissedKey) ?? []).contains(peerID)
    }

    /// The welcome said whether this Mac offers it (from the receiver's queue).
    nonisolated static func macOffers(_ offers: Bool, peerID: String) {
        Task { @MainActor in
            let model = RelayReceiverEnrollment.shared
            if offers { model.macOffers.insert(peerID) } else { model.macOffers.remove(peerID) }
        }
    }

    func turnOn(peerID: String) {
        guard macOffers.contains(peerID), !RelayReceiverConnector.isEnrolled(peerID: peerID),
              let key = RelayRoleKey.generate() else { return }
        pendingKeys[peerID] = key
        declined.remove(peerID)
        waiting.insert(peerID)
        dismissOffer(peerID: peerID)
        send?(peerID, .request(phoneKey: key.publicKey))
    }

    func turnOff(peerID: String) {
        pendingKeys[peerID] = nil
        waiting.remove(peerID)
        send?(peerID, .disable)
        RelayReceiverConnector.revokeAndRemove(peerID: peerID)
        RelayReachability.record(peerID: peerID, .off)
    }

    /// Forget or Block on this device.
    nonisolated static func forget(peerID: String) {
        RelayReceiverConnector.revokeAndRemove(peerID: peerID)
        Task { @MainActor in
            let model = RelayReceiverEnrollment.shared
            model.pendingKeys[peerID] = nil
            model.waiting.remove(peerID)
            model.macOffers.remove(peerID)
        }
    }

    /// A `relayEnroll` message from the admitted Mac `peerID`.
    func handle(_ message: RelayEnrollWire.Message, peerID: String) {
        switch message {
        case .pending:
            if pendingKeys[peerID] != nil { waiting.insert(peerID) }
        case .grant(let url, let macKey, let pair):
            guard let key = pendingKeys.removeValue(forKey: peerID) else {
                // Already enrolled with this pair: nothing to do. Otherwise
                // this phone has no key for it: tell the Mac to drop it.
                if RelayReceiverConnector.enrollment(peerID: peerID)?.pair != pair { send?(peerID, .disable) }
                return
            }
            waiting.remove(peerID)
            guard RelayEnrollWire.acceptedGrant(url: url, macKey: macKey, pair: pair, ownPhoneKey: key.publicKey) != nil,
                  let pin = TrustStore.receiverRole.pin(peerID: peerID) else {
                Log.info("relay: grant from \(peerID) refused (wrong pair or relay address)")
                send?(peerID, .disable)
                return
            }
            let enrollment = RelayEnrollment(
                peerID: peerID, pinDigest: RemoteEndpointsWire.pinDigest(pin), endpoint: url, role: .phone,
                macKey: macKey, phoneKey: key.publicKey, keyKind: key.kind, ownKey: key.data, enrolledAt: Date())
            if RelayReceiverConnector.store.save(enrollment) {
                Log.info("relay: Connect from Anywhere on for \(peerID) \(pair)")
            } else {
                send?(peerID, .disable)
            }
        case .declined:
            pendingKeys[peerID] = nil
            waiting.remove(peerID)
            declined.insert(peerID)
        case .unavailable:
            pendingKeys[peerID] = nil
            waiting.remove(peerID)
            macOffers.remove(peerID)
        case .disable:
            pendingKeys[peerID] = nil
            waiting.remove(peerID)
            RelayReceiverConnector.store.remove(peerID: peerID)
            RelayReachability.record(peerID: peerID, .off)
        case .status(let macPair):
            let local = RelayReceiverConnector.enrollment(peerID: peerID)?.pair
            switch RelayEnrollmentReconcile.decide(local: local, mac: macPair) {
            case .keep:
                break
            case .dropLocal:
                RelayReceiverConnector.store.remove(peerID: peerID)
            case .disableOnMac:
                if pendingKeys[peerID] == nil { send?(peerID, .disable) }
            case .dropLocalAndDisableOnMac:
                RelayReceiverConnector.store.remove(peerID: peerID)
                send?(peerID, .disable)
            }
        case .request:
            break   // device → Mac only
        }
        revision += 1
    }
}
