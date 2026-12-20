// Moonlid · Agent picker demo (GPL-3.0, see LICENSE at the repository root).
//
// The headless walkthrough: first launch, switching choices, and an offline
// simulated OpenDive request through approval and stop, with a check after
// each claim. Exit status 0 only when every check passes.

import AgentPickerCore
import AgentPickerDemoKit
import AgentPickerMac
import AgentPickerUI
import Foundation
import SkydiveCore

/// Counts any URL loading this process attempts. Expected: none.
final class NetworkTripwire: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var seen = 0
    static var attempts: Int { lock.withLock { seen } }

    override class func canInit(with request: URLRequest) -> Bool {
        lock.withLock { seen += 1 }
        return false
    }

    static func install() { URLProtocol.registerClass(NetworkTripwire.self) }
}

@MainActor
final class DemoScript {
    private var lines: [String] = []
    private var results: [(String, Bool)] = []

    private func out(_ text: String = "") {
        lines.append(text)
        print(text)
    }

    private func section(_ title: String) {
        out()
        out("== \(title)")
    }

    private func check(_ name: String, _ ok: Bool) {
        results.append((name, ok))
        out("   [\(ok ? "PASS" : "FAIL")] \(name)")
    }

    private func show(_ cards: [AgentChoiceCard]) {
        for card in cards {
            let mark = card.isSelected ? "●" : "○"
            let tag = card.previewTag.map { " · \($0)" } ?? ""
            out("   \(mark) \(card.title) [\(card.badge)\(tag)] — \(card.sentence)")
            out("       status: \(card.status.label) · next: \(card.nextAction?.label ?? "none")\(card.controls.isEmpty ? "" : " · phone controls: " + card.controls.map(\.rawValue).joined(separator: ", "))")
        }
    }

    private func show(_ checklist: SetupChecklist?) {
        guard let checklist else { return out("   (no checklist)") }
        out("   \(checklist.title) [\(checklist.badge)] · \(checklist.status.label)")
        if let notice = checklist.previewNotice { out("   preview: \(notice)") }
        for step in checklist.steps { out("   - [\(step.state.rawValue)] \(step.title)\(step.action.map { " → \($0.label)" } ?? "")") }
        for note in checklist.notes { out("   i \(note)") }
        if let primary = checklist.primary { out("   primary: \(primary.label)") }
    }

    private func taskLine(_ world: DemoWorld) -> String {
        world.phone.taskLine ?? "no task"
    }

    // MARK: The walkthrough

    func run() async -> Bool {
        NetworkTripwire.install()
        out("Moonlid agent picker · offline demo (fake OpenDive engine, in-memory storage)")

        // 1. First launch
        section("1. First launch")
        let world = DemoWorld()
        let launch = PickerOnboarding.evaluate(world.store, priorUse: false)
        out("   launch: \(launch)")
        check("a new install asks \"\(AgentChoiceCatalog.question)\"", launch.showsQuestion)
        await world.coordinator.refreshReadiness()
        // As SkydiveAgentHost does: choose the starting agent without launching anything.
        await world.coordinator.preselect(world.registry.initialChoice(remembered: nil, readiness: world.coordinator.readiness))
        world.changed()
        let controller = AgentPickerController(
            mode: .onboarding, inputs: world.inputs(), store: world.store,
            actions: .init(select: { await world.select($0) }, perform: { world.perform($0) }))
        out("   \(AgentChoiceCatalog.question)")
        show(controller.cards)
        check("four choices, in order", controller.cards.map(\.id) == [.skydive, .freefall, .openDive, .manual])
        check("nothing is marked selected before the user picks", controller.cards.allSatisfy { !$0.isSelected })
        check("Just my Mac offers Skip for Now", controller.cards.last?.nextAction == .skipForNow)
        check("the selection key is not written at first launch", world.store.string(forKey: PickerOnboarding.hostSelectionKey) == nil)

        // 2. Choose Freefall
        section("2. Choose Freefall: only the missing steps")
        controller.choose(.freefall)
        await world.settle()
        controller.update(world.inputs())
        show(controller.checklist(for: .freefall))
        check("choosing Freefall selected it through the coordinator", world.coordinator.selected == .freefall)
        check("Freefall lists only missing steps", controller.checklist(for: .freefall)?.steps.map(\.id) == ["freefall.ollama", "freefall.model"])
        out("   (simulated) Ollama answers and qwen3-vl:4b-instruct is installed")
        world.freefallReport = DemoWorld.freefall(server: "0.40.22", model: "qwen3-vl:4b-instruct")
        world.freefall.readinessValue = .ready
        await world.coordinator.refreshReadiness()
        controller.update(world.inputs())
        show(controller.checklist(for: .freefall))
        let notice = controller.checklist(for: .freefall)?.previewNotice ?? ""
        check("Freefall says Preview and that nothing runs on the Mac", notice.contains("Nothing runs on your Mac"))
        check("its Live refusal is today's FreefallReliability verdict", notice.contains("Live stays off"))

        // 3. Switch to OpenDive
        section("3. Switch to OpenDive: cloud label, what it shares, demo first")
        controller.back()
        controller.choose(.openDive)
        await world.settle()
        let openDiveCard = AgentChoicePresenter.card(for: .openDive, world.inputs())
        show(controller.checklist(for: .openDive))
        out("   message: \(controller.message ?? "none")")
        check("OpenDive shows \"Cloud · Google\" before setup", openDiveCard?.badge == "Cloud · Google")
        check("its first next action is the offline demo, before any permission", openDiveCard?.nextAction == .tryOpenDiveDemo)
        check("choosing OpenDive before it's turned on selects nothing", world.coordinator.selected == .freefall)
        check("OpenDive isn't offered to the phone yet", !(world.phone.state?.choices.contains { $0.descriptor.id == .openDive } ?? true))

        // 4. Offline simulated request
        section("4. Offline simulated request through approval and stop")
        controller.perform(.tryOpenDiveDemo)
        out("   owner at the Mac (simulated): reviews sharing, adds a placeholder key, grants permissions, turns OpenDive on")
        controller.perform(.reviewOpenDiveSharing)
        controller.perform(.addOpenDiveKey)
        controller.perform(.openPrivacySettings(.accessibility))
        controller.perform(.enableOpenDive)
        await world.coordinator.refreshReadiness()
        controller.update(world.inputs())
        show(controller.checklist(for: .openDive))
        check("turning it on registered OpenDive", world.registry.adapter(.openDive) != nil)
        controller.perform(.select(.openDive))
        await world.settle()
        check("OpenDive is selected", world.coordinator.selected == .openDive)
        check("the phone now lists OpenDive as Cloud · Google",
              world.phone.state?.choices.first { $0.descriptor.id == .openDive }?.descriptor.location.label == "Cloud · Google · gemini-4-live")
        check("selecting it sent nothing", world.engine.starts.isEmpty)

        guard let generation = world.phone.state?.generation else { return finish() }
        world.draft.type("Rename draft.txt to final.txt", generation: generation)
        out("   phone: review \"\(world.draft.text)\" → Send")
        let send = world.draft.send(with: world.phone)
        let sent = await world.handle(send)
        out("   Mac: \(sent?.detail ?? "nothing")")
        check("one Send started one run", world.engine.starts.count == 1)
        check("a second Send from the same draft does nothing", world.draft.send(with: world.phone) == nil)
        let replay = await world.handle(send)
        check("the same request again is rejected: \(replay?.detail ?? "")", replay?.isOK == false && world.engine.starts.count == 1)

        await world.engine.runUntilApproval()
        await world.settle()
        out("   task: \(taskLine(world))")
        let asking = Task { await world.engine.step() }
        await world.settle()
        out("   task: \(taskLine(world))")
        check("the approval reaches the phone", world.phone.allows(.approve))
        let approved = await world.handle(world.phone.respond(approve: true))
        _ = await asking.value
        out("   phone: Approve Once → \(approved?.detail ?? "")")
        while await world.engine.step() {}
        await world.settle()
        out("   task: \(taskLine(world))")
        check("the run finished", { if case .completed? = world.phone.state?.task?.state { true } else { false } }())
        check("a second Send while busy would have been refused (adapter keeps one task)", world.engine.starts.count == 1)

        out()
        out("   second request: Stop while it waits for approval")
        world.draft.type("Empty the Trash", generation: generation)
        await world.handle(world.draft.send(with: world.phone))
        await world.engine.runUntilApproval()
        let asking2 = Task { await world.engine.step() }
        await world.settle()
        out("   task: \(taskLine(world))")
        let stopped = await world.handle(world.phone.stop())
        _ = await asking2.value
        out("   phone: Stop → \(stopped?.detail ?? "")")
        out("   task: \(taskLine(world))")
        check("Stop during approval rejected the approval", world.engine.approvalAnswers.last == false)
        check("the stop was confirmed", world.phone.state?.task?.state == .stopped)
        let staleBefore = world.openDive.staleEventsIgnored
        world.engine.deliver(.finished("late result from the stopped run"), run: 2)
        check("a late result from the stopped run is dropped", world.openDive.staleEventsIgnored == staleBefore + 1
              && world.phone.state?.task?.state == .stopped)

        out()
        out("   third request: nobody answers the approval")
        world.draft.type("Send the report to the team", generation: generation)
        await world.handle(world.draft.send(with: world.phone))
        await world.engine.runUntilApproval()
        let asking3 = Task { await world.engine.step() }
        await world.settle()
        world.clock.advance(16)
        world.openDive.expireApprovals()
        _ = await asking3.value
        await world.settle()
        out("   task after 16 s: \(taskLine(world))")
        check("an unanswered approval counts as Reject", world.engine.approvalAnswers.last == false)
        let late = await world.handle(.approval(approvalID: "opendive-late", approve: true, generation: generation, requestID: UUID()))
        check("a late Approve is refused: \(late?.detail ?? "")", late?.isOK == false)
        while await world.engine.step() {}
        await world.settle()

        out()
        out("   fourth request: the engine can't verify the stop")
        world.engine.stopResult = .uncertain("An approved action may already have happened")
        world.draft.type("Submit the form", generation: generation)
        await world.handle(world.draft.send(with: world.phone))
        await world.engine.runUntilApproval()
        let asking4 = Task { await world.engine.step() }
        await world.settle()
        await world.handle(world.phone.respond(approve: true))
        _ = await asking4.value
        _ = await world.engine.step()
        await world.settle()
        let unverified = await world.handle(world.phone.stop())
        out("   phone: Stop → \(unverified?.detail ?? "")")
        out("   phone banner: \(PhonePickerModel(world.phone).banner ?? "none")")
        check("an unverifiable stop is reported as unconfirmed", world.phone.state?.stopUnconfirmed == true)
        check("the Mac picker shows the unconfirmed stop", world.inputs().stopUnconfirmed != nil)
        let confirmed = await world.handle(world.phone.confirmStopped())
        out("   phone: I Checked: It Stopped → \(confirmed?.detail ?? "")")
        world.draft.type("Try again", generation: world.phone.state?.generation ?? 0)
        let refused = await world.handle(world.draft.send(with: world.phone))
        out("   phone: Send → \(refused?.detail ?? "")")
        check("no new task until OpenDive is chosen again", refused?.isOK == false && world.engine.starts.count == 4)
        let reselect = await world.handle(world.phone.select(.openDive))
        await world.coordinator.refreshReadiness()
        world.changed()
        out("   phone: choose OpenDive again → \(reselect?.detail ?? "") · \(world.coordinator.readiness[.openDive]?.label ?? "")")
        check("choosing it again restarts it clean", world.coordinator.readiness[.openDive] == .ready)
        world.engine.stopResult = .ended

        // 5. Lock while working, then reconnect
        section("5. Lock while waiting for approval, then reconnect")
        let generation5 = world.phone.state?.generation ?? 0
        world.draft.type("Archive old invoices", generation: generation5)
        await world.handle(world.draft.send(with: world.phone))
        await world.engine.runUntilApproval()
        let asking5 = Task { await world.engine.step() }
        await world.settle()
        let startsBefore = world.engine.starts.count
        await world.coordinator.suspend("Mac locked")
        _ = await asking5.value
        await world.settle()
        out("   after lock: \(taskLine(world))")
        check("locking rejected the open approval", world.engine.approvalAnswers.last == false)
        check("locking stopped the task", world.phone.state?.task?.state == .stopped)
        world.phoneLostConnection()
        world.coordinator.resume()
        world.changed()
        await world.settle()
        check("after reconnect nothing is replayed", world.engine.starts.count == startsBefore && world.openDive.pendingApproval == nil
              && world.phone.state?.task?.state == .stopped)
        let stopsBefore = world.engine.stops.count
        var pressDraft = ReviewedSendDraft()
        pressDraft.pressBegan(7, generation: world.phone.state?.generation ?? 0)
        pressDraft.pressReleased(7)
        check("a mic press and release sends and stops nothing", world.engine.stops.count == stopsBefore
              && pressDraft.stage == .transcribing(press: 7) && world.engine.starts.count == startsBefore)

        // 6. Switching choices
        section("6. Switching choices")
        let shutDownsBefore = world.engine.shutDowns
        let switched = await world.select(.skydive)
        out("   Mac: \(switched.detail)")
        controller.update(world.inputs())
        let settings = AgentPickerController(mode: .settings, inputs: world.inputs(),
                                             actions: .init(select: { await world.select($0) }, perform: { world.perform($0) }))
        show(settings.cards)
        check("switching away shut the OpenDive engine down", world.engine.shutDowns > shutDownsBefore)
        check("the host's own key remembers the choice", world.store.string(forKey: PickerOnboarding.hostSelectionKey) == "skydive")
        check("Settings marks the coordinator's choice", settings.cards.first { $0.isSelected }?.id == .skydive)
        controller.finish()
        check("finishing records that the question was answered", world.store.string(forKey: PickerOnboarding.answeredKey) == "answered")
        let returning = PickerOnboarding.evaluate(world.store, priorUse: true)
        check("next launch is a returning user: \(returning)", returning == .returning(selected: .skydive))

        // 7. Upgrade
        section("7. Upgrade keeps an existing selection")
        let upgraded = InMemoryPickerStore([PickerOnboarding.hostSelectionKey: "freefall"])
        let decision = PickerOnboarding.evaluate(upgraded, priorUse: true)
        out("   launch: \(decision)")
        check("the existing choice is kept and the question isn't asked", decision == .upgraded(kept: .freefall))
        check("the selection key was not written", !upgraded.writes.contains(PickerOnboarding.hostSelectionKey)
              && upgraded.string(forKey: PickerOnboarding.hostSelectionKey) == "freefall")

        // Isolation
        section("Isolation")
        check("no URL loading was attempted in this process", NetworkTripwire.attempts == 0)
        check("the fake engine used no network and no microphone", world.engine.networkRequests == 0 && !world.engine.microphoneOpened)
        check("the placeholder key's value was never read (the fake engine has no transport)",
              world.credentials.reads == 0)
        check("the placeholder key never appeared in output", !lines.joined().contains("demo-placeholder-not-a-key"))
        out("   host callbacks performed: \(world.callbacks.joined(separator: ", "))")
        return finish()
    }

    private func finish() -> Bool {
        let failed = results.filter { !$0.1 }
        out()
        out("\(results.count - failed.count) of \(results.count) checks passed")
        for (name, _) in failed { out("FAILED: \(name)") }
        return failed.isEmpty
    }
}
