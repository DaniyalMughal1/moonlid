// One outbound WebSocket (wss://, or ws:// to a development relay on this
// device's own loopback) over Network.framework. Message-based, with send
// completions for backpressure and the live NWPath for cost decisions.
//
// Threading: every callback runs on `queue`, and all mutable state is only
// touched there. The type is @unchecked Sendable on that basis.
import Foundation
import Network
import MoonlidRelayProtocol

public enum RelaySocketClose: Error, Equatable, Sendable, CustomStringConvertible {
    /// We closed it.
    case local
    /// The service closed it, or sent an error first.
    case remote(RelayReason?)
    /// The network failed or the service stopped answering pings.
    case network(String)
    /// Didn't connect, authenticate or open in time.
    case timeout
    /// The service broke the protocol (an unexpected or oversized message).
    case protocolViolation

    public var description: String {
        switch self {
        case .local: return "local"
        case .remote(let reason): return "remote(\(reason?.rawValue ?? "-"))"
        case .network(let detail): return "network(\(detail))"
        case .timeout: return "timeout"
        case .protocolViolation: return "protocol"
        }
    }
}

public final class RelayWebSocket: @unchecked Sendable {
    public enum Event {
        case ready
        case text(Data)
        case binary(Data)
        case path(NWPath)
        /// A better network appeared (for example Wi-Fi after cellular).
        case betterPath
        case closed(RelaySocketClose)
    }

    public let queue: DispatchQueue
    private let connection: NWConnection
    private var onEvent: ((Event) -> Void)?
    private var closed = false
    private var pingTimer: DispatchSourceTimer?
    private var awaitingPong = false
    private var lastPongOrMessage = DispatchTime.now()
    private let pingInterval: TimeInterval
    /// When true, after each binary message the socket stops reading until
    /// `resumeReceiving()`: the bridge's backpressure from its local leg.
    private let pauseAfterBinary: Bool
    private var receivePaused = false

    /// - Parameters:
    ///   - prohibitedInterfaces: lets a test or a deliberate route choice keep
    ///     the socket off an interface (production passes none).
    public init(url: URL, queue: DispatchQueue, maximumMessageSize: Int,
                pingInterval: TimeInterval = RelayLimits.pingInterval,
                pauseAfterBinary: Bool = false,
                prohibitedInterfaces: [NWInterface.InterfaceType] = []) {
        self.queue = queue
        self.pingInterval = pingInterval
        self.pauseAfterBinary = pauseAfterBinary
        let secure = url.scheme?.lowercased() == "wss"
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 15
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        tcp.connectionTimeout = 10
        // Outer TLS for wss: the operating system's normal certificate
        // validation for the relay's own hostname. Moonlid's pinned TLS runs
        // inside, end to end, and doesn't depend on this one.
        let parameters = NWParameters(tls: secure ? NWProtocolTLS.Options() : nil, tcp: tcp)
        let webSocket = NWProtocolWebSocket.Options(.version13)
        webSocket.autoReplyPing = true
        webSocket.maximumMessageSize = maximumMessageSize
        parameters.defaultProtocolStack.applicationProtocols.insert(webSocket, at: 0)
        parameters.prohibitedInterfaceTypes = prohibitedInterfaces
        parameters.serviceClass = .interactiveVideo
        connection = NWConnection(to: .url(url), using: parameters)
    }

    public var currentPath: NWPath? { connection.currentPath }

    /// Starts connecting. `handler` gets every event, on `queue`, until (and
    /// including) exactly one `.closed`.
    public func start(_ handler: @escaping (Event) -> Void) {
        // Called only on `queue` (see the type's threading note).
        nonisolated(unsafe) let handler = handler
        queue.async { [self] in
            onEvent = handler
            connection.stateUpdateHandler = { [weak self] state in self?.handle(state) }
            connection.pathUpdateHandler = { [weak self] path in self?.emit(.path(path)) }
            connection.betterPathUpdateHandler = { [weak self] better in if better { self?.emit(.betterPath) } }
            connection.viabilityUpdateHandler = { [weak self] viable in
                // A socket on a network that went away won't come back by
                // itself; let the owner reconnect on what's usable now.
                if !viable { self?.queue.asyncAfter(deadline: .now() + 3) { [weak self] in
                    guard let self, !self.closed, self.connection.currentPath?.status != .satisfied else { return }
                    self.finish(.network("not viable"))
                } }
            }
            connection.start(queue: queue)
        }
    }

    private func handle(_ state: NWConnection.State) {
        switch state {
        case .ready:
            lastPongOrMessage = .now()
            emit(.ready)
            receiveNext()
            startPinging()
        case .waiting(let error):
            // No route right now (for example airplane mode). Fail fast so the
            // owner's backoff and path monitor decide when to try again.
            finish(.network("waiting: \(error)"))
        case .failed(let error):
            finish(.network("\(error)"))
        case .cancelled:
            finish(.local)
        default:
            break
        }
    }

    private func receiveNext() {
        connection.receiveMessage { [weak self] content, context, _, error in
            guard let self, !self.closed else { return }
            if let error {
                self.finish(.network("\(error)"))
                return
            }
            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                as? NWProtocolWebSocket.Metadata
            self.lastPongOrMessage = .now()
            switch metadata?.opcode {
            case .text?:
                self.emit(.text(content ?? Data()))
            case .binary?:
                if self.pauseAfterBinary {
                    self.receivePaused = true
                    self.emit(.binary(content ?? Data()))
                    return
                }
                self.emit(.binary(content ?? Data()))
            case .close?:
                // Answer the relay's close so it can end the socket at once.
                self.closeGracefully(.remote(nil))
                return
            default:
                break
            }
            if !self.closed { self.receiveNext() }
        }
    }

    /// Reads the next message after a paused binary one. Any queue.
    public func resumeReceiving() {
        queue.async { [self] in
            guard !closed, receivePaused else { return }
            receivePaused = false
            receiveNext()
        }
    }

    private func startPinging() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + pingInterval, repeating: pingInterval)
        timer.setEventHandler { [weak self] in self?.pingTick() }
        timer.resume()
        pingTimer = timer
    }

    /// Our own liveness check: a ping each interval; no pong (or any message)
    /// for two intervals means the path is dead even if TCP hasn't noticed.
    private func pingTick() {
        guard !closed else { return }
        let silence = Double(DispatchTime.now().uptimeNanoseconds - lastPongOrMessage.uptimeNanoseconds) / 1e9
        if awaitingPong && silence > 2 * pingInterval {
            finish(.network("no pong"))
            return
        }
        awaitingPong = true
        let metadata = NWProtocolWebSocket.Metadata(opcode: .ping)
        metadata.setPongHandler(queue) { [weak self] error in
            guard let self, error == nil else { return }
            self.awaitingPong = false
            self.lastPongOrMessage = .now()
        }
        let context = NWConnection.ContentContext(identifier: "ping", metadata: [metadata])
        connection.send(content: Data(), contentContext: context, isComplete: true, completion: .idempotent)
    }

    public func sendText(_ data: Data, completion: ((Bool) -> Void)? = nil) {
        send(data, opcode: .text, completion: completion)
    }

    /// `completion(true)` once the bytes are handed to the network stack: the
    /// caller's signal to send the next chunk (one chunk in flight at a time).
    public func sendBinary(_ data: Data, completion: @escaping (Bool) -> Void) {
        send(data, opcode: .binary, completion: completion)
    }

    private func send(_ data: Data, opcode: NWProtocolWebSocket.Opcode, completion: ((Bool) -> Void)?) {
        nonisolated(unsafe) let completion = completion
        queue.async { [self] in
            guard !closed else { completion?(false); return }
            let metadata = NWProtocolWebSocket.Metadata(opcode: opcode)
            let context = NWConnection.ContentContext(identifier: opcode == .text ? "text" : "binary",
                                                      metadata: [metadata])
            connection.send(content: data, contentContext: context, isComplete: true,
                            completion: .contentProcessed { [weak self] error in
                guard let self else { completion?(false); return }
                if let error {
                    self.finish(.network("send: \(error)"))
                    completion?(false)
                } else {
                    completion?(!self.closed)
                }
            })
        }
    }

    /// Closes with a WebSocket close frame and reports `reason` at once.
    public func close(_ reason: RelaySocketClose = .local) {
        queue.async { [self] in
            guard !closed else { return }
            closeGracefully(reason)
        }
    }

    /// The longest a closed socket stays open for its close frame to go out.
    static let closeFrameWait: TimeInterval = 1

    /// Sends the close frame and cancels the connection only once the frame
    /// is out (or after `closeFrameWait`). The frame is how the relay learns
    /// the socket ended when a proxy sits in front of it: an edge proxy
    /// (Fly.io's) may not pass a bare TCP close on promptly, and cancelling
    /// right after queueing the frame can drop it on TLS. `.closed` is
    /// reported at once either way. Must run on `queue`.
    private func closeGracefully(_ reason: RelaySocketClose) {
        guard connection.state == .ready else { return finish(reason) }
        let connection = self.connection
        finish(reason, cancellingConnection: false)
        let metadata = NWProtocolWebSocket.Metadata(opcode: .close)
        metadata.closeCode = .protocolCode(.normalClosure)
        let context = NWConnection.ContentContext(identifier: "close", metadata: [metadata])
        connection.send(content: nil, contentContext: context, isComplete: true,
                        completion: .contentProcessed { _ in connection.cancel() })
        queue.asyncAfter(deadline: .now() + Self.closeFrameWait) { connection.cancel() }
    }

    /// Ends the socket and reports `reason` once. Must run on `queue`.
    func finish(_ reason: RelaySocketClose, cancellingConnection: Bool = true) {
        guard !closed else { return }
        closed = true
        pingTimer?.cancel()
        pingTimer = nil
        connection.stateUpdateHandler = nil
        connection.pathUpdateHandler = nil
        connection.betterPathUpdateHandler = nil
        connection.viabilityUpdateHandler = nil
        if cancellingConnection { connection.cancel() }
        let handler = onEvent
        onEvent = nil
        handler?(.closed(reason))
    }

    private func emit(_ event: Event) {
        guard !closed else { return }
        onEvent?(event)
    }
}
