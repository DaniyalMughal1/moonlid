// WebSocket handlers for the two endpoints, plus the plain HTTP fallback
// (health check, 404). All run on the hub's single event loop.
import Foundation
import NIOCore
import NIOHTTP1
import NIOWebSocket
import NIOFoundationCompat
import MoonlidRelayProtocol

/// Shared frame plumbing: send text, ping, close with a reason.
class RelayWebSocketHandler {
    weak var context: ChannelHandlerContext?
    let hub: RelayHub
    private(set) var closing = false
    private var pinger: RepeatedTask?

    init(hub: RelayHub) { self.hub = hub }

    func send(_ message: RelayControlMessage) {
        guard let context, !closing, let data = try? message.encoded() else { return }
        let frame = WebSocketFrame(fin: true, opcode: .text, data: context.channel.allocator.buffer(data: data))
        context.writeAndFlush(NIOAny(frame), promise: nil)
    }

    func startPinging(every interval: TimeAmount) {
        guard let context else { return }
        pinger = context.eventLoop.scheduleRepeatedTask(initialDelay: interval, delay: interval) { [weak self] _ in
            guard let self, let context = self.context, !self.closing else { return }
            let frame = WebSocketFrame(fin: true, opcode: .ping, data: context.channel.allocator.buffer(capacity: 0))
            context.writeAndFlush(NIOAny(frame), promise: nil)
        }
    }

    /// Sends an error message when there's a reason, then a close frame, then closes.
    func close(_ reason: RelayReason?) {
        guard let context, !closing else { return }
        closing = true
        pinger?.cancel()
        if let reason, let data = try? RelayControlMessage.error(reason).encoded() {
            let frame = WebSocketFrame(fin: true, opcode: .text, data: context.channel.allocator.buffer(data: data))
            context.write(NIOAny(frame), promise: nil)
        }
        var code = context.channel.allocator.buffer(capacity: 2)
        code.write(webSocketErrorCode: reason == nil ? .normalClosure : .policyViolation)
        let frame = WebSocketFrame(fin: true, opcode: .connectionClose, data: code)
        // The closing handshake: the client's close (or its FIN) ends the
        // connection, so the reason above is read before the socket goes. A
        // client that never answers is cut off after `closeGrace`.
        context.writeAndFlush(NIOAny(frame)).whenComplete { result in
            guard case .success = result else { context.close(promise: nil); return }
            context.eventLoop.scheduleTask(in: Self.closeGrace) { context.close(promise: nil) }
        }
    }

    static let closeGrace: TimeAmount = .seconds(1)

    func stopPinging() { pinger?.cancel() }

    /// Handles ping, pong and close frames; returns false for data frames.
    func handleControlFrame(_ frame: WebSocketFrame, context: ChannelHandlerContext) -> Bool {
        switch frame.opcode {
        case .ping:
            let pong = WebSocketFrame(fin: true, opcode: .pong, data: frame.unmaskedData)
            context.writeAndFlush(NIOAny(pong), promise: nil)
            return true
        case .pong:
            return true
        case .connectionClose:
            if closing {
                // The client answered our close: the handshake is complete.
                context.close(promise: nil)
            } else {
                closing = true
                pinger?.cancel()
                var code = context.channel.allocator.buffer(capacity: 2)
                code.write(webSocketErrorCode: .normalClosure)
                context.writeAndFlush(NIOAny(WebSocketFrame(fin: true, opcode: .connectionClose, data: code)))
                    .whenComplete { _ in context.close(promise: nil) }
            }
            return true
        default:
            return false
        }
    }
}

// MARK: - /v1/control

final class ControlHandler: RelayWebSocketHandler, ChannelInboundHandler {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    var role: RelayRole?
    var pairs: Set<RelayPairID> = []
    private var nonce = ""
    private var authenticated = false
    private var lastHeard = NIODeadline.now()
    private var watchdog: RepeatedTask?

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
        nonce = RelayRandom.token(32)
        send(.challenge(nonce: nonce))
        let configuration = hub.configuration
        context.eventLoop.scheduleTask(in: configuration.authTimeout) { [weak self] in
            guard let self, !self.authenticated else { return }
            self.close(.timeout)
        }
        startPinging(every: configuration.pingInterval)
        watchdog = context.eventLoop.scheduleRepeatedTask(initialDelay: .seconds(5), delay: .seconds(5)) { [weak self] _ in
            guard let self, NIODeadline.now() - self.lastHeard > configuration.controlIdleTimeout else { return }
            self.close(.timeout)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        lastHeard = .now()
        if handleControlFrame(frame, context: context) { return }
        guard frame.opcode == .text, !closing else {
            close(.protocolError)
            return
        }
        let payload = frame.unmaskedData
        guard payload.readableBytes <= RelayLimits.maxControlMessageBytes else {
            close(.tooLarge)
            return
        }
        guard let message = try? RelayControlMessage.decode(Data(payload.readableBytesView)) else {
            close(.protocolError)
            return
        }
        handle(message)
    }

    private func handle(_ message: RelayControlMessage) {
        if !authenticated {
            guard message.t == .hello, let role = message.role, let proofs = message.proofs, !proofs.isEmpty else {
                close(.notAuthenticated)
                return
            }
            self.role = role
            let result = hub.authenticate(self, role: role, proofs: proofs, nonce: nonce)
            guard !result.accepted.isEmpty else {
                var ready = RelayControlMessage(.ready)
                ready.pairs = []
                ready.rejected = result.rejected
                send(ready)
                close(nil)
                return
            }
            authenticated = true
            var ready = RelayControlMessage(.ready)
            ready.pairs = result.accepted
            ready.rejected = result.rejected
            // Present only with an APNs provider, so a relay without one
            // answers exactly as before.
            if hub.alerts != nil { ready.alerts = true }
            send(ready)
            return
        }
        switch message.t {
        case .connect:
            guard let pair = message.pair, let request = message.request else { close(.protocolError); return }
            hub.connect(from: self, pair: pair, request: request)
        case .revoke:
            guard let pair = message.pair else { close(.protocolError); return }
            hub.revoke(from: self, pair: pair)
        case .pushRegister:
            guard let pair = message.pair, let device = message.push else { close(.protocolError); return }
            hub.registerPush(from: self, pair: pair, device: device)
        case .pushUnregister:
            guard let pair = message.pair else { close(.protocolError); return }
            hub.registerPush(from: self, pair: pair, device: nil)
        case .alert:
            guard let pair = message.pair, let alert = message.alert else { close(.protocolError); return }
            hub.sendAlert(from: self, pair: pair, alert: alert)
        default:
            break   // ignore what a newer client may send
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        teardown()
        context.fireChannelInactive()
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        teardown()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        close(.protocolError)
    }

    private func teardown() {
        stopPinging()
        watchdog?.cancel()
        watchdog = nil
        hub.controlClosed(self)
        context = nil
    }
}

// MARK: - /v1/stream

final class StreamHandler: RelayWebSocketHandler, ChannelDuplexHandler {
    typealias InboundIn = WebSocketFrame
    typealias OutboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    var pair: RelayPairID?
    var attemptID: String?
    weak var peer: StreamHandler?
    private(set) var bytesIn = 0
    private var joined = false
    private var opened = false
    private var pendingRead = false
    private var lastData = NIODeadline.now()
    private var watchdog: RepeatedTask?
    private var tornDown = false

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
        let configuration = hub.configuration
        context.eventLoop.scheduleTask(in: configuration.authTimeout) { [weak self] in
            guard let self, !self.joined else { return }
            self.close(.timeout)
        }
        startPinging(every: configuration.pingInterval)
        watchdog = context.eventLoop.scheduleRepeatedTask(initialDelay: .seconds(1), delay: .seconds(1)) { [weak self] _ in
            guard let self, self.opened, NIODeadline.now() - self.lastData > configuration.streamIdleTimeout else { return }
            self.close(.timeout)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        if handleControlFrame(frame, context: context) { return }
        guard !closing else { return }
        switch frame.opcode {
        case .text where !joined:
            let payload = frame.unmaskedData
            guard payload.readableBytes <= RelayLimits.maxControlMessageBytes,
                  let message = try? RelayControlMessage.decode(Data(payload.readableBytesView)),
                  message.t == .join, let attempt = message.attempt, let ticket = message.ticket,
                  let role = message.role else {
                close(.protocolError)
                return
            }
            joined = true
            switch hub.join(self, attempt: attempt, ticket: ticket, role: role) {
            case .waiting:
                break
            case .opened(let peer):
                open()
                peer.open()
            case .rejected(let reason):
                close(reason)
            }
        case .binary where opened:
            guard let peer, let pair else { close(.peerLeft); return }
            let payload = frame.unmaskedData
            guard payload.readableBytes <= RelayLimits.maxStreamMessageBytes else {
                close(.tooLarge)
                return
            }
            bytesIn += payload.readableBytes
            lastData = .now()
            hub.configuration.forwardTap?(Data(payload.readableBytesView))
            peer.forward(payload)
            hub.account(payload.readableBytes, pair: pair)
        default:
            // Binary before both joined, text after: neither is allowed.
            close(.protocolError)
        }
    }

    func open() {
        opened = true
        lastData = .now()
        var message = RelayControlMessage(.open)
        message.v = RelayWire.version
        send(message)
    }

    /// Writes the other side's bytes here, unchanged. Flushed on read-complete.
    func forward(_ payload: ByteBuffer) {
        guard let context, !closing else { return }
        lastData = .now()
        context.write(NIOAny(WebSocketFrame(fin: true, opcode: .binary, data: payload)), promise: nil)
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        peer?.context?.flush()
        context.fireChannelReadComplete()
    }

    // Backpressure: hold this side's reads while the other side's socket is
    // above its write high-water mark, or while the pair is over its budget.
    func read(context: ChannelHandlerContext) {
        if mayRead {
            context.read()
        } else {
            pendingRead = true
        }
    }

    private var mayRead: Bool {
        if let pair, hub.isThrottled(pair) { return false }
        if let peerChannel = peer?.context?.channel, !peerChannel.isWritable { return false }
        return true
    }

    func resumeIfPossible() {
        guard pendingRead, mayRead, let context else { return }
        pendingRead = false
        context.read()
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if context.channel.isWritable { peer?.resumeIfPossible() }
        context.fireChannelWritabilityChanged()
    }

    func channelInactive(context: ChannelHandlerContext) {
        teardown()
        context.fireChannelInactive()
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        teardown()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        close(.protocolError)
    }

    private func teardown() {
        guard !tornDown else { return }
        tornDown = true
        stopPinging()
        watchdog?.cancel()
        watchdog = nil
        hub.streamClosed(self)
        context = nil
    }
}

// MARK: - Plain HTTP

/// Anything that isn't a WebSocket upgrade: /healthz answers "ok", the rest 404.
final class HTTPFallbackHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private var path = ""

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head):
            path = String(head.uri.split(separator: "?", maxSplits: 1).first ?? "")
        case .body:
            break
        case .end:
            let healthy = path.hasSuffix(RelayWire.healthPath)
            let body = healthy ? "ok\n" : "not found\n"
            var headers = HTTPHeaders()
            headers.add(name: "content-type", value: "text/plain; charset=utf-8")
            headers.add(name: "content-length", value: String(body.utf8.count))
            headers.add(name: "connection", value: "close")
            headers.add(name: "cache-control", value: "no-store")
            let head = HTTPResponseHead(version: .http1_1, status: healthy ? .ok : .notFound, headers: headers)
            context.write(wrapOutboundOut(.head(head)), promise: nil)
            context.write(wrapOutboundOut(.body(.byteBuffer(context.channel.allocator.buffer(string: body)))), promise: nil)
            context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in context.close(promise: nil) }
        }
    }
}
