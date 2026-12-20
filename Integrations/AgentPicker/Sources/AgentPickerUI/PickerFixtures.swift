// Moonlid · Agent picker (GPL-3.0, see LICENSE at the repository root).
//
// Fixed scenarios for previews, the demo's renderer and tests. They are
// pictures of states, not measurements: Freefall's Live verdict is passed in
// by the caller (the demo passes the real FreefallReliability verdict).

import AgentPickerCore
import Foundation
import SkydiveCore

public enum PickerScenario: String, CaseIterable, Identifiable, Sendable {
    case newInstall
    case returningUser
    case offline
    case setupBlocked
    case missingModelAndKey
    case unconfirmedStop
    case ready

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .newInstall: "New install"
        case .returningUser: "Returning user"
        case .offline: "Offline"
        case .setupBlocked: "Setup blocked"
        case .missingModelAndKey: "Missing model and key"
        case .unconfirmedStop: "Unconfirmed task stop"
        case .ready: "Ready"
        }
    }

    public var mode: PickerFlow.Mode { self == .newInstall ? .onboarding : .settings }

    public static let genericRefusal = "Live stays off until this model passes Moonlid's reliability check"

    public enum Descriptors {
        public static let skydive = AgentDescriptor(id: .skydive, label: "Skydive", kind: .skydive, location: .macApp("ChatGPT"),
                                                    capabilities: [.onScreenPanel, .shortcut, .voiceVirtualMic])
        public static let freefall = AgentDescriptor(id: .freefall, label: "Freefall", kind: .freefall, location: .thisMac,
                                                     capabilities: [.submitText, .status, .stop, .voiceText, .approvals], mode: "Dry run")
        public static let openDive = AgentDescriptor(id: .openDive, label: "OpenDive", kind: .adapter,
                                                     location: .cloud(provider: "Google", model: "gemini-4-live"),
                                                     capabilities: [.submitText, .status, .stop, .approvals])
        public static let manual = AgentDescriptor(id: .manual, label: "Manual desktop", kind: .manual, location: .none, capabilities: [])
        /// An owner-approved ordinary app: it can only be opened.
        public static let notes = AgentDescriptor(id: "app.notes", label: "Notes", kind: .appProfile, location: .macApp("Notes"),
                                                  capabilities: [.openApp])
    }

    public func inputs(freefallRefusal: String? = PickerScenario.genericRefusal) -> PickerInputs {
        typealias D = Descriptors
        let readyFreefall = FreefallSetupReport(runtime: .builtIn, server: .running(version: "0.40.22"),
                                                model: .chosen(name: "qwen3-vl:4b-instruct", installed: true, vision: true),
                                                readiness: .ready, liveRefusal: freefallRefusal)
        let readyOpenDive = OpenDiveSetupReport(availability: .available, enabledOnMac: true, sharingAccepted: true, hasKey: true,
                                                missingPermissions: [], demoTried: true, readiness: .ready)
        let setUpSkydive = SkydiveSetupReport(chatGPTInstalled: true, ownerConfirmed: true)
        switch self {
        case .newInstall:
            return PickerInputs(
                selected: .skydive, registered: [D.skydive, D.freefall, D.manual],
                readiness: [.skydive: .needsSetup("Open Skydive and confirm its panel works"), .freefall: .needsSetup("Needs model"), .manual: .ready],
                skydive: SkydiveSetupReport(chatGPTInstalled: true, ownerConfirmed: false),
                freefall: FreefallSetupReport(runtime: .builtIn, server: .notFound, model: .none,
                                              readiness: .needsSetup("Needs model"), liveRefusal: "Choose a model first"),
                openDive: OpenDiveSetupReport(availability: .available))
        case .returningUser:
            return PickerInputs(
                selected: .freefall, registered: [D.skydive, D.freefall, D.openDive, D.manual, D.notes],
                readiness: [.skydive: .ready, .freefall: .ready, .openDive: .ready, .manual: .ready, "app.notes": .ready],
                skydive: setUpSkydive, freefall: readyFreefall, openDive: readyOpenDive)
        case .offline:
            return PickerInputs(
                selected: .openDive, registered: [D.skydive, D.freefall, D.openDive, D.manual],
                readiness: [.skydive: .ready, .freefall: .ready, .openDive: .ready, .manual: .ready],
                skydive: setUpSkydive, freefall: readyFreefall, openDive: readyOpenDive, connectivity: .offline)
        case .setupBlocked:
            return PickerInputs(
                selected: .manual, registered: [D.manual],
                readiness: [.manual: .ready],
                skydive: SkydiveSetupReport(chatGPTInstalled: false, ownerConfirmed: false),
                freefall: FreefallSetupReport(runtime: .missing("Freefall isn't included in this build"), server: .notFound,
                                              model: .none, readiness: .unavailable("Freefall isn't included in this build"),
                                              liveRefusal: "Choose a model first"),
                openDive: OpenDiveSetupReport(availability: .demoOnly("The OpenDive bridge isn't part of this build")))
        case .missingModelAndKey:
            return PickerInputs(
                selected: .freefall, registered: [D.skydive, D.freefall, D.manual],
                readiness: [.skydive: .ready, .freefall: .needsSetup("Needs model"), .manual: .ready],
                skydive: setUpSkydive,
                freefall: FreefallSetupReport(runtime: .builtIn, server: .running(version: "0.40.22"),
                                              model: .chosen(name: "qwen3-vl:4b-instruct", installed: false, vision: true),
                                              readiness: .needsSetup("Needs model"), liveRefusal: freefallRefusal),
                openDive: OpenDiveSetupReport(availability: .available, sharingAccepted: true, hasKey: false,
                                              missingPermissions: [.screenRecording], demoTried: true))
        case .unconfirmedStop:
            return PickerInputs(
                selected: .openDive, registered: [D.skydive, D.freefall, D.openDive, D.manual],
                readiness: [.skydive: .ready, .freefall: .ready, .openDive: .needsFix("Check the Mac: an approved action may already have happened. Then choose OpenDive again"), .manual: .ready],
                skydive: setUpSkydive, freefall: readyFreefall,
                openDive: OpenDiveSetupReport(availability: .available, enabledOnMac: true, sharingAccepted: true, hasKey: true,
                                              missingPermissions: [], demoTried: true,
                                              readiness: .needsFix("Check the Mac: an approved action may already have happened. Then choose OpenDive again")),
                stopUnconfirmed: "An approved action may already have happened")
        case .ready:
            return PickerInputs(
                selected: .skydive, registered: [D.skydive, D.freefall, D.openDive, D.manual, D.notes],
                readiness: [.skydive: .ready, .freefall: .ready, .openDive: .ready, .manual: .ready, "app.notes": .ready],
                skydive: setUpSkydive, freefall: readyFreefall, openDive: readyOpenDive)
        }
    }

    /// What an agent-aware phone would have received from this Mac.
    public func phoneState(freefallRefusal: String? = PickerScenario.genericRefusal) -> PhoneAgentState {
        let inputs = inputs(freefallRefusal: freefallRefusal)
        let choices = inputs.registered.map { AgentChoice(descriptor: $0, readiness: inputs.readiness[$0.id] ?? .checking) }
        var allowed: [AgentAction] = [.refresh, .select]
        var task: AgentTask?
        if self == .unconfirmedStop {
            allowed = [.refresh, .confirmStopped]
            task = AgentTask(requestID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, taskID: "opendive-1-demo",
                             agentID: .openDive, generation: 4, state: .unknown("An approved action may already have happened"),
                             submittedAt: Date(timeIntervalSince1970: 1_800_000_000))
        }
        let message = AgentStateMessage(generation: 4, selected: inputs.selected ?? .manual, choices: choices,
                                        phase: self == .unconfirmedStop ? "Stop unconfirmed" : "Ready",
                                        stopUnconfirmed: self == .unconfirmedStop, task: task, allowed: allowed,
                                        fallbacks: [], micRoute: "Transcribed on this Mac")
        var phone = PhoneAgentState()
        _ = phone.receive(message)
        if self == .offline { phone.connectionLost() }
        return phone
    }
}
