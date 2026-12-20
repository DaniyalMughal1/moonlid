// Bootstraps the relay: one event loop, HTTP/1.1 with WebSocket upgrade on
// /v1/control and /v1/stream (also under a base path, for a reverse proxy
// that keeps one), and /healthz. Plain WebSocket only: terminate TLS in front.
import Foundation
import NIOCore
import NIOPosix
import NIOHTTP1
import NIOWebSocket
import MoonlidRelayProtocol

public final class RelayServer {
    public let configuration: RelayServerConfiguration
    private let group: MultiThreadedEventLoopGroup
    private let ownsGroup: Bool
    public let hub: RelayHub
    private var channel: Channel?

    public init(configuration: RelayServerConfiguration, group: MultiThreadedEventLoopGroup? = nil) {
        self.configuration = configuration
        // One loop: every handler and the hub share it, so state needs no locks.
        // A single core relays far more than a household's streams need.
        self.group = group ?? MultiThreadedEventLoopGroup(numberOfThreads: 1)
        ownsGroup = group == nil
        hub = RelayHub(loop: self.group.next(), configuration: configuration)
    }

    /// Binds and returns the port (useful with port 0 in tests).
    @discardableResult
    public func start() throws -> Int {
        let hub = self.hub
        let loop = hub.loop
        let configuration = self.configuration
        let upgrader = NIOWebSocketServerUpgrader(
            maxFrameSize: RelayLimits.maxStreamMessageBytes,
            automaticErrorHandling: true,
            shouldUpgrade: { channel, head in
                let path = Self.path(head.uri)
                guard path.hasSuffix(RelayWire.controlPath) || path.hasSuffix(RelayWire.streamPath) else {
                    return channel.eventLoop.makeSucceededFuture(nil)
                }
                return channel.eventLoop.makeSucceededFuture(HTTPHeaders())
            },
            upgradePipelineHandler: { channel, head in
                let path = Self.path(head.uri)
                return channel.eventLoop.makeCompletedFuture {
                    let handler: ChannelHandler = path.hasSuffix(RelayWire.controlPath)
                        ? ControlHandler(hub: hub) : StreamHandler(hub: hub)
                    let aggregator = NIOWebSocketFrameAggregator(
                        minNonFinalFragmentSize: 0,
                        maxAccumulatedFrameCount: 64,
                        maxAccumulatedFrameSize: RelayLimits.maxStreamMessageBytes)
                    try channel.pipeline.syncOperations.addHandler(aggregator)
                    try channel.pipeline.syncOperations.addHandler(handler)
                }
            })

        let bootstrap = ServerBootstrap(group: loop)
            .serverChannelOption(ChannelOptions.backlog, value: 256)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                guard hub.admitConnection() else { return channel.close() }
                channel.closeFuture.whenComplete { _ in hub.connectionClosed() }
                return channel.eventLoop.makeCompletedFuture {
                    let fallback = HTTPFallbackHandler()
                    let bound = NIOLoopBound(fallback, eventLoop: channel.eventLoop)
                    let upgrade: NIOHTTPServerUpgradeConfiguration = (
                        upgraders: [upgrader],
                        completionHandler: { context in
                            context.pipeline.syncOperations.removeHandler(bound.value, promise: nil)
                        })
                    try channel.pipeline.syncOperations.configureHTTPServerPipeline(withServerUpgrade: upgrade)
                    try channel.pipeline.syncOperations.addHandler(fallback)
                }
            }
            .childChannelOption(ChannelOptions.tcpOption(.tcp_nodelay), value: 1)
            .childChannelOption(ChannelOptions.socketOption(.so_keepalive), value: 1)
            .childChannelOption(ChannelOptions.maxMessagesPerRead, value: 4)
            .childChannelOption(ChannelOptions.writeBufferWaterMark,
                                value: .init(low: configuration.writeLowWater, high: configuration.writeHighWater))

        let channel = try bootstrap.bind(host: configuration.host, port: configuration.port).wait()
        self.channel = channel
        let port = channel.localAddress?.port ?? configuration.port
        configuration.log?("moonlid-relay listening on \(configuration.host):\(port)")
        return port
    }

    public func stats() throws -> RelayStats {
        try hub.loop.submit { self.hub.snapshot() }.wait()
    }

    public func shutdown() {
        try? channel?.close().wait()
        channel = nil
        if ownsGroup { try? group.syncShutdownGracefully() }
    }

    /// Closes the listener and every open connection, but keeps the loop (tests:
    /// "the relay died" without tearing down the process).
    public func stopListeningAndDrop() throws {
        try channel?.close().wait()
        channel = nil
    }

    static func path(_ uri: String) -> String {
        String(uri.split(separator: "?", maxSplits: 1).first ?? "")
    }
}
