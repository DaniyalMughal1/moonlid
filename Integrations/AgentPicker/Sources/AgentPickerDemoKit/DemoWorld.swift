// Moonlid · Agent picker demo (GPL-3.0, see LICENSE at the repository root).
//
// A fully offline stand-in for the Mac host. The registry and coordinator
// are SkydiveCore's real ones; every agent behind them is harmless:
// Skydive's real adapter with fixed answers, a Freefall fixture that never
// launches anything, and the OpenDive adapter on the scripted fake engine.
// Storage is in memory. No key, permission, microphone or network is used.

import AgentPickerCore
import AgentPickerMac
import AgentPickerUI
import Foundation
import SwiftUI
import SkydiveAgents
import SkydiveCore

/// A clock the demo moves by hand (approval expiry).
@MainActor
package final class DemoClock {
    package var now = Date(timeIntervalSince1970: 1_800_000_000)
    package func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
}

/// Freefall's descriptor and readiness, without its runtime: selecting it starts nothing.
@MainActor
package final class DemoFreefallAgent: AgentAdapter {
    package var readinessValue: AgentReadiness
    package init(readiness: AgentReadiness) { readinessValue = readiness }

    package var descriptor: AgentDescriptor {
        AgentDescriptor(id: .freefall, label: "Freefall", kind: .freefall, location: .thisMac,
                        capabilities: [.submitText, .status, .stop, .voiceText, .approvals], mode: "Dry run")
    }

    package func readiness() async -> AgentReadiness { readinessValue }

    package func submit(text: String, requestID: UUID) async throws -> String? {
        throw AgentError.unsupported("The demo doesn't run Freefall")
    }
}

@MainActor
package final class SettingsBox {
    package var value = OpenDiveSettings()
}

@MainActor
package final class DemoWorld: ObservableObject {
    package let store: InMemoryPickerStore
    package let clock = DemoClock()
    package let credentials = InMemoryCredentialSource()
    package let engine = ScriptedOpenDiveEngine()
    package let registry: AgentRegistry
    package let coordinator: AgentCoordinator
    package let openDive: OpenDiveAgent
    package let freefall: DemoFreefallAgent

    /// Read by the adapter on every check, so changes apply at once.
    private let settingsBox = SettingsBox()
    package var openDiveSettings: OpenDiveSettings {
        get { settingsBox.value }
        set { settingsBox.value = newValue }
    }
    package var skydiveConfirmed = false
    package var demoTried = false
    package var fakePermissionsGranted = false
    package var freefallReport: FreefallSetupReport
    package private(set) var phone = PhoneAgentState()
    package var draft = ReviewedSendDraft()
    @Published package private(set) var revision = 0
    /// What the host would have done for callbacks (Open Skydive, Test Talk…).
    package private(set) var callbacks: [String] = []

    /// The digest Ollama would report for the installed model (simulated; Freefall's
    /// verdict below is computed by FreefallReliability from it at run time).
    package static let simulatedDigest = "84f7ed8042fa7cdbd902f7dcb7d0370e032095047cc3244179f263b77b5bc318"

    package init(storeValues: [String: String] = [:]) {
        store = InMemoryPickerStore(storeValues)
        freefallReport = Self.freefall(server: nil, model: nil)
        freefall = DemoFreefallAgent(readiness: .needsSetup("Needs model"))
        let store = self.store
        let clock = self.clock
        registry = AgentRegistry([ManualDesktopAgent()])
        coordinator = AgentCoordinator(
            registry: registry, initial: .manual,
            // The host's remember hook writes its own key, as SkydiveAgentHost does.
            hooks: .init(remember: { id in store.set(id.rawValue, forKey: PickerOnboarding.hostSelectionKey) }),
            now: { MainActor.assumeIsolated { clock.now } },
            sleep: { _ in await Task.yield() })
        coordinator.stopTimeout = .milliseconds(20)
        coordinator.pollInterval = .milliseconds(10)

        let box = settingsBox
        openDive = OpenDiveAgent(engine: engine, environment: .init(
            settings: { box.value }, credentials: credentials,
            target: { OpenDiveTarget(bundleID: "com.apple.finder", pid: 0, displayID: 1) },
            now: { clock.now },
            // Approvals expire only when the demo moves the clock.
            sleep: { _ in try? await Task.sleep(for: .seconds(3600)) }))
        openDive.onChange = { [weak self] in self?.changed() }
        try? registry.register(SkydiveAgent(appInstalled: { true },
                                            ownerConfirmed: { [weak self] in self?.skydiveConfirmed ?? false }))
        try? registry.register(freefall)
        coordinator.onChange = { [weak self] in self?.changed() }
    }

    package static func freefall(server: String?, model: String?) -> FreefallSetupReport {
        var settings = FreefallSettings()
        if let model { settings.choose(.local(model: model)) }
        let facts = model.map { [FreefallModelFact(name: $0, digest: simulatedDigest, hasLocalWeights: true, capabilities: ["completion", "vision"])] } ?? []
        let readiness: AgentReadiness = server == nil || model == nil ? .needsSetup("Needs model") : .ready
        return FreefallSetupReporter.report(origin: .builtIn, installationProblems: [], serverVersion: server, managedRunning: false,
                                            settings: settings, models: facts, readiness: readiness)
    }

    // MARK: Host state for the picker

    package func inputs() -> PickerInputs {
        PickerInputs(
            selected: coordinator.selected,
            registered: registry.descriptors,
            readiness: coordinator.readiness,
            skydive: SkydiveSetupReport(chatGPTInstalled: true, ownerConfirmed: skydiveConfirmed),
            freefall: freefallReport,
            openDive: OpenDiveSetupReport(
                availability: .available, enabledOnMac: openDiveSettings.enabled,
                sharingAccepted: openDiveSettings.consent != nil, hasKey: credentials.hasCredential,
                missingPermissions: fakePermissionsGranted ? [] : PrivacyPermission.allCases, demoTried: demoTried,
                readiness: registry.adapter(.openDive) == nil ? nil : coordinator.readiness[.openDive], model: engine.model),
            stopUnconfirmed: {
                if case .stopUnconfirmed(let why, _) = coordinator.phase { return why }
                return nil
            }())
    }

    /// The phone lost the Mac (its last state goes stale; nothing is resent on its own).
    package func phoneLostConnection() { phone.connectionLost() }

    package func changed() {
        _ = phone.receive(coordinator.stateMessage(micRoute: MicRoutePolicy.route(
            selected: coordinator.selectedDescriptor, peerKnowsAgents: true, suspended: coordinator.isSuspended)))
        revision += 1
    }

    // MARK: Host callbacks

    package func perform(_ action: ChoiceAction) {
        callbacks.append(action.label)
        switch action {
        case .tryOpenDiveDemo: demoTried = true
        case .openSkydive: skydiveConfirmed = true
        case .reviewOpenDiveSharing: acceptSharing()
        case .addOpenDiveKey: addDemoKey()
        case .openPrivacySettings: fakePermissionsGranted = true
        case .enableOpenDive: enableOpenDive()
        default: break
        }
        Task { await coordinator.refreshReadiness() }
        changed()
    }

    package func acceptSharing() {
        openDiveSettings.consent = OpenDiveConsent(model: engine.model, scope: .startingAppAndDisplay, acceptedAt: clock.now)
    }

    package func addDemoKey() {
        // A placeholder, not a key. It never leaves this process.
        credentials.set(OpenDiveCredential("demo-placeholder-not-a-key"))
    }

    @discardableResult
    package func enableOpenDive() -> OpenDiveRegistration.Result {
        openDiveSettings.enabled = true
        let result = OpenDiveRegistration.registerIfEnabled(openDive, in: registry, settings: openDiveSettings)
        changed()
        return result
    }

    package func select(_ id: AgentID) async -> AgentCoordinator.Outcome {
        let outcome = await coordinator.select(id)
        await coordinator.refreshReadiness()
        changed()
        return outcome
    }

    /// One phone command, as SkydiveAgentHost.handle would take it (control allowed).
    @discardableResult
    package func handle(_ command: AgentCommand?) async -> AgentCoordinator.Outcome? {
        guard let command else { return nil }
        let outcome: AgentCoordinator.Outcome? = switch command {
        case .select(let agent, let seen, let request):
            await coordinator.select(agent, seenGeneration: seen, requestID: request)
        case .submit(let agent, let text, let generation, let request):
            await coordinator.submit(text: text, requestID: request, generation: generation, agent: agent)
        case .stop(_, let taskID, let generation, let request):
            await coordinator.stop(generation: generation, taskID: taskID, requestID: request)
        case .confirmStopped(let generation, let request):
            await coordinator.confirmStopped(seenGeneration: generation, requestID: request)
        case .approval(let id, let approve, let generation, let request):
            await coordinator.respond(toApproval: id, approve: approve, generation: generation, requestID: request)
        case .openApp, .refresh:
            nil
        }
        await coordinator.refreshStatus()
        changed()
        return outcome
    }

    /// Lets the adapter register an approval the engine just asked for.
    package func settle() async {
        for _ in 0..<20 { await Task.yield() }
        await coordinator.refreshStatus()
        changed()
    }
}
