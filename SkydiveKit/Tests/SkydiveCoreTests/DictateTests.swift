import Foundation
import Testing
@testable import SkydiveCore

// Dictate's rules, deterministic: routing never reaches a virtual microphone,
// each delivery runs at most once, stale bindings refuse, the phone's draft
// ignores late, repeated and cancelled results, and nothing replays.

private let mac = UUID()
private let skydive = AgentDescriptor(id: .skydive, label: "Skydive", kind: .skydive, location: .macApp("ChatGPT"),
                                      capabilities: [.onScreenPanel, .shortcut, .voiceVirtualMic])

private func destination(_ delivery: DictateDelivery = .insert, generation: UInt64 = 4, token: UUID = mac) -> DictateDestination {
    DictateDestination(agent: .skydive, label: "Skydive", agentGeneration: generation, delivery: delivery, macToken: token)
}

private func draftResult(_ press: UUID, _ text: String = "Show the diff, don't commit it", complete: Bool = true,
                         dest: DictateDestination = destination()) -> DictateResult {
    DictateResult(pressID: press, generation: 9, outcome: .draft(text: text, complete: complete), destination: dest)
}

@Suite("Dictate routing")
struct DictateRoutingTests {
    @Test func skydiveTextNeverGoesToTheVirtualMicrophone() {
        let unverified = DictatePolicy.destination(selected: skydive, readiness: .ready, agentGeneration: 3,
                                                   skydivePanel: "Check first")
        #expect(unverified.delivery == .reviewOnly)
        #expect(unverified.note == "Check first")
        let insert = DictatePolicy.destination(selected: skydive, readiness: .needsSetup("x"), agentGeneration: 3,
                                               skydivePanel: nil, macToken: mac)
        #expect(insert.delivery == .insert)
        #expect(insert.macToken == mac)
    }

    @Test func aDualCapabilityAgentGetsTextNotAudio() {
        let both = AgentDescriptor(id: "local.both", label: "Both", kind: .adapter, location: .thisMac,
                                   capabilities: [.submitText, .voiceText, .voiceVirtualMic])
        let d = DictatePolicy.destination(selected: both, readiness: .ready, agentGeneration: 1, skydivePanel: "n/a")
        #expect(d.delivery == .submit)
        // Live Voice keeps the old route for the same profile.
        #expect(MicRoutePolicy.route(selected: both, peerKnowsAgents: true, suspended: false) == .virtualMic)
        // Not ready, or no text: review only, never audio.
        #expect(DictatePolicy.destination(selected: both, readiness: .needsSetup("Needs model"), agentGeneration: 1,
                                          skydivePanel: "n/a").delivery == .reviewOnly)
        let voiceOnly = AgentDescriptor(id: "local.voice", label: "Voice", kind: .adapter, location: .thisMac,
                                        capabilities: [.voiceVirtualMic])
        #expect(DictatePolicy.destination(selected: voiceOnly, readiness: .ready, agentGeneration: 1,
                                          skydivePanel: "n/a").delivery == .reviewOnly)
    }

    @Test func withNoTextAgentDictateTypesIntoTheVerifiedSkydivePanelOnly() {
        let manual = AgentDescriptor(id: .manual, label: "Manual desktop", kind: .manual, location: .none, capabilities: [])
        let unverified = DictatePolicy.destination(selected: manual, readiness: .ready, agentGeneration: 1,
                                                   skydivePanel: "Run the insert check")
        #expect(unverified.delivery == .reviewOnly)
        #expect(unverified.note == "Run the insert check")
        let insert = DictatePolicy.destination(selected: manual, readiness: .ready, agentGeneration: 4,
                                               skydivePanel: nil, macToken: mac)
        #expect(insert.delivery == .insert)
        #expect(insert.label == "Skydive")
        // Still bound to the selection: choosing another agent is a target change.
        #expect(insert.agent == .manual && insert.agentGeneration == 4 && insert.macToken == mac)
        let profile = AgentDescriptor(id: "app.notes", label: "Notes", kind: .appProfile, location: .thisMac, capabilities: [])
        #expect(DictatePolicy.destination(selected: profile, readiness: .ready, agentGeneration: 1,
                                          skydivePanel: nil).delivery == .insert)
    }

    @Test func startNeedsNoLoopbackOnlyConsentRecognizerAndAnUnlockedMac() {
        #expect(DictatePolicy.startRefusal(negotiated: true, macLocked: false, consent: true, recognizer: nil,
                                           suspended: nil, busy: nil) == nil)
        #expect(DictatePolicy.startRefusal(negotiated: false, macLocked: false, consent: true, recognizer: nil,
                                           suspended: nil, busy: nil) != nil)
        #expect(DictatePolicy.startRefusal(negotiated: true, macLocked: true, consent: true, recognizer: nil,
                                           suspended: nil, busy: nil) == MacMicBlock.macLocked.message)
        #expect(DictatePolicy.startRefusal(negotiated: true, macLocked: false, consent: false, recognizer: nil,
                                           suspended: nil, busy: nil) == MacMicBlock.noConsent.message)
        // Speech assets missing, or a language that can't be recognized on-device: said as the Mac says it.
        let unsupported = "fr-CA can't be transcribed on this Mac without a server; nothing will be sent"
        #expect(DictatePolicy.startRefusal(negotiated: true, macLocked: false, consent: true, recognizer: unsupported,
                                           suspended: nil, busy: nil) == unsupported)
        #expect(DictatePolicy.startRefusal(negotiated: true, macLocked: false, consent: true, recognizer: nil,
                                           suspended: nil, busy: "Another device is dictating") == "Another device is dictating")
    }

    @Test func olderPeersInEitherDirectionNeverNegotiateDictate() {
        let olderPhone = SkydiveHello(features: SkydiveFeatures.all.subtracting(.dictate))
        #expect(!SkydiveFeatures.negotiate(local: .all, remote: olderPhone).dictates)
        let olderMacLocal = SkydiveFeatures.all.subtracting(.dictate)
        #expect(!SkydiveFeatures.negotiate(local: olderMacLocal, remote: SkydiveHello(features: .all)).dictates)
        #expect(SkydiveFeatures.negotiate(local: .all, remote: SkydiveHello(features: .all)).dictates)
        // Dictate also needs the mic stream.
        #expect(!SkydiveFeatures([.dictate]).dictates)
    }

    @Test func dictateMessagesRoundTripAndTheAudioStartIsUnchanged() throws {
        let press = UUID()
        let messages: [SkydiveControl] = [
            .dictateStart(DictateStart(generation: 5, mode: .holdToTalk, pressID: press)),
            .dictateStatus(DictateStatus(ready: true, detail: "Dictate · to Skydive", destination: destination())),
            .dictateResult(draftResult(press)),
            .dictateDeliver(DictateDeliveryRequest(requestID: UUID(), pressID: press, agent: .skydive, agentGeneration: 4,
                                                   text: "Open AgentWire.swift in Moonlid.", macToken: mac)),
            .dictateDelivery(DictateDeliveryStatus(requestID: UUID(), state: .failed(draftOnMac: true), detail: "x")),
            .dictateCheck(requestID: UUID()),
        ]
        for message in messages {
            let wrapped = try #require(SkydiveEnvelope.wrap(message))
            #expect(SkydiveEnvelope.unwrap(wrapped) == message)
        }
        // A Dictate press is never an audio start on the wire.
        let start = try #require(SkydiveEnvelope.wrap(.dictateStart(DictateStart(generation: 5, mode: .holdToTalk, pressID: press))))
        if case .micControl? = SkydiveEnvelope.unwrap(start) { Issue.record("a Dictate press decoded as audio") }
    }
}

@Suite("Dictate delivery on the Mac")
struct DictateLedgerTests {
    @Test func aRequestRunsOnceAndRepeatsGetTheCachedAnswer() {
        var ledger = DictateLedger()
        let id = UUID()
        do { let outcome = ledger.admit(id) == .run; #expect(outcome) }
        // A resend while it runs: answered with "working", not run again.
        guard case .replay(let working) = ledger.admit(id) else {
            Issue.record("expected replay")
            return
        }
        #expect(working.state == .working)
        ledger.record(DictateDeliveryStatus(requestID: id, state: .inserted(recognized: true), detail: "In the field"))
        #expect(ledger.admit(id) == .replay(DictateDeliveryStatus(requestID: id, state: .inserted(recognized: true),
                                                                   detail: "In the field")))
        #expect(ledger.active == nil)
    }

    @Test func oneDeliveryAtATime() {
        var ledger = DictateLedger()
        let first = UUID(), second = UUID()
        do { let outcome = ledger.admit(first) == .run; #expect(outcome) }
        do { let outcome = ledger.admit(second) == .busy; #expect(outcome) }
        ledger.record(DictateDeliveryStatus(requestID: first, state: .failed(draftOnMac: false), detail: "no"))
        do { let outcome = ledger.admit(second) == .run; #expect(outcome) }
    }

    @Test func statusesForUnknownRequestsAreIgnoredAndMemoryIsBounded() {
        var ledger = DictateLedger()
        ledger.record(DictateDeliveryStatus(requestID: UUID(), state: .accepted, detail: "stray"))
        #expect(ledger.active == nil)
        var ids: [UUID] = []
        for _ in 0..<(DictateLedger.capacity + 5) {
            let id = UUID()
            ids.append(id)
            do { let outcome = ledger.admit(id) == .run; #expect(outcome) }
            ledger.record(DictateDeliveryStatus(requestID: id, state: .reviewOnly, detail: ""))
        }
        #expect(ledger.status(for: ids[0]) == nil)
        #expect(ledger.status(for: ids.last!) != nil)
    }

    private func facts(connection: UInt64? = 2, control: Bool = true, locked: Bool = false, suspended: String? = nil,
                       agent: AgentID = .skydive, generation: UInt64 = 4) -> DictatePolicy.Facts {
        DictatePolicy.Facts(connectionGeneration: connection, negotiated: true, control: control, macLocked: locked,
                            suspended: suspended, selected: agent, agentGeneration: generation)
    }

    @Test func staleBindingsRefuseBeforeEachSideEffect() {
        let binding = DictatePolicy.Binding(peerID: "p", connectionGeneration: 2, agent: .skydive, agentGeneration: 4)
        #expect(DictatePolicy.recheck(binding, facts()) == nil)
        #expect(DictatePolicy.recheck(binding, facts(connection: nil)) != nil)        // disconnected
        #expect(DictatePolicy.recheck(binding, facts(connection: 3)) != nil)          // reconnected: a new session
        #expect(DictatePolicy.recheck(binding, facts(control: false)) != nil)         // Control revoked
        #expect(DictatePolicy.recheck(binding, facts(locked: true)) == "The Mac is locked")
        #expect(DictatePolicy.recheck(binding, facts(suspended: "Mac locked")) != nil)
        #expect(DictatePolicy.recheck(binding, facts(generation: 5)) != nil)          // agent reselected
        #expect(DictatePolicy.recheck(binding, facts(agent: .freefall)) != nil)       // switched agent
        var unnegotiated = facts()
        unnegotiated.negotiated = false
        #expect(DictatePolicy.recheck(binding, unnegotiated) != nil)
    }
}

@Suite("Skydive's prompt field")
struct SkydiveComposerTests {
    private func field(_ role: String = "AXTextArea", secure: Bool = false, enabled: Bool = true, settable: Bool = true,
                       count: Int? = 0, placeholder: Bool = false) -> ComposerCandidate {
        ComposerCandidate(role: role, secure: secure, enabled: enabled, valueSettable: settable,
                          characterCount: count, placeholderMatches: placeholder)
    }

    @Test func oneEmptyEditableFieldIsChosen() {
        #expect(SkydiveComposer.readyField([field()], buttons: [.send]) == .success(0))
        // Skydive's placeholder wins over another editable field.
        #expect(SkydiveComposer.readyField([field("AXTextField"), field(placeholder: true)], buttons: []) == .success(1))
    }

    @Test func changedOrAmbiguousUIIsReviewOnly() {
        #expect(SkydiveComposer.readyField([], buttons: []) == .failure(.noField))
        #expect(SkydiveComposer.readyField([field(), field()], buttons: []) == .failure(.ambiguous))
        #expect(SkydiveComposer.readyField([field(placeholder: true), field(placeholder: true)], buttons: []) == .failure(.ambiguous))
        #expect(SkydiveComposer.readyField([field(secure: true)], buttons: []) == .failure(.secure))
        #expect(SkydiveComposer.readyField([field(settable: false)], buttons: []) == .failure(.notEditable))
        #expect(SkydiveComposer.readyField([field(count: nil)], buttons: []) == .failure(.unreadable))
    }

    @Test func anExistingDraftIsNeverEdited() {
        #expect(SkydiveComposer.readyField([field(count: 12)], buttons: [.send]) == .failure(.notEmpty))
    }

    @Test func aPermissionOrLimitPromptBlocksTyping() {
        #expect(SkydiveComposer.readyField([field()], buttons: [.other, .prompt]) == .failure(.promptShowing))
        #expect(SkydiveComposer.kind(forLabel: " Allow ") == .prompt)
        #expect(SkydiveComposer.kind(forLabel: "Don’t Allow") == .prompt)
        #expect(SkydiveComposer.kind(forLabel: "Send") == .send)
        #expect(SkydiveComposer.kind(forLabel: "Speak to Skydive") == .other)
    }

    @Test func skydivesUsageNoticeBlocksButItsStopControlDoesNot() {
        // Check Panel on Skydive 26.1214: one empty text area, with these controls around it.
        #expect(SkydiveComposer.kind(forLabel: "Dismiss usage notice") == .prompt)
        #expect(SkydiveComposer.kind(forLabel: "Stop Skydive") == .other)
        #expect(SkydiveComposer.kind(forLabel: "Speak to Skydive") == .other)
        let field = ComposerCandidate(role: "AXTextArea", secure: false, enabled: true, valueSettable: true,
                                      characterCount: 0, placeholderMatches: false)
        #expect(SkydiveComposer.readyField([field], buttons: [.prompt, .other, .other]) == .failure(.promptShowing))
        #expect(SkydiveComposer.readyField([field], buttons: [.other, .other]) == .success(0))
    }

    @Test func placeholderAndChromeLabels() {
        #expect(SkydiveComposer.placeholderMatches("Type to Skydive while it controls your apps…"))
        #expect(!SkydiveComposer.placeholderMatches("Search"))
        #expect(SkydiveComposer.isChromeLabel("Mute microphone"))
        #expect(!SkydiveComposer.isChromeLabel("Open the Moonlid project and show me the last three commits"))
    }

    @Test func recognitionNeedsSendToTurnOn() {
        #expect(SkydiveComposer.recognized(sendBefore: false, sendAfter: true) == true)
        #expect(SkydiveComposer.recognized(sendBefore: false, sendAfter: false) == false)
        #expect(SkydiveComposer.recognized(sendBefore: true, sendAfter: true) == nil)   // can't tell
        #expect(SkydiveComposer.recognized(sendBefore: nil, sendAfter: nil) == nil)
        // Skydive 26.1214 shows no labelled Send: its placeholder hiding is the sign instead.
        #expect(SkydiveComposer.recognized(placeholderBefore: true, placeholderAfter: false) == true)
        #expect(SkydiveComposer.recognized(placeholderBefore: true, placeholderAfter: true) == false)
        #expect(SkydiveComposer.recognized(placeholderBefore: false, placeholderAfter: false) == nil)
        // Or the launcher changes shape once its draft isn't empty.
        #expect(SkydiveComposer.recognized(launcherBefore: ["StaticText": 1, "Button": 2],
                                           launcherAfter: ["Button": 3]) == true)
        #expect(SkydiveComposer.recognized(launcherBefore: ["Button": 2], launcherAfter: ["Button": 2]) == nil)
    }
}

@Suite("Dictate's Skydive checks")
struct DictateSkydiveChecksTests {
    /// Typed into Skydive's field and never sent, once the insert check passed.
    @Test func skydiveTextIsInsertedNeverSent() {
        let destination = DictatePolicy.destination(selected: skydive, readiness: .ready, agentGeneration: 1, skydivePanel: nil)
        #expect(destination.delivery == .insert)
    }
}

@Suite("Dictate draft on the phone")
struct DictateDraftModelTests {
    private let t0 = Date(timeIntervalSince1970: 1_000)

    private func reviewed(_ dest: DictateDestination = destination()) -> (DictateDraftModel, UUID) {
        var m = DictateDraftModel()
        let press = UUID()
        m.pressStarted(press)
        m.pressReleased(press)
        do { let outcome = m.resultReceived(draftResult(press, dest: dest)); #expect(outcome) }
        return (m, press)
    }

    @Test func aReleasedPressBecomesADraftOnTheIPhone() {
        let (m, _) = reviewed()
        #expect(m.phase == .draft)
        #expect(m.statusLabel == "Draft on iPhone")
        #expect(m.text == "Show the diff, don't commit it")
        #expect(m.sendBlockedReason == nil)
    }

    @Test func lateRepeatedAndCancelledResultsAreIgnored() {
        var m = DictateDraftModel()
        let old = UUID(), current = UUID()
        m.pressStarted(old)
        m.pressStarted(current)                                    // a new press replaces the old one
        do { let outcome = !m.resultReceived(draftResult(old, "late")); #expect(outcome) }       // late result from the old press
        m.pressReleased(current)
        do { let outcome = m.resultReceived(draftResult(current, "first")); #expect(outcome) }
        do { let outcome = !m.resultReceived(draftResult(current, "again")); #expect(outcome) }  // repeated final
        #expect(m.text == "first")

        var c = DictateDraftModel()
        let cancelled = UUID()
        c.pressStarted(cancelled)
        c.pressCancelled(cancelled)                                // slid away
        #expect(c.note == "Cancelled · nothing sent")
        do { let outcome = !c.resultReceived(draftResult(cancelled)); #expect(outcome) }
        #expect(c.phase == .idle)
    }

    @Test func textThatNeverComesBackEndsTheWaitAndALateAnswerIsIgnored() {
        var m = DictateDraftModel()
        let press = UUID()
        m.pressStarted(press)
        m.pressReleased(press, now: t0)
        #expect(m.isWaitingForMac)
        // The Mac's own recognizer gives up after 30 s and answers: no timeout before that.
        do { let overdue = m.tick(now: t0.addingTimeInterval(40)); #expect(!overdue) }
        #expect(m.phase == .transcribing(press))
        // Its answer was lost (the connection was replaced): the phone stops waiting.
        do { let overdue = m.tick(now: t0.addingTimeInterval(DictateDraftModel.textTimeout)); #expect(overdue) }
        #expect(m.phase == .idle && !m.isWaitingForMac)
        #expect(m.note?.contains("didn't send the text back") == true)
        // The answer turns up after all: it doesn't appear out of nowhere.
        do { let outcome = !m.resultReceived(draftResult(press)); #expect(outcome) }
        #expect(m.phase == .idle)
        // The next press works as usual.
        let next = UUID()
        m.pressStarted(next)
        m.pressReleased(next, now: t0.addingTimeInterval(100))
        do { let outcome = m.resultReceived(draftResult(next)); #expect(outcome) }
        #expect(m.phase == .draft && !m.isWaitingForMac)
    }

    @Test func anEarlyReleaseThatTheMacDiscardsLeavesNoDraft() {
        var m = DictateDraftModel()
        let press = UUID()
        m.pressStarted(press)
        m.pressReleased(press)
        let taken = m.resultReceived(DictateResult(pressID: press, generation: 1, outcome: .discarded("Too short to transcribe"),
                                                   destination: nil))
        #expect(taken)
        #expect(m.phase == .idle)
        #expect(m.note == "Too short to transcribe")
        do { let outcome = m.send(now: t0) == nil; #expect(outcome) }
    }

    @Test func insertedIsNeverSentTwice() throws {
        var (m, _) = reviewed()
        let requestSent = m.send(requestID: UUID(), now: t0)
        let request = try #require(requestSent)
        #expect(request.macToken == mac)
        do { let outcome = m.send(now: t0) == nil; #expect(outcome) }                            // already delivering
        m.statusReceived(DictateDeliveryStatus(requestID: request.requestID, state: .inserted(recognized: true), detail: ""))
        #expect(m.statusLabel == "Inserted")
        #expect(m.sendBlockedReason != nil)
        m.edit("changed")                                          // no edits once it's on the Mac
        #expect(m.text == "Show the diff, don't commit it")
        do { let outcome = m.send(now: t0) == nil; #expect(outcome) }
    }

    @Test func insertedButNotSentSaysTheDraftIsOnTheMac() throws {
        var (m, _) = reviewed(destination(.insertAndSend))
        let requestSent = m.send(now: t0)
        let request = try #require(requestSent)
        m.statusReceived(DictateDeliveryStatus(requestID: request.requestID, state: .failed(draftOnMac: true), detail: "x"))
        #expect(m.statusLabel == "Inserted, not sent")
        do { let outcome = m.send(now: t0) == nil; #expect(outcome) }
    }

    @Test func nothingDeliveredMaySendAgainAsANewRequest() throws {
        var (m, _) = reviewed()
        let firstSent = m.send(now: t0)
        let first = try #require(firstSent)
        m.statusReceived(DictateDeliveryStatus(requestID: first.requestID, state: .failed(draftOnMac: false), detail: "Locked"))
        let secondSent = m.send(now: t0)
        let second = try #require(secondSent)
        #expect(second.requestID != first.requestID)
    }

    @Test func aDroppedReplyIsUnknownAndOnlyCheckMacIsOffered() throws {
        var (m, _) = reviewed()
        let requestSent = m.send(now: t0)
        let request = try #require(requestSent)
        do { let outcome = !m.tick(now: t0.addingTimeInterval(DictateDraftModel.answerTimeout - 1)); #expect(outcome) }
        do { let outcome = m.tick(now: t0.addingTimeInterval(DictateDraftModel.answerTimeout)); #expect(outcome) }
        #expect(m.statusLabel == "Outcome unknown")
        do { let outcome = m.send(now: t0) == nil; #expect(outcome) }                            // never resent
        #expect(m.checkRequestID == request.requestID)
        // Check Mac answers from the ledger.
        m.statusReceived(DictateDeliveryStatus(requestID: request.requestID, state: .submissionUnconfirmed, detail: ""))
        #expect(m.statusLabel == "Submission unconfirmed")
        // A stray status for another request changes nothing.
        m.statusReceived(DictateDeliveryStatus(requestID: UUID(), state: .accepted, detail: ""))
        #expect(m.statusLabel == "Submission unconfirmed")
    }

    @Test func disconnectDuringAHoldOrAfterSendNeverReplays() throws {
        var hold = DictateDraftModel()
        let press = UUID()
        hold.pressStarted(press)
        hold.connectionLost()
        #expect(hold.phase == .idle)
        do { let outcome = !hold.resultReceived(draftResult(press)); #expect(outcome) }

        var (m, _) = reviewed()
        let requestSent = m.send(now: t0)
        let request = try #require(requestSent)
        m.connectionLost()
        #expect(m.statusLabel == "Outcome unknown")
        do { let outcome = m.send(now: t0) == nil; #expect(outcome) }
        #expect(m.checkRequestID == request.requestID)

        var kept = reviewed().0                                    // a draft that never left stays
        kept.connectionLost()
        #expect(kept.phase == .draft)
    }

    @Test func aNewPressWaitsWhileADeliveryIsUnanswered() throws {
        var (m, _) = reviewed()
        let requestSent = m.send(now: t0)
        let request = try #require(requestSent)
        let refused = m.pressStarted(UUID())
        #expect(!refused)
        #expect(m.checkRequestID == request.requestID)
        m.statusReceived(DictateDeliveryStatus(requestID: request.requestID, state: .inserted(recognized: nil), detail: ""))
        let next = m.pressStarted(UUID())
        #expect(next)
    }

    @Test func aRelaunchedOrMissingMacRecordIsUnknown() throws {
        var (m, _) = reviewed()
        let requestSent = m.send(now: t0)
        let request = try #require(requestSent)
        m.statusReceived(DictateDeliveryStatus(requestID: request.requestID, state: .unknown, detail: "No record"))
        #expect(m.statusLabel == "Outcome unknown")
        do { let outcome = m.send(now: t0) == nil; #expect(outcome) }
    }

    @Test func switchingAgentsOrMacsClearsTheDraft() {
        var agentChange = reviewed().0
        agentChange.targetChanged(to: .freefall, generation: 5)
        #expect(agentChange.phase == .idle)
        #expect(agentChange.note != nil)

        var otherMac = reviewed().0                                // same agent and generation, another Mac
        otherMac.destinationChanged(destination(token: UUID()))
        #expect(otherMac.phase == .idle)

        var sameTarget = reviewed(destination(.reviewOnly)).0      // an owner check passed meanwhile
        #expect(sameTarget.sendBlockedReason != nil)
        sameTarget.destinationChanged(destination(.insert))
        #expect(sameTarget.phase == .draft)
        #expect(sameTarget.sendBlockedReason == nil)
    }

    @Test func lockAndRevocationClear() {
        var m = reviewed().0
        m.clear("Cleared when the iPhone locked")
        #expect(m.phase == .idle)
        #expect(m.text.isEmpty)
        #expect(m.note == "Cleared when the iPhone locked")
    }

    @Test func reviewOnlyAndInvalidTextCantBeSent() {
        var m = reviewed(destination(.reviewOnly)).0
        do { let outcome = m.send(now: t0) == nil; #expect(outcome) }
        var multi = reviewed().0
        multi.edit("line one\nline two")
        #expect(multi.sendBlockedReason != nil)
        do { let outcome = multi.send(now: t0) == nil; #expect(outcome) }
    }
}

@Suite("Dictate end to end over the wire")
struct DictateRoundTripTests {
    private let t0 = Date(timeIntervalSince1970: 2_000)

    /// Encodes and decodes like the real link, so both sides only see what the wire carries.
    private func carry(_ message: SkydiveControl) throws -> SkydiveControl {
        let data = try #require(SkydiveEnvelope.wrap(message))
        return try #require(SkydiveEnvelope.unwrap(data))
    }

    @Test func aDroppedReplyIsAnsweredByCheckMacAndADuplicateNeverRunsTwice() throws {
        var phone = DictateDraftModel()
        var ledger = DictateLedger()
        var runs = 0
        let press = UUID()

        // Hold, speak, release: the Mac answers with a draft for Skydive.
        phone.pressStarted(press)
        guard case .dictateStart(let start) = try carry(.dictateStart(DictateStart(generation: 3, mode: .holdToTalk, pressID: press)))
        else { Issue.record("start didn't survive the wire"); return }
        phone.pressReleased(start.pressID)
        guard case .dictateResult(let result) = try carry(.dictateResult(draftResult(press, "Open Moonlid's README")))
        else { Issue.record("result didn't survive the wire"); return }
        let taken = phone.resultReceived(result)
        #expect(taken)

        // One Send. The Mac runs it once and its reply is lost.
        let sent = phone.send(now: t0)
        let request = try #require(sent)
        guard case .dictateDeliver(let delivered) = try carry(.dictateDeliver(request)) else {
            Issue.record("delivery didn't survive the wire")
            return
        }
        #expect(delivered.text == "Open Moonlid's README")
        if ledger.admit(delivered.requestID) == .run { runs += 1 }
        ledger.record(DictateDeliveryStatus(requestID: delivered.requestID, state: .inserted(recognized: true), detail: "In Skydive"))

        // The link resends the same request (reconnect, retry): answered, never run again.
        if case .replay(let known) = ledger.admit(delivered.requestID) {
            #expect(known.state == .inserted(recognized: true))
        } else {
            runs += 1
        }
        #expect(runs == 1)

        // The phone gives up waiting, offers Check Mac, and can't resend.
        phone.tick(now: t0.addingTimeInterval(DictateDraftModel.answerTimeout))
        #expect(phone.statusLabel == "Outcome unknown")
        let blocked = phone.send(now: t0)
        #expect(blocked == nil)
        let checkID = try #require(phone.checkRequestID)
        guard case .dictateCheck(let asked) = try carry(.dictateCheck(requestID: checkID)) else {
            Issue.record("check didn't survive the wire")
            return
        }
        let answer = ledger.status(for: asked)
            ?? DictateDeliveryStatus(requestID: asked, state: .unknown, detail: "No record")
        guard case .dictateDelivery(let status) = try carry(.dictateDelivery(answer)) else {
            Issue.record("answer didn't survive the wire")
            return
        }
        phone.statusReceived(status)
        #expect(phone.statusLabel == "Inserted")
        #expect(runs == 1)
    }

    @Test func aMacThatRestartedSaysUnknownNotDelivered() throws {
        var phone = DictateDraftModel()
        let press = UUID()
        phone.pressStarted(press)
        phone.pressReleased(press)
        let taken = phone.resultReceived(draftResult(press))
        #expect(taken)
        let sent = phone.send(now: t0)
        let request = try #require(sent)
        phone.connectionLost()
        // A relaunched Mac has an empty ledger: it can only say it doesn't know.
        let fresh = DictateLedger()
        let answer = fresh.status(for: request.requestID)
            ?? DictateDeliveryStatus(requestID: request.requestID, state: .unknown, detail: "No record")
        guard case .dictateDelivery(let status) = try carry(.dictateDelivery(answer)) else {
            Issue.record("answer didn't survive the wire")
            return
        }
        phone.statusReceived(status)
        #expect(phone.statusLabel == "Outcome unknown")
        let blocked = phone.send(now: t0)
        #expect(blocked == nil)
    }
}
