import AgentPickerCore
import AgentPickerMac
import Foundation
import SkydiveCore
import Testing

@Suite("OpenDive: setup, consent and the descriptor")
@MainActor
struct OpenDiveSetupGateTests {
    @Test func readinessFollowsEachStepAndNeverReadsTheKey() async {
        let h = Harness()
        #expect(await h.adapter.readiness() == .needsSetup("Turn on OpenDive on the Mac"))
        h.settings.value.enabled = true
        #expect(await h.adapter.readiness() == .needsSetup("Review what OpenDive shares, on the Mac"))
        // Consent covers one model and one scope.
        h.settings.value.consent = OpenDiveConsent(model: "another-model", scope: .startingAppAndDisplay, acceptedAt: h.clock.value)
        #expect(await h.adapter.readiness() == .needsSetup("Review what OpenDive shares, on the Mac"))
        h.agree()
        h.settings.value.shareScope = .startingDisplay
        #expect(await h.adapter.readiness() == .needsSetup("Review what OpenDive shares, on the Mac"), "wider sharing needs a new agreement")
        h.settings.value.shareScope = .startingAppAndDisplay
        #expect(await h.adapter.readiness() == .needsSetup("Add a Gemini API key on the Mac"))
        h.credentials.set(OpenDiveCredential(Harness.placeholder))
        h.engine.blockerList = ["Turn off OpenDive's debug logging first"]
        #expect(await h.adapter.readiness() == .needsFix("Turn off OpenDive's debug logging first"))
        h.engine.blockerList = []
        #expect(await h.adapter.readiness() == .ready)
        #expect(h.credentials.reads == 0)
        #expect(h.engine.starts.isEmpty)
    }

    @Test func nothingRegistersOrActivatesUntilTurnedOnAtTheMac() async {
        let h = Harness()
        #expect(OpenDiveRegistration.registerIfEnabled(h.adapter, in: h.registry, settings: h.settings.value) == .off)
        #expect(h.registry.adapter(.openDive) == nil)
        await #expect(throws: AgentError.self) { try await h.adapter.activate() }
        #expect(h.phoneMessage.choices.allSatisfy { $0.descriptor.id != .openDive }, "the phone isn't offered it")

        #expect(h.turnOn() == .registered)
        #expect(OpenDiveRegistration.registerIfEnabled(h.adapter, in: h.registry, settings: h.settings.value) == .alreadyRegistered)
        #expect(h.phoneMessage.choices.contains { $0.descriptor.id == .openDive })
        #expect(h.engine.starts.isEmpty, "turning it on sends nothing")
    }

    @Test func anotherAgentHoldingTheIDIsAConflict() {
        let h = Harness()
        try? h.registry.register(OpenOnlyApp(.openDive))
        h.agree()
        h.settings.value.enabled = true
        if case .conflict = OpenDiveRegistration.registerIfEnabled(h.adapter, in: h.registry, settings: h.settings.value) {} else {
            Issue.record("expected a conflict")
        }
        #expect(h.registry.adapter(.openDive) !== h.adapter)
    }

    @Test func descriptorIsAccurate() {
        let h = Harness()
        let descriptor = h.adapter.descriptor
        #expect(descriptor.id == .openDive)
        #expect(descriptor.id.isWellFormed)
        #expect(descriptor.kind == .adapter)
        #expect(descriptor.location.label == "Cloud · Google · gemini-4-live")
        #expect(descriptor.capabilities == [.submitText, .status, .stop, .approvals])
        // Talk only through Moonlid's own transcription and review, once offered; never a virtual mic.
        h.settings.value.offersTalk = true
        #expect(h.adapter.descriptor.capabilities == [.submitText, .status, .stop, .approvals, .voiceText])
        #expect(!h.adapter.descriptor.capabilities.contains(.voiceVirtualMic))
    }

    @Test func revokedConsentFailsClosedMidTask() async {
        let h = Harness()
        await h.ready()
        let asking = await h.runToApproval()
        // The owner withdraws consent at the Mac while an approval waits.
        h.settings.value.consent = nil
        let approval = h.adapter.pendingApproval!
        let task = h.coordinator.task!
        await #expect(throws: AgentError.self) { try await h.adapter.respond(to: approval, of: task, approve: true) }
        await asking.value
        #expect(h.engine.approvalAnswers == [false], "nothing was approved")

        await h.adapter.revoke("Consent withdrawn on the Mac")
        #expect(await h.adapter.readiness() == .needsSetup("Consent withdrawn on the Mac"))
        #expect(h.engine.shutDowns >= 1)
        #expect(h.engine.stops == [1])
        let refused = await h.submit()
        #expect(!refused.isOK)
        #expect(h.engine.starts.count == 1)
    }
}

@Suite("OpenDive: sending a reviewed task")
@MainActor
struct OpenDiveSendTests {
    @Test func aMissingKeyFailsClosed() async {
        let h = Harness()
        h.agree()
        h.settings.value.enabled = true
        _ = OpenDiveRegistration.registerIfEnabled(h.adapter, in: h.registry, settings: h.settings.value)
        _ = await h.coordinator.select(.openDive)
        let outcome = await h.submit()
        #expect(outcome == .rejected("Add a Gemini API key on the Mac"))
        await #expect(throws: AgentError.notReady("Add a Gemini API key on the Mac")) {
            _ = try await h.adapter.submit(text: "x", requestID: UUID())
        }
        #expect(h.engine.starts.isEmpty)
        #expect(h.credentials.reads == 0)
    }

    @Test func anUnconfirmedTargetFailsClosed() async {
        let h = Harness()
        await h.ready()
        h.target.value = nil
        let outcome = await h.submit()
        #expect(!outcome.isOK)
        #expect(outcome.detail.contains("couldn't confirm which app and display"))
        #expect(h.engine.starts.isEmpty)
    }

    @Test func startsOnceWithTheReviewedTextAndTarget() async {
        let h = Harness()
        await h.ready()
        let id = UUID()
        let first = await h.submit("  Rename draft.txt  ", id: id)
        #expect(first == .ok("Sent to OpenDive"))
        #expect(h.engine.starts.map(\.task) == ["Rename draft.txt"])
        #expect(h.engine.starts.first?.target == Harness.finder)
        #expect(h.coordinator.task?.taskID?.hasPrefix("opendive-1-") == true)

        // The same request again, at the coordinator and at the adapter.
        #expect(await h.submit(id: id) == .rejected("Already received. Nothing was sent again."))
        await #expect(throws: AgentError.self) { _ = try await h.adapter.submit(text: "again", requestID: id) }
        // A second task while the first runs.
        let second = await h.submit("Something else")
        #expect(!second.isOK)
        await #expect(throws: AgentError.self) { _ = try await h.adapter.submit(text: "x", requestID: UUID()) }
        #expect(h.engine.starts.count == 1)
    }

    @Test func aFailedStartIsReportedAndNeverRetried() async {
        let h = Harness()
        await h.ready()
        h.engine.startError = AgentError.transport("The connection couldn't be created")
        let outcome = await h.submit()
        #expect(!outcome.isOK)
        if case .failed? = h.state {} else { Issue.record("expected a failed task, got \(String(describing: h.state))") }
        #expect(h.engine.starts.isEmpty)
        h.engine.startError = nil
        for _ in 0..<5 { await Task.yield() }
        #expect(h.engine.starts.isEmpty, "nothing retries on its own")
        #expect(await h.submit().isOK)
        #expect(h.engine.starts.count == 1)
    }

    @Test func unusableTextIsRefused() async {
        let h = Harness()
        await h.ready()
        await #expect(throws: AgentError.self) { _ = try await h.adapter.submit(text: "   ", requestID: UUID()) }
        let long = String(repeating: "a", count: OpenDiveAgent.maxTaskLength + 1)
        await #expect(throws: AgentError.self) { _ = try await h.adapter.submit(text: long, requestID: UUID()) }
        #expect(h.engine.starts.isEmpty)
    }
}

@Suite("OpenDive: approvals")
@MainActor
struct OpenDiveApprovalTests {
    @Test func approveOnceThenFinish() async {
        let h = Harness()
        await h.ready()
        let asking = await h.runToApproval()
        let approvalID = h.approvalID
        #expect(approvalID?.hasPrefix(h.coordinator.task!.taskID! + "-a") == true)
        #expect(h.phoneMessage.allowed.contains(.approve))
        #expect(await h.respond(true) == .ok("Approved"))
        await asking.value
        #expect(h.engine.approvalAnswers == [true])
        await h.engine.step()
        await h.engine.step()
        await h.settle()
        #expect(h.state == .completed("Renamed draft.txt to final.txt (simulated)"))
        // One-shot: answering the same approval again does nothing.
        let again = await h.coordinator.respond(toApproval: approvalID!, approve: true, generation: h.coordinator.generation,
                                                requestID: UUID())
        #expect(!again.isOK)
        #expect(h.engine.approvalAnswers == [true])
    }

    @Test func rejectIsPassedOn() async {
        let h = Harness()
        await h.ready()
        let asking = await h.runToApproval()
        #expect(await h.respond(false) == .ok("Rejected"))
        await asking.value
        #expect(h.engine.approvalAnswers == [false])
        #expect(h.state == .running("Not approved"))
    }

    @Test func noAnswerInTimeCountsAsReject() async {
        let h = Harness()
        await h.ready()
        let asking = await h.runToApproval()
        let approval = h.adapter.pendingApproval!
        let task = h.coordinator.task!
        h.advance(16)
        h.adapter.expireApprovals()
        await asking.value
        #expect(h.engine.approvalAnswers == [false])
        await #expect(throws: AgentError.self) { try await h.adapter.respond(to: approval, of: task, approve: true) }
        #expect(!(await h.coordinator.respond(toApproval: approval.id, approve: true, generation: h.coordinator.generation,
                                              requestID: UUID())).isOK)
        #expect(h.engine.approvalAnswers == [false])
    }

    @Test func theApprovalTimerRejectsOnItsOwn() async {
        let h = Harness(realTime: true)
        h.adapter.maxApprovalWait = .milliseconds(30)
        await h.ready()
        let asking = await h.runToApproval()
        // Nobody answers.
        await asking.value
        #expect(h.adapter.pendingApproval == nil)
        #expect(h.engine.approvalAnswers == [false])
    }

    @Test func theEngineCannotAskForMoreThanTheCap() async {
        let h = Harness(script: [.phase(.acting), .approval(summary: "Finder · Press Return", timeout: .seconds(600))])
        await h.ready()
        let asking = await h.runToApproval()
        let approval = h.adapter.pendingApproval!
        #expect(approval.expiresAt == h.clock.value.addingTimeInterval(60))
        await h.respond(false)
        await asking.value
    }

    @Test func oneApprovalAtATimeAndNoneForOtherRuns() async {
        let h = Harness()
        await h.ready()
        let asking = await h.runToApproval()
        let first = h.adapter.pendingApproval
        #expect(await h.engine.ask(run: 1) == false, "a second request while one waits")
        #expect(h.adapter.pendingApproval == first)
        let ignored = h.adapter.staleEventsIgnored
        #expect(await h.engine.ask(run: 99) == false)
        #expect(h.adapter.staleEventsIgnored == ignored + 1)
        await h.respond(false)
        await asking.value
    }
}

@Suite("OpenDive: stop, lock, disconnect and stale results")
@MainActor
struct OpenDiveStopTests {
    @Test func stopDuringApprovalRejectsItAndDropsLateResults() async {
        let h = Harness()
        await h.ready()
        let asking = await h.runToApproval()
        let approvalID = h.approvalID!
        #expect(await h.coordinator.stop(generation: h.coordinator.generation) == .ok("Stopped"))
        await asking.value
        #expect(h.engine.stops == [1])
        #expect(h.state == .stopped)
        let ignored = h.adapter.staleEventsIgnored
        h.engine.deliver(.finished("Late result"), run: 1)
        h.engine.deliver(.acting, run: 1)
        await h.settle()
        #expect(h.state == .stopped)
        #expect(h.adapter.staleEventsIgnored == ignored + 2)
        let late = await h.coordinator.respond(toApproval: approvalID, approve: true, generation: h.coordinator.generation,
                                               requestID: UUID())
        #expect(!late.isOK)
        #expect(h.engine.approvalAnswers == [false])
    }

    @Test func anUnverifiedStopIsSaidAndBlocksNewWorkUntilChosenAgain() async {
        let h = Harness()
        await h.ready()
        let asking = await h.runToApproval()
        h.engine.stopResult = .uncertain("An approved action may already have happened")
        let outcome = await h.coordinator.stop()
        #expect(outcome == .rejected("Stop unconfirmed: An approved action may already have happened"))
        await asking.value
        if case .stopUnconfirmed = h.coordinator.phase {} else { Issue.record("expected stopUnconfirmed, got \(h.coordinator.phase)") }
        #expect(h.phoneMessage.stopUnconfirmed)
        #expect(h.phoneMessage.allowed.contains(.confirmStopped))
        #expect(!h.phoneMessage.allowed.contains(.select) && !h.phoneMessage.allowed.contains(.submitText))
        if case .needsFix(let fix) = await h.adapter.readiness() { #expect(fix.hasPrefix("Check the Mac")) } else {
            Issue.record("expected needsFix")
        }

        #expect(await h.coordinator.confirmStopped() == .ok("Marked as stopped"))
        let blocked = await h.submit()
        #expect(!blocked.isOK, "still waiting for the owner to choose OpenDive again")
        #expect(await h.coordinator.select(.openDive) == .ok("OpenDive selected"))
        #expect(await h.adapter.readiness() == .ready)
        h.engine.stopResult = .ended
        #expect(await h.submit().isOK)
        #expect(h.engine.starts.count == 2)
    }

    @Test func anEngineFailureWithUnknownOutcomeNeedsTheOwner() async {
        let h = Harness()
        await h.ready()
        #expect(await h.submit().isOK)
        h.engine.deliver(.failed("The connection dropped after an approved click", outcomeUnknown: true), run: 1)
        await h.settle()
        #expect(h.state == .unknown("The connection dropped after an approved click"))
        #expect(h.adapter.outcomeUnknown != nil)
        #expect(!(await h.submit()).isOK)
        h.adapter.ownerCheckedOutcome()
        #expect(await h.adapter.readiness() == .ready)
    }

    @Test func disconnectDuringWorkCancelsAndNothingReplays() async {
        let h = Harness()
        await h.ready()
        let id = UUID()
        #expect(await h.submit(id: id).isOK)
        await h.engine.runUntilApproval()
        await h.coordinator.suspend("Phone disconnected")
        #expect(h.engine.stops == [1])
        #expect(h.state == .stopped)
        #expect(h.micStops.value >= 1)
        #expect(await h.submit() == .rejected("Paused: Phone disconnected"))
        h.coordinator.resume()
        await h.settle()
        #expect(h.engine.starts.count == 1, "no replay after reconnect")
        #expect(h.state == .stopped)
        #expect(await h.submit(id: id) == .rejected("Already received. Nothing was sent again."))
    }

    @Test func disconnectDuringApprovalRejectsIt() async {
        let h = Harness()
        await h.ready()
        let asking = await h.runToApproval()
        await h.coordinator.suspend("Phone disconnected")
        await asking.value
        #expect(h.engine.approvalAnswers == [false])
        #expect(h.adapter.pendingApproval == nil)
    }

    @Test func lockClosesTheProviderSession() async {
        let h = Harness()
        await h.ready()
        let asking = await h.runToApproval()
        await h.adapter.invalidate("Mac locked")
        await asking.value
        #expect(h.engine.stops == [1])
        #expect(h.engine.shutDowns == 1)
        h.engine.deliver(.finished("Late"), run: 1)
        await h.settle()
        #expect(h.state == .stopped)
    }

    @Test func switchingAwayStopsAndShutsDown() async {
        let h = Harness()
        await h.ready()
        #expect(await h.submit().isOK)
        let task = h.coordinator.task!
        #expect(await h.coordinator.select(.manual) == .ok("Manual desktop selected"))
        #expect(h.engine.stops == [1])
        #expect(h.engine.shutDowns >= 1)
        #expect(h.remembered.value.last == .manual)
        #expect(await h.adapter.status(of: task) == .unknown("That task is no longer current"))
        let ignored = h.adapter.staleEventsIgnored
        h.engine.deliver(.finished("Late"), run: 1)
        #expect(h.adapter.staleEventsIgnored == ignored + 1)
    }

    @Test func releasingTheMicNeverCancelsARunningTask() async {
        let h = Harness()
        await h.ready()
        #expect(await h.submit().isOK)
        await h.engine.runUntilApproval()
        var phone = PhoneAgentState()
        _ = phone.receive(h.phoneMessage)
        var draft = ReviewedSendDraft()
        draft.pressBegan(1, generation: h.coordinator.generation)
        draft.pressReleased(1)
        await h.settle()
        #expect(h.engine.stops.isEmpty)
        #expect(h.state == .running("Acting on your Mac"))
        #expect(h.engine.isRunning)
    }
}

@Suite("OpenDive: what the phone sees")
@MainActor
struct OpenDivePhoneBoundaryTests {
    @Test func theKeyNeverLeavesTheMacAndNeverPrints() async throws {
        let h = Harness()
        await h.ready()
        let asking = await h.runToApproval()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let wire = String(decoding: try encoder.encode(h.phoneMessage), as: UTF8.self)
        for secret in [Harness.placeholder, "consent", "acceptedAt", "/Users/", "com.apple.finder"] {
            #expect(!wire.contains(secret), "\(secret)")
        }
        #expect(wire.contains("Google"))

        let credential = try #require(OpenDiveCredential(Harness.placeholder))
        var dumped = ""
        dump(credential, to: &dumped)
        for text in ["\(credential)", String(reflecting: credential), dumped] {
            #expect(!text.contains(Harness.placeholder), "\(text)")
        }
        #expect(OpenDiveCredential("   ") == nil)
        await h.respond(false)
        await asking.value
    }

    @Test func aDoubleSendFromThePhoneStartsOneRun() async throws {
        let h = Harness()
        await h.ready()
        var phone = PhoneAgentState()
        _ = phone.receive(h.phoneMessage)
        var draft = ReviewedSendDraft()
        draft.type("Rename draft.txt", generation: h.coordinator.generation)
        let first = draft.send(with: phone)
        let command = try #require(first)
        let second = draft.send(with: phone)
        #expect(second == nil)
        guard case .submit(let agent, let text, let generation, let request) = command else {
            Issue.record("expected a submit")
            return
        }
        #expect(await h.coordinator.submit(text: text, requestID: request, generation: generation, agent: agent).isOK)
        // The same command delivered twice (a resend after a blip).
        #expect(!(await h.coordinator.submit(text: text, requestID: request, generation: generation, agent: agent)).isOK)
        #expect(h.engine.starts.count == 1)

        // Reconnect: the phone sees the Mac's state; the sent draft stays sent.
        phone.connectionLost()
        #expect(phone.submit("again") == nil)
        _ = phone.receive(h.phoneMessage)
        let afterReconnect = draft.send(with: phone)
        #expect(afterReconnect == nil)
        #expect(h.engine.starts.count == 1)
    }

    @Test func anOrdinaryAppOnlyOffersOpen() async {
        let h = Harness()
        try? h.registry.register(OpenOnlyApp())
        #expect(await h.coordinator.select("app.notes") == .ok("Notes selected"))
        let message = h.phoneMessage
        #expect(message.allowed.contains(.openApp))
        for action: AgentAction in [.submitText, .stop, .approve, .voice, .panel] {
            #expect(!message.allowed.contains(action), "\(action)")
        }
        #expect(await h.coordinator.submit(text: "x", requestID: UUID(), generation: h.coordinator.generation, agent: "app.notes")
                == .rejected("Notes doesn't take tasks from the phone"))
        var phone = PhoneAgentState()
        _ = phone.receive(message)
        #expect(phone.submit("x") == nil)
        #expect(phone.stop() == nil)
        #expect(phone.openApp() != nil)
    }
}

@Suite("No network, no microphone")
@MainActor
struct OpenDiveIsolationTests {
    @Test func aWholeSimulatedRunMakesNoRequestsAndReadsNoKey() async {
        URLProtocol.registerClass(URLTripwire.self)
        defer { URLProtocol.unregisterClass(URLTripwire.self) }
        let before = URLTripwire.attempts
        let h = Harness()
        await h.ready()
        let asking = await h.runToApproval()
        await h.respond(true)
        await asking.value
        await h.engine.step()
        await h.engine.step()
        await h.settle()
        #expect(h.state == .completed("Renamed draft.txt to final.txt (simulated)"))
        #expect(URLTripwire.attempts == before)
        #expect(h.engine.networkRequests == 0)
        #expect(!h.engine.microphoneOpened)
        #expect(h.credentials.reads == 0, "only a real engine's transport factory reads the key, after Send")
    }
}
