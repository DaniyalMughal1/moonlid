// swift-tools-version:6.0
// SkydiveKit: the Skydive-specific additions to this MeowDisplay fork.
//
// Kept as a local Swift package so the logic builds and tests with the
// Command Line Tools alone (`./test.sh`), and links into the Xcode targets
// through project.yml. Licensed GPL-3.0 with the rest of the fork; files
// adapted from Insomnia keep their MIT notice (see THIRD_PARTY_NOTICES.md).
import PackageDescription

let package = Package(
    name: "SkydiveKit",
    platforms: [.macOS(.v14), .iOS("16.4")],
    products: [
        .library(name: "SkydiveCore", targets: ["SkydiveCore"]),
        .library(name: "SkydiveAudioCodec", targets: ["SkydiveAudioCodec"]),
        .library(name: "SkydiveMac", targets: ["SkydiveMac"]),
        .library(name: "SkydivePhone", targets: ["SkydivePhone"]),
        .library(name: "SkydiveTrayUI", targets: ["SkydiveTrayUI"]),
        .library(name: "SkydiveAgents", targets: ["SkydiveAgents"]),
        .executable(name: "skydive-check", targets: ["skydive-check"]),
        .executable(name: "skydive-recovery-agent", targets: ["skydive-recovery-agent"]),
        .executable(name: "skydive-fixture-agent", targets: ["skydive-fixture-agent"]),
    ],
    targets: [
        // Platform-neutral state machines, policies, wire formats. Foundation only.
        .target(name: "SkydiveCore"),
        // Opus over Apple's AVAudioConverter (no libopus binary needed).
        .target(name: "SkydiveAudioCodec", dependencies: ["SkydiveCore"]),
        // macOS-only system adapters: brightness, lid, power, thermal, Core Audio.
        .target(name: "SkydiveMac", dependencies: ["SkydiveCore", "SkydiveAudioCodec"]),
        // iOS-only microphone capture (AirPods route). Compiles to stubs elsewhere.
        .target(name: "SkydivePhone", dependencies: ["SkydiveCore", "SkydiveAudioCodec"]),
        // The Skydive control tray (SwiftUI); builds on macOS too so it can be checked without Xcode.
        .target(name: "SkydiveTrayUI", dependencies: ["SkydiveCore"]),
        // Mac-side agent integrations: MCP client, profile adapters, Freefall, local models.
        // Foundation only; the process transport is macOS-only.
        .target(name: "SkydiveAgents", dependencies: ["SkydiveCore"]),
        // A second, independent MCP server used to test the adapter system (never acts on the Mac).
        .target(name: "SkydiveAgentFixture"),
        .executableTarget(name: "skydive-fixture-agent", dependencies: ["SkydiveAgentFixture"]),
        // Read-only checks: hardware status probe, audio devices, and the step-one
        // virtual-microphone proof (plays a known phrase into the loopback device).
        .executableTarget(name: "skydive-check", dependencies: ["SkydiveMac", "SkydiveCore", "SkydiveAudioCodec"]),
        // The independent recovery agent (login item registered by the Mac app with the owner's approval).
        .executableTarget(name: "skydive-recovery-agent", dependencies: ["SkydiveMac"]),
        .testTarget(name: "SkydiveCoreTests", dependencies: ["SkydiveCore"]),
        .testTarget(name: "SkydiveMacTests", dependencies: ["SkydiveMac", "SkydiveCore", "SkydiveAudioCodec"]),
        .testTarget(name: "SkydiveAudioCodecTests", dependencies: ["SkydiveAudioCodec", "SkydiveCore"]),
        .testTarget(name: "SkydiveAgentsTests", dependencies: ["SkydiveAgents", "SkydiveAgentFixture", "SkydiveCore"],
                    exclude: ["Fixtures"]),
    ]
)
