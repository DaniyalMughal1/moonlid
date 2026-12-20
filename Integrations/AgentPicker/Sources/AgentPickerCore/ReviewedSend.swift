// Moonlid · Agent picker (GPL-3.0, see LICENSE at the repository root).
//
// The review step between talking (or typing) and sending to an agent that
// takes text, such as OpenDive:
//
//   Hold → the Mac transcribes on device → release → review or edit → Send.
//
// The v0.3 Talk owner drives the press and the transcript; this model only
// keeps the draft honest. Releasing the button never stops anything: it only
// ends the press. A draft is sent once, to the agent selection it was made
// for, and only from an explicit Send.

import Foundation
import SkydiveCore

public struct ReviewedSendDraft: Equatable, Sendable {
    public enum Stage: Equatable, Sendable {
        case empty
        /// The button is held. Listening belongs to the Talk owner, not to the agent.
        case holding(press: UInt32)
        /// Released; the Mac is transcribing.
        case transcribing(press: UInt32)
        /// Text ready to review or edit. Nothing has been sent.
        case reviewing
        /// Handed to PhoneAgentState as one submit with this request id.
        case sent(requestID: UUID)
        case discarded(String)
    }

    public enum Source: Equatable, Sendable {
        case typed
        case spoken
    }

    public private(set) var stage: Stage = .empty
    public private(set) var text = ""
    public private(set) var source: Source = .typed
    /// The agent selection the draft was made for (AgentStateMessage.generation).
    public private(set) var generation: UInt64?

    public init() {}

    public var canSend: Bool {
        stage == .reviewing && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: Typing

    public mutating func type(_ text: String, generation: UInt64) {
        guard !isHolding else { return }
        self.text = text
        self.generation = generation
        source = .typed
        stage = .reviewing
    }

    // MARK: Talking (driven by the Talk owner)

    public var isHolding: Bool { if case .holding = stage { true } else { false } }

    /// A press began. Any unsent draft is replaced; a running task is untouched.
    public mutating func pressBegan(_ press: UInt32, generation: UInt64) {
        stage = .holding(press: press)
        self.generation = generation
        text = ""
        source = .spoken
    }

    /// The button was released. This ends listening only: it never cancels,
    /// stops or sends anything. Returns false for a press this draft isn't tracking.
    @discardableResult
    public mutating func pressReleased(_ press: UInt32) -> Bool {
        guard stage == .holding(press: press) else { return false }
        stage = .transcribing(press: press)
        return true
    }

    /// The Mac's transcript for a press. Accepted only for that press and selection.
    @discardableResult
    public mutating func transcribed(_ text: String, press: UInt32, generation: UInt64) -> Bool {
        guard stage == .transcribing(press: press), generation == self.generation else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            stage = .discarded("Nothing was heard")
            return false
        }
        self.text = trimmed
        stage = .reviewing
        return true
    }

    public mutating func edit(_ text: String) {
        guard stage == .reviewing else { return }
        self.text = text
    }

    // MARK: Sending

    /// The one explicit Send. Returns the command once; a second Send, a draft
    /// for an earlier selection, or a Mac that doesn't allow submitting gives nil.
    public mutating func send(with phone: PhoneAgentState, requestID: UUID = UUID()) -> AgentCommand? {
        guard canSend, let generation, phone.state?.generation == generation,
              let command = phone.submit(text, requestID: requestID) else { return nil }
        stage = .sent(requestID: requestID)
        return command
    }

    public mutating func discard(_ why: String) {
        if case .sent = stage { return }
        stage = .discarded(why)
        text = ""
    }

    /// The Mac reported a different agent or selection: an unsent draft can't follow it.
    public mutating func selectionChanged(to generation: UInt64) {
        guard generation != self.generation else { return }
        discard("The agent changed. Nothing was sent.")
    }
}
