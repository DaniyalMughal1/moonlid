// Moonlid · Agent picker, Mac side (GPL-3.0, see LICENSE at the repository root).
//
// Builds the picker's reports from what SkydiveAgents already knows, and
// registers OpenDive only after the owner turned it on. Freefall's runtime,
// model server, model choice, Dry-run/Live rule and reliability verdict are
// used as they are: nothing here changes the pinned runtime, the threshold
// or the held-out records.

import Foundation
import SkydiveAgents
import SkydiveCore
import AgentPickerCore

/// One installed model as the picker needs it. `LocalModel` has no public
/// initializer, so tests and the demo build this directly; the host maps its
/// models with `init(_:capabilities:)`.
public struct FreefallModelFact: Equatable, Sendable {
    public var name: String
    public var digest: String
    public var hasLocalWeights: Bool
    public var capabilities: [String]

    public init(name: String, digest: String, hasLocalWeights: Bool, capabilities: [String]) {
        self.name = name
        self.digest = digest
        self.hasLocalWeights = hasLocalWeights
        self.capabilities = capabilities
    }

    public init(_ model: LocalModel, capabilities: [String]) {
        self.init(name: model.name, digest: model.digest, hasLocalWeights: model.hasLocalWeights, capabilities: capabilities)
    }
}

public enum FreefallSetupReporter {
    /// `installationProblems`: nil when no runtime is configured at all, else
    /// `FreefallInstallation.problems()` (empty when it's usable).
    public static func report(origin: FreefallSetupReport.Runtime, installationProblems: [String]?,
                              serverVersion: String?, managedRunning: Bool, settings: FreefallSettings,
                              models: [FreefallModelFact], readiness: AgentReadiness) -> FreefallSetupReport {
        let runtime: FreefallSetupReport.Runtime = switch installationProblems {
        case nil: .missing("Freefall isn't included in this build")
        case let problems? where !problems.isEmpty: .missing(problems[0])
        default: origin
        }

        let server: FreefallSetupReport.Server =
            if settings.server == .managed, !managedRunning { .managedStopped }
            else if let serverVersion { .running(version: serverVersion) }
            else { .notFound }

        var digest: String?
        let model: FreefallSetupReport.Model
        switch settings.planner {
        case nil, .cloud?:
            // Cloud planners aren't offered for Freefall; treat as no model chosen.
            model = .none
        case .demo?:
            model = .demo
        case .local(let name)?:
            let fact = models.first { $0.name == name && $0.hasLocalWeights }
            digest = fact?.digest
            model = .chosen(name: name, installed: fact != nil,
                            vision: fact.map { $0.capabilities.contains("vision") } ?? true)
        }

        // The current verdict for these exact weights, from Moonlid's own rule.
        let verdict = FreefallReliability.verdict(for: settings.planner, digest: digest)
        return FreefallSetupReport(runtime: runtime, server: server, model: model, readiness: readiness,
                                   liveRefusal: verdict.reason, mode: settings.mode == .live ? .live : .dryRun)
    }
}

#if os(macOS)
public enum OpenDiveRegistration {
    public enum Result: Equatable, Sendable {
        case registered
        case alreadyRegistered
        case off
        case conflict(String)
    }

    /// Registers the adapter only when the owner turned OpenDive on. Turning it
    /// off is the host's job: revoke the adapter, select another agent, then unregister.
    @MainActor
    public static func registerIfEnabled(_ adapter: OpenDiveAgent, in registry: AgentRegistry, settings: OpenDiveSettings) -> Result {
        guard settings.enabled else { return .off }
        if let existing = registry.adapter(.openDive) {
            return existing === adapter ? .alreadyRegistered : .conflict("Another agent already uses the id \(AgentID.openDive)")
        }
        do {
            try registry.register(adapter)
            return .registered
        } catch {
            return .conflict(error.localizedDescription)
        }
    }
}
#endif
