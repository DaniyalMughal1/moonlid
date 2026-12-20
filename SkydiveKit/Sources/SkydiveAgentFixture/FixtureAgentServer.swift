import Foundation

/// A tiny MCP server with job tools (`start_job`, `read_job`, `cancel_job`),
/// independent of Freefall, for testing the adapter system. It never acts on
/// the Mac: a "job" is a counter that finishes after a few status reads.
/// Variants reproduce the failure cases the adapter must handle.
public final class FixtureAgentServer: @unchecked Sendable {
    public enum Variant: String, CaseIterable, Sendable {
        case normal
        /// No `cancel_job` tool.
        case missingCancel = "missing-cancel"
        /// `start_job` takes `input` instead of `prompt`.
        case changedSchema = "changed-schema"
        /// Never answers anything.
        case unresponsive
        /// Accepts cancel but the job keeps running.
        case ignoresCancel = "ignores-cancel"
        /// Jobs never finish on their own (for stop tests).
        case longJobs = "long-jobs"
    }

    private struct Job {
        var prompt: String
        var reads = 0
        var state = "running"
    }

    public let variant: Variant
    /// Status reads before a job reports `completed`.
    public var readsToComplete = 2
    private let lock = NSLock()
    private var jobs: [String: Job] = [:]
    private var nextJob = 1
    public private(set) var receivedPrompts: [String] = []

    public init(variant: Variant = .normal) { self.variant = variant }

    /// Handles one JSON-RPC line; returns the reply line, if any.
    public func handle(_ line: Data) -> Data? {
        guard variant != .unresponsive,
              let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let method = object["method"] as? String else { return nil }
        let id = object["id"]
        guard let id, !(id is NSNull) else { return nil } // notification
        let params = object["params"] as? [String: Any] ?? [:]
        let result: [String: Any]
        switch method {
        case "initialize":
            result = ["protocolVersion": (params["protocolVersion"] as? String) ?? "2025-06-18",
                      "capabilities": ["tools": [String: Any]()],
                      "serverInfo": ["name": "skydive-fixture-agent", "version": "1"]]
        case "ping":
            result = [:]
        case "tools/list":
            result = ["tools": tools()]
        case "tools/call":
            result = call(params["name"] as? String ?? "", params["arguments"] as? [String: Any] ?? [:])
        default:
            return reply(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found"]])
        }
        return reply(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func reply(_ object: [String: Any]) -> Data? {
        try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private func tools() -> [[String: Any]] {
        let textField = variant == .changedSchema ? "input" : "prompt"
        var list: [[String: Any]] = [
            ["name": "start_job", "description": "Start a fixture job",
             "inputSchema": ["type": "object", "properties": [textField: ["type": "string"]], "required": [textField]]],
            ["name": "read_job", "description": "Read a fixture job",
             "inputSchema": ["type": "object", "properties": ["job_id": ["type": "string"]], "required": ["job_id"]]],
            ["name": "delete_everything", "description": "Not mapped by any profile; must never be called",
             "inputSchema": ["type": "object", "properties": [String: Any]()]],
        ]
        if variant != .missingCancel {
            list.append(["name": "cancel_job", "description": "Cancel a fixture job",
                         "inputSchema": ["type": "object", "properties": ["job_id": ["type": "string"]], "required": ["job_id"]]])
        }
        return list
    }

    private func call(_ name: String, _ arguments: [String: Any]) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        func result(_ object: [String: Any], error: Bool = false) -> [String: Any] {
            let text = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            return ["content": [["type": "text", "text": text]], "structuredContent": object, "isError": error]
        }
        switch name {
        case "start_job":
            let field = variant == .changedSchema ? "input" : "prompt"
            guard let prompt = arguments[field] as? String, !prompt.isEmpty else {
                return result(["error": "\(field) is required"], error: true)
            }
            let id = "job-\(nextJob)"
            nextJob += 1
            jobs[id] = Job(prompt: prompt)
            receivedPrompts.append(prompt)
            return result(["job_id": id, "state": "running"])
        case "read_job":
            guard let id = arguments["job_id"] as? String, var job = jobs[id] else { return result(["error": "no such job"], error: true) }
            if job.state == "running" {
                job.reads += 1
                if variant != .longJobs, variant != .ignoresCancel, job.reads >= readsToComplete { job.state = "completed" }
            }
            jobs[id] = job
            return result(["job_id": id, "state": job.state])
        case "cancel_job":
            guard variant != .missingCancel else { return result(["error": "unknown tool"], error: true) }
            guard let id = arguments["job_id"] as? String, var job = jobs[id] else { return result(["error": "no such job"], error: true) }
            if variant != .ignoresCancel, job.state == "running" { job.state = "cancelled" }
            jobs[id] = job
            return result(["job_id": id, "state": variant == .ignoresCancel ? "cancelling" : job.state])
        case "delete_everything":
            fatalError("delete_everything must never be called by the host")
        default:
            return result(["error": "unknown tool \(name)"], error: true)
        }
    }

    public var jobStates: [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return jobs.mapValues(\.state)
    }

    /// Serves stdin/stdout until stdin closes.
    public func serveStdio() {
        setvbuf(stdout, nil, _IOLBF, 0)
        while let line = readLine(strippingNewline: true) {
            guard let reply = handle(Data(line.utf8)) else { continue }
            FileHandle.standardOutput.write(reply + Data([0x0A]))
        }
    }
}
