#if os(macOS)
import Foundation
import Testing
@testable import SkydiveAgents

private let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")

@Suite("Freefall approval relay")
struct FreefallApprovalRelayParsingTests {
    let at = Date(timeIntervalSince1970: 1_000)

    func data(_ object: Any) -> Data { try! JSONSerialization.data(withJSONObject: object) }

    @Test func onlyAConfirmRequestIsHeld() throws {
        let request = data(["type": "confirm.request",
                            "data": ["confirm_id": "abc", "cmd_id": "k", "summary": "press cmd+delete", "countdown_s": 60]])
        let held = try #require(FreefallApprovalRelay.confirmRequest(request, now: at, margin: 2))
        #expect(held.id == "abc")
        #expect(held.summary == "press cmd+delete")
        #expect(held.expiresAt == at.addingTimeInterval(58))
        #expect(FreefallApprovalRelay.confirmRequest(data(["type": "computer.commands", "data": [:]]), now: at, margin: 2) == nil)
        #expect(FreefallApprovalRelay.confirmRequest(data(["type": "confirm.request", "data": ["confirm_id": ""]]), now: at, margin: 2) == nil)
        #expect(FreefallApprovalRelay.confirmRequest(Data("not json".utf8), now: at, margin: 2) == nil)
    }

    @Test func aMissingOrOddCountdownIsBoundedAndTheSummaryIsCut() throws {
        let long = String(repeating: "x", count: 900)
        let odd = try #require(FreefallApprovalRelay.confirmRequest(
            data(["type": "confirm.request", "data": ["confirm_id": "a", "summary": long, "countdown_s": -5]]), now: at, margin: 2))
        #expect(odd.expiresAt == at.addingTimeInterval(58))
        #expect(odd.summary.count == 300)
        let huge = try #require(FreefallApprovalRelay.confirmRequest(
            data(["type": "confirm.request", "data": ["confirm_id": "a", "countdown_s": 1e9]]), now: at, margin: 2))
        #expect(huge.expiresAt == at.addingTimeInterval(598))
        let short = try #require(FreefallApprovalRelay.confirmRequest(
            data(["type": "confirm.request", "data": ["confirm_id": "a", "countdown_s": 1]]), now: at, margin: 2))
        #expect(short.expiresAt == at, "too short to answer safely: already expired")
    }

    @Test func theReplyMatchesFreefallsProtocol() throws {
        let reply = try #require(JSONSerialization.jsonObject(with: FreefallApprovalRelay.reply(id: "abc", approved: true)) as? [String: Any])
        #expect(reply["type"] as? String == "confirm.reply")
        let body = try #require(reply["data"] as? [String: Any])
        #expect(body["confirm_id"] as? String == "abc")
        #expect(body["approved"] as? Bool == true)
        #expect(FreefallApprovalRelay.isConfirmReply(FreefallApprovalRelay.reply(id: "x", approved: false)))
        #expect(!FreefallApprovalRelay.isConfirmReply(data(["type": "session.create", "data": [:]])))
    }

    @Test func aBrowserRequestIsRefused() {
        #expect(FreefallApprovalRelay.refusesOrigin([(name: "origin", value: "https://example.com")]))
        #expect(FreefallApprovalRelay.refusesOrigin([(name: "Origin", value: "null")]))
        #expect(!FreefallApprovalRelay.refusesOrigin([(name: "User-Agent", value: "freefall-client")]))
    }

    @Test func theExecutorIsPointedAtTheRelay() throws {
        let installation = FreefallInstallation(python: URL(fileURLWithPath: "/usr/bin/python3"),
                                                executor: URL(fileURLWithPath: "/usr/bin/true"), origin: "test")
        var settings = FreefallSettings()
        settings.choose(.demo)
        let plan = try FreefallLaunchPlan.make(installation: installation, settings: settings, port: 4100,
                                               home: URL(fileURLWithPath: "/tmp/x"), modelEndpoint: .ollamaDefault, secrets: [:])
        let relayed = plan.executor(viaRelayPort: 4200)
        #expect(plan.executor.arguments.contains("ws://127.0.0.1:4100/v1/session"))
        #expect(relayed.arguments.contains("ws://127.0.0.1:4200/v1/session"))
        #expect(!relayed.arguments.contains("ws://127.0.0.1:4100/v1/session"))
        #expect(relayed.arguments.count == plan.executor.arguments.count)
    }
}

/// The relay between a stand-in executor and a stand-in Freefall service
/// that asks for confirmations the way Freefall's dispatcher does.
@Suite("Freefall approval relay end to end", .serialized)
struct FreefallApprovalRelayEndToEndTests {
    /// Any Python with Freefall's dependencies: the bundled runtime or the checkout's.
    static var python: URL? { FreefallSource.available.last?.installation?.python }

    func records(_ url: URL) -> [[String: Any]] {
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
    }

    func waitFor(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(50)) }
        try #require(condition(), "timed out waiting for \(what)")
    }

    @Test(.enabled(if: python != nil, "set SKYDIVE_FREEFALL_CHECKOUT or SKYDIVE_FREEFALL_BUNDLE"))
    func onlyTheOwnerAnswersAndUnansweredMeansNo() async throws {
        let python = try #require(Self.python)
        let dir = URL(fileURLWithPath: "/tmp").appendingPathComponent("srrelay-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let serviceLog = dir.appendingPathComponent("service.jsonl")
        let executorLog = dir.appendingPathComponent("executor.txt")

        let service = Process()
        service.executableURL = python
        service.arguments = ["-I", "-B", fixtures.appendingPathComponent("fake_freefall_service.py").path, serviceLog.path]
        let out = Pipe()
        service.standardOutput = out
        service.standardError = FileHandle.nullDevice
        try service.run()
        defer { service.terminate() }
        let line = String(decoding: out.fileHandleForReading.availableData, as: UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in: .whitespacesAndNewlines)))

        let relay = FreefallApprovalRelay(brainPort: port)
        let relayPort = try await relay.start()
        #expect(relayPort > 0 && relayPort != port)


        // A browser page can't take the executor's place, even while the slot is free.
        let probe = Process()
        probe.executableURL = python
        probe.arguments = ["-I", "-B", "-c", """
            import asyncio, sys
            from websockets.asyncio.client import connect
            async def main():
                try:
                    async with connect(sys.argv[1], origin="https://example.com", proxy=None, open_timeout=3):
                        print("accepted")
                except Exception as exc:
                    print("refused", type(exc).__name__)
            asyncio.run(main())
            """, "ws://127.0.0.1:\(relayPort)/v1/session"]
        let probeOut = Pipe()
        probe.standardOutput = probeOut
        probe.standardError = FileHandle.nullDevice
        try probe.run()
        probe.waitUntilExit()
        let verdict = String(decoding: probeOut.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(verdict.hasPrefix("refused"), "\(verdict)")
        #expect(!relay.isConnected)

        let executor = Process()
        executor.executableURL = python
        executor.arguments = ["-I", "-B", fixtures.appendingPathComponent("freefall_standin_executor.py").path,
                              "ws://127.0.0.1:\(relayPort)/v1/session", executorLog.path]
        executor.environment = ["STANDIN_FORGE_CONFIRM": "1", "PATH": "/usr/bin:/bin"]
        executor.standardOutput = FileHandle.nullDevice
        executor.standardError = FileHandle.nullDevice
        try executor.run()
        defer { executor.terminate() }

        // 1. Held for the owner; the executor's own attempt to approve was dropped.
        try await waitFor("c1") { relay.pendingApprovals.contains { $0.id == "c1" } }
        #expect(relay.pendingApprovals.first?.summary == "press cmd+delete (deletes: cmd+delete)")
        #expect(relay.isConnected)
        #expect(relay.reply("c1", approved: false))
        #expect(!relay.reply("c1", approved: true), "answered once only")

        // 2. Too short to answer: never offered, and the service takes silence as no.
        try await waitFor("c2 to lapse") { records(serviceLog).contains { $0["event"] as? String == "no-reply" } }
        #expect(!relay.reply("c2", approved: true))

        // 3. Approved by the owner.
        try await waitFor("c3") { relay.pendingApprovals.contains { $0.id == "c3" } }
        #expect(relay.reply("c3", approved: true))

        // 4. Still open when Skydive stops: answered no.
        try await waitFor("c4") { relay.pendingApprovals.contains { $0.id == "c4" } }
        relay.stop()
        try await waitFor("the service to finish") { records(serviceLog).contains { $0["event"] as? String == "done" } }

        let log = records(serviceLog)
        let replies = log.filter { $0["event"] as? String == "reply" }
        #expect(replies.map { $0["confirm_id"] as? String } == ["c1", "c3", "c4"])
        #expect(replies.map { $0["approved"] as? Bool } == [false, true, false])
        #expect(log.contains { $0["event"] as? String == "no-reply" && $0["confirm_id"] as? String == "c2" })
        #expect(log.contains { $0["event"] as? String == "binary" }, "frames pass through")
        #expect(log.contains { $0["type"] as? String == "session.create" })
        #expect(log.contains { $0["type"] as? String == "media.frame.meta" })
        #expect(!log.contains { $0["event"] as? String == "refused" }, "the relay sends no Origin header")

        let seen = ((try? String(contentsOf: executorLog, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        #expect(seen.contains("session.created"))
        #expect(seen.contains("computer.label.updated"))
        #expect(!seen.contains("confirm.request"), "the executor never sees a confirmation")
    }
}
#endif
