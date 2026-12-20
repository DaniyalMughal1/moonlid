// Moonlid · Agent picker (GPL-3.0, see LICENSE at the repository root).
//
// Previews for every state the brief names: new install, returning user,
// offline, setup blocked, missing model and key, unconfirmed task stop and
// ready. Light and dark, a small window and a regular one. PreviewProvider
// is used so the package also builds with `swift build` alone.

import AgentPickerCore
import SkydiveCore
import SwiftUI

extension AgentPickerController {
    /// A controller over a fixed scenario. Actions do nothing.
    public static func preview(_ scenario: PickerScenario, screen: PickerFlow.Screen = .choose) -> AgentPickerController {
        let controller = AgentPickerController(
            mode: scenario.mode, inputs: scenario.inputs(),
            actions: .init(select: { _ in .ok("Preview") }, perform: { _ in }))
        if screen != .choose { controller.show(screen) }
        return controller
    }
}

/// One scenario as the Mac picker, the setup checklist and the phone show it.
public struct PickerScenarioGallery: View {
    let scenario: PickerScenario
    let screen: PickerFlow.Screen

    public init(_ scenario: PickerScenario, screen: PickerFlow.Screen = .choose) {
        self.scenario = scenario
        self.screen = screen
    }

    public var body: some View {
        AgentPickerView(controller: .preview(scenario, screen: screen))
    }
}

public struct PhonePickerPreview: View {
    let scenario: PickerScenario

    public init(_ scenario: PickerScenario) { self.scenario = scenario }

    public var body: some View {
        let phone = scenario.phoneState()
        VStack(alignment: .leading, spacing: 16) {
            Text(scenario.title).font(.caption).foregroundStyle(.secondary)
            CompactAgentPicker(model: PhonePickerModel(phone), onChoose: { _ in })
            if let state = phone.state {
                AgentTaskPanel(state: state, showsStopNotice: false, onApprove: { _ in }, onStop: {}, onConfirmStopped: {})
            }
        }
        .padding()
    }
}

struct AgentPicker_Previews: PreviewProvider {
    static var previews: some View {
        Group {
            ForEach(PickerScenario.allCases) { scenario in
                PickerScenarioGallery(scenario)
                    .frame(width: 520, height: 720)
                    .previewDisplayName("\(scenario.title) · regular")
            }
            ForEach(PickerScenario.allCases) { scenario in
                PickerScenarioGallery(scenario)
                    .frame(width: 300, height: 560)
                    .environment(\.colorScheme, .dark)
                    .previewDisplayName("\(scenario.title) · small · dark")
            }
        }
    }
}

struct SetupChecklist_Previews: PreviewProvider {
    static var previews: some View {
        Group {
            PickerScenarioGallery(.newInstall, screen: .setup(.openDive))
                .previewDisplayName("OpenDive setup · new install")
            PickerScenarioGallery(.missingModelAndKey, screen: .setup(.freefall))
                .previewDisplayName("Freefall · missing model")
            PickerScenarioGallery(.setupBlocked, screen: .setup(.skydive))
                .environment(\.colorScheme, .dark)
                .previewDisplayName("Skydive · blocked · dark")
        }
        .frame(width: 420, height: 640)
    }
}

struct PhonePicker_Previews: PreviewProvider {
    static var previews: some View {
        Group {
            ForEach(PickerScenario.allCases) { scenario in
                PhonePickerPreview(scenario)
                    .frame(width: 375)
                    .previewDisplayName("Phone · \(scenario.title)")
            }
        }
    }
}
