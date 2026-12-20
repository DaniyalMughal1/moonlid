import Foundation
import Testing
@testable import SkydiveAgents
import SkydiveAgentFixture
import SkydiveCore

private func examplesURL() -> URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Examples")
}

private func exampleProfile() throws -> AgentProfile {
    try AgentProfile.load(Data(contentsOf: examplesURL().appendingPathComponent("fixture.local.json")))
}

private func fixtureTransport(_ server: FixtureAgentServer) -> InMemoryMCPTransport {
    InMemoryMCPTransport { line, reply in
        if let out = server.handle(line) { reply(out) }
    }
}

@MainActor
private func coordinator(with agent: ProfileAgent) async -> AgentCoordinator {
    let registry = AgentRegistry([ManualDesktopAgent(), agent])
    let c = AgentCoordinator(registry: registry, initial: agent.profile.id, sleep: { _ in })
    c.stopTimeout = .seconds(3)
    c.pollInterval = .seconds(1)
    await c.start()
    return c
}

@Suite("MCP client")
struct MCPClientTests {
    @Test func handshakeListAndCall() async throws {
        let server = FixtureAgentServer()
        let client = MCPClient(transport: fixtureTransport(server))
        let info = try await client.connect()
        #expect(info.name == "skydive-fixture-agent")
        #expect(info.hasTools)
        let tools = try await client.listTools()
        #expect(tools.map(\.name).contains("start_job"))
        let result = try await client.callTool("start_job", arguments: ["prompt": .string("pine47")])
        #expect(result.object?["job_id"] == .string("job-1"))
        #expect(server.receivedPrompts == ["pine47"])
    }

    @Test func answersServerPingsAndDeclinesOtherRequests() async throws {
        let transport = InMemoryMCPTransport { line, reply in
            let message = try? JSONValue.parse(line)
            guard message?["method"]?.stringValue == "initialize", let id = message?["id"] else { return }
            reply(try! JSONValue.object(["jsonrpc": .string("2.0"), "id": .string("s1"), "method": .string("ping")]).data())
            reply(try! JSONValue.object(["jsonrpc": .string("2.0"), "id": .string("s2"), "method": .string("sampling/createMessage")]).data())
            reply(try! JSONValue.object(["jsonrpc": .string("2.0"), "id": id, "result": .object([
                "protocolVersion": .string("2025-06-18"), "capabilities": .object(["tools": .object([:])]),
                "serverInfo": .object(["name": .string("t"), "version": .string("1")]),
            ])]).data())
        }
        _ = try await MCPClient(transport: transport).connect()
        let replies = transport.sent.compactMap { try? JSONValue.parse($0) }
        #expect(replies.contains { $0["id"] == .string("s1") && $0["result"] == .object([:]) })
        #expect(replies.contains { $0["id"] == .string("s2") && $0["error"]?["code"] == .number(-32601) })
    }

    @Test func anUnresponsiveServerTimesOut() async {
        let client = MCPClient(transport: fixtureTransport(FixtureAgentServer(variant: .unresponsive)), requestTimeout: .milliseconds(100))
        await #expect(throws: MCPError.timeout("initialize")) { try await client.connect() }
    }

    @Test func refusesAnUnknownProtocolVersion() async {
        let transport = InMemoryMCPTransport { line, reply in
            guard let id = (try? JSONValue.parse(line))?["id"] else { return }
            reply(try! JSONValue.object(["jsonrpc": .string("2.0"), "id": id, "result": .object(["protocolVersion": .string("1999-01-01")])]).data())
        }
        await #expect(throws: MCPError.unsupportedVersion("1999-01-01")) { try await MCPClient(transport: transport).connect() }
    }

    @Test func closingFailsWhatIsPending() async throws {
        let transport = InMemoryMCPTransport { _, _ in }
        let client = MCPClient(transport: transport, requestTimeout: .seconds(30))
        let waiting = Task { try await client.connect() }
        try await Task.sleep(for: .milliseconds(50))
        client.close()
        await #expect(throws: MCPError.self) { try await waiting.value }
        #expect(client.isClosed)
    }

    @Test func linesAreSplitAcrossChunksAndOversizeLinesDropped() {
        var splitter = LineSplitter()
        splitter.maxLine = 16
        #expect(splitter.append(Data("{\"a\":".utf8)).isEmpty)
        #expect(splitter.append(Data("1}\r\n{}\n".utf8)) == [Data("{\"a\":1}".utf8), Data("{}".utf8)])
        #expect(splitter.append(Data("0123456789012345678\nok\n".utf8)) == [Data("ok".utf8)])
    }
}

@Suite("Agent profiles")
struct AgentProfileTests {
    @Test func theExampleProfileLoads() throws {
        let profile = try exampleProfile()
        #expect(profile.id == "fixture.local")
        #expect(profile.declaredCapabilities == [.submitText, .status, .stop])
    }

    @Test func unsafeOrIncompleteProfilesAreRefused() throws {
        let base = try JSONSerialization.jsonObject(with: Data(contentsOf: examplesURL().appendingPathComponent("fixture.local.json"))) as! [String: Any]
        func load(_ change: (inout [String: Any]) -> Void) -> Bool {
            var copy = base
            change(&copy)
            return (try? AgentProfile.load(JSONSerialization.data(withJSONObject: copy))) != nil
        }
        #expect(load { _ in })
        #expect(!load { $0["version"] = 2 })
        #expect(!load { $0["id"] = "freefall" })
        // OpenDive's id is built in, even in builds without OpenDive.
        #expect(!load { $0["id"] = "opendive" })
        #expect(!load { $0["id"] = "../etc" })
        #expect(!load { $0["connection"] = "url" })
        #expect(!load { $0["capabilities"] = ["submitText", "shell"] })
        #expect(!load { $0["capabilities"] = [] })
        #expect(!load { p in
            var tools = p["tools"] as! [String: Any]
            tools["submitText"] = ["name": "start job; rm -rf", "textField": "prompt", "returnsId": "job_id"]
            p["tools"] = tools
        })
        #expect(!load { p in
            var tools = p["tools"] as! [String: Any]
            tools["submitText"] = ["name": "start_job", "textField": "prompt"]
            p["tools"] = tools
        })
        #expect(!load { p in
            var tools = p["tools"] as! [String: Any]
            tools.removeValue(forKey: "stop")
            p["tools"] = tools
        })
    }

    @Test func verificationDropsWhatTheServerNoLongerSupports() throws {
        let profile = try exampleProfile()
        let fixture = FixtureAgentServer(variant: .changedSchema)
        let tools = (try JSONValue.parse(fixture.handle(Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8))!))["result"]?["tools"]
        let decoded = try JSONDecoder().decode([MCPTool].self, from: tools!.data())
        let verification = ProfileVerification.verify(profile, against: decoded)
        #expect(verification.supported == [.status, .stop])
        #expect(verification.problems == ["start_job no longer takes \"prompt\""])
    }

    @Test func stateWordsAreReadConservatively() {
        #expect(ProfileTaskState.read(["state": .string("running")], tool: nil) == .running(nil))
        #expect(ProfileTaskState.read(["status": .string("Cancelled")], tool: nil) == .stopped)
        #expect(ProfileTaskState.read(["state": .string("done"), "detail": .string("ok")], tool: nil) == .completed("ok"))
        #expect(ProfileTaskState.read(["state": .string("cancelling")], tool: nil) == .unknown("reported \"cancelling\""))
        #expect(ProfileTaskState.read(nil, tool: nil) == .unknown("no readable result"))
    }
}

@Suite("Profile adapter against the fixture server")
@MainActor
struct ProfileAgentTests {
    @Test func submitStatusAndCompletion() async throws {
        let server = FixtureAgentServer()
        let agent = ProfileAgent(profile: try exampleProfile()) { fixtureTransport(server) }
        let c = await coordinator(with: agent)
        #expect(agent.descriptor.capabilities == [.submitText, .status, .stop])
        #expect(await agent.readiness() == .ready)
        await c.refreshReadiness()
        #expect(c.allowedActions.contains(.submitText))
        #expect(await c.submit(text: "count to three", requestID: UUID(), generation: c.generation, agent: "fixture.local").isOK)
        #expect(c.task?.taskID == "job-1")
        #expect(c.allowedActions.contains(.stop))
        await c.refreshStatus()
        #expect(c.task?.state == .running(nil))
        await c.refreshStatus()
        #expect(c.task?.state == .completed(nil))
        #expect(server.receivedPrompts == ["count to three"])
    }

    @Test func stopIsVerifiedByTheServer() async throws {
        let server = FixtureAgentServer(variant: .longJobs)
        let agent = ProfileAgent(profile: try exampleProfile()) { fixtureTransport(server) }
        let c = await coordinator(with: agent)
        await c.refreshReadiness()
        #expect(await c.submit(text: "long", requestID: UUID(), generation: c.generation, agent: "fixture.local").isOK)
        let stop = await c.stop(requestID: UUID())
        #expect(stop.isOK)
        #expect(c.task?.state == .stopped)
        #expect(server.jobStates["job-1"] == "cancelled")
    }

    @Test func aServiceThatIgnoresCancelLeavesStopUnconfirmed() async throws {
        let server = FixtureAgentServer(variant: .ignoresCancel)
        let agent = ProfileAgent(profile: try exampleProfile()) { fixtureTransport(server) }
        let c = await coordinator(with: agent)
        await c.refreshReadiness()
        #expect(await c.submit(text: "long", requestID: UUID(), generation: c.generation, agent: "fixture.local").isOK)
        let stop = await c.stop(requestID: UUID())
        #expect(!stop.isOK)
        #expect(stop.detail.hasPrefix("Stop unconfirmed"))
        #expect(c.allowedActions.contains(.confirmStopped))
        #expect(c.stateMessage(micRoute: .refused("x")).stopUnconfirmed)
    }

    @Test func aMissingCancelToolRemovesTheStopButton() async throws {
        let agent = ProfileAgent(profile: try exampleProfile()) { fixtureTransport(FixtureAgentServer(variant: .missingCancel)) }
        let c = await coordinator(with: agent)
        await c.refreshReadiness()
        #expect(agent.descriptor.capabilities == [.submitText, .status])
        #expect(await agent.readiness() == .needsFix("cancel_job isn't offered by the service"))
        #expect(!c.allowedActions.contains(.submitText)) // not ready until the owner fixes the profile
        #expect(!c.allowedActions.contains(.stop))
    }

    @Test func aChangedSchemaRemovesSubmit() async throws {
        let agent = ProfileAgent(profile: try exampleProfile()) { fixtureTransport(FixtureAgentServer(variant: .changedSchema)) }
        let c = await coordinator(with: agent)
        await c.refreshReadiness()
        #expect(!agent.descriptor.capabilities.contains(.submitText))
        #expect(!c.allowedActions.contains(.submitText))
        #expect(c.stateMessage(micRoute: .refused("x")).selectedChoice?.readiness == .needsFix("start_job no longer takes \"prompt\""))
    }

    @Test func anUnresponsiveServiceFailsToStartAndOffersManual() async throws {
        let agent = ProfileAgent(profile: try exampleProfile()) { fixtureTransport(FixtureAgentServer(variant: .unresponsive)) }
        agent.requestTimeout = .milliseconds(100)
        let c = await coordinator(with: agent)
        #expect(c.phaseLabel.contains("didn't start"))
        #expect(c.fallbacks == [.manual])
        #expect(agent.descriptor.capabilities.isEmpty)
        #expect(await c.select(.manual).isOK)
    }

    @Test func aPreflightProblemStopsTheLaunch() async throws {
        var launched = false
        let agent = ProfileAgent(profile: try exampleProfile(), preflight: { .needsFix("start-job changed since you approved it") }) {
            launched = true
            return fixtureTransport(FixtureAgentServer())
        }
        let c = await coordinator(with: agent)
        #expect(!launched)
        #expect(c.phaseLabel.contains("changed since you approved it"))
    }

    @Test func aManualOnlyAppShowsOnlyItsOwnControls() async {
        var opened: [String] = []
        let app = AppProfileAgent(profile: .init(id: "notes.app", label: "Notes", bundleIdentifier: "com.apple.Notes", shortcut: nil),
                                  isInstalled: { _ in true }, open: { opened.append($0) })
        let registry = AgentRegistry([ManualDesktopAgent(), app])
        let c = AgentCoordinator(registry: registry, initial: "notes.app")
        await c.start()
        #expect(opened.isEmpty) // selecting doesn't launch it
        #expect(c.allowedActions == [.select, .openApp, .refresh])
        try? await app.bringForward()
        #expect(opened == ["com.apple.Notes"])
        #expect(await c.submit(text: "x", requestID: UUID(), generation: c.generation, agent: "notes.app").isOK == false)
    }
}

#if os(macOS)
@Suite("Stdio adapter end to end", .serialized)
@MainActor
struct StdioAdapterTests {
    nonisolated static var fixtureBinary: URL? {
        // test.sh builds the fixture and exports its path.
        let url = ProcessInfo.processInfo.environment["SKYDIVE_FIXTURE_AGENT"].map { URL(fileURLWithPath: $0) }
        return url.flatMap { FileManager.default.isExecutableFile(atPath: $0.path) ? $0 : nil }
    }

    @Test(.enabled(if: fixtureBinary != nil, "build the skydive-fixture-agent product first"))
    func theExampleProfileDrivesALocalProcess() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-agent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let service = try RegisteredService.approve(executablePath: Self.fixtureBinary!.path, arguments: ["--variant", "long-jobs"])
        #expect(service.check() == .ready)
        var transport: ProcessStdioTransport?
        let agent = ProfileAgent(profile: try exampleProfile(), preflight: { service.check() }) {
            let t = ProcessStdioTransport(service.launch(home: home))
            transport = t
            return t
        }
        let c = await coordinator(with: agent)
        await c.refreshReadiness()
        #expect(agent.descriptor.capabilities == [.submitText, .status, .stop])
        let pid = try #require(transport?.processIdentifier)
        #expect(await c.submit(text: "pine47", requestID: UUID(), generation: c.generation, agent: "fixture.local").isOK)
        #expect(await c.stop(requestID: UUID()).isOK)
        #expect(c.task?.state == .stopped)
        // Deselecting stops the service.
        #expect(await c.select(.manual).isOK)
        for _ in 0..<40 where kill(pid, 0) == 0 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(kill(pid, 0) != 0)
    }

    @Test func anApprovedProgramThatChangesMustBeApprovedAgain() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-pin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let program = dir.appendingPathComponent("agent.sh")
        let script = dir.appendingPathComponent("server.py")
        try "#!/bin/sh\nexit 0\n".write(to: program, atomically: true, encoding: .utf8)
        try "print('v1')\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        let service = try RegisteredService.approve(executablePath: program.path, arguments: [script.path])
        #expect(service.pins.count == 2)
        #expect(service.check() == .ready)
        try "print('v2')\n".write(to: script, atomically: true, encoding: .utf8)
        #expect(service.check() == .needsFix("server.py changed since you approved it. Approve it again on the Mac."))
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: program.path)
        #expect(throws: AgentError.self) { try RegisteredService.approve(executablePath: program.path, arguments: []) }
        #expect(throws: AgentError.self) { try RegisteredService.approve(executablePath: "relative/agent", arguments: []) }
    }

    @Test func childrenInheritNothingFromTheHost() {
        let env = ChildEnvironment.minimal(home: "/Users/x", tmp: "/tmp/x")
        #expect(Set(env.keys) == ["PATH", "HOME", "TMPDIR", "LANG"])
        #expect(env["PATH"] == "/usr/bin:/bin:/usr/sbin:/sbin")
    }

    @Test func registrationsDropHandEditedEntriesThatFailValidation() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("reg-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        var regs = AgentRegistrations()
        var bad = try exampleProfile()
        bad.id = "skydive"
        regs.adapters = [.init(profile: try exampleProfile(), service: RegisteredService(executablePath: "/bin/echo", arguments: [], pins: [:])),
                         .init(profile: bad, service: RegisteredService(executablePath: "/bin/echo", arguments: [], pins: [:]))]
        regs.apps = [.init(id: "freefall", label: "x", bundleIdentifier: "x", shortcut: nil)]
        try regs.save(to: url)
        let loaded = AgentRegistrations.load(from: url)
        #expect(loaded.adapters.map(\.profile.id) == ["fixture.local"])
        #expect(loaded.apps.isEmpty)
    }
}
#endif
