// swift-tools-version:6.0
// Moonlid · Agent picker: Skydive's setup checklist and the Mac's choice of
// agent (Skydive or just the Mac). No network dependencies: it uses the
// checkout's own SkydiveKit by path.
import PackageDescription

let skydiveCore: Target.Dependency = .product(name: "SkydiveCore", package: "SkydiveKit")

let package = Package(
    name: "AgentPicker",
    platforms: [.macOS(.v14), .iOS("16.4")],
    products: [
        // Platform-neutral state: choices, setup checklists, onboarding.
        .library(name: "AgentPickerCore", targets: ["AgentPickerCore"]),
        // SwiftUI for the Mac picker and setup checklist.
        .library(name: "AgentPickerUI", targets: ["AgentPickerUI"]),
    ],
    dependencies: [
        .package(path: "../../SkydiveKit"),
    ],
    targets: [
        .target(name: "AgentPickerCore", dependencies: [skydiveCore]),
        .target(name: "AgentPickerUI", dependencies: ["AgentPickerCore", skydiveCore]),
        .testTarget(name: "AgentPickerCoreTests", dependencies: ["AgentPickerCore", "AgentPickerUI", skydiveCore]),
    ]
)
