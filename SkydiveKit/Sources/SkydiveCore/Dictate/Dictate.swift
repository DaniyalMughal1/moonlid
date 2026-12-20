import Foundation

// Dictate: hold the phone's mic, and the press becomes text (recognized on
// the paired Mac, on-device only), reviewed on the phone, then delivered with
// one explicit Send. It never plays audio into an app, never switches the
// Mac's input, never starts an app's own listening and never presses ⌘D.
// Live Voice (the original audio into the virtual microphone) stays as it was.
//
// A Dictate press is its own wire message (`dictateStart`), negotiated with
// `SkydiveFeatures.dictate`: a Mac that predates it can't mistake the press
// for audio, and a phone never sends one to such a Mac.

/// How the phone's microphone is used, chosen by the owner on the phone.
public enum VoiceMode: String, Codable, Sendable, CaseIterable {
    /// Text: reviewed on the phone, delivered with one Send.
    case dictate
    /// The original audio, live, into the agent's microphone (BlackHole), as before.
    case liveVoice

    public var label: String {
        switch self {
        case .dictate: "Dictate"
        case .liveVoice: "Live Voice"
        }
    }
}

/// How a reviewed draft can reach its destination, as the Mac decided it.
public enum DictateDelivery: String, Codable, Sendable {
    /// Typed into Skydive's verified prompt field and read back. Sending stays on the Mac.
    case insert
    /// Typed in, then Skydive's own Send pressed once: only after the owner's
    /// supervised send check passed on this Mac, and only if that delivery's own checks pass.
    case insertAndSend
    /// Handed to a typed agent integration that returns a task (Freefall, adapters).
    case submit
    /// The draft stays on the phone.
    case reviewOnly
}

/// Where the text of a Dictate press would go. Bound to the agent selection
/// it was made under: a different agent or generation is a different target.
public struct DictateDestination: Codable, Equatable, Hashable, Sendable {
    public var agent: AgentID
    public var label: String
    public var agentGeneration: UInt64
    public var delivery: DictateDelivery
    /// Why it's review only, or what to do first. Short and safe to show.
    public var note: String?
    /// This Mac app's launch: a draft made with another Mac, or before Moonlid
    /// restarted, is a different target even when agent and generation match.
    public var macToken: UUID?

    public init(agent: AgentID, label: String, agentGeneration: UInt64, delivery: DictateDelivery, note: String? = nil,
                macToken: UUID? = nil) {
        self.agent = agent
        self.label = label
        self.agentGeneration = agentGeneration
        self.delivery = delivery
        self.note = note
        self.macToken = macToken
    }

    public func sameTarget(as other: DictateDestination) -> Bool {
        agent == other.agent && agentGeneration == other.agentGeneration && macToken == other.macToken
    }

    /// "Send to Skydive", "Insert into Skydive", "Review only".
    public var sendTitle: String {
        switch delivery {
        case .insert: "Insert into \(label)"
        case .insertAndSend, .submit: "Send to \(label)"
        case .reviewOnly: "Review only"
        }
    }
}

/// Mac → phone (`.dictate`): whether a Dictate press can start now, and where its text would go.
public struct DictateStatus: Codable, Equatable, Sendable {
    public var ready: Bool
    public var detail: String
    public var destination: DictateDestination?
    /// Skydive's own microphone as read on the Mac ("Skydive's mic is off"). Shown, never acted on from here.
    public var listener: String?

    public init(ready: Bool, detail: String, destination: DictateDestination?, listener: String? = nil) {
        self.ready = ready
        self.detail = detail
        self.destination = destination
        self.listener = listener
    }
}

/// Phone → Mac (`.dictate`): a held press whose audio must become text, never sound.
/// Its packets and its end are the usual `skydiveMic` frames and `micControl(.stop)`.
public struct DictateStart: Codable, Equatable, Sendable {
    public var generation: UInt32
    public var mode: TalkMode
    /// The phone's id for this press; results for any other press are ignored.
    public var pressID: UUID

    public init(generation: UInt32, mode: TalkMode, pressID: UUID) {
        self.generation = generation
        self.mode = mode
        self.pressID = pressID
    }
}

/// Mac → phone (`.dictate`): what one press became.
public struct DictateResult: Codable, Equatable, Sendable {
    public enum Outcome: Codable, Equatable, Sendable {
        /// `complete`: no audio was lost on the way. An incomplete press is never sent automatically.
        case draft(text: String, complete: Bool)
        case discarded(String)
    }

    public var pressID: UUID
    public var generation: UInt32
    public var outcome: Outcome
    public var destination: DictateDestination?

    public init(pressID: UUID, generation: UInt32, outcome: Outcome, destination: DictateDestination?) {
        self.pressID = pressID
        self.generation = generation
        self.outcome = outcome
        self.destination = destination
    }
}

/// Phone → Mac (`.dictate`): deliver this reviewed text to the destination the phone showed.
public struct DictateDeliveryRequest: Codable, Equatable, Sendable {
    public var requestID: UUID
    public var pressID: UUID?
    public var agent: AgentID
    public var agentGeneration: UInt64
    public var text: String
    /// The Mac launch the draft was made with (`DictateDestination.macToken`).
    public var macToken: UUID?

    public init(requestID: UUID, pressID: UUID?, agent: AgentID, agentGeneration: UInt64, text: String, macToken: UUID? = nil) {
        self.requestID = requestID
        self.pressID = pressID
        self.agent = agent
        self.agentGeneration = agentGeneration
        self.text = text
        self.macToken = macToken
    }
}

/// What happened to one delivery, as honestly as the Mac can tell.
public enum DictateDeliveryState: Codable, Equatable, Sendable {
    case working
    /// Typed into the field and read back exactly. `recognized`: the app's Send
    /// control turned on for it (nil: couldn't tell). Not sent.
    case inserted(recognized: Bool?)
    /// Send was pressed. Nothing the Mac can read ties a task to this request yet.
    case submissionUnconfirmed
    /// An attributable signal: the agent returned a task for this request.
    case accepted
    /// Not delivered. `draftOnMac`: it was typed in (and is still there) but not sent.
    case failed(draftOnMac: Bool)
    /// Nothing was tried: this destination takes review only.
    case reviewOnly
    /// The Mac has no record (it restarted, or the request never arrived). It
    /// may or may not have the text: check its screen. Never resent.
    case unknown

    public var isFinal: Bool { self != .working }

    /// The draft reached the Mac, or may have: Send must never run again for it.
    public var reachedMac: Bool {
        switch self {
        case .inserted, .submissionUnconfirmed, .accepted, .failed(draftOnMac: true), .unknown: true
        case .working, .failed(draftOnMac: false), .reviewOnly: false
        }
    }

    public var label: String {
        switch self {
        case .working: "Delivering…"
        case .inserted: "Inserted"
        case .submissionUnconfirmed: "Submission unconfirmed"
        case .accepted: "Accepted"
        case .failed(let onMac): onMac ? "Inserted, not sent" : "Not delivered"
        case .reviewOnly: "Draft on iPhone"
        case .unknown: "Outcome unknown"
        }
    }
}

/// Mac → phone (`.dictate`), for one request id. A repeated request gets the
/// cached status again; it is never carried out twice.
public struct DictateDeliveryStatus: Codable, Equatable, Sendable {
    public var requestID: UUID
    public var state: DictateDeliveryState
    public var detail: String

    public init(requestID: UUID, state: DictateDeliveryState, detail: String) {
        self.requestID = requestID
        self.state = state
        self.detail = detail
    }
}

// MARK: Mac-side rules

public enum DictatePolicy {
    /// Why a Dictate press can't start, or nil. Dictate needs no virtual
    /// microphone, input switch, shortcut or Accessibility: only the owner's
    /// microphone consent for this phone, on-device recognition, and an unlocked Mac.
    public static func startRefusal(negotiated: Bool, macLocked: Bool, consent: Bool, recognizer: String?,
                                    suspended: String?, busy: String?) -> String? {
        if !negotiated { return "Update Moonlid on the Mac to use Dictate" }
        if macLocked { return MacMicBlock.macLocked.message }
        if !consent { return MacMicBlock.noConsent.message }
        if let recognizer { return recognizer }
        if let suspended { return "Paused: \(suspended)" }
        if let busy { return busy }
        return nil
    }

    /// Where a press's text can go for the selected agent. Text never reaches a
    /// virtual microphone, whatever the agent's other voice capabilities are.
    /// With no text agent chosen (Manual desktop, an app profile), the text goes
    /// to Skydive's verified panel, the one place Dictate types without an agent.
    /// The text is typed into Skydive's field, never sent: Skydive has no Send control
    /// Moonlid can press, so the owner sends it there.
    /// - skydivePanel: nil when Skydive's prompt field passed the owner's insert check;
    ///   otherwise why the text can't be typed into it.
    public static func destination(selected: AgentDescriptor, readiness: AgentReadiness?, agentGeneration: UInt64,
                                   skydivePanel: String?, macToken: UUID? = nil) -> DictateDestination {
        func make(_ delivery: DictateDelivery, _ note: String? = nil) -> DictateDestination {
            DictateDestination(agent: selected.id, label: selected.label, agentGeneration: agentGeneration,
                               delivery: delivery, note: note, macToken: macToken)
        }
        switch selected.kind {
        case .skydive:
            if let why = skydivePanel { return make(.reviewOnly, why) }
            return make(.insert)
        case .freefall, .adapter:
            guard selected.capabilities.contains(.submitText) else {
                return make(.reviewOnly, "\(selected.label) doesn't take text from the phone")
            }
            if let readiness, !readiness.isReady { return make(.reviewOnly, readiness.label) }
            return make(.submit)
        case .manual, .appProfile:
            if let why = skydivePanel { return make(.reviewOnly, why) }
            return DictateDestination(agent: selected.id, label: "Skydive", agentGeneration: agentGeneration,
                                      delivery: .insert, macToken: macToken)
        }
    }

    /// Who and what a delivery was made for, captured when it arrives.
    public struct Binding: Equatable, Sendable {
        public var peerID: String
        public var connectionGeneration: UInt64
        public var agent: AgentID
        public var agentGeneration: UInt64

        public init(peerID: String, connectionGeneration: UInt64, agent: AgentID, agentGeneration: UInt64) {
            self.peerID = peerID
            self.connectionGeneration = connectionGeneration
            self.agent = agent
            self.agentGeneration = agentGeneration
        }
    }

    /// The facts at the moment of a side effect. Read fresh each time.
    public struct Facts: Equatable, Sendable {
        /// The connection generation of that phone's session now (nil: gone).
        public var connectionGeneration: UInt64?
        public var negotiated: Bool
        public var control: Bool
        public var macLocked: Bool
        public var suspended: String?
        public var selected: AgentID
        public var agentGeneration: UInt64

        public init(connectionGeneration: UInt64?, negotiated: Bool, control: Bool, macLocked: Bool, suspended: String?,
                    selected: AgentID, agentGeneration: UInt64) {
            self.connectionGeneration = connectionGeneration
            self.negotiated = negotiated
            self.control = control
            self.macLocked = macLocked
            self.suspended = suspended
            self.selected = selected
            self.agentGeneration = agentGeneration
        }
    }

    /// Checked before every side effect and again after each await. Any
    /// change means nothing more happens for that request.
    public static func recheck(_ binding: Binding, _ facts: Facts) -> String? {
        guard let now = facts.connectionGeneration, now == binding.connectionGeneration, facts.negotiated else {
            return "The iPhone's connection changed"
        }
        if facts.macLocked { return "The Mac is locked" }
        if !facts.control { return "Allow control of this Mac for this phone first" }
        if let suspended = facts.suspended { return "Paused: \(suspended)" }
        guard facts.selected == binding.agent, facts.agentGeneration == binding.agentGeneration else {
            return "The selected agent changed"
        }
        return nil
    }
}

/// Mac side: one delivery at a time, each request id carried out at most once,
/// and the last statuses kept so a repeat (a resend after a dropped reply, or
/// "Check Mac") is answered from what already happened.
public struct DictateLedger: Equatable, Sendable {
    public static let capacity = 64

    public enum Admission: Equatable, Sendable {
        /// New: carry it out.
        case run
        /// Seen before: answer with this, do nothing.
        case replay(DictateDeliveryStatus)
        /// Another delivery is still running.
        case busy
    }

    public private(set) var active: UUID?
    private var statuses: [UUID: DictateDeliveryStatus] = [:]
    private var order: [UUID] = []

    public init() {}

    public mutating func admit(_ requestID: UUID) -> Admission {
        if let known = statuses[requestID] { return .replay(known) }
        if active != nil { return .busy }
        active = requestID
        remember(DictateDeliveryStatus(requestID: requestID, state: .working, detail: "Delivering…"))
        return .run
    }

    /// The latest word for a request. A final state ends the active delivery.
    public mutating func record(_ status: DictateDeliveryStatus) {
        guard statuses[status.requestID] != nil else { return }
        remember(status)
        if status.state.isFinal, active == status.requestID { active = nil }
    }

    public func status(for requestID: UUID) -> DictateDeliveryStatus? { statuses[requestID] }

    private mutating func remember(_ status: DictateDeliveryStatus) {
        if statuses[status.requestID] == nil {
            order.append(status.requestID)
            if order.count > Self.capacity { statuses[order.removeFirst()] = nil }
        }
        statuses[status.requestID] = status
    }
}

// MARK: Phone-side draft

/// The phone's one Dictate draft, in memory only: the press it came from, the
/// text the owner reviews, and what happened when they sent it. Late or
/// repeated results, results for a cancelled press, and anything after a
/// target change are ignored. A draft that reached the Mac (or may have) is
/// never sent again: only "Check Mac" asks what happened.
public struct DictateDraftModel: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        /// A press is live.
        case listening(UUID)
        /// Released; the Mac is turning it into text.
        case transcribing(UUID)
        /// Text to review on the phone.
        case draft
        /// Sent; waiting for the Mac's word.
        case delivering(UUID)
        /// The Mac answered (`delivery` says what), or the answer didn't come in time.
        case done
    }

    public struct Delivery: Equatable, Sendable {
        public var requestID: UUID
        public var sentAt: Date
        /// nil until the Mac answers (or after a timeout: unknown).
        public var state: DictateDeliveryState?
        public var detail: String
        /// No answer in time. The outcome is unknown; nothing is resent.
        public var timedOut: Bool
    }

    /// How long to wait for the Mac's answer before saying the outcome is unknown.
    public static let answerTimeout: TimeInterval = 10
    /// How long to wait for the text after a release. The Mac gives up recognizing after
    /// 30 s and says so; past this, its answer was lost (the connection was replaced, say).
    public static let textTimeout: TimeInterval = 45

    public private(set) var phase: Phase = .idle
    public private(set) var text = ""
    public private(set) var pressID: UUID?
    public private(set) var destination: DictateDestination?
    /// The Mac heard all of the audio for this draft.
    public private(set) var complete = false
    public private(set) var delivery: Delivery?
    /// Why the draft went away or what happened, shown once.
    public private(set) var note: String?
    private var cancelled: Set<UUID> = []
    private var finished: Set<UUID> = []
    private var releasedAt: Date?

    public init() {}

    public var hasDraft: Bool { phase == .draft || phase == .done || isDelivering }
    public var isDelivering: Bool { if case .delivering = phase { true } else { false } }
    /// Waiting for the Mac: the text of a released press, or a delivery's answer.
    public var isWaitingForMac: Bool {
        switch phase {
        case .transcribing, .delivering: true
        case .idle, .listening, .draft, .done: false
        }
    }

    /// "Draft on iPhone", "Inserted", "Submission unconfirmed", "Accepted", or the unknown outcome.
    public var statusLabel: String? {
        switch phase {
        case .idle: return nil
        case .listening: return "Listening"
        case .transcribing: return "Turning it into text on the Mac…"
        case .draft: return "Draft on iPhone"
        case .delivering: return "Delivering…"
        case .done:
            guard let delivery else { return nil }
            if delivery.timedOut, delivery.state == nil { return "Outcome unknown" }
            return delivery.state?.label
        }
    }

    /// Send is offered only for a reviewed draft that never reached the Mac.
    public var sendBlockedReason: String? {
        guard hasDraft else { return "Nothing to send" }
        if isDelivering { return "Already sent. Waiting for the Mac." }
        if let delivery {
            if delivery.timedOut, delivery.state == nil { return "The Mac didn't answer. Check the Mac before sending again." }
            if delivery.state?.reachedMac == true { return "It's already on the Mac. Edit it there." }
            if delivery.state == .accepted { return "Already sent." }
        }
        guard let destination else { return "No destination" }
        if destination.delivery == .reviewOnly { return destination.note ?? "This destination takes review only" }
        if case .failure(let why) = PromptText.review(text, revision: 0) { return why.description }
        return nil
    }

    // MARK: Press

    /// False while a delivery waits for the Mac's answer: that answer (and
    /// Check Mac) would be lost, so the press is refused instead.
    @discardableResult
    public mutating func pressStarted(_ id: UUID) -> Bool {
        if isDelivering { return false }
        if case .listening(let old) = phase { cancelled.insert(old) }
        if case .transcribing(let old) = phase { cancelled.insert(old) }
        // A new press replaces a draft that never reached the Mac.
        reset(keepingHistory: true)
        pressID = id
        phase = .listening(id)
        return true
    }

    public mutating func pressReleased(_ id: UUID, now: Date = Date()) {
        guard phase == .listening(id) else { return }
        phase = .transcribing(id)
        releasedAt = now
    }

    /// Slid away or stopped another way: nothing from this press is used.
    public mutating func pressCancelled(_ id: UUID, note: String? = "Cancelled · nothing sent") {
        cancelled.insert(id)
        guard phase == .listening(id) || phase == .transcribing(id) else { return }
        reset(keepingHistory: true)
        self.note = note
    }

    /// Returns true if the result was taken.
    @discardableResult
    public mutating func resultReceived(_ result: DictateResult) -> Bool {
        let id = result.pressID
        guard !cancelled.contains(id), !finished.contains(id), pressID == id else { return false }
        guard phase == .listening(id) || phase == .transcribing(id) else { return false }
        finished.insert(id)
        switch result.outcome {
        case .draft(let words, let wasComplete):
            text = words
            complete = wasComplete
            destination = result.destination
            phase = .draft
            note = nil
        case .discarded(let why):
            reset(keepingHistory: true)
            note = why
        }
        return true
    }

    // MARK: Review

    public mutating func edit(_ newText: String) {
        guard phase == .draft || phase == .done, delivery?.state?.reachedMac != true else { return }
        text = newText
    }

    /// The one request to send, or nil when Send isn't allowed.
    public mutating func send(requestID: UUID = UUID(), now: Date) -> DictateDeliveryRequest? {
        guard sendBlockedReason == nil, let destination else { return nil }
        delivery = Delivery(requestID: requestID, sentAt: now, state: nil, detail: "Delivering…", timedOut: false)
        phase = .delivering(requestID)
        return DictateDeliveryRequest(requestID: requestID, pressID: pressID, agent: destination.agent,
                                      agentGeneration: destination.agentGeneration, text: text, macToken: destination.macToken)
    }

    public mutating func statusReceived(_ status: DictateDeliveryStatus) {
        guard var current = delivery, current.requestID == status.requestID else { return }
        current.state = status.state
        current.detail = status.detail
        if status.state.isFinal { current.timedOut = false }
        delivery = current
        if status.state.isFinal { phase = .done }
    }

    /// Call periodically. True when the text or the answer just became overdue.
    @discardableResult
    public mutating func tick(now: Date) -> Bool {
        if case .transcribing(let id) = phase, let releasedAt, now.timeIntervalSince(releasedAt) >= Self.textTimeout {
            // A late answer for it is ignored (cancelled), so nothing appears out of nowhere.
            pressCancelled(id, note: "The Mac didn't send the text back · nothing sent. Hold to dictate again.")
            return true
        }
        guard case .delivering = phase, var current = delivery,
              now.timeIntervalSince(current.sentAt) >= Self.answerTimeout else { return false }
        current.timedOut = true
        current.detail = "The Mac didn't answer in time. It may or may not have the text; check the Mac."
        delivery = current
        phase = .done
        return true
    }

    /// The request to ask about ("Check Mac"); never a resend.
    public var checkRequestID: UUID? {
        guard let delivery, delivery.state == nil || delivery.state == .working || delivery.state == .submissionUnconfirmed
        else { return nil }
        return delivery.requestID
    }

    // MARK: Clearing

    /// The Mac's current destination. The same agent and generation only
    /// refresh how a waiting draft can be delivered (an owner check just
    /// passed, say); anything else is a different target.
    public mutating func destinationChanged(_ current: DictateDestination?) {
        guard let destination else { return }
        guard let current, current.sameTarget(as: destination) else {
            return clear("The agent or Mac changed, so the draft was cleared")
        }
        if phase == .draft { self.destination = current }
    }

    /// The selected agent changed (or a different Mac): the draft's target is gone.
    public mutating func targetChanged(to agent: AgentID?, generation: UInt64?) {
        guard let destination, destination.agent != agent || destination.agentGeneration != generation else { return }
        clear("The agent changed, so the draft was cleared")
    }

    /// Lock, revocation, disconnect, discard: drafts live in memory only.
    public mutating func clear(_ why: String?) {
        if case .listening(let id) = phase { cancelled.insert(id) }
        if case .transcribing(let id) = phase { cancelled.insert(id) }
        reset(keepingHistory: true)
        note = why
    }

    /// The link dropped. A live press is over (the Mac throws its audio away);
    /// a delivery in flight is unknown and never replayed on reconnection.
    /// A reviewed draft that never left stays for the owner to send or discard.
    public mutating func connectionLost() {
        switch phase {
        case .listening(let id), .transcribing(let id):
            pressCancelled(id, note: "Connection lost · nothing sent")
        case .delivering:
            guard var current = delivery else { return }
            current.timedOut = true
            current.detail = "The connection dropped before the Mac answered. It may or may not have the text; check the Mac."
            delivery = current
            phase = .done
        case .idle, .draft, .done:
            break
        }
    }

    public mutating func dismissNote() { note = nil }

    private mutating func reset(keepingHistory: Bool) {
        phase = .idle
        text = ""
        pressID = nil
        destination = nil
        complete = false
        delivery = nil
        note = nil
        if !keepingHistory {
            cancelled.removeAll()
            finished.removeAll()
        }
        // Bounded: old press ids only matter for a few seconds.
        if cancelled.count > 64 { cancelled.removeAll() }
        if finished.count > 64 { finished.removeAll() }
    }
}
