// swift-tools-version:6.0
// Moonlid · OpenDive (DiveKit) bridge. Optional and macOS only.
//
// Kept out of ../Package.swift so the offline picker, the adapter, the demo and
// the iOS app never resolve, fetch or link OpenDive. Only DiveKit (the agent
// loop, executor, input and Gemini Live transport) is used: not OpenDive's app,
// URL control, menu bar, shortcuts or overlay. Pinned to one reviewed revision.
// MIT notices: ../THIRD_PARTY_NOTICES.md.
import PackageDescription

let package = Package(
    name: "OpenDiveDiveKitBridge",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "OpenDiveDiveKitBridge", targets: ["OpenDiveDiveKitBridge"]),
    ],
    dependencies: [
        .package(path: ".."),
        .package(url: "https://github.com/zicojiao/opendive.git", revision: "30ea89989b41eae3e79d24875b8fce691f993495"),
    ],
    targets: [
        .target(name: "OpenDiveDiveKitBridge", dependencies: [
            .product(name: "AgentPickerMac", package: "AgentPicker"),
            .product(name: "DiveKit", package: "opendive"),
        ]),
        .testTarget(name: "OpenDiveDiveKitBridgeTests", dependencies: [
            "OpenDiveDiveKitBridge",
            .product(name: "AgentPickerMac", package: "AgentPicker"),
            .product(name: "DiveKit", package: "opendive"),
        ]),
    ]
)
