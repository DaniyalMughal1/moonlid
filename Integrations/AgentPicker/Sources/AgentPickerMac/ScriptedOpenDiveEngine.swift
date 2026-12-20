// Moonlid · OpenDive adapter (GPL-3.0, see LICENSE at the repository root).
//
// A deterministic, fully fake OpenDive engine for the offline demo and the
// tests. It has no transport, no microphone, no screen capture and no input
// injection: it only plays a script of phases and approval requests, one
// step at a time, and records what it was asked to do.

#if os(macOS)
import Foundation
import SkydiveCore

@MainActor
public final class ScriptedOpenDiveEngine: OpenDiveEngine {
    public enum Step: Equatable, Sendable {
        case phase(OpenDivePhase)
        case approval(summary: String, timeout: Duration)
    }

    public struct Start: Equatable, Sendable {
        public var task: String
        public var run: UInt64
        public var target: OpenDiveTarget
    }

    /// A short, plausible run: think, act, ask once, act, finish.
    public static let demoScript: [Step] = [
        .phase(.connecting),
        .phase(.thinking),
        .phase(.acting),
        .approval(summary: "Finder · Press Return — rename “draft.txt” to “final.txt”", timeout: .seconds(15)),
        .phase(.acting),
        .phase(.finished("Renamed draft.txt to final.txt (simulated)")),
    ]

    public let model: String
    public var handlers = OpenDiveEngineHandlers()
    public var script: [Step]
    /// What `stop` reports. `.uncertain` simulates an approved action that may have happened.
    public var stopResult: OpenDiveEngineStop = .ended
    public var blockerList: [String] = []
    /// Makes `start` throw (e.g. a transport that can't be created).
    public var startError: (any Error)?

    public private(set) var starts: [Start] = []
    public private(set) var stops: [UInt64] = []
    public private(set) var shutDowns = 0
    public private(set) var approvalAnswers: [Bool] = []
    /// Always zero: this engine has no transport. Kept so tests and the demo can say so.
    public let networkRequests = 0
    /// Always false: this engine never opens a microphone.
    public let microphoneOpened = false

    private var cursor = 0
    private var currentRun: UInt64?

    public init(model: String = "gemini-4-live", script: [Step] = ScriptedOpenDiveEngine.demoScript) {
        self.model = model
        self.script = script
    }

    public func blockers() -> [String] { blockerList }

    public func start(task: String, run: UInt64, target: OpenDiveTarget) throws {
        if let startError { throw startError }
        starts.append(Start(task: task, run: run, target: target))
        currentRun = run
        cursor = 0
    }

    public var isRunning: Bool { currentRun != nil }
    public var remainingSteps: Int { currentRun == nil ? 0 : script.count - cursor }

    /// Plays the next step of the current run. Returns false when there is none.
    /// An approval step returns only once the adapter answers.
    @discardableResult
    public func step() async -> Bool {
        guard let run = currentRun, cursor < script.count else { return false }
        let next = script[cursor]
        cursor += 1
        switch next {
        case .phase(let phase):
            handlers.phase(run, phase)
            if case .finished = phase { currentRun = nil }
            if case .failed = phase { currentRun = nil }
        case .approval(let summary, let timeout):
            let approved = await handlers.approval(run, OpenDiveApprovalRequest(summary: summary, timeout: timeout))
            approvalAnswers.append(approved)
        }
        return true
    }

    /// Plays steps until the next approval request (not including it) or the end.
    public func runUntilApproval() async {
        while let run = currentRun, cursor < script.count {
            if case .approval = script[cursor] { return }
            _ = run
            await step()
        }
    }

    public func stop(run: UInt64) async -> OpenDiveEngineStop {
        stops.append(run)
        if currentRun == run { currentRun = nil }
        return stopResult
    }

    public func shutDown() {
        shutDowns += 1
        currentRun = nil
    }

    /// Delivers a phase for any run, current or not (to test stale callbacks).
    public func deliver(_ phase: OpenDivePhase, run: UInt64) {
        handlers.phase(run, phase)
    }

    /// Asks for an approval for any run, current or not.
    public func ask(run: UInt64, summary: String = "Late request", timeout: Duration = .seconds(5)) async -> Bool {
        await handlers.approval(run, OpenDiveApprovalRequest(summary: summary, timeout: timeout))
    }
}
#endif
