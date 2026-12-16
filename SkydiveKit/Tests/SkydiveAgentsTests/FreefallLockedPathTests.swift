import Foundation
import Testing
@testable import SkydiveAgents
import SkydiveCore

private let instruct = "qwen3-vl:4b-instruct"
private let instructDigest = "84f7ed8042fa7cdbd902f7dcb7d0370e032095047cc3244179f263b77b5bc318"
private let locked = "Live stays off: qwen3-vl:4b-instruct landed 25 of 32 checks (needs 29 of 32)"
private let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")

private func decide(_ state: AgentTaskState, _ planner: FreefallSettings.Planner? = .local(model: instruct),
                    mode: FreefallSettings.Mode = .dryRun, stopped: Bool = false) -> FreefallLockedOutcome.Decision {
    FreefallLockedOutcome.decide(state: state, planner: planner, mode: mode, stopRequested: stopped, lockedBecause: locked)
}

@Suite("Freefall locked path: preview and text reply")
struct FreefallLockedOutcomeTests {
    @Test func aProposalIsShownAsAPreviewNamingItsSource() {
        guard case .preview(let preview) = decide(.completed("Open Mail and click Send")) else {
            Issue.record("expected a preview")
            return
        }
        #expect(preview.proposal == "Open Mail and click Send")
        #expect(preview.model == instruct && !preview.isDemo)
        #expect(preview.sourceLabel == "Suggested by qwen3-vl:4b-instruct on this Mac")
        #expect(preview.lockedBecause == locked)
        #expect(AgentPreview.heading == "Preview only: not run on your Mac")

        // The scripted demo is never presented as a model.
        guard case .preview(let demo) = decide(.completed("Would click OK"), .demo) else {
            Issue.record("expected a demo preview")
            return
        }
        #expect(demo.isDemo && demo.model == nil)
        #expect(demo.sourceLabel == "Scripted demo, not a model")
    }

    @Test func noUsablePlanFallsBackToATextReplyFromTheOwnersModel() {
        let noPlan: [AgentTaskState] = [
            .completed(nil), .completed("  \n"),                       // empty or thinking-only reply
            .failed("Stopped after 8 turns without finishing"),        // no command parsed, turn after turn
            .failed("Task failed: ValueError: no command"),            // parse failure
            .failed("Task ended without verification"),
            .failed("Task exceeded its time limit"),
        ]
        for state in noPlan {
            #expect(decide(state) == .textReply(model: instruct, why: "no usable plan"), "\(state)")
        }
        // The model comes from the Mac's settings, whatever it is.
        #expect(decide(.completed(nil), .local(model: "llava:7b")) == .textReply(model: "llava:7b", why: "no usable plan"))
    }

    @Test func noFallbackAfterAStopInLiveForTheDemoOrACloudPlanner() {
        #expect(decide(.failed("Stopped after 8 turns without finishing"), stopped: true) == .none)
        #expect(decide(.failed("Task stopped: by the user")) == .none)
        #expect(decide(.stopped) == .none)
        #expect(decide(.failed("Task failed"), mode: .live) == .none)
        #expect(decide(.completed("Clicked Send"), mode: .live) == .none)
        #expect(decide(.failed("Task failed"), .demo) == .none)
        #expect(decide(.completed(nil), .demo) == .none)
        #expect(decide(.failed("Task failed"), .cloud(provider: "openrouter", model: "m")) == .none)
        #expect(decide(.completed(nil), nil) == .none)
        for state: AgentTaskState in [.submitted, .running("planning"), .unknown("?"),
                                      .awaitingApproval(AgentApproval(id: "a", summary: "s"))] {
            #expect(decide(state) == .none)
        }
    }

    @Test func theTextRequestIsLoopbackToolFreeAndThinkingOff() throws {
        let request = try LocalTextReplyRequest.make(endpoint: .ollamaDefault, model: instruct, text: "What's on my calendar?")
        #expect(request.url?.absoluteString == "http://127.0.0.1:11434/api/chat")
        #expect(request.httpMethod == "POST")
        #expect(request.timeoutInterval == LocalTextReplyRequest.timeout)
        let body = try JSONValue.parse(try #require(request.httpBody))
        #expect(body["model"]?.stringValue == instruct)
        #expect(body["stream"]?.boolValue == false)
        #expect(body["think"]?.boolValue == false)
        #expect(body["tools"] == nil && body["format"] == nil && body["images"] == nil)
        let messages = try #require(body["messages"]?.arrayValue)
        #expect(messages.map { $0["role"]?.stringValue } == ["system", "user"])
        #expect(messages[1]["content"]?.stringValue == "What's on my calendar?")
        #expect(messages.allSatisfy { $0["images"] == nil && $0["tool_calls"] == nil })
        #expect(body["options"]?["num_predict"]?.numberValue == Double(LocalTextReplyRequest.maxTokens))

        // The managed server is used as chosen on the Mac.
        let managed = try LocalTextReplyRequest.make(endpoint: .ollamaManaged, model: instruct, text: "hi")
        #expect(managed.url?.absoluteString == "http://127.0.0.1:11435/api/chat")
        // Only loopback addresses can even be expressed.
        for address in ["http://192.168.1.20:11434", "https://127.0.0.1:11434", "http://ollama.com", "http://user:pw@127.0.0.1:11434"] {
            #expect(LoopbackEndpoint(address) == nil, "\(address)")
        }
        // A model name can't smuggle in an address or arguments, or name a cloud model.
        for bad in ["", "http://evil.example/m", "qwen3 --verbose", "gpt-oss:120b-cloud", "deepseek-v3.1:671b-cloud", "m:cloud"] {
            #expect(throws: AgentError.self) { try LocalTextReplyRequest.make(endpoint: .ollamaDefault, model: bad, text: "hi") }
        }
    }

    @Test func repliesAreReadWithoutThinkingAndEmptyOnesAreRefused() throws {
        func data(_ s: String) -> Data { Data(s.utf8) }
        #expect(try LocalTextReplyRequest.read(data(#"{"message":{"role":"assistant","content":"<think>hm</think>\n Paris."}}"#)) == "Paris.")
        #expect(throws: AgentError.self) { try LocalTextReplyRequest.read(data(#"{"message":{"content":"<think>only thinking"}}"#)) }
        #expect(throws: AgentError.self) { try LocalTextReplyRequest.read(data(#"{"message":{"content":"  "}}"#)) }
        #expect(throws: AgentError.self) { try LocalTextReplyRequest.read(data(#"{"error":"model not found"}"#)) }
        #expect(throws: AgentError.self) { try LocalTextReplyRequest.read(data("not json")) }
        let long = String(repeating: "a", count: 5000)
        #expect(try LocalTextReplyRequest.read(data(#"{"message":{"content":"\#(long)"}}"#)).count == LocalTextReplyRequest.maxCharacters + 1)
    }
}

/// Counts calls and can wait until cancelled.
private actor SendLog {
    var calls = 0
    func record() { calls += 1 }
}

@Suite("Freefall locked task")
@MainActor
struct FreefallLockedTaskTests {
    @Test func aReplyIsWrittenOnceAndStopIsSeenToEndIt() async throws {
        let log = SendLog()
        let task = FreefallLockedTask(taskID: "7", request: "summarise my day")
        let send: @Sendable (String, String) async throws -> AgentTextReply = { model, _ in
            await log.record()
            try await Task.sleep(for: .seconds(30))
            return AgentTextReply(text: "late", model: model)
        }
        let decision = FreefallLockedOutcome.Decision.textReply(model: instruct, why: "no usable plan")
        let first = task.state(after: .failed("Stopped after 8 turns without finishing"), decision: decision, send: send)
        guard case .running(let detail?) = first else {
            Issue.record("expected running")
            return
        }
        #expect(detail.contains("text-only reply"))
        // Further polls report the reply, and never start another one.
        #expect(task.state(after: .failed("x"), decision: decision, send: send) == first)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await log.calls == 1)

        #expect(await task.stop())
        #expect(task.replyState == .stopped)
        #expect(task.extras.reply == nil)
        #expect(await task.stop() == false) // nothing left to stop
    }

    @Test func aFinishedReplyIsShownAsTextOnlyFromTheLocalModel() async throws {
        let task = FreefallLockedTask(taskID: "8", request: "what's 2+2")
        var changed = false
        task.onChange = { changed = true }
        _ = task.state(after: .completed(nil), decision: .textReply(model: instruct, why: "no usable plan")) { model, text in
            #expect(text == "what's 2+2")
            return AgentTextReply(text: "4", model: model)
        }
        for _ in 0..<100 where !changed { try await Task.sleep(for: .milliseconds(10)) }
        #expect(changed)
        #expect(task.replyState == .completed("Text reply ready"))
        let reply = try #require(task.extras.reply)
        #expect(reply.heading == "Text reply from qwen3-vl:4b-instruct (local)")
        #expect(AgentTextReply.note == "Text only. Nothing was done on your Mac.")
        #expect(task.extras.preview == nil)
    }

    @Test func noReplyStartsAfterStopAndAFailedReplySaysSo() async throws {
        let stopped = FreefallLockedTask(taskID: "9", request: "x")
        #expect(await stopped.stop() == false)
        let state = stopped.state(after: .failed("Task failed"), decision: .textReply(model: instruct, why: "no usable plan")) { _, _ in
            Issue.record("must not send after a stop")
            return AgentTextReply(text: "", model: "")
        }
        #expect(state == .failed("Task failed"))
        #expect(stopped.replyState == nil)

        let failing = FreefallLockedTask(taskID: "10", request: "x")
        var changed = false
        failing.onChange = { changed = true }
        _ = failing.state(after: .completed(nil), decision: .textReply(model: instruct, why: "no usable plan")) { _, _ in
            throw AgentError.transport("The local model server didn't answer")
        }
        for _ in 0..<100 where !changed { try await Task.sleep(for: .milliseconds(10)) }
        #expect(failing.replyState == .failed("No usable plan, and the text reply didn't come: The local model server didn't answer"))
    }

    @Test func aPreviewIsKeptForThePhoneAndTheReportStands() {
        let task = FreefallLockedTask(taskID: "11", request: "x")
        let preview = AgentPreview(proposal: "Click Send", model: instruct, lockedBecause: locked)
        let state = task.state(after: .completed("Click Send"), decision: .preview(preview)) { _, _ in
            Issue.record("a preview never asks for a reply")
            return AgentTextReply(text: "", model: "")
        }
        #expect(state == .completed("Click Send"))
        #expect(task.extras == AgentTaskExtras(preview: preview))
        #expect(task.replyState == nil)
    }
}

@Suite("Freefall locked path never reaches input")
struct FreefallLockedPathInputTests {
    /// The measured instruct build (25 of 32) can't be put in Live, and a
    /// stored Live setting can't launch: the executor only ever gets `--mode dry-run`.
    @Test func theMeasuredModelStaysInDryRunWhateverIsStored() throws {
        let install = FreefallInstallation(python: URL(fileURLWithPath: "/opt/ff/python/bin/python3"),
                                           executor: URL(fileURLWithPath: "/opt/ff/freefall-client"), origin: "test")
        var settings = FreefallSettings()
        settings.choose(.local(model: instruct))
        settings.liveConfirmedOnFixture = true
        #expect(throws: AgentError.self) { try settings.setMode(.live, modelDigest: instructDigest) }
        #expect(FreefallReliability.verdict(for: .local(model: instruct), digest: instructDigest).reason == locked)

        settings.mode = .live // as if an old build had stored it
        #expect(throws: AgentError.self) {
            try FreefallLaunchPlan.make(installation: install, settings: settings, port: 18_766, home: URL(fileURLWithPath: "/tmp/sr-ff"),
                                        modelEndpoint: .ollamaDefault, modelDigest: instructDigest)
        }
        #expect(settings.enforceReliability(modelDigest: instructDigest) == locked)
        #expect(settings.mode == .dryRun)
        let plan = try FreefallLaunchPlan.make(installation: install, settings: settings, port: 18_766,
                                               home: URL(fileURLWithPath: "/tmp/sr-ff"), modelEndpoint: .ollamaDefault,
                                               modelDigest: instructDigest)
        let mode = try #require(plan.executor.arguments.firstIndex(of: "--mode"))
        #expect(plan.executor.arguments[mode + 1] == "dry-run")
        #expect(!plan.executor.arguments.contains("background"))
    }

    /// Nothing in the agent, preview or reply code can post input: no event,
    /// accessibility-action or script APIs, and the reply path calls no Freefall tool.
    @Test func thePreviewAndReplyCodeHasNoWayToPostInput() throws {
        let inputAPIs = ["CGEvent", "CGEventPost", "AXUIElementPerformAction", "AXUIElementSetAttributeValue", "postToPid",
                         "NSAppleScript", "InputInjector", "IOHIDPostEvent", "CGWarpMouseCursorPosition"]
        let dirs = ["SkydiveAgents", "SkydiveAgents/Freefall", "SkydiveCore/Agents", "SkydiveTrayUI"]
        var checked = 0
        for dir in dirs {
            let folder = sources.appendingPathComponent(dir)
            for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) where name.hasSuffix(".swift") {
                let text = try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
                for api in inputAPIs { #expect(!text.contains(api), "\(dir)/\(name) mentions \(api)") }
                checked += 1
            }
        }
        #expect(checked >= 15)
        let reply = try String(contentsOf: sources.appendingPathComponent("SkydiveAgents/Freefall/FreefallTextReply.swift"), encoding: .utf8)
        for forbidden in ["callTool", "FreefallPin", "freefall_", "Process(", "MCPClient", "\"tools\""] {
            #expect(!reply.contains(forbidden), "the text reply path mentions \(forbidden)")
        }
    }
}

/// One real call to the installed local model, only when asked:
/// `SKYDIVE_OLLAMA_SMOKE=1 SkydiveKit/test.sh --filter LocalModelSmoke`.
/// Loopback only; prints timing and length, never the reply.
@Suite("Local model smoke")
struct LocalModelSmokeTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SKYDIVE_OLLAMA_SMOKE"] == "1", "set SKYDIVE_OLLAMA_SMOKE=1"))
    func aRealTextOnlyReplyFromTheInstalledModel() async throws {
        let model = ProcessInfo.processInfo.environment["SKYDIVE_OLLAMA_MODEL"] ?? instruct
        let replier = LocalTextReplier(endpoint: .ollamaDefault, model: model)
        let start = ContinuousClock.now
        let reply = try await replier.reply(to: "In one short sentence: what is the capital of France?")
        let elapsed = ContinuousClock.now - start
        print("local-model-smoke model=\(reply.model) seconds=\(elapsed) chars=\(reply.text.count) mentionsParis=\(reply.text.lowercased().contains("paris"))")
        #expect(reply.model == model)
        #expect(reply.text.lowercased().contains("paris"))
    }
}
