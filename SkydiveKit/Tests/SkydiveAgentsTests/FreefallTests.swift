import Foundation
import Testing
@testable import SkydiveAgents
import SkydiveCore

private let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
private let install = FreefallInstallation(python: URL(fileURLWithPath: "/opt/ff/python/bin/python3"),
                                           executor: URL(fileURLWithPath: "/opt/ff/freefall-client"), origin: "test")

private func plan(_ settings: FreefallSettings, secrets: [String: String] = [:], home: String = "/tmp/sr-ff") throws -> FreefallLaunchPlan {
    try FreefallLaunchPlan.make(installation: install, settings: settings, port: 18_765, home: URL(fileURLWithPath: home),
                                modelEndpoint: .ollamaManaged, secrets: secrets)
}

@Suite("Freefall launch plan")
struct FreefallPlanTests {
    @Test func localModeIsLoopbackKeylessAndDryRunFirst() throws {
        var settings = FreefallSettings()
        settings.choose(.local(model: "qwen3-vl:4b"))
        let p = try plan(settings, secrets: ["OPENROUTER_API_KEY": "should-not-pass"])
        #expect(p.serve.arguments == ["-I", "-B", "-u", "/tmp/sr-ff/skydive_freefall_serve.py", "serve", "--host", "127.0.0.1",
                                      "--port", "18765", "--provider", "ollama:qwen3-vl:4b", "--decider", "local", "--stt", "whisper-local"])
        #expect(p.serveShimPath.path == "/tmp/sr-ff/skydive_freefall_serve.py")
        for command in [p.serve, p.executor, p.mcp] {
            #expect(command.environment["HOME"] == "/tmp/sr-ff")
            #expect(command.environment["FREEFALL_PORT"] == "18765")
            #expect(!command.environment.keys.contains { $0.hasSuffix("_API_KEY") || $0.hasSuffix("_TOKEN") })
            #expect(command.environment["FREEFALL_POINTER"] == nil && command.environment["FREEFALL_DEXTER_URL"] == nil)
        }
        #expect(p.serve.environment["FREEFALL_OLLAMA_BASE_URL"] == "http://127.0.0.1:11435/v1")
        #expect(p.serve.environment["FREEFALL_GROUNDER"] == "")
        #expect(p.serve.environment["FREEFALL_EXIT_WITH_APP"] == "1")
        #expect(p.executor.arguments == ["connect", "--brain", "ws://127.0.0.1:18765/v1/session", "--mode", "dry-run",
                                         "--confirmations", "on", "--interrupt-on-input", "yes", "--capture", "screen"])
        #expect(p.mcp.arguments == ["-I", "-B", "-u", "/tmp/sr-ff/skydive_freefall_mcp.py"])
        #expect(p.controlSocket.path == "/tmp/sr-ff/.freefall/control-18765.sock")
    }

    @Test func liveNeedsAReliableModelAndAFixtureCheck() throws {
        let digest = "d1"
        let reliable = [FreefallReliabilityRecord(model: "qwen3-vl:4b-instruct", digest: digest, coordinateSpace: .norm1000,
                                                  passed: 31, runs: 32, measured: "test")]
        var settings = FreefallSettings()
        settings.choose(.local(model: "qwen3-vl:4b-instruct"))
        settings.liveConfirmedOnFixture = true
        // The shipped measurements don't cover it; a record for other weights doesn't count.
        #expect(throws: AgentError.self) { try settings.setMode(.live, modelDigest: digest) }
        #expect(throws: AgentError.self) { try settings.setMode(.live, modelDigest: "other", records: reliable) }
        #expect(throws: AgentError.self) { try settings.setMode(.live, modelDigest: nil, records: reliable) }
        settings.liveConfirmedOnFixture = false
        #expect(throws: AgentError.self) { try settings.setMode(.live, modelDigest: digest, records: reliable) }
        settings.liveConfirmedOnFixture = true
        try settings.setMode(.live, modelDigest: digest, records: reliable)
        #expect(settings.mode == .live)

        // The plan refuses Live without proof for these weights, whatever the stored setting says.
        settings.capture = .app("TextEdit")
        #expect(throws: AgentError.self) { try plan(settings) }
        let p = try FreefallLaunchPlan.make(installation: install, settings: settings, port: 18_765, home: URL(fileURLWithPath: "/tmp/sr-ff"),
                                            modelEndpoint: .ollamaManaged, secrets: [:], modelDigest: digest,
                                            testEnvironment: [:], testProvider: nil, reliability: reliable)
        #expect(p.executor.arguments.suffix(6) == ["--interrupt-on-input", "yes", "--capture", "app", "--target-app", "TextEdit"])
        #expect(p.executor.arguments.contains("background"))

        // New weights put a stored Live setting back to Dry run, and say why.
        var stale = settings
        #expect(stale.enforceReliability(modelDigest: "new-weights", records: reliable) != nil)
        #expect(stale.mode == .dryRun)
        var kept = settings
        #expect(kept.enforceReliability(modelDigest: digest, records: reliable) == nil)
        #expect(kept.mode == .live)

        settings.choose(.local(model: "qwen3-vl:8b"))
        #expect(settings.mode == .dryRun)
        #expect(!settings.liveConfirmedOnFixture)
    }

    @Test func noMeasuredModelMeetsTheBarYet() {
        for record in FreefallReliability.records {
            let verdict = FreefallReliability.verdict(for: .local(model: record.model), digest: record.digest)
            #expect(!verdict.isAllowed, "\(record.model)")
        }
        let thinking = FreefallReliability.verdict(for: .local(model: "qwen3-vl:4b"),
                                                   digest: "a1b29c246319cdcb1f3842f36d29f198f737c0cf516ba1bcba34b1b974e87980")
        #expect(thinking.reason == "Live stays off: qwen3-vl:4b landed 3 of 32 checks (needs 29 of 32)")
        #expect(FreefallReliability.verdict(for: .local(model: "llava:7b"), digest: "x").reason
                == "Live stays off: llava:7b hasn't been through the reliability check")
        #expect(!FreefallReliability.verdict(for: .demo, digest: nil).isAllowed)
        #expect(!FreefallReliability.verdict(for: .cloud(provider: "openrouter", model: "m"), digest: nil).isAllowed)
        // Too few runs never establishes anything, however good.
        let short = [FreefallReliabilityRecord(model: "m:1", digest: "d", coordinateSpace: .auto, passed: 10, runs: 10, measured: "test")]
        #expect(!FreefallReliability.verdict(for: .local(model: "m:1"), digest: "d", records: short).isAllowed)
        // A record measured in another coordinate space doesn't count.
        let otherSpace = [FreefallReliabilityRecord(model: "qwen3-vl:4b-instruct", digest: "d", coordinateSpace: .pixels,
                                                    passed: 32, runs: 32, measured: "test")]
        #expect(!FreefallReliability.verdict(for: .local(model: "qwen3-vl:4b-instruct"), digest: "d", records: otherSpace).isAllowed)
    }

    @Test func eachModelsClicksAreReadTheWayItWritesThem() throws {
        let qwen3 = FreefallModelProfile.profile(for: "qwen3-vl:4b-instruct")
        #expect(qwen3.coordinateSpace == .norm1000 && !qwen3.thinkingOnly)
        #expect(FreefallModelProfile.profile(for: "qwen3-vl:4b").thinkingOnly)
        #expect(FreefallModelProfile.profile(for: "qwen3-vl").thinkingOnly)
        #expect(FreefallModelProfile.profile(for: "qwen3-vl:8b-thinking").thinkingOnly)
        let hf = FreefallModelProfile.profile(for: "hf.co/Qwen/Qwen3-VL-4B-Instruct-GGUF:Q4_K_M")
        #expect(hf.coordinateSpace == .norm1000 && !hf.thinkingOnly)
        #expect(FreefallModelProfile.profile(for: "qwen2.5vl:7b").coordinateSpace == .pixels)
        #expect(FreefallModelProfile.profile(for: "llava:7b").coordinateSpace == .auto)
        #expect(FreefallModelProfile.profile(for: "gemma3:4b").coordinateSpace == .auto)

        var settings = FreefallSettings()
        settings.choose(.local(model: "qwen3-vl:4b-instruct"))
        #expect(try plan(settings).serve.environment["FREEFALL_COORDINATE_SPACE"] == "norm1000")
        settings.choose(.local(model: "qwen2.5vl:7b"))
        #expect(try plan(settings).serve.environment["FREEFALL_COORDINATE_SPACE"] == "pixels")
        settings.choose(.local(model: "llava:7b"))
        #expect(try plan(settings).serve.environment["FREEFALL_COORDINATE_SPACE"] == nil)
        // Only the service gets it; the executor and the bridge don't read it.
        settings.choose(.local(model: "qwen3-vl:4b-instruct"))
        let p = try plan(settings)
        #expect(p.executor.environment["FREEFALL_COORDINATE_SPACE"] == nil && p.mcp.environment["FREEFALL_COORDINATE_SPACE"] == nil)
        // Moonlid's planner notes: for every model on this Mac, never for the demo or a cloud planner.
        #expect(p.serve.environment[FreefallPlannerShim.notesVariable] == "local")
        #expect(p.executor.environment[FreefallPlannerShim.notesVariable] == nil && p.mcp.environment[FreefallPlannerShim.notesVariable] == nil)
        settings.choose(.local(model: "llava:7b"))
        #expect(try plan(settings).serve.environment[FreefallPlannerShim.notesVariable] == "local")
        settings.choose(.demo)
        #expect(try plan(settings).serve.environment[FreefallPlannerShim.notesVariable] == nil)
        settings.choose(.cloud(provider: "openrouter", model: "m"))
        #expect(try plan(settings, secrets: ["OPENROUTER_API_KEY": "k"]).serve.environment[FreefallPlannerShim.notesVariable] == nil)
    }

    @Test func demoIsDryRunOnlyAndCloudNeedsAKey() throws {
        var settings = FreefallSettings()
        settings.choose(.demo)
        #expect(try plan(settings).serve.arguments.contains("fake:demo"))
        settings.liveConfirmedOnFixture = true
        #expect(throws: AgentError.self) { try settings.setMode(.live, modelDigest: nil) }

        settings.choose(.cloud(provider: "openrouter", model: "google/gemini-3.1-flash-lite"))
        #expect(throws: AgentError.self) { try plan(settings) }
        let p = try plan(settings, secrets: ["OPENROUTER_API_KEY": "sk-test"])
        #expect(p.serve.environment["OPENROUTER_API_KEY"] == "sk-test")
        #expect(p.executor.environment["OPENROUTER_API_KEY"] == nil)
        #expect(p.mcp.environment["OPENROUTER_API_KEY"] == nil)
        #expect(settings.location == .cloud(provider: "openrouter", model: "google/gemini-3.1-flash-lite"))
        #expect(throws: AgentError.self) { try plan(FreefallSettings()) }
    }

    @Test func theControlSocketPathMustFit() {
        var settings = FreefallSettings()
        settings.choose(.demo)
        #expect(throws: AgentError.self) { try plan(settings, home: "/tmp/" + String(repeating: "x", count: 90)) }
    }

    @Test func cloudConsentIsSpecific() {
        let consent = CloudConsent(provider: "openrouter", model: "m", acceptedAt: Date(), capture: .app("TextEdit"))
        #expect(consent.covers(.cloud(provider: "openrouter", model: "m"), capture: .app("TextEdit")))
        #expect(!consent.covers(.cloud(provider: "openrouter", model: "m2"), capture: .app("TextEdit")))
        #expect(!consent.covers(.cloud(provider: "openrouter", model: "m"), capture: .screen))
        #expect(CloudConsent.disclosure(provider: "openrouter", model: "m", capture: .screen).first!.contains("every window"))
    }

    @Test func taskStatesFollowUpstream() {
        #expect(FreefallTaskState.read(["state": .string("active"), "notes": .array([])]) == .running(nil))
        #expect(FreefallTaskState.read(["state": .string("queued")]) == .running(nil))
        #expect(FreefallTaskState.read(["state": .string("done"), "notes": .array([.string("ok")])]) == .completed("ok"))
        #expect(FreefallTaskState.read(["state": .string("stopped"), "notes": .array([])]) == .stopped)
        #expect(FreefallTaskState.read(["state": .string("stopped"), "notes": .array([.string("Task exceeded its time limit")])])
                == .failed("Task exceeded its time limit"))
        #expect(FreefallAgent.clean("Error executing tool freefall_run_task: busy, stop the active task first") == "busy, stop the active task first")
    }
}

/// Where the Freefall under test comes from: the reviewed checkout's .venv,
/// or the runtime the Mac app carries (scripts/bundle-freefall.sh).
enum FreefallSource: String, CustomStringConvertible, Sendable, CaseIterable {
    case checkout, bundle
    var description: String { rawValue }

    /// test.sh sets these when they exist.
    var installation: FreefallInstallation? {
        let env = ProcessInfo.processInfo.environment
        let candidate: FreefallInstallation
        switch self {
        case .checkout:
            guard let path = env["SKYDIVE_FREEFALL_CHECKOUT"] else { return nil }
            candidate = .checkout(URL(fileURLWithPath: path))
        case .bundle:
            // The folder that holds Freefall/, as an app's Resources does.
            guard let path = env["SKYDIVE_FREEFALL_BUNDLE"] else { return nil }
            candidate = .bundled(resources: URL(fileURLWithPath: path))
        }
        return FileManager.default.isExecutableFile(atPath: candidate.python.path) ? candidate : nil
    }

    static var available: [FreefallSource] { allCases.filter { $0.installation != nil } }
}

/// Runs the pinned Freefall brain and MCP bridge for real, with a stand-in
/// executor (dry-run, no screen, no input) instead of the Swift executor,
/// once per available source: the checkout and the bundled runtime.
@Suite("Freefall end to end (pinned, dry run)", .serialized)
@MainActor
struct FreefallEndToEndTests {
    func makeAgent(provider: String, home: URL, source: FreefallSource, planner: FreefallSettings.Planner = .demo,
                   script: String = "freefall_slow_script.txt",
                   sendTextReply: @escaping @Sendable (LocalTextReplier, String) async throws -> AgentTextReply = { _, _ in
                       throw AgentError.unsupported("no text replies in this test")
                   }) -> FreefallAgent {
        let installation = source.installation!
        let python = installation.python
        var settings = FreefallSettings()
        settings.choose(planner)
        let standIn = fixtures.appendingPathComponent("freefall_standin_executor.py").path
        return FreefallAgent(.init(
            settings: { settings },
            installation: { installation },
            modelReadiness: { _ in .ready },
            makePlan: { settings, installation in
                guard let port = FreefallSupervisor.freePort() else { throw AgentError.transport("no port") }
                return try FreefallLaunchPlan.make(installation: installation, settings: settings, port: port, home: home,
                                                   modelEndpoint: .ollamaDefault, secrets: [:],
                                                   testEnvironment: ["FREEFALL_FAKE_SCRIPT_FILE": fixtures.appendingPathComponent(script).path],
                                                   testProvider: provider)
            },
            executorOverride: { command in
                .command(.init(executable: python, arguments: ["-I", "-B", standIn, Self.brainURL(command)],
                               environment: command.environment, workingDirectory: command.workingDirectory))
            },
            sendTextReply: sendTextReply))
    }

    /// Where the executor was told to connect: the approval relay, not the service.
    nonisolated static func brainURL(_ command: FreefallLaunchPlan.Command) -> String {
        guard let index = command.arguments.firstIndex(of: "--brain") else { return "" }
        return command.arguments[index + 1]
    }

    func shortHome() throws -> URL {
        let home = URL(fileURLWithPath: "/tmp").appendingPathComponent("srff-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    func coordinator(_ agent: FreefallAgent) async -> AgentCoordinator {
        let c = AgentCoordinator(registry: AgentRegistry([ManualDesktopAgent(), agent]), initial: .freefall,
                                 sleep: { try? await Task.sleep(for: $0) })
        c.stopTimeout = .seconds(15)
        c.pollInterval = .milliseconds(250)
        await c.start()
        await c.refreshReadiness()
        return c
    }

    func waitForTerminal(_ c: AgentCoordinator) async throws {
        for _ in 0..<80 {
            await c.refreshStatus()
            if c.task?.state.isTerminal == true { return }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    @Test(.enabled(if: !FreefallSource.available.isEmpty, "set SKYDIVE_FREEFALL_CHECKOUT or SKYDIVE_FREEFALL_BUNDLE"),
          arguments: FreefallSource.available)
    func aDryRunTaskCompletesThroughTheRealBridge(source: FreefallSource) async throws {
        let home = try shortHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let agent = makeAgent(provider: "fake:demo", home: home, source: source)
        let c = await coordinator(agent)
        defer { Task { @MainActor in await agent.deactivate() } }
        #expect(c.phase == .ready, "\(c.phaseLabel)")
        #expect(c.readiness[.freefall] == .ready)
        #expect(c.allowedActions.contains(.submitText))
        let sent = await c.submit(text: "show me a dry run", requestID: UUID(), generation: c.generation, agent: .freefall)
        #expect(sent.isOK, "\(sent.detail)")
        #expect(c.task?.taskID == "1")
        try await waitForTerminal(c)
        #expect(c.task?.state == .completed("dry run finished, nothing was sent to your apps"))
        // The phone gets it as a preview from the scripted demo, not from a model.
        #expect(c.task?.preview == AgentPreview(proposal: "dry run finished, nothing was sent to your apps", model: nil,
                                                lockedBecause: "The demo only runs as a dry run"))
        #expect(c.task?.reply == nil)
    }

    /// A planner that only thinks and never writes a command: Freefall gives
    /// up, and the same local model is asked once for a text-only reply (here
    /// a stand-in, so no model runs). Nothing reaches the executor.
    @Test(.enabled(if: !FreefallSource.available.isEmpty, "set SKYDIVE_FREEFALL_CHECKOUT or SKYDIVE_FREEFALL_BUNDLE"),
          arguments: FreefallSource.available)
    func noUsablePlanBecomesATextOnlyReply(source: FreefallSource) async throws {
        let home = try shortHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let asked = AskLog()
        let agent = makeAgent(provider: "fake:nocommand", home: home, source: source, planner: .local(model: "qwen3-vl:4b-instruct"),
                              script: "freefall_no_command_script.txt") { replier, text in
            await asked.record(endpoint: replier.endpoint, model: replier.model, text: text)
            return AgentTextReply(text: "stand-in reply", model: replier.model)
        }
        let c = await coordinator(agent)
        defer { Task { @MainActor in await agent.deactivate() } }
        #expect(c.phase == .ready, "\(c.phaseLabel)")
        let sent = await c.submit(text: "what time is it in Tokyo", requestID: UUID(), generation: c.generation, agent: .freefall)
        #expect(sent.isOK, "\(sent.detail)")
        for _ in 0..<160 {
            await c.refreshStatus()
            if c.task?.state.isTerminal == true { break }
            try await Task.sleep(for: .milliseconds(250))
        }
        #expect(c.task?.state == .completed("Text reply ready"), "\(String(describing: c.task?.state))")
        #expect(c.task?.reply == AgentTextReply(text: "stand-in reply", model: "qwen3-vl:4b-instruct"))
        #expect(c.task?.preview == nil)
        let calls = await asked.calls
        #expect(calls.count == 1)
        #expect(calls.first?.endpoint == .ollamaDefault)
        #expect(calls.first?.text == "what time is it in Tokyo")
    }

    /// The real thing, only when asked (`SKYDIVE_OLLAMA_SMOKE=1`): the installed
    /// instruct model plans a dry run against the stand-in's synthetic frame
    /// (no screen capture, no input). Whatever it does, the phone gets either a
    /// preview from the model or a text-only reply from it. Prints the path and
    /// timing, never the model's words.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SKYDIVE_OLLAMA_SMOKE"] == "1" && FreefallSource.available.contains(.bundle),
                   "set SKYDIVE_OLLAMA_SMOKE=1 with the bundled runtime"))
    func aRealLocalModelDryRunEndsInAPreviewOrATextReply() async throws {
        let model = ProcessInfo.processInfo.environment["SKYDIVE_OLLAMA_MODEL"] ?? "qwen3-vl:4b-instruct"
        let home = try shortHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let installation = FreefallSource.bundle.installation!
        var settings = FreefallSettings()
        settings.choose(.local(model: model))
        let standIn = fixtures.appendingPathComponent("freefall_standin_executor.py").path
        let agent = FreefallAgent(.init(
            settings: { settings }, installation: { installation }, modelReadiness: { _ in .ready },
            makePlan: { settings, installation in
                guard let port = FreefallSupervisor.freePort() else { throw AgentError.transport("no port") }
                return try FreefallLaunchPlan.make(installation: installation, settings: settings, port: port, home: home,
                                                   modelEndpoint: .ollamaDefault)
            },
            executorOverride: { command in
                .command(.init(executable: installation.python, arguments: ["-I", "-B", standIn, Self.brainURL(command)],
                               environment: command.environment, workingDirectory: command.workingDirectory))
            }))
        let c = await coordinator(agent)
        defer { Task { @MainActor in await agent.deactivate() } }
        #expect(c.phase == .ready, "\(c.phaseLabel)")
        let start = ContinuousClock.now
        let sent = await c.submit(text: "What is the capital of France?", requestID: UUID(), generation: c.generation, agent: .freefall)
        #expect(sent.isOK, "\(sent.detail)")
        var sawReplyBeingWritten = false
        for _ in 0..<480 {
            await c.refreshStatus()
            if case .running(let detail?) = c.task?.state, detail.contains("text-only reply") { sawReplyBeingWritten = true }
            if c.task?.state.isTerminal == true { break }
            try await Task.sleep(for: .milliseconds(250))
        }
        let task = try #require(c.task)
        let path = task.reply != nil ? "text reply" : task.preview != nil ? "preview" : "neither"
        print("freefall-real-model-smoke model=\(model) path=\(path) seconds=\(ContinuousClock.now - start) "
              + "replyChars=\(task.reply?.text.count ?? 0) previewChars=\(task.preview?.proposal.count ?? 0) "
              + "sawReplyBeingWritten=\(sawReplyBeingWritten) state=\(task.state.isTerminal ? "terminal" : "not terminal")")
        #expect(task.state.isTerminal)
        #expect(task.reply?.model == model || task.preview?.model == model)
    }

    /// The owner picks another model on the Mac while a task runs: that task
    /// keeps the session (and model) it started with and is attributed to it,
    /// no new task goes to the old model, and selecting Freefall again starts
    /// a session with the new one under a new selection generation.
    @Test(.enabled(if: !FreefallSource.available.isEmpty, "set SKYDIVE_FREEFALL_CHECKOUT or SKYDIVE_FREEFALL_BUNDLE"),
          arguments: FreefallSource.available)
    func aModelChangedMidTaskWaitsForTheOwnerToSelectFreefallAgain(source: FreefallSource) async throws {
        final class Box { var settings = FreefallSettings(); var planned: [FreefallSettings.Planner?] = [] }
        let home = try shortHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let box = Box()
        box.settings.choose(.local(model: "model-a:1"))
        let installation = source.installation!
        let standIn = fixtures.appendingPathComponent("freefall_standin_executor.py").path
        let agent = FreefallAgent(.init(
            settings: { box.settings }, installation: { installation }, modelReadiness: { _ in .ready },
            makePlan: { settings, installation in
                box.planned.append(settings.planner)
                guard let port = FreefallSupervisor.freePort() else { throw AgentError.transport("no port") }
                return try FreefallLaunchPlan.make(installation: installation, settings: settings, port: port, home: home,
                                                   modelEndpoint: .ollamaDefault, secrets: [:], testEnvironment: [:],
                                                   testProvider: "fake:demo")
            },
            executorOverride: { command in
                .command(.init(executable: installation.python, arguments: ["-I", "-B", standIn, Self.brainURL(command)],
                               environment: command.environment, workingDirectory: command.workingDirectory))
            },
            liveRefusal: {
                guard case .local(let model)? = box.settings.planner else { return nil }
                return "Live stays off for \(model)"
            }))
        let c = await coordinator(agent)
        defer { Task { @MainActor in await agent.deactivate() } }
        #expect(c.phase == .ready, "\(c.phaseLabel)")
        let first = c.generation
        #expect(await c.submit(text: "show me a dry run", requestID: UUID(), generation: first, agent: .freefall).isOK)

        // Mid-task, on the Mac: another model.
        box.settings.choose(.local(model: "model-b:1"))
        await c.refreshReadiness()
        #expect(c.readiness[.freefall] == .needsFix("Select Freefall again to switch to model-b:1"))
        try await waitForTerminal(c)
        #expect(c.task?.preview == AgentPreview(proposal: "dry run finished, nothing was sent to your apps", model: "model-a:1",
                                                lockedBecause: "Live stays off for model-a:1"))
        // Nothing new goes to the old session, through the coordinator or the adapter itself.
        let refused = await c.submit(text: "again", requestID: UUID(), generation: first, agent: .freefall)
        #expect(refused.detail == "Select Freefall again to switch to model-b:1")
        await #expect(throws: AgentError.notReady("Select Freefall again to switch to model-b:1")) {
            try await agent.submit(text: "again", requestID: UUID())
        }

        // Selecting Freefall again: a new session on the new model, a new generation.
        #expect(await c.select(.freefall).isOK)
        #expect(c.generation > first)
        #expect(box.planned == [.local(model: "model-a:1"), .local(model: "model-b:1")])
        #expect(c.readiness[.freefall] == .ready)
        #expect(await c.submit(text: "show me a dry run", requestID: UUID(), generation: first, agent: .freefall).isOK == false)
        #expect(await c.submit(text: "show me a dry run", requestID: UUID(), generation: c.generation, agent: .freefall).isOK)
        try await waitForTerminal(c)
        #expect(c.task?.preview?.model == "model-b:1")
        #expect(c.task?.preview?.lockedBecause == "Live stays off for model-b:1")
    }

    @Test(.enabled(if: !FreefallSource.available.isEmpty, "set SKYDIVE_FREEFALL_CHECKOUT or SKYDIVE_FREEFALL_BUNDLE"),
          arguments: FreefallSource.available)
    func stopIsVerifiedAndALostExecutorFailsClosed(source: FreefallSource) async throws {
        let home = try shortHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let agent = makeAgent(provider: "fake:slow", home: home, source: source)
        let c = await coordinator(agent)
        #expect(c.phase == .ready, "\(c.phaseLabel)")
        let sent = await c.submit(text: "slow scripted task", requestID: UUID(), generation: c.generation, agent: .freefall)
        #expect(sent.isOK, "\(sent.detail)")
        await c.refreshStatus()
        #expect(c.task?.state == .running(nil))
        let stopped = await c.stop(requestID: UUID())
        #expect(stopped.isOK, "\(stopped.detail)")
        #expect(c.task?.state == .stopped)

        // Take the executor away: nothing may run, through the adapter or the bridge itself.
        let supervisor = try #require(agent.supervisor)
        let pids = supervisor.pids
        #expect(pids.count == 2)
        kill(pids[1], SIGTERM)
        for _ in 0..<40 where supervisor.probe() != .noExecutor { try await Task.sleep(for: .milliseconds(100)) }
        #expect(supervisor.probe() == .noExecutor)
        let refused = await c.submit(text: "should not run", requestID: UUID(), generation: c.generation, agent: .freefall)
        #expect(!refused.isOK)
        #expect(refused.detail.contains("executor"), "\(refused.detail)")
        // Even with the coordinator's readiness check skipped, the adapter itself refuses.
        await #expect(throws: AgentError.notReady("Freefall's executor isn't attached; nothing was sent")) {
            try await agent.submit(text: "should not run", requestID: UUID())
        }
        let direct = try await #require(supervisor.client).callTool(FreefallPin.runTask, arguments: ["text": .string("x"), "mode": .string("dry-run")])
        #expect(direct.isError)
        #expect(direct.text.contains("executor not attached"))

        // Deselecting stops the brain.
        #expect(await c.select(.manual).isOK)
        for _ in 0..<40 where kill(pids[0], 0) == 0 { try await Task.sleep(for: .milliseconds(100)) }
        #expect(kill(pids[0], 0) != 0)
    }
}

/// Moonlid's planner shim, run against the pinned Freefall (the checkout or
/// the bundled runtime): what it changes in the service, and what it leaves.
@Suite("Freefall planner shim")
struct FreefallPlannerShimTests {
    static let probe = #"""
    import json, runpy, sys
    shim = runpy.run_path(sys.argv[1], run_name="moonlid_planner_shim")
    import freefall.commands as c

    def read(line, space="pixels"):
        p = c.LineParser(width=1280, height=800, space=space)
        out = []
        for item in p.feed(line + "\n") + p.flush():
            out.append({"ok": isinstance(item, c.Command), "raw": item.raw, "args": getattr(item, "args", None)})
        return out

    import freefall.brain.loop as loop
    import freefall.brain.prompt as prompt

    def prompts():
        kw = dict(platform="macos", app_client=True, draw=False)
        return {"plan": loop.system_prompt("norm1000", **kw), "guide": loop.system_prompt("norm1000", guide=True, **kw)}

    upstream = prompts()
    before = read("click 590 567 [left]", "norm1000")
    shim["apply"]({"SKYDIVE_PLANNER_NOTES": sys.argv[2]} if len(sys.argv) > 2 else {})
    shim["apply"]({"SKYDIVE_PLANNER_NOTES": "local"})  # a second apply changes nothing
    lines = ["click 590 567 [left]", "1. click 10 20 [right]", "click 10 20 [x2]", "click 10 20 [left|right|middle]",
             "click 10 20 [middle] [x3]", 'type "[left]"', "click 10 20 left"]
    now = prompts()
    print(json.dumps({"before": before, "grid": read("click 590 567 [left]", "norm1000"),
                      "after": {line: read(line) for line in lines},
                      "planAdded": now["plan"][len(upstream["plan"]):] if now["plan"].startswith(upstream["plan"]) else None,
                      "guideUnchanged": now["guide"] == upstream["guide"],
                      "upstreamPromptUnchanged": prompt.system_prompt("norm1000", platform="macos", app_client=True, draw=False)
                          == upstream["plan"],
                      "notes": shim["LOCAL_NOTES"]}, default=str))
    """#

    struct Line: Decodable { var ok: Bool; var raw: String; var args: [String: JSONValue]? }
    struct Probe: Decodable {
        var before: [Line]; var grid: [Line]; var after: [String: [Line]]
        var planAdded: String?; var guideUnchanged: Bool; var upstreamPromptUnchanged: Bool; var notes: String
    }

    func run(_ source: FreefallSource, notes: String?) throws -> Probe {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("srff-shim-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let shim = dir.appendingPathComponent(FreefallPlannerShim.fileName)
        try Data(FreefallPlannerShim.source.utf8).write(to: shim)
        let process = Process()
        process.executableURL = source.installation!.python
        process.arguments = ["-I", "-B", "-c", Self.probe, shim.path] + (notes.map { [$0] } ?? [])
        process.environment = ChildEnvironmentBuilder.minimal(home: dir.path)
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        return try JSONDecoder().decode(Probe.self, from: data)
    }

    @Test(.enabled(if: !FreefallSource.available.isEmpty, "set SKYDIVE_FREEFALL_CHECKOUT or SKYDIVE_FREEFALL_BUNDLE"),
          arguments: FreefallSource.available)
    func bracketedClickOptionsAreReadAndNothingElseChanges(source: FreefallSource) throws {
        let probe = try run(source, notes: nil)

        // Unchanged Freefall refuses the bracket; with the shim it's a left click, on the grid as on pixels.
        #expect(probe.before.map(\.ok) == [false])
        #expect(probe.grid.map(\.raw) == ["click 755 453 left"])
        func only(_ line: String) -> Line? { probe.after[line]?.count == 1 ? probe.after[line]?.first : nil }
        #expect(only("click 590 567 [left]")?.raw == "click 590 567 left")
        #expect(only("1. click 10 20 [right]")?.args?["button"] == .string("right"))
        #expect(only("click 10 20 [x2]")?.args?["count"] == .number(2))
        #expect(only("click 10 20 [middle] [x3]")?.raw == "click 10 20 middle x3")
        // Anything that isn't one known option stays refused; other lines are untouched.
        #expect(only("click 10 20 [left|right|middle]")?.ok == false)
        #expect(only(#"type "[left]""#)?.args?["text"] == .string("[left]"))
        #expect(only("click 10 20 left")?.raw == "click 10 20 left")
        // Without the notes variable the planner's prompt is Freefall's own.
        #expect(probe.planAdded == "")
        #expect(probe.guideUnchanged && probe.upstreamPromptUnchanged)
    }

    @Test(.enabled(if: !FreefallSource.available.isEmpty, "set SKYDIVE_FREEFALL_CHECKOUT or SKYDIVE_FREEFALL_BUNDLE"),
          arguments: FreefallSource.available)
    func aLocalModelsPromptEndsWithTheNotesAndGuideIsLeftAlone(source: FreefallSource) throws {
        let probe = try run(source, notes: "local")
        #expect(probe.planAdded == probe.notes)
        #expect(probe.notes.contains("click the field first, then type"))
        #expect(probe.guideUnchanged, "Guide mode never types, so its prompt is Freefall's own")
        #expect(probe.upstreamPromptUnchanged, "only the planner loop's prompt is wrapped")
        // Notes are fixed text in the app: nothing in them comes from the phone or the task.
        #expect(FreefallPlannerShim.source.contains(probe.notes.trimmingCharacters(in: .newlines)))
    }
}

private actor AskLog {
    struct Call: Sendable { var endpoint: LoopbackEndpoint; var model: String; var text: String }
    var calls: [Call] = []
    func record(endpoint: LoopbackEndpoint, model: String, text: String) { calls.append(Call(endpoint: endpoint, model: model, text: text)) }
}
