import Foundation
import Testing
@testable import SkydiveCore

@Suite("Phone agent state")
struct PhoneAgentStateTests {
    let freefall = AgentDescriptor(id: .freefall, label: "Freefall", kind: .freefall, location: .thisMac, capabilities: [.submitText, .status, .stop, .voiceText])
    let skydive = AgentDescriptor(id: .skydive, label: "Skydive", kind: .skydive, location: .macApp("ChatGPT"), capabilities: [.onScreenPanel, .shortcut, .voiceVirtualMic])
    let manual = AgentDescriptor(id: .manual, label: "Manual desktop", kind: .manual, location: .none, capabilities: [])

    func message(_ selected: AgentID, generation: UInt64, allowed: [AgentAction], task: AgentTask? = nil,
                 route: MicRoute = .localTranscription) -> AgentStateMessage {
        AgentStateMessage(generation: generation, selected: selected,
                          choices: [freefall, skydive, manual].map { AgentChoice(descriptor: $0, readiness: .ready) },
                          phase: "Ready", stopUnconfirmed: false, task: task, allowed: allowed, fallbacks: [], micRoute: route.label)
    }

    @Test func commandsCarryTheGenerationTheOwnerSaw() throws {
        var s = PhoneAgentState()
        let r1 = s.receive(message(.freefall, generation: 4, allowed: [.select, .submitText, .voice]))
        #expect(r1 == .none)
        let id = UUID()
        #expect(s.submit("  open the fixture  ", requestID: id) == .submit(agent: .freefall, text: "open the fixture", generation: 4, requestID: id))
        #expect(s.submit("   ") == nil)
        #expect(s.select(.freefall) == nil, "already selected")
        #expect(s.select("not.offered") == nil)
        guard case .select(.skydive, 4, _)? = s.select(.skydive) else { Issue.record("select"); return }
        #expect(s.stop() == nil, "nothing running")
        #expect(s.sendsToAgent)
        #expect(!s.showsShortcut)
        #expect(s.talksAsText)
    }

    @Test func aSwitchClearsTheTranscriptAndAStaleOneIsRefused() {
        var s = PhoneAgentState()
        _ = s.receive(message(.freefall, generation: 1, allowed: [.submitText]))
        let accepted = s.receiveTranscript(generation: 1, text: " pine forty seven ")
        #expect(accepted)
        #expect(s.transcript == "pine forty seven")
        let r2 = s.receive(message(.skydive, generation: 2, allowed: [.panel, .shortcut], route: .virtualMic))
        #expect(r2 == .agentChanged)
        #expect(s.transcript == nil)
        let late = s.receiveTranscript(generation: 1, text: "late")
        #expect(!late)
        #expect(s.transcript == nil)
        #expect(!s.sendsToAgent)
        #expect(s.showsShortcut)
        #expect(!s.talksAsText)
        let r3 = s.receive(message(.skydive, generation: 2, allowed: [.panel]))
        #expect(r3 == .none)
    }

    @Test func nothingIsAllowedFromAStaleState() {
        var s = PhoneAgentState()
        let task = AgentTask(requestID: UUID(), taskID: "7", agentID: .freefall, generation: 3, state: .running(nil), submittedAt: Date())
        _ = s.receive(message(.freefall, generation: 3, allowed: [.stop, .select], task: task))
        guard case .stop(.freefall, "7", 3, _)? = s.stop() else { Issue.record("stop"); return }
        s.connectionLost()
        #expect(s.stale)
        #expect(s.stop() == nil)
        #expect(s.select(.manual) == nil)
        let afterDrop = s.receiveTranscript(generation: 3, text: "x")
        #expect(!afterDrop)
    }

    @Test func approvalsNameTheExactRequest() {
        var s = PhoneAgentState()
        let approval = AgentApproval(id: "c9", summary: "Send the email")
        let task = AgentTask(requestID: UUID(), taskID: "2", agentID: "fixture.local", generation: 5, state: .awaitingApproval(approval), submittedAt: Date())
        _ = s.receive(message(.freefall, generation: 5, allowed: [.approve, .stop], task: task))
        guard case .approval("c9", false, 5, _)? = s.respond(approve: false) else { Issue.record("approval"); return }
    }

    @Test func aMacWithoutAgentsKeepsTheOriginalTray() {
        let s = PhoneAgentState()
        #expect(s.showsShortcut)
        #expect(!s.sendsToAgent)
        #expect(s.submit("x") == nil)
    }
    func task(_ state: AgentTaskState, preview: AgentPreview? = nil, reply: AgentTextReply? = nil) -> AgentTask {
        AgentTask(requestID: UUID(), taskID: "3", agentID: .freefall, generation: 1, state: state,
                  submittedAt: Date(timeIntervalSince1970: 0), preview: preview, reply: reply)
    }

    @Test func aPreviewAndATextReplySayNothingWasDoneOnTheMac() {
        var s = PhoneAgentState()
        let preview = AgentPreview(proposal: "Click Send", model: "qwen3-vl:4b-instruct")
        _ = s.receive(message(.freefall, generation: 1, allowed: [.refresh], task: task(.completed("Click Send"), preview: preview)))
        #expect(s.taskLine == "Dry run finished. Nothing was run on your Mac.")
        #expect(!s.allows(.approve) && !s.allows(.submitText))

        let reply = AgentTextReply(text: "Paris.", model: "qwen3-vl:4b-instruct")
        _ = s.receive(message(.freefall, generation: 1, allowed: [.refresh], task: task(.completed("Text reply ready"), reply: reply)))
        #expect(s.taskLine == "Text reply ready. Nothing was done on your Mac.")

        // While the reply is written, Stop stays available and the line says what's happening.
        _ = s.receive(message(.freefall, generation: 1, allowed: [.stop, .refresh], task: task(.running("writing a text-only reply"))))
        #expect(s.allows(.stop))
        #expect(s.taskLine == "Working · writing a text-only reply")

        // An older Mac's task (no preview, no reply) reads as before.
        _ = s.receive(message(.freefall, generation: 1, allowed: [.refresh], task: task(.completed("done"))))
        #expect(s.taskLine == "Done · done")
    }

    @Test func stopWordingNeverClaimsMoreThanTheMacSaw() {
        var s = PhoneAgentState()
        var unconfirmed = message(.freefall, generation: 2, allowed: [.confirmStopped, .refresh], task: task(.unknown("stop not confirmed")))
        unconfirmed.stopUnconfirmed = true
        _ = s.receive(unconfirmed)
        #expect(s.stopLine == "Stop sent. Check the screen.")
        #expect(s.taskLine?.contains("Stopped") == false)

        _ = s.receive(message(.skydive, generation: 3, allowed: [.select, .voice, .shortcut, .panel, .refresh], route: .virtualMic))
        #expect(s.stopsOnScreen)
        #expect(s.stopLine == "Stop Skydive with its own Stop on the Mac screen. This phone can't see whether it stopped.")
        #expect(s.stop() == nil, "the phone never sends a stop it can't verify for Skydive")

        _ = s.receive(message(.manual, generation: 4, allowed: [.select, .refresh]))
        #expect(s.stopLine == nil && !s.stopsOnScreen)
    }
}
