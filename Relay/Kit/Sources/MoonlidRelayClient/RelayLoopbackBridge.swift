// Carries Moonlid's existing pinned TLS stream through one relay attempt.
//
// Like Mac/USBTLSBridge.swift, this contains no cryptography and no Moonlid
// protocol: it moves opaque TLS ciphertext between a loopback TCP connection
// and the attempt's /v1/stream WebSocket. Network.framework can't run TLS over
// a WebSocket message stream directly, so each side exposes a loopback
// endpoint scoped to this one attempt:
//
// - Mac (`.dialer`): a plain TCP listener on 127.0.0.1, ephemeral port, that
//   accepts exactly one connection. MacSender dials it with its normal client
//   TLS, pinned to the iPhone, exactly as it dials a Wi-Fi or USB route.
// - iPhone (`.acceptor`): a TLS listener on 127.0.0.1, ephemeral port, built
//   by the app with its server identity and ONLY the expected Mac's pin, plus
//   our own plain TCP connection into it. The accepted, still unstarted TLS
//   connection goes to the app's normal admission path.
//
// The bridge opens the loopback side only after the service reports both
// devices joined ("open"), so the inner handshake never races the rendezvous.
// Backpressure: one chunk in flight per direction. A slow far side stalls the
// WebSocket, which stalls our loopback reads, which stalls the inner TLS
// writer, which is where Moonlid already drops video before encryption.
import Foundation
import Network
import MoonlidRelayProtocol

public enum RelayBridgeFailure: Error, Equatable, Sendable, CustomStringConvertible {
    case expired
    case join(RelaySocketClose)
    case listener(String)
    case cancelled

    public var description: String {
        switch self {
        case .expired: return "expired"
        case .join(let close): return "join(\(close))"
        case .listener(let detail): return "listener(\(detail))"
        case .cancelled: return "cancelled"
        }
    }
}

public final class RelayLoopbackBridge: @unchecked Sendable {
    public enum Mode {
        /// Mac: expose a plain loopback endpoint for the outgoing TLS dial.
        case dialer
        /// iPhone: run `tlsListenerParameters` on loopback and hand its one
        /// accepted connection (unstarted) to `onAccept`.
        case acceptor(tlsListenerParameters: NWParameters, onAccept: (NWConnection) -> Void)
    }

    public let grant: RelayGrant
    public let queue: DispatchQueue
    private let mode: Mode
    private let socket: RelayWebSocket
    private var listener: NWListener?
    private var local: NWConnection?
    private var startCompletion: ((Result<NWEndpoint.Port, RelayBridgeFailure>) -> Void)?
    private var opened = false
    private var accepted = false
    private var finished = false
    private var setupTimer: DispatchWorkItem?
    private var pendingAccepts: [NWConnection] = []
    private var acceptorClientPort: NWEndpoint.Port?
    private var heldInbound: Data?
    /// Bytes moved each way, for logs and the data estimates (never content).
    public private(set) var bytesUp: Int = 0
    public private(set) var bytesDown: Int = 0

    /// Outer network changes (Wi-Fi ↔ cellular), on `queue`.
    public var onOuterPath: ((NWPath) -> Void)?
    /// Exactly once, after a successful start, when either leg ends.
    public var onClosed: ((RelaySocketClose) -> Void)?

    public init(grant: RelayGrant, mode: Mode, queue: DispatchQueue,
                prohibitedInterfaces: [NWInterface.InterfaceType] = []) {
        self.grant = grant
        self.mode = mode
        self.queue = queue
        socket = RelayWebSocket(url: grant.endpoint.streamURL, queue: queue,
                                maximumMessageSize: RelayLimits.maxStreamMessageBytes,
                                pauseAfterBinary: true, prohibitedInterfaces: prohibitedInterfaces)
    }

    /// The outer WebSocket's path: what cost and cellular decisions use,
    /// never the loopback leg's.
    public var outerPath: NWPath? { socket.currentPath }

    /// Joins the attempt and, once both sides are in, opens the loopback side.
    /// `.dialer`: the port to dial. `.acceptor`: the listener's port (already
    /// connected to by the bridge itself).
    public func start(_ completion: @escaping (Result<NWEndpoint.Port, RelayBridgeFailure>) -> Void) {
        nonisolated(unsafe) let completion = completion
        queue.async { [self] in
            guard !finished else { completion(.failure(.cancelled)); return }
            let remaining = grant.expiresAt.timeIntervalSinceNow
            guard remaining > 0 else { completion(.failure(.expired)); return }
            startCompletion = completion
            let timer = DispatchWorkItem { [weak self] in self?.fail(.join(.timeout)) }
            setupTimer = timer
            // The ticket must be used before it expires; the far side then has
            // the service's setup window to join.
            queue.asyncAfter(deadline: .now() + remaining + RelayLimits.streamSetupTimeout + 2, execute: timer)
            socket.start { [weak self] event in self?.handle(event) }
        }
    }

    public func cancel() {
        queue.async { [self] in
            if startCompletion != nil { fail(.cancelled) } else { teardown(.local) }
        }
    }

    // MARK: - Join

    private func handle(_ event: RelayWebSocket.Event) {
        switch event {
        case .ready:
            let join = RelayControlMessage.join(attempt: grant.attempt, ticket: grant.ticket, role: grant.role)
            guard let data = try? join.encoded() else { fail(.join(.protocolViolation)); return }
            socket.sendText(data)
        case .text(let data):
            guard let message = try? RelayControlMessage.decode(data) else {
                fail(.join(.protocolViolation))
                return
            }
            switch message.t {
            case .open where !opened:
                opened = true
                openLocalSide()
            case .error:
                // Before open: the join was refused. After: the far side left,
                // the pair was revoked or the stream idled out.
                fail(.join(.remote(message.reason)))
            default:
                fail(.join(.protocolViolation))
            }
        case .binary(let data):
            guard opened else { fail(.join(.protocolViolation)); return }
            if let local, accepted {
                deliver(data, to: local)
            } else {
                // The far side's first bytes (the Mac's ClientHello) can beat
                // our loopback leg. The socket is paused after a binary
                // message, so at most this one message waits here.
                heldInbound = data
            }
        case .path(let path):
            onOuterPath?(path)
        case .betterPath:
            break   // the owner decides whether to migrate; this stream keeps going
        case .closed(let reason):
            if startCompletion != nil { fail(.join(reason)) } else { teardown(reason) }
        }
    }

    // MARK: - Loopback side

    private func openLocalSide() {
        let parameters: NWParameters
        switch mode {
        case .dialer:
            parameters = NWParameters.tcp
        case .acceptor(let tls, _):
            parameters = tls
        }
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: 0)
        parameters.acceptLocalOnly = true
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            fail(.listener("\(error)"))
            return
        }
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            self.receiveLocal(connection)
        }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self, self.listener === listener else { return }
            switch state {
            case .ready:
                guard let port = listener.port else { return }
                self.listenerReady(port: port)
            case .failed(let error):
                self.fail(.listener("\(error)"))
            default:
                break
            }
        }
        listener.start(queue: queue)
    }

    private func listenerReady(port: NWEndpoint.Port) {
        switch mode {
        case .dialer:
            succeed(port)
        case .acceptor:
            // Our own plain leg into the TLS listener. The listener's TLS
            // handshake then runs over the relay with the Mac.
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            let parameters = NWParameters(tls: nil, tcp: tcp)
            parameters.requiredInterfaceType = .loopback
            let client = NWConnection(host: "127.0.0.1", port: port, using: parameters)
            local = client
            client.stateUpdateHandler = { [weak self] state in
                guard let self, self.local === client else { return }
                switch state {
                case .ready:
                    if case .hostPort(_, let clientPort)? = client.currentPath?.localEndpoint {
                        self.acceptorClientPort = clientPort
                    }
                    self.matchPendingAccepts()
                    self.accepted = true
                    self.pumpLocalToRelay(client)
                    self.releaseHeldInbound(to: client)
                    self.succeed(port)
                case .failed(let error):
                    self.fail(.listener("client: \(error)"))
                default:
                    break
                }
            }
            client.start(queue: queue)
        }
    }

    private func receiveLocal(_ connection: NWConnection) {
        guard case .hostPort(let host, _) = connection.endpoint, Self.isLoopback(host), !finished else {
            connection.cancel()
            return
        }
        switch mode {
        case .dialer:
            guard !accepted else { connection.cancel(); return }
            // One-shot, exactly like USBTLSBridge: stop listening first.
            accepted = true
            listener?.cancel()
            listener = nil
            local = connection
            connection.stateUpdateHandler = { [weak self] state in
                guard let self, self.local === connection else { return }
                switch state {
                case .ready:
                    self.pumpLocalToRelay(connection)
                    self.releaseHeldInbound(to: connection)
                case .failed(let error):
                    self.teardown(.network("loopback: \(error)"))
                case .cancelled:
                    self.teardown(.local)
                default:
                    break
                }
            }
            connection.start(queue: queue)
        case .acceptor:
            pendingAccepts.append(connection)
            if pendingAccepts.count > 4 { pendingAccepts.removeFirst().cancel() }
            matchPendingAccepts()
        }
    }

    /// iPhone: hand over only the accepted connection that is our own client
    /// leg (same loopback port), never a stray local connection.
    private func matchPendingAccepts() {
        guard case .acceptor(_, let onAccept) = mode, let clientPort = acceptorClientPort else { return }
        let candidates = pendingAccepts
        pendingAccepts.removeAll()
        for candidate in candidates {
            if case .hostPort(_, let port) = candidate.endpoint, port == clientPort, listener != nil {
                listener?.cancel()
                listener = nil
                onAccept(candidate)
            } else {
                candidate.cancel()
            }
        }
    }

    private func deliver(_ data: Data, to local: NWConnection) {
        bytesDown += data.count
        local.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if let error { self.teardown(.network("loopback send: \(error)")) } else { self.socket.resumeReceiving() }
        })
    }

    private func releaseHeldInbound(to local: NWConnection) {
        if let held = heldInbound {
            heldInbound = nil
            deliver(held, to: local)
        } else {
            socket.resumeReceiving()
        }
    }

    private func pumpLocalToRelay(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1,
                           maximumLength: RelayLimits.clientStreamChunkBytes) { [weak self] data, _, isComplete, error in
            guard let self, !self.finished else { return }
            if let data, !data.isEmpty {
                self.bytesUp += data.count
                self.socket.sendBinary(data) { [weak self] ok in
                    guard let self else { return }
                    if !ok { self.teardown(.network("relay send")) }
                    else if isComplete || error != nil { self.teardown(.local) }
                    else { self.pumpLocalToRelay(connection) }
                }
            } else if isComplete || error != nil {
                self.teardown(error.map { .network("loopback: \($0)") } ?? .local)
            } else {
                self.pumpLocalToRelay(connection)
            }
        }
    }

    // MARK: - Ending

    private func succeed(_ port: NWEndpoint.Port) {
        setupTimer?.cancel()
        setupTimer = nil
        let completion = startCompletion
        startCompletion = nil
        completion?(.success(port))
    }

    /// Before a successful start: completes `start` with `failure`. After:
    /// ends the bridge and reports it through `onClosed`.
    private func fail(_ failure: RelayBridgeFailure) {
        guard let completion = startCompletion else {
            if case .join(let close) = failure { teardown(close) } else { teardown(.local) }
            return
        }
        startCompletion = nil
        teardown(.local, notify: false)
        completion(.failure(failure))
    }

    private func teardown(_ reason: RelaySocketClose, notify: Bool = true) {
        guard !finished else { return }
        finished = true
        setupTimer?.cancel()
        listener?.cancel()
        listener = nil
        local?.cancel()
        local = nil
        for pending in pendingAccepts { pending.cancel() }
        pendingAccepts.removeAll()
        socket.close(reason)
        if notify, startCompletion == nil {
            let handler = onClosed
            onClosed = nil
            handler?(reason)
        }
    }

    static func isLoopback(_ host: NWEndpoint.Host) -> Bool {
        switch host {
        case .ipv4(let address): return address.isLoopback
        case .ipv6(let address): return address.isLoopback
        case .name(let name, _): return name == "localhost"
        @unknown default: return false
        }
    }
}
