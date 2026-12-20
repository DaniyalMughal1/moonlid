// swift-tools-version:6.0
// MoonlidRelayKit: what the iPhone app, the Mac app and the relay service share
// about Connect from Anywhere.
//
// - MoonlidRelayProtocol: the relay's wire format, pair IDs, signed requests and
//   limits. Foundation plus CryptoKit (swift-crypto's `Crypto` on Linux), so the
//   service and both apps build the same bytes from one source.
// - MoonlidRelayClient: the apps' outbound WebSocket channels and the loopback
//   bridge that carries Moonlid's own pinned TLS stream through a relay. Apple
//   platforms only (Network.framework).
//
// No SwiftNIO here: the apps never link the server. The service lives in
// ../Server and depends on this package by path.
import PackageDescription

let package = Package(
    name: "MoonlidRelayKit",
    platforms: [.macOS(.v12), .iOS("16.4")],
    products: [
        .library(name: "MoonlidRelayProtocol", targets: ["MoonlidRelayProtocol"]),
        .library(name: "MoonlidRelayClient", targets: ["MoonlidRelayClient"]),
    ],
    dependencies: [
        // Only built on Linux (the service); Apple platforms use CryptoKit. The
        // apps pin 5.0.3 exactly in project.yml, which this range includes.
        .package(url: "https://github.com/apple/swift-crypto", "3.0.0"..<"6.0.0"),
    ],
    targets: [
        .target(
            name: "MoonlidRelayProtocol",
            dependencies: [
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
            ]
        ),
        .target(name: "MoonlidRelayClient", dependencies: ["MoonlidRelayProtocol"]),
        .testTarget(name: "MoonlidRelayProtocolTests", dependencies: ["MoonlidRelayProtocol"]),
    ]
)
