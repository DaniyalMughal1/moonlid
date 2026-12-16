#if os(macOS)
import Foundation
import Network
import SkydiveCore

/// Sits on loopback between Freefall's executor and its service and passes
/// every message through unchanged, except confirmations: the service's
/// `confirm.request` is held here, shown to the owner (on the phone or Mac),
/// and answered with `confirm.reply` only when the owner decides. The
/// executor never sees the request, so its own fixed policy never answers.
/// Freefall's protocol: `{"type": "confirm.request", "data": {"confirm_id",
/// "cmd_id", "summary", "countdown_s"}}`; with no reply within the countdown
/// the service treats it as "no".
public final class FreefallApprovalRelay: @unchecked Sendable {
    public struct Pending: Equatable, Sendable {
        public var id: String
        public var summary: String
        public var receivedAt: Date
        public var expiresAt: Date
    }

    public enum RelayError: Error, LocalizedError, Equatable {
        case listenerFailed(String)
        public var errorDescription: String? {
            switch self { case .listenerFailed(let why): "Freefall's approval relay didn't start: \(why)" }
        }
    }

    public let brainPort: Int
    /// Answered this long before the service's own deadline, so a late tap can't race it.
    public var safetyMargin: TimeInterval = 2
    /// Called (on the relay's queue) whenever an approval arrives or ends.
    public var onChange: (@Sendable () -> Void)?

    private let queue = DispatchQueue(label: "skydive.freefall.relay")
    private let lock = NSLock()
    private var listener: NWListener?
    private var executor: NWConnection?
    private var brain: NWConnection?
    private var pending: [Pending] = []
    private var stopped = false
    private let now: @Sendable () -> Date

    public init(brainPort: Int, now: @escaping @Sendable () -> Date = Date.init) {
        self.brainPort = brainPort
        self.now = now
    }

    // MARK: Lifecycle

    /// Listens on 127.0.0.1 and returns the port the executor should use.
    /// Like Freefall's own service, it refuses any request that carries an
    /// Origin header, so a web page in a local browser can't connect.
    public func start() async throws -> Int {
        let parameters = Self.webSocketParameters(server: true)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        parameters.acceptLocalOnly = true
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            throw RelayError.listenerFailed(error.localizedDescription)
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        self.listener = listener
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int, Error>) in
            let once = ResumeGuard()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if once.claim() { continuation.resume(returning: Int(listener.port?.rawValue ?? 0)) }
                case .failed(let error):
                    if once.claim() { continuation.resume(throwing: RelayError.listenerFailed(error.localizedDescription)) }
                case .cancelled:
                    if once.claim() { continuation.resume(throwing: RelayError.listenerFailed("cancelled")) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    /// Stops relaying. Anything still waiting is answered "no" first; each
    /// side gets a close frame after everything already queued for it.
    public func stop() {
        denyAll()
        let (l, e, b) = lock.withLock { () -> (NWListener?, NWConnection?, NWConnection?) in
            stopped = true
            defer { listener = nil; executor = nil; brain = nil }
            return (listener, executor, brain)
        }
        l?.cancel()
        for connection in [e, b].compactMap({ $0 }) { closeGracefully(connection) }
    }

    private func closeGracefully(_ connection: NWConnection) {
        guard case .ready = connection.state else {
            connection.cancel()
            return
        }
        let metadata = NWProtocolWebSocket.Metadata(opcode: .close)
        metadata.closeCode = .protocolCode(.normalClosure)
        let context = NWConnection.ContentContext(identifier: "close", metadata: [metadata])
        connection.send(content: nil, contentContext: context, isComplete: true,
                        completion: .contentProcessed { _ in connection.cancel() })
        // Never wait on a peer that doesn't drain.
        queue.asyncAfter(deadline: .now() + 2) { connection.cancel() }
    }

    public var isConnected: Bool { lock.withLock { executor != nil && brain != nil } }

    // MARK: Approvals

    /// Requests still open (expired ones are dropped; the service already took them as "no").
    public var pendingApprovals: [Pending] {
        let at = now()
        return lock.withLock {
            pending.removeAll { $0.expiresAt <= at }
            return pending
        }
    }

    /// Answers one request. False if it's unknown, already answered or expired.
    @discardableResult
    public func reply(_ id: String, approved: Bool) -> Bool {
        let at = now()
        let (found, brain) = lock.withLock { () -> (Pending?, NWConnection?) in
            guard let index = pending.firstIndex(where: { $0.id == id }) else { return (nil, nil) }
            let item = pending.remove(at: index)
            return (item.expiresAt > at ? item : nil, self.brain)
        }
        guard let found, let brain else { return false }
        send(Self.reply(id: found.id, approved: approved), opcode: .text, on: brain)
        onChange?()
        return true
    }

    /// Answers every open request "no" (stop, lock, lost control, switch).
    public func denyAll() {
        let (open, brain) = lock.withLock { () -> ([Pending], NWConnection?) in
            defer { pending.removeAll() }
            return (pending, self.brain)
        }
        guard let brain, !open.isEmpty else { return }
        for item in open { send(Self.reply(id: item.id, approved: false), opcode: .text, on: brain) }
        onChange?()
    }

    static func reply(id: String, approved: Bool) -> Data {
        let object: [String: Any] = ["type": "confirm.reply", "data": ["confirm_id": id, "approved": approved]]
        return (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    /// A `confirm.request` from the service, or nil for anything else.
    static func confirmRequest(_ data: Data, now: Date, margin: TimeInterval) -> Pending? {
        guard data.count < 64 << 10,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["type"] as? String == "confirm.request",
              let body = object["data"] as? [String: Any],
              let id = body["confirm_id"] as? String, !id.isEmpty, id.count <= 128 else { return nil }
        let summary = String((body["summary"] as? String ?? "An action that needs your approval").prefix(300))
        let countdown = (body["countdown_s"] as? Double).flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 60
        return Pending(id: id, summary: summary, receivedAt: now,
                       expiresAt: now.addingTimeInterval(max(0, min(countdown, 600) - margin)))
    }

    static func isConfirmReply(_ data: Data) -> Bool {
        guard data.count < 64 << 10,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return object["type"] as? String == "confirm.reply"
    }

    // MARK: Relaying

    static func refusesOrigin(_ headers: [(name: String, value: String)]) -> Bool {
        headers.contains { $0.name.caseInsensitiveCompare("Origin") == .orderedSame }
    }

    private static func webSocketParameters(server: Bool = false) -> NWParameters {
        let parameters = NWParameters.tcp
        let options = NWProtocolWebSocket.Options()
        options.autoReplyPing = true
        options.maximumMessageSize = 32 << 20
        if server {
            options.setClientRequestHandler(DispatchQueue(label: "skydive.freefall.relay.upgrade")) { _, headers in
                NWProtocolWebSocket.Response(status: refusesOrigin(headers) ? .reject : .accept, subprotocol: nil)
            }
        }
        parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        return parameters
    }

    private func accept(_ connection: NWConnection) {
        // One executor at a time; anything else is turned away.
        let taken = lock.withLock { () -> Bool in
            if stopped || executor != nil { return true }
            executor = connection
            return false
        }
        if taken {
            connection.cancel()
            return
        }
        let brain = NWConnection(to: .url(URL(string: "ws://127.0.0.1:\(brainPort)/v1/session")!),
                                 using: Self.webSocketParameters())
        lock.withLock { self.brain = brain }
        let started = ResumeGuard()
        brain.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                guard started.claim() else { return }
                connection.start(queue: self.queue)
                self.pump(from: connection, to: brain, towardBrain: true)
                self.pump(from: brain, to: connection, towardBrain: false)
            case .failed, .cancelled:
                self.closeSession()
            default: break
            }
        }
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.closeSession()
            default: break
            }
        }
        brain.start(queue: queue)
    }

    private func pump(from source: NWConnection, to destination: NWConnection, towardBrain: Bool) {
        source.receiveMessage { [weak self] data, context, _, error in
            guard let self else { return }
            if error != nil {
                self.closeSession()
                return
            }
            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            switch metadata?.opcode {
            case .text?:
                let body = data ?? Data()
                if towardBrain {
                    // Only the owner answers confirmations; anything the executor says is dropped.
                    if !Self.isConfirmReply(body) { self.send(body, opcode: .text, on: destination) }
                } else if let request = Self.confirmRequest(body, now: self.now(), margin: self.safetyMargin) {
                    self.lock.withLock {
                        self.pending.removeAll { $0.id == request.id }
                        self.pending.append(request)
                    }
                    self.onChange?()
                } else {
                    self.send(body, opcode: .text, on: destination)
                }
            case .binary?:
                self.send(data ?? Data(), opcode: .binary, on: destination)
            case .close?:
                self.closeSession()
                return
            default:
                break
            }
            self.pump(from: source, to: destination, towardBrain: towardBrain)
        }
    }

    private func send(_ data: Data, opcode: NWProtocolWebSocket.Opcode, on connection: NWConnection) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: opcode)
        let context = NWConnection.ContentContext(identifier: "relay", metadata: [metadata])
        connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
    }

    /// Either side went away: the other goes too, and open requests count as "no".
    private func closeSession() {
        let (e, b, hadPending) = lock.withLock { () -> (NWConnection?, NWConnection?, Bool) in
            defer { executor = nil; brain = nil; pending.removeAll() }
            return (executor, brain, !pending.isEmpty)
        }
        e?.cancel()
        b?.cancel()
        if hadPending { onChange?() }
    }
}

private final class ResumeGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool { lock.withLock { defer { done = true }; return !done } }
}
#endif
