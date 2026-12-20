// Moonlid (GPL-3.0): the agent picker on the Mac. It keeps no selection of
// its own: the agent host's coordinator is the source of truth, and the
// picker's inputs are rebuilt from it and from the live-speech, Talk, Freefall
// and OpenDive settings whenever they change. Showing the picker starts
// nothing: no listener, model, server or provider connection.

import AgentPickerCore
import AgentPickerMac
import AgentPickerUI
import AppKit
import Combine
import SkydiveAgents
import SkydiveCore
import SkydiveMac
import SwiftUI

@MainActor
final class AgentPickerHost: ObservableObject {
    enum Sheet: Identifiable {
        case openDiveSharing, openDiveKey, pairedTest(TalkProfile)

        var id: String {
            switch self {
            case .openDiveSharing: "sharing"
            case .openDiveKey: "key"
            case .pairedTest(let profile): "test.\(profile.id)"
            }
        }
    }

    /// Where an action leads in Settings; the presenting view closes the picker first.
    enum Destination { case system }

    @Published var sheet: Sheet?
    @Published var confirmRemoveKey = false
    /// The last check's or mute's result, in plain words.
    @Published private(set) var note: String?
    @Published private(set) var busy = false

    let host: SkydiveHost
    let controller: AgentPickerController
    var agents: SkydiveAgentHost { host.agents }
    var navigate: (Destination) -> Void = { _ in }
    var close: () -> Void = {}

    private let defaults: UserDefaults
    private var observers: Set<AnyCancellable> = []
    private var ticker: Timer?

    init(host: SkydiveHost, mode: PickerFlow.Mode, defaults: UserDefaults = .standard) {
        self.host = host
        self.defaults = defaults
        let box = Weak<AgentPickerHost>()
        let select: @MainActor (AgentID) async -> AgentCoordinator.Outcome = { id in
            guard let picker = box.value else { return .rejected("The picker closed") }
            return await picker.select(id)
        }
        let perform: @MainActor (ChoiceAction) -> Void = { action in box.value?.perform(action) }
        let finish: @MainActor () -> Void = { box.value?.close() }
        let close: @MainActor () -> Void = { box.value?.close() }
        let leave: (@MainActor () -> Void)? = mode == .onboarding ? close : nil
        controller = AgentPickerController(
            mode: mode, inputs: Self.inputs(host: host), store: UserDefaultsPickerStore(defaults),
            actions: .init(select: select, perform: perform, finish: finish, leave: leave))
        box.value = self
        // Rebuilt on every change of the agent host or the live-speech/Talk host.
        host.agents.objectWillChange.merge(with: host.objectWillChange)
            .debounce(for: .milliseconds(150), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &observers)
    }

    /// While the picker is open: re-read what can change outside Moonlid (ChatGPT
    /// running, Skydive's microphone, permissions). Core Audio and process lists only.
    func appeared() {
        refresh()
        Task { await agents.refresh() }
        ticker?.invalidate()
        ticker = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    func disappeared() {
        ticker?.invalidate()
        ticker = nil
    }

    func refresh() { controller.update(Self.inputs(host: host)) }

    // MARK: Inputs

    static func inputs(host: SkydiveHost) -> PickerInputs {
        let agents = host.agents
        let coordinator = agents.coordinator
        let accessibility = AXIsProcessTrusted()
        var missing: [PrivacyPermission] = []
        if !accessibility { missing.append(.accessibility) }
        if !CGPreflightScreenCaptureAccess() { missing.append(.screenRecording) }
        let stopUnconfirmed: String? = if case .stopUnconfirmed(let why, _) = coordinator.phase { why } else { nil }
        let chatGPTInstalled = SkydiveAgentHost.chatGPTBundleIDs.contains {
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil
        }
        return PickerInputs(
            selected: coordinator.selected,
            registered: agents.registry.descriptors,
            readiness: coordinator.readiness,
            skydive: SkydiveSetupReport(chatGPTInstalled: chatGPTInstalled, ownerConfirmed: agents.skydiveConfirmed,
                                        voice: host.skydiveVoiceReport(accessibility: accessibility)),
            freefall: freefallReport(agents),
            openDive: OpenDiveSetupReport(
                availability: agents.openDiveAvailability, enabledOnMac: agents.openDive.enabled,
                sharingAccepted: agents.openDive.consent?.covers(model: OpenDiveBuild.model, scope: agents.openDive.shareScope) == true,
                hasKey: agents.openDiveHasKey, missingPermissions: missing, demoTried: agents.openDiveDemoTried,
                readiness: coordinator.readiness[.openDive], model: OpenDiveBuild.model),
            stopUnconfirmed: stopUnconfirmed)
    }

    private static func freefallReport(_ agents: SkydiveAgentHost) -> FreefallSetupReport {
        let installation = agents.freefallInstallation
        let origin: FreefallSetupReport.Runtime = installation?.origin == "Development checkout" ? .checkout : .builtIn
        let models = agents.installedModels.map { FreefallModelFact($0, capabilities: agents.modelCapabilities[$0.name] ?? []) }
        return FreefallSetupReporter.report(
            origin: origin, installationProblems: installation?.problems(), serverVersion: agents.serverVersion,
            managedRunning: agents.managedRunning, settings: agents.freefall, models: models,
            readiness: agents.coordinator.readiness[.freefall] ?? .checking)
    }

    // MARK: Actions

    /// Through the coordinator only. The first explicit answer is remembered, so Getting Started stops asking.
    private func select(_ id: AgentID) async -> AgentCoordinator.Outcome {
        let outcome = await agents.coordinator.select(id)
        if outcome.isOK, defaults.string(forKey: SkydiveAgentHost.selectedKey) == nil {
            defaults.set(agents.coordinator.selected.rawValue, forKey: SkydiveAgentHost.selectedKey)
        }
        refresh()
        return outcome
    }

    func perform(_ action: ChoiceAction) {
        note = nil
        switch action {
        case .openSkydive:
            // Brings ChatGPT forward. Never its launch shortcut, never its voice.
            // ChatGPT hosts Skydive: open it, never Skydive's own app directly (and never its voice).
            if let url = SkydiveApp.chatGPTBundleIDs.sorted().lazy
                .compactMap({ NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }).first {
                NSWorkspace.shared.openApplication(at: url, configuration: .init())
            }
        case .testTalk:
            let profile = host.skydiveTalkProfile ?? host.setUpSkydiveTalk()
            sheet = .pairedTest(profile)
        case .getBlackHole:
            if let url = URL(string: "https://existential.audio/blackhole/") { NSWorkspace.shared.open(url) }
        case .openVoiceSettings, .openFreefallSettings, .addAgentProfile:
            navigate(.system)
        case .addSkydiveTalk:
            host.setUpSkydiveTalk()
            note = "Skydive's ⌘D toggle is saved. Test it once with Skydive's panel in front; until then Talk sends audio only."
        case .checkSkydiveMic:
            note = host.checkSkydiveMic()
        case .muteSkydiveOnce:
            guard !busy else { return }
            busy = true
            Task {
                note = await host.muteSkydiveOnce()
                busy = false
                refresh()
            }
        case .openPrivacySettings(let permission):
            PermissionMonitor.openPrivacyPane(permission == .accessibility ? "Privacy_Accessibility" : "Privacy_ScreenCapture")
        case .tryOpenDiveDemo:
            agents.noteOpenDiveDemoTried()
            controller.show(.openDiveDemo)
        case .reviewOpenDiveSharing:
            sheet = .openDiveSharing
        case .addOpenDiveKey:
            sheet = .openDiveKey
        case .removeOpenDiveKey:
            confirmRemoveKey = true
        case .enableOpenDive:
            Task { await agents.enableOpenDive() }
        case .openApp(let id):
            Task { _ = await agents.handle(.openApp(agent: id, generation: agents.coordinator.generation, requestID: UUID()),
                                           mayControl: true) }
        case .addApp:
            agents.addApp()
        case .confirmStopped:
            Task { await agents.confirmStopped() }
        case .refresh:
            Task { await agents.refresh() }
        case .select, .showSetup, .skipForNow:
            break // the controller handles these
        }
        refresh()
    }

    func removeKey() {
        Task {
            await agents.removeOpenDiveKey()
            note = agents.openDiveHasKey ? nil : "The Gemini key was removed from this Mac."
        }
    }
}

private final class Weak<T: AnyObject> {
    weak var value: T?
}
