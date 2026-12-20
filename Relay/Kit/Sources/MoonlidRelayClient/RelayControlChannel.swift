// The authenticated control channel (/v1/control). A Mac keeps one open as
// its presence for every pair it enrolled; an iPhone opens one when it wants
// a connection and closes it once it has an attempt (or a clear "no").
import Foundation
import Network
import MoonlidRelayProtocol

/// One pair this device can prove: both role keys and its own role's signer.
public struct RelayCredential: Sendable {
    public let keys: RelayPairKeys
    public let signer: RelaySigning

    public init(keys: RelayPairKeys, signer: RelaySigning) {
        self.keys = keys
        self.signer = signer
    }

    public var pair: RelayPairID { keys.pairID }
}

/// What the service hands each side of one attempt. Single use, short-lived,
/// bound by the service to this pair, role and attempt.
public struct RelayGrant: Sendable, Equatable {
    public let endpoint: RelayEndpoint
    public let pair: RelayPairID
    public let role: RelayRole
    public let attempt: String
    public let ticket: String
    public let expiresAt: Date

    public init(endpoint: RelayEndpoint, pair: RelayPairID, role: RelayRole, attempt: String,
                ticket: String, expiresAt: Date) {
        self.endpoint = endpoint
        self.pair = pair
        self.role = role
        self.attempt = attempt
        self.ticket = ticket
        self.expiresAt = expiresAt
    }
}

/// An iPhone's request as the Mac receives it: still sealed. The Mac opens it
/// with the iPhone's enrolled key before doing anything.
public struct RelayIncoming: Sendable, Equatable {
    public let grant: RelayGrant
    public let sealedRequest: String
}

public final class RelayControlChannel: @unchecked Sendable {
    public enum Event {
        /// Authenticated. Accepted pairs (with the peer's presence) and refused ones.
        case ready(accepted: [RelayPairStatus], rejected: [RelayPairRejection])
        case presence(RelayPairID, online: Bool)
        /// Mac only: an iPhone asked; the Mac's ticket comes with it.
        case incoming(RelayIncoming)
        /// iPhone only: the service started an attempt for our connect.
        case attempt(RelayGrant)
        /// iPhone only: why the service couldn't start one (offline, rate limited…).
        case unavailable(RelayPairID, RelayReason)
        /// The pair ended on this service, by this side or the other.
        case revoked(RelayPairID)
        /// iPhone only: the outcome of `registerPush` / `unregisterPush`.
        case pushRegistration(RelayPairID, RelayPushRegistrationResult)
        /// Mac only: the outcome of `sendAlert`, with the alert as the service read it.
        case alertResult(RelayPairID, RelayAlert, RelayAlertResult)
        case path(NWPath)
        case betterPath
        case closed(RelaySocketClose)
    }

    public let endpoint: RelayEndpoint
    public let role: RelayRole
    public let queue: DispatchQueue
    private let credentials: [RelayPairID: RelayCredential]
    private let socket: RelayWebSocket
    private var onEvent: ((Event) -> Void)?
    private var authenticated = false
    private var authTimer: DispatchWorkItem?
    private var closed = false
    /// Whether the service said it delivers agent alerts (it has an APNs
    /// provider). Set with `.ready`; read on `queue`.
    public private(set) var alertsAvailable = false

    public init(endpoint: RelayEndpoint, role: RelayRole, credentials: [RelayCredential],
                queue: DispatchQueue, pingInterval: TimeInterval = RelayLimits.pingInterval) {
        precondition(!credentials.isEmpty && credentials.count <= RelayLimits.maxPairsPerControl)
        self.endpoint = endpoint
        self.role = role
        self.queue = queue
        var byPair: [RelayPairID: RelayCredential] = [:]
        for credential in credentials { byPair[credential.pair] = credential }
        self.credentials = byPair
        socket = RelayWebSocket(url: endpoint.controlURL, queue: queue,
                                maximumMessageSize: RelayLimits.maxControlMessageBytes,
                                pingInterval: pingInterval)
    }

    public var pairs: Set<RelayPairID> { Set(credentials.keys) }
    public var currentPath: NWPath? { socket.currentPath }

    public func start(_ handler: @escaping (Event) -> Void) {
        nonisolated(unsafe) let handler = handler
        queue.async { [self] in
            onEvent = handler
            let timer = DispatchWorkItem { [weak self] in
                guard let self, !self.authenticated else { return }
                self.fail(.timeout)
            }
            authTimer = timer
            queue.asyncAfter(deadline: .now() + RelayLimits.authTimeout, execute: timer)
            socket.start { [weak self] event in self?.handle(event) }
        }
    }

    /// iPhone: ask for an attempt with a request sealed for the Mac.
    public func connect(pair: RelayPairID, sealedRequest: String) {
        var message = RelayControlMessage(.connect)
        message.pair = pair
        message.request = sealedRequest
        send(message)
    }

    /// Ends `pair` on this service for good: tickets, attempts and live
    /// streams of the pair are dropped and the pair can't authenticate again.
    public func revoke(pair: RelayPairID) {
        var message = RelayControlMessage(.revoke)
        message.pair = pair
        send(message)
    }

    /// iPhone: register (or replace) this pair's APNs token. Valid after
    /// `.ready`, and only useful when `alertsAvailable`. Answered with
    /// `.pushRegistration`.
    public func registerPush(pair: RelayPairID, device: RelayPushDevice) {
        var message = RelayControlMessage(.pushRegister)
        message.pair = pair
        message.push = device
        send(message)
    }

    /// iPhone: drop this pair's APNs token. Answered with `.pushRegistration`.
    public func unregisterPush(pair: RelayPairID) {
        var message = RelayControlMessage(.pushUnregister)
        message.pair = pair
        send(message)
    }

    /// Mac: push one agent alert to the pair's iPhone. Valid after `.ready`
    /// when `alertsAvailable`. Answered with `.alertResult`.
    public func sendAlert(pair: RelayPairID, alert: RelayAlert) {
        var message = RelayControlMessage(.alert)
        message.pair = pair
        message.alert = alert
        send(message)
    }

    public func close() {
        queue.async { [self] in
            guard !closed else { return }
            socket.close(.local)
        }
    }

    private func send(_ message: RelayControlMessage) {
        guard let data = try? message.encoded() else { return }
        socket.sendText(data)
    }

    private func handle(_ event: RelayWebSocket.Event) {
        switch event {
        case .ready:
            break   // the service speaks first, with its challenge
        case .text(let data):
            guard let message = try? RelayControlMessage.decode(data) else {
                fail(.protocolViolation)
                return
            }
            handle(message)
        case .binary:
            fail(.protocolViolation)
        case .path(let path):
            emit(.path(path))
        case .betterPath:
            emit(.betterPath)
        case .closed(let reason):
            finish(reason)
        }
    }

    private func handle(_ message: RelayControlMessage) {
        switch message.t {
        case .challenge:
            guard !authenticated, let nonce = message.nonce, nonce.count >= 22, nonce.count <= 64 else {
                fail(.protocolViolation)
                return
            }
            var hello = RelayControlMessage(.hello)
            hello.v = RelayWire.version
            hello.role = role
            hello.proofs = credentials.values.compactMap {
                try? RelayAuth.proof(nonce: nonce, role: role, keys: $0.keys, signer: $0.signer)
            }
            send(hello)
        case .ready:
            authenticated = true
            authTimer?.cancel()
            alertsAvailable = message.alerts == true
            emit(.ready(accepted: (message.pairs ?? []).filter { credentials[$0.pair] != nil },
                        rejected: message.rejected ?? []))
        case .presence:
            guard authenticated, let pair = message.pair, credentials[pair] != nil else { return }
            emit(.presence(pair, online: message.online ?? false))
        case .incoming:
            guard authenticated, role == .mac, let grant = grant(from: message, role: .mac),
                  let request = message.request else { return }
            emit(.incoming(RelayIncoming(grant: grant, sealedRequest: request)))
        case .attempt:
            guard authenticated, role == .phone, let grant = grant(from: message, role: .phone) else { return }
            emit(.attempt(grant))
        case .unavailable:
            guard let pair = message.pair, credentials[pair] != nil else { return }
            emit(.unavailable(pair, message.reason ?? .offline))
        case .revoked:
            guard let pair = message.pair, credentials[pair] != nil else { return }
            emit(.revoked(pair))
        case .pushRegistration:
            guard authenticated, role == .phone, let pair = message.pair, credentials[pair] != nil else { return }
            emit(.pushRegistration(pair, message.registration ?? .unavailable))
        case .alertResult:
            guard authenticated, role == .mac, let pair = message.pair, credentials[pair] != nil,
                  let alert = message.alert else { return }
            emit(.alertResult(pair, alert, message.result ?? .unavailable))
        case .error:
            fail(.remote(message.reason))
        default:
            break   // newer service; ignore what we don't know
        }
    }

    private func grant(from message: RelayControlMessage, role: RelayRole) -> RelayGrant? {
        guard let pair = message.pair, credentials[pair] != nil,
              let attempt = message.attempt, RelayBase64URL.decode(attempt)?.count == 16,
              let ticket = message.ticket, RelayBase64URL.decode(ticket)?.count == 32 else { return nil }
        let lifetime = min(Double(message.expiresIn ?? Int(RelayLimits.ticketLifetime)), RelayLimits.ticketLifetime)
        return RelayGrant(endpoint: endpoint, pair: pair, role: role, attempt: attempt, ticket: ticket,
                          expiresAt: Date().addingTimeInterval(lifetime))
    }

    private func fail(_ reason: RelaySocketClose) {
        socket.close(reason)
    }

    private func finish(_ reason: RelaySocketClose) {
        guard !closed else { return }
        closed = true
        authTimer?.cancel()
        let handler = onEvent
        onEvent = nil
        handler?(.closed(reason))
    }

    private func emit(_ event: Event) {
        guard !closed else { return }
        onEvent?(event)
    }
}
