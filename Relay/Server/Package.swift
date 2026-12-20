// swift-tools-version:6.0
// moonlid-relay: the self-hostable rendezvous and relay for Connect from
// Anywhere. Runs on Linux (the deployment target) and macOS (development and
// tests). It terminates plain WebSockets; put TLS (wss on 443) in front of it
// with a reverse proxy such as Caddy. See ../README.md.
import PackageDescription

let package = Package(
    name: "MoonlidRelayServer",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "moonlid-relay", targets: ["moonlid-relay"]),
        .library(name: "MoonlidRelayServer", targets: ["MoonlidRelayServer"]),
    ],
    dependencies: [
        // Exact, like the app's own packages: raise deliberately, then re-test.
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.106.1"),
        .package(path: "../Kit"),
    ],
    targets: [
        .target(
            name: "MoonlidRelayServer",
            dependencies: [
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOWebSocket", package: "swift-nio"),
                .product(name: "NIOFoundationCompat", package: "swift-nio"),
                .product(name: "MoonlidRelayProtocol", package: "Kit"),
            ],
            // Everything runs on one event loop (see RelayHub); NIO's
            // non-Sendable handlers read most plainly in the Swift 5 mode.
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "moonlid-relay",
            dependencies: ["MoonlidRelayServer"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "MoonlidRelayServerTests",
            dependencies: [
                "MoonlidRelayServer",
                .product(name: "MoonlidRelayProtocol", package: "Kit"),
                // A plain HTTP client for the health test, which also runs on Linux.
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                // A local stand-in for APNs, for the real URLSession transport.
                .product(name: "NIOHTTP1", package: "swift-nio"),
                // The apps' real transport, for the end-to-end tests (macOS only).
                .product(name: "MoonlidRelayClient", package: "Kit", condition: .when(platforms: [.macOS])),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
