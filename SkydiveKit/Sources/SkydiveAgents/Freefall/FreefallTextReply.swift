import Foundation
import SkydiveCore

// While Freefall's actions on the Mac stay locked (Dry run), what its planner
// proposes is shown as a preview and never run. When the planner gives
// nothing usable, the same local model may answer in text only: no tools, no
// screen, nothing done on the Mac. Everything here is display or text; none of
// it reaches Freefall's executor or any input path.

/// What a locked (Dry run) Freefall task becomes on the phone.
public enum FreefallLockedOutcome {
    public enum Decision: Equatable, Sendable {
        /// Show Freefall's own report as it is (still running, stopped by you, or Live).
        case none
        /// The planner proposed something: show it as a preview, never run.
        case preview(AgentPreview)
        /// The planner gave nothing usable: ask the local model for a text-only reply.
        case textReply(model: String, why: String)
    }

    /// Freefall's own words for a task that ended without a plan
    /// (`freefall.server.session.failure_message`).
    static let noPlanPrefixes = ["Task failed", "Stopped after", "Task exceeded", "Stopped:", "Task ended without verification", "not finished"]

    /// - Parameters:
    ///   - state: Freefall's report for the task.
    ///   - planner, mode: the owner's settings for the running session (on the Mac).
    ///   - stopRequested: the owner pressed Stop, or the Mac paused it (lock, lost control, disconnect).
    ///   - lockedBecause: why Live is off for this model, if it is.
    public static func decide(state: AgentTaskState, planner: FreefallSettings.Planner?, mode: FreefallSettings.Mode,
                              stopRequested: Bool, lockedBecause: String?) -> Decision {
        // Only the locked path: in Live, Freefall's own report stands.
        guard mode == .dryRun, !stopRequested else { return .none }
        let model: String? = if case .local(let name) = planner { name } else { nil }
        switch state {
        case .completed(let summary):
            let text = summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if text.isEmpty {
                // Finished with nothing to show (an empty or thinking-only reply).
                guard let model else { return .none }
                return .textReply(model: model, why: "no usable plan")
            }
            switch planner {
            case .local(let name): return .preview(AgentPreview(proposal: text, model: name, lockedBecause: lockedBecause))
            case .demo: return .preview(AgentPreview(proposal: text, model: nil, lockedBecause: "The demo only runs as a dry run"))
            case .cloud, nil: return .none
            }
        case .failed(let why):
            // A user's stop reads "Task stopped…"; anything else means the planner gave no usable command.
            guard let model, !why.hasPrefix("Task stopped") else { return .none }
            return .textReply(model: model, why: noPlanPrefixes.contains { why.hasPrefix($0) } ? "no usable plan" : "the plan failed")
        case .submitted, .running, .awaitingApproval, .stopped, .unknown:
            return .none
        }
    }
}

/// The text-only request: the owner's chosen local model on a loopback
/// address, no tools, thinking off, short. Built only on the Mac; the phone
/// supplies the request text and nothing else.
public enum LocalTextReplyRequest {
    public static let systemPrompt = """
        You are a helpful assistant running on this Mac. You cannot see the screen and cannot click, type or \
        open anything. Answer the user's request in plain text in a few short sentences. If it asks you to \
        do something on the computer, say briefly how they could do it themselves.
        """
    /// Replies longer than this are cut.
    public static let maxCharacters = 1200
    public static let maxTokens = 300
    public static let timeout: TimeInterval = 45

    public static func body(model: String, text: String) -> JSONValue {
        .object([
            "model": .string(model),
            "stream": .bool(false),
            // Thinking builds would otherwise spend the reply thinking.
            "think": .bool(false),
            "messages": .array([
                .object(["role": .string("system"), "content": .string(systemPrompt)]),
                .object(["role": .string("user"), "content": .string(text)]),
            ]),
            "options": .object(["num_predict": .number(Double(maxTokens)), "temperature": .number(0.3)]),
        ])
    }

    public static func make(endpoint: LoopbackEndpoint, model: String, text: String) throws -> URLRequest {
        guard !model.isEmpty, !model.contains(where: \.isWhitespace), !model.contains("://") else {
            throw AgentError.rejected("Choose a local model on the Mac")
        }
        // Ollama's cloud models run off this Mac; a text reply never uses one.
        guard !model.hasSuffix(":cloud"), !model.hasSuffix("-cloud") else { throw AgentError.rejected("\(model) doesn't run on this Mac") }
        var request = URLRequest(url: endpoint.url.appendingPathComponent("api/chat"))
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try body(model: model, text: text).data()
        return request
    }

    /// The reply text: `message.content` with any thinking removed, trimmed and capped.
    public static func read(_ data: Data) throws -> String {
        guard let value = try? JSONValue.parse(data) else { throw AgentError.transport("The local model's reply couldn't be read") }
        if let error = value["error"]?.stringValue { throw AgentError.rejected("The local model refused: \(error.prefix(160))") }
        var text = value["message"]?["content"]?.stringValue ?? ""
        while let open = text.range(of: "<think>") {
            let close = text.range(of: "</think>", range: open.upperBound..<text.endIndex)
            text.removeSubrange(open.lowerBound..<(close?.upperBound ?? text.endIndex))
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw AgentError.rejected("The local model gave no text") }
        return text.count > maxCharacters ? String(text.prefix(maxCharacters)) + "…" : text
    }
}

/// Sends one text-only request to the local model. Cancel the calling task to stop it.
public struct LocalTextReplier: Sendable {
    public let endpoint: LoopbackEndpoint
    public let model: String
    private let session: URLSession

    public init(endpoint: LoopbackEndpoint, model: String,
                session: URLSession = OllamaClient.loopbackSession(timeout: LocalTextReplyRequest.timeout)) {
        self.endpoint = endpoint
        self.model = model
        self.session = session
    }

    public func reply(to text: String) async throws -> AgentTextReply {
        let request = try LocalTextReplyRequest.make(endpoint: endpoint, model: model, text: text)
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as URLError where error.code == .timedOut {
            throw AgentError.timeout("The local model took too long")
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw AgentError.transport("The local model server didn't answer: \(error.localizedDescription)")
        }
        try Task.checkCancellation()
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            let message = (try? JSONValue.parse(data))?["error"]?.stringValue ?? "status \(http.statusCode)"
            throw AgentError.rejected("The local model refused: \(message.prefix(160))")
        }
        return AgentTextReply(text: try LocalTextReplyRequest.read(data), model: model)
    }
}

/// One Dry-run task as the phone sees it: Freefall's report, a preview of
/// what it proposed, or (when it proposed nothing usable) a text-only reply
/// written once by the local model. The request text is held in memory for
/// that one reply only, then dropped; it's never logged or stored.
@MainActor
public final class FreefallLockedTask {
    public enum Reply: Equatable, Sendable {
        case writing(model: String)
        case done(AgentTextReply)
        case failed(String)
        case stopped
    }

    public let taskID: String
    private var request: String?
    public private(set) var preview: AgentPreview?
    public private(set) var reply: Reply?
    /// The owner pressed Stop, or the Mac paused the task: no reply starts after this.
    public var stopRequested = false
    private var job: Task<Void, Never>?
    /// A reply finished: refresh the phone at once.
    public var onChange: (@MainActor () -> Void)?

    public init(taskID: String, request: String) {
        self.taskID = taskID
        self.request = request
    }

    /// The reply's state, once one has started; it then stands for the task.
    public var replyState: AgentTaskState? { reply.map(Self.state(of:)) }

    /// Freefall's report with the decision applied. `send` writes the reply
    /// (the local model and the text); it runs at most once per task.
    public func state(after report: AgentTaskState, decision: FreefallLockedOutcome.Decision,
                      send: @escaping @Sendable (_ model: String, _ text: String) async throws -> AgentTextReply) -> AgentTaskState {
        if let replyState { return replyState }
        switch decision {
        case .none:
            if report.isTerminal { request = nil } // ended without needing a reply
            return report
        case .preview(let proposal):
            preview = proposal
            request = nil // no reply will be needed
            return report
        case .textReply(let model, _):
            guard !stopRequested, let request else { return report }
            self.request = nil
            reply = .writing(model: model)
            job = Task { [weak self] in
                let outcome: Reply
                do {
                    outcome = .done(try await send(model, request))
                } catch is CancellationError {
                    outcome = .stopped
                } catch {
                    outcome = Task.isCancelled ? .stopped : .failed(error.localizedDescription)
                }
                guard let self, case .writing? = self.reply else { return }
                self.reply = outcome
                self.onChange?()
            }
            return Self.state(of: .writing(model: model))
        }
    }

    static func state(of reply: Reply) -> AgentTaskState {
        switch reply {
        case .writing(let model): .running("No usable plan, so \(model) is writing a text-only reply on this Mac")
        case .done: .completed("Text reply ready")
        case .failed(let why): .failed("No usable plan, and the text reply didn't come: \(why)")
        case .stopped: .stopped
        }
    }

    /// Stops a reply being written and waits until it has ended. True when
    /// one was being written (so the stop is seen, not assumed).
    public func stop() async -> Bool {
        stopRequested = true
        request = nil
        guard case .writing? = reply, let job else { return false }
        reply = .stopped
        job.cancel()
        await job.value
        return true
    }

    /// Switching away or quitting: nothing carries on.
    public func cancel() {
        stopRequested = true
        request = nil
        job?.cancel()
        if case .writing? = reply { reply = .stopped }
    }

    public var extras: AgentTaskExtras {
        if case .done(let text)? = reply { return AgentTaskExtras(preview: preview, reply: text) }
        return AgentTaskExtras(preview: preview)
    }
}
