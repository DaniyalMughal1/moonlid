import AgentPickerCore
import AgentPickerMac
import Foundation
import SkydiveCore
import Testing

@MainActor
final class Box<Value> {
    var value: Value
    init(_ value: Value) { self.value = value }
}

/// SkydiveCore's real registry and coordinator, with OpenDive on the scripted
/// engine behind them. In-memory settings and key; a clock the test moves.
@MainActor
final class Harness {
    static let placeholder = "test-placeholder-not-a-key"
    static let finder = OpenDiveTarget(bundleID: "com.apple.finder", pid: 42, displayID: 1)

    let settings = Box(OpenDiveSettings())
    let target = Box<OpenDiveTarget?>(Harness.finder)
    let clock = Box(Date(timeIntervalSince1970: 1_800_000_000))
    let credentials = InMemoryCredentialSource()
    let engine: ScriptedOpenDiveEngine
    let registry = AgentRegistry([ManualDesktopAgent()])
    let coordinator: AgentCoordinator
    let adapter: OpenDiveAgent
    let remembered = Box<[AgentID]>([])
    let micStops = Box(0)

    /// `realTime`: the approval timer uses real sleeps and the real clock.
    init(script: [ScriptedOpenDiveEngine.Step] = ScriptedOpenDiveEngine.demoScript, realTime: Bool = false) {
        engine = ScriptedOpenDiveEngine(script: script)
        let clock = self.clock, remembered = self.remembered, micStops = self.micStops
        coordinator = AgentCoordinator(
            registry: registry, initial: .manual,
            hooks: .init(stopMicrophone: { micStops.value += 1 }, remember: { remembered.value.append($0) }),
            now: { MainActor.assumeIsolated { realTime ? Date() : clock.value } },
            sleep: { _ in await Task.yield() })
        coordinator.stopTimeout = .milliseconds(20)
        coordinator.pollInterval = .milliseconds(10)
        let settings = self.settings, target = self.target
        let approvalSleep: @Sendable (Duration) async -> Void = realTime
            ? { @Sendable wait in try? await Task.sleep(for: wait) }
            : { @Sendable _ in try? await Task.sleep(for: .seconds(3600)) }
        adapter = OpenDiveAgent(engine: engine, environment: .init(
            settings: { settings.value }, credentials: credentials, target: { target.value },
            now: { realTime ? Date() : clock.value }, sleep: approvalSleep))
    }

    // MARK: Setup at the Mac

    func agree() {
        settings.value.consent = OpenDiveConsent(model: engine.model, scope: settings.value.shareScope, acceptedAt: clock.value)
    }

    /// Everything the owner does at the Mac, then registration.
    @discardableResult
    func turnOn() -> OpenDiveRegistration.Result {
        agree()
        credentials.set(OpenDiveCredential(Self.placeholder))
        settings.value.enabled = true
        return OpenDiveRegistration.registerIfEnabled(adapter, in: registry, settings: settings.value)
    }

    func ready() async {
        turnOn()
        let outcome = await coordinator.select(.openDive)
        #expect(outcome.isOK, "\(outcome)")
        await coordinator.refreshReadiness()
    }

    // MARK: Work

    @discardableResult
    func submit(_ text: String = "Rename draft.txt to final.txt", id: UUID = UUID()) async -> AgentCoordinator.Outcome {
        await coordinator.submit(text: text, requestID: id, generation: coordinator.generation, agent: .openDive)
    }

    /// Submits and plays the engine up to its approval request, which then waits.
    func runToApproval() async -> Task<Void, Never> {
        let sent = await submit()
        #expect(sent.isOK, "\(sent)")
        await engine.runUntilApproval()
        let engine = self.engine
        let asking = Task { @MainActor in _ = await engine.step() }
        await settle()
        #expect(adapter.pendingApproval != nil)
        return asking
    }

    func settle() async {
        for _ in 0..<50 { await Task.yield() }
        await coordinator.refreshStatus()
    }

    var state: AgentTaskState? { coordinator.task?.state }

    var approvalID: String? {
        if case .awaitingApproval(let approval)? = coordinator.task?.state { approval.id } else { nil }
    }

    @discardableResult
    func respond(_ approve: Bool) async -> AgentCoordinator.Outcome {
        await coordinator.respond(toApproval: approvalID ?? "none", approve: approve,
                                  generation: coordinator.generation, requestID: UUID())
    }

    func advance(_ seconds: TimeInterval) { clock.value = clock.value.addingTimeInterval(seconds) }

    var phoneMessage: AgentStateMessage {
        coordinator.stateMessage(micRoute: MicRoutePolicy.route(selected: coordinator.selectedDescriptor,
                                                                peerKnowsAgents: true, suspended: coordinator.isSuspended))
    }
}

/// An owner-approved ordinary app: it declares Open and nothing else.
@MainActor
final class OpenOnlyApp: AgentAdapter {
    let id: AgentID
    init(_ id: AgentID = "app.notes") { self.id = id }
    var descriptor: AgentDescriptor {
        AgentDescriptor(id: id, label: "Notes", kind: .appProfile, location: .macApp("Notes"), capabilities: [.openApp])
    }
    func readiness() async -> AgentReadiness { .ready }
}

/// Counts URL loading anywhere in the test process. Expected: none.
final class URLTripwire: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var seen = 0
    static var attempts: Int { lock.withLock { seen } }

    override class func canInit(with request: URLRequest) -> Bool {
        lock.withLock { seen += 1 }
        return false
    }
}
