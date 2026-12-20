import NIOCore
import NIOPosix
import XCTest
@testable import MoonlidRelayServer

/// Plain HTTP against a real listener on every platform. The end-to-end
/// tests need Network.framework, so on Linux (where the relay is deployed)
/// this is the test that proves connections are accepted at all: a child
/// socket option the kernel refuses closes every connection before it is
/// read, which macOS can hide.
final class RelayHealthTests: XCTestCase {
    func testHealthAnswersAndOtherPathsAreNotFound() throws {
        var configuration = RelayServerConfiguration()
        configuration.host = "127.0.0.1"
        configuration.port = 0
        configuration.log = nil
        let server = RelayServer(configuration: configuration)
        let port = try server.start()
        defer { server.shutdown() }

        XCTAssertTrue(try get("/healthz", port: port).hasPrefix("HTTP/1.1 200 OK"))
        XCTAssertTrue(try get("/relay/healthz", port: port).hasPrefix("HTTP/1.1 200 OK"), "under a proxy's base path")
        XCTAssertTrue(try get("/anything", port: port).hasPrefix("HTTP/1.1 404"))
        // Each answered connection is closed and counted out (on the relay's loop).
        let deadline = Date().addingTimeInterval(2)
        while try server.stats().connections > 0, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertEqual(try server.stats().connections, 0)
    }

    private func get(_ path: String, port: Int) throws -> String {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let collector = ResponseCollector()
        let channel = try ClientBootstrap(group: group)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture { try channel.pipeline.syncOperations.addHandler(collector) }
            }
            .connect(host: "127.0.0.1", port: port).wait()
        var request = channel.allocator.buffer(capacity: 128)
        request.writeString("GET \(path) HTTP/1.1\r\nHost: relay\r\nConnection: close\r\n\r\n")
        try channel.writeAndFlush(request).wait()
        // The relay closes after answering.
        try channel.closeFuture.wait()
        return collector.text
    }
}

/// Written on the channel's loop, read after the channel closed.
private final class ResponseCollector: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    private(set) var text = ""

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        text += buffer.readString(length: buffer.readableBytes) ?? ""
    }
}
