// swift-tools-version:6.0
// Moonlid · Agent picker and OpenDive adapter, built apart from the app so it
// can be reviewed and tested before integration.
//
// This package has no network dependencies: it uses the checkout's own
// SkydiveKit by path. The real OpenDive (DiveKit) bridge lives in Bridge/,
// a separate package that is never part of this graph or the iOS app's.
import PackageDescription

let skydiveCore: Target.Dependency = .product(name: "SkydiveCore", package: "SkydiveKit")
let skydiveAgents: Target.Dependency = .product(name: "SkydiveAgents", package: "SkydiveKit")

let package = Package(
    name: "AgentPicker",
    platforms: [.macOS(.v14), .iOS("16.4")],
    products: [
        // Platform-neutral state: choices, setup checklists, onboarding, phone picker, reviewed send.
        .library(name: "AgentPickerCore", targets: ["AgentPickerCore"]),
        // SwiftUI for the Mac picker, setup checklist and the phone's compact picker.
        .library(name: "AgentPickerUI", targets: ["AgentPickerUI"]),
        // Mac only: the OpenDive adapter (engine-agnostic) and Freefall's setup report.
        .library(name: "AgentPickerMac", targets: ["AgentPickerMac"]),
        // Mac only: OpenDive's offline demo (scripted fake engine), shown from the picker.
        .library(name: "AgentPickerDemoKit", targets: ["AgentPickerDemoKit"]),
        .executable(name: "agent-picker-demo", targets: ["agent-picker-demo"]),
    ],
    dependencies: [
        .package(path: "../../SkydiveKit"),
    ],
    targets: [
        .target(name: "AgentPickerCore", dependencies: [skydiveCore]),
        .target(name: "AgentPickerUI", dependencies: ["AgentPickerCore", skydiveCore]),
        .target(name: "AgentPickerMac", dependencies: ["AgentPickerCore", skydiveCore, skydiveAgents]),
        .target(name: "AgentPickerDemoKit",
                dependencies: ["AgentPickerCore", "AgentPickerUI", "AgentPickerMac", skydiveCore, skydiveAgents]),
        .executableTarget(name: "agent-picker-demo",
                          dependencies: ["AgentPickerCore", "AgentPickerUI", "AgentPickerMac", "AgentPickerDemoKit",
                                         skydiveCore, skydiveAgents]),
        .testTarget(name: "AgentPickerCoreTests", dependencies: ["AgentPickerCore", "AgentPickerUI", skydiveCore]),
        .testTarget(name: "AgentPickerMacTests",
                    dependencies: ["AgentPickerMac", "AgentPickerCore", skydiveCore, skydiveAgents]),
    ]
)
