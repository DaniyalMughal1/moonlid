import AgentPickerCore
import Foundation
import SkydiveCore

/// Picker inputs for the tests: Skydive and Just my Mac, in the states a Mac can be in.
enum PickerScenario: String, CaseIterable, Sendable {
    case newInstall
    case setupBlocked
    case unconfirmedStop
    case ready

    var mode: PickerFlow.Mode { self == .newInstall ? .onboarding : .settings }

    enum Descriptors {
        static let skydive = AgentDescriptor(id: .skydive, label: "Skydive", kind: .skydive, location: .macApp("ChatGPT"),
                                             capabilities: [.onScreenPanel, .shortcut, .voiceVirtualMic])
        static let manual = AgentDescriptor(id: .manual, label: "Manual desktop", kind: .manual, location: .none, capabilities: [])
    }

    func inputs() -> PickerInputs {
        typealias D = Descriptors
        let setUpSkydive = SkydiveSetupReport(chatGPTInstalled: true, ownerConfirmed: true)
        switch self {
        case .newInstall:
            return PickerInputs(
                selected: .skydive, registered: [D.skydive, D.manual],
                readiness: [.skydive: .needsSetup("Open Skydive and confirm its panel works"), .manual: .ready],
                skydive: SkydiveSetupReport(chatGPTInstalled: true, ownerConfirmed: false))
        case .setupBlocked:
            return PickerInputs(
                selected: .manual, registered: [D.manual], readiness: [.manual: .ready],
                skydive: SkydiveSetupReport(chatGPTInstalled: false, ownerConfirmed: false))
        case .unconfirmedStop:
            return PickerInputs(
                selected: .skydive, registered: [D.skydive, D.manual],
                readiness: [.skydive: .ready, .manual: .ready],
                skydive: setUpSkydive, stopUnconfirmed: "The last task may still be running")
        case .ready:
            return PickerInputs(
                selected: .skydive, registered: [D.skydive, D.manual],
                readiness: [.skydive: .ready, .manual: .ready], skydive: setUpSkydive)
        }
    }
}
