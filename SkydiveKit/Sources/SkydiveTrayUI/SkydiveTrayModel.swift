import Combine
import Foundation
import SkydiveCore

/// Where on the Mac desktop Skydive's panel sits. It can move between the
/// top centre and either top corner, so taps are never sent to a fixed
/// coordinate: these only move the phone's own zoomed view.
public enum SkydivePanelRegion: String, CaseIterable, Sendable {
    case topLeft, topCenter, topRight

    public var label: String {
        switch self {
        case .topLeft: "Top left"
        case .topCenter: "Top centre"
        case .topRight: "Top right"
        }
    }
}

/// Mic controls as the tray shows them; the iPhone app maps these to `PhoneMicStreamer`.
public struct TrayMicView: Equatable, Sendable {
    public var state: PhoneMicState
    public var level: Float
    public var routeSummary: String
    public var inputs: [String: String] // uid → name
    public var selectedInputUID: String?
    public var problem: String?
    public var mac: MacMicStatusMessage?
    public var supported: Bool
    /// The last press delivered no sound: offer Try Again.
    public var silent = false

    public init(state: PhoneMicState = .muted(nil), level: Float = 0, routeSummary: String = "", inputs: [String: String] = [:],
                selectedInputUID: String? = nil, problem: String? = nil, mac: MacMicStatusMessage? = nil, supported: Bool = false) {
        self.state = state
        self.level = level
        self.routeSummary = routeSummary
        self.inputs = inputs
        self.selectedInputUID = selectedInputUID
        self.problem = problem
        self.mac = mac
        self.supported = supported
    }
}

/// Glue between the tray's pure rules (`SkydiveTrayState`) and the app's
/// transport. The app sets the closures; the view only calls `handle`.
@MainActor
public final class SkydiveTrayModel: ObservableObject {
    @Published public private(set) var tray: SkydiveTrayState
    @Published public var power: PowerStatusMessage?
    @Published public var mic = TrayMicView()
    @Published public var features: SkydiveFeatures = []
    @Published public var requestNote: String?
    @Published public var zoomed: SkydivePanelRegion?
    /// The Mac's agent selection, as last reported (agent-aware Macs only).
    @Published public private(set) var agents = PhoneAgentState()
    /// Bumped when the compose field must be cleared (the agent changed).
    @Published public private(set) var draftResets = 0
    /// Text for the compose field to take over (a transcript to review).
    @Published public var incomingDraft: String?
    @Published public var agentNote: String?
    /// One-hold Talk: presses come back as text to review instead of audio into the Mac's app.
    @Published public var dictateText = false {
        didSet { if dictateText != oldValue { saveDictateText(dictateText) } }
    }
    /// What the Mac last said about a Talk press ("Claude · ⌘D · Listening").
    @Published public var talkLine: String?
    /// The last press may have left Skydive listening: offer the Mac's read-only check.
    @Published public var offersListenerCheck = false
    /// Skydive couldn't be confirmed off, so the Mac holds its input on the virtual
    /// microphone: offer Retry Mute and Restore Mac Mic (the phone stays muted).
    @Published public var offersListenerRecovery = false
    /// Where a live press's audio gets to: iPhone, the Mac's virtual mic, Skydive (from existing status).
    @Published public var pathLine: String?
    /// Sends a recovery request to the Mac; false when nothing left the phone.
    public var sendRecovery: (ListenerRecoveryRequest) -> Bool = { _ in false }

    /// Sends a tray command; calls back with delivery (nil = unknown).
    public var perform: (TrayCommand, @escaping @MainActor (Bool?) -> Void) -> Void = { _, done in done(false) }
    /// Ask the Mac for (or give up) input control for this phone.
    public var requestControl: (Bool) -> Void = { _ in }
    public var sendAvailability: (AvailabilityRequest) -> Void = { _ in }
    public var disconnect: () -> Void = {}
    public var micStart: (TalkMode) -> Void = { _ in }
    public var micStop: () -> Void = {}
    /// Try Again after a silent press (explicit tap).
    public var micRetry: () -> Void = {}
    /// The hold-to-talk button was let go: the utterance is complete (Freefall transcribes it).
    public var micRelease: () -> Void = {}
    public var micSelect: (String) -> Void = { _ in }
    public var zoom: (SkydivePanelRegion?) -> Void = { _ in }
    public var saveSettings: (SkydiveTraySettings) -> Void = { _ in }
    public var saveDictateText: (Bool) -> Void = { _ in }
    /// Sends an agent command; false when nothing left the phone.
    public var sendAgent: (AgentCommand) -> Bool = { _ in false }

    private let now: () -> Date

    public init(settings: SkydiveTraySettings = .init(), now: @escaping () -> Date = Date.init) {
        tray = SkydiveTrayState(settings: settings)
        self.now = now
    }

    public func handle(_ event: TrayEvent) {
        if case .setMode(let mode) = event {
            // Control needs the Mac's consent: ask, and stay in Observe until granted.
            requestControl(mode == .control)
        }
        let commands = tray.handle(event, now: now())
        for command in commands {
            if case .insertText(let revision, _) = command {
                perform(command) { [weak self] delivered in
                    guard let self else { return }
                    _ = self.tray.handle(.insertReported(revision: revision, delivered: delivered), now: self.now())
                }
            } else {
                perform(command) { _ in }
            }
        }
    }

    public func updateSettings(_ settings: SkydiveTraySettings) {
        tray.settings = settings
        saveSettings(settings)
    }

    public func endAvailability() {
        sendAvailability(.endAvailability(requestID: UUID()))
        requestNote = "Asked the Mac to turn off availability. The connection may drop when normal sleep resumes."
    }

    public func restorePanel() {
        sendAvailability(.restorePanel(requestID: UUID()))
        requestNote = "Asked the Mac to restore its screen brightness."
    }

    // MARK: Agents

    public func agentStateReceived(_ message: AgentStateMessage) {
        if agents.receive(message) == .agentChanged {
            // Nothing carries over to a different agent: drafts and speech end here.
            micStop()
            draftResets += 1
            incomingDraft = nil
            agentNote = "Now using \(message.selectedChoice?.descriptor.label ?? message.selected.rawValue)."
        }
    }

    public func transcriptReceived(generation: UInt64, text: String) {
        guard agents.receiveTranscript(generation: generation, text: text) else { return }
        incomingDraft = agents.takeTranscript()
        agentNote = "Review the text, then send it."
    }

    public func agentConnectionLost() {
        agents.connectionLost()
    }

    public func chooseAgent(_ id: AgentID) { send(agents.select(id), what: "choose that agent") }

    /// Sends the reviewed draft to the selected agent. The draft is cleared only once it's on its way.
    @discardableResult
    public func sendToAgent(_ text: String) -> Bool { send(agents.submit(text), what: "send it") }

    public func stopAgentTask() { send(agents.stop(), what: "stop the task") }

    public func confirmAgentStopped() { send(agents.confirmStopped(), what: "confirm") }

    public func respondToApproval(_ approve: Bool) { send(agents.respond(approve: approve), what: approve ? "approve" : "reject") }

    public func openAgentApp() { send(agents.openApp(), what: "open the app") }

    /// Skydive stops with its own on-screen Stop: zoom to its panel and say
    /// that the phone can't confirm the stop. Sends nothing to the Mac.
    public func showOnScreenStop() {
        showZoom(zoomed ?? .topCenter)
        agentNote = "Tap Stop in Skydive's panel in the picture. This phone can't see whether it stopped, so check the screen."
    }

    public func refreshAgents() { _ = sendAgent(.refresh) }

    /// "Check Skydive Mic": the Mac reads whether Skydive is listening and
    /// answers on the Talk line. It never presses anything for this.
    /// Retry Mute: the Mac presses Skydive's mute once (never start) and checks it stays off.
    public func retryMacMute() {
        guard sendRecovery(.retryMute(requestID: UUID())) else {
            talkLine = "Not connected to the Mac"
            return
        }
        talkLine = "Asking the Mac to mute Skydive…"
    }

    /// Restore Mac Mic, after the warning: the Mac's own microphone comes back while Skydive may still listen.
    public func restoreMacMic() {
        guard sendRecovery(.restoreMacMicrophone(requestID: UUID())) else {
            talkLine = "Not connected to the Mac"
            return
        }
        offersListenerRecovery = false
        talkLine = "Asking the Mac to put its microphone back…"
    }

    public func checkMacListener() {
        guard sendAgent(.refresh) else {
            talkLine = "Not connected to the Mac"
            return
        }
        talkLine = "Asking the Mac whether Skydive is listening…"
    }

    @discardableResult
    private func send(_ command: AgentCommand?, what: String) -> Bool {
        guard let command else {
            agentNote = "Can't \(what) right now."
            return false
        }
        guard sendAgent(command) else {
            agentNote = "Not sent: the Mac isn't connected."
            return false
        }
        agentNote = nil
        return true
    }

    public func showZoom(_ region: SkydivePanelRegion?) {
        zoomed = region
        zoom(region)
    }
}
