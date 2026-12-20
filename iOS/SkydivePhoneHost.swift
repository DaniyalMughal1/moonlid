// Skydive Remote (personal fork of MeowDisplay v2.2.0, GPL-3.0): the iPhone side.
//
// Connects the Skydive tray and the live microphone to the receiver. Every
// action goes over the existing paired session: keys and text use upstream's
// keyboard messages (so the Mac's input consent still applies), availability
// requests and microphone frames use the `skydive` / `skydiveMic` messages the
// Mac accepts only from an admitted session. Nothing is sent anywhere else.
//
// No UIKit here: the same file type-checks for macOS against the shared
// receiver (tools/skydive-typecheck/typecheck-mac.sh --with-phone-host).

import Combine
import Foundation
import SkydiveCore
import SkydivePhone
import SkydiveTrayUI

/// Where agent-alert messages from the Mac go on the phone (`AgentAlertCenter`).
@MainActor
protocol SkydiveAlertSink: AnyObject {
    func alertLinkReady(macID: String?, send: @escaping @MainActor (SkydiveControl) -> Bool)
    func alertLinkLost()
    func alertMessage(_ control: SkydiveControl, macID: String?)
}

@MainActor
final class SkydivePhoneHost: ObservableObject {
    /// Agent alerts ride this link only as transport (`AgentAlertCenter` owns them).
    weak var alertSink: SkydiveAlertSink? {
        didSet { if features.contains(.agentAlerts) { alertLinkReady() } }
    }

    static let settingsKey = "skydive.tray.settings"
    static let dictateKey = "skydive.talk.dictateText"

    let tray: SkydiveTrayModel
    let mic: PhoneMicStreamer
    /// The connected Mac speaks Skydive (shows the tray button).
    @Published private(set) var available = false
    /// One-hold Talk: what the Mac says about the current press (target app, phase, the fix if blocked).
    @Published private(set) var talk: TalkStatusMessage?
    /// The Mac negotiated Talk into its focused app.
    var talksToFocusedApp: Bool { features.contains(.focusedTalk) }
    /// The one step the Mac said is missing for one-hold Talk (from the last
    /// blocked press), until a press listens, the step is done, or the link drops.
    @Published private(set) var setupStep: TalkSetupStep?
    /// The answer to the last setup action, shown by the mic for a moment.
    @Published private(set) var setupNote: String?
    private var pendingSetupRequest: UUID?

    /// What the phone itself can do about the missing step. Steps only the
    /// Mac's owner can take (live speech, Accessibility, the loopback check,
    /// a shortcut test) have none: the Mac's own line says where to do them.
    enum SetupAction: Equatable {
        case turnOnInputSwitch, requestControl
        var title: String {
            switch self {
            case .turnOnInputSwitch: "Turn On Input Switch"
            case .requestControl: "Request Control"
            }
        }
    }

    var setupAction: SetupAction? {
        switch setupStep {
        case .switchInput?: features.contains(.talkSetup) && pendingSetupRequest == nil ? .turnOnInputSwitch : nil
        case .allowControl?: .requestControl
        default: nil
        }
    }

    /// The press each surface holds. One press at a time across both (the gate refuses a second).
    private var pressTokens: [TalkSurface: TalkPressGate.Token] = [:]
    /// Touch-down of the current press: the Mac may act on its app only once
    /// the finger has stayed down `tapGuard` (an accidental tap presses nothing).
    private var pressDownAt: Date?
    static let tapGuard: TimeInterval = 0.15

    enum TalkSurface: Hashable { case thumb, tray }
    @Published var trayShown = false

    // MARK: Dictate state
    /// The one Dictate draft, in memory only.
    @Published private(set) var dictate = DictateDraftModel()
    /// What the Mac says about Dictate now (ready, destination). nil: not negotiated or not heard yet.
    @Published private(set) var dictateStatus: DictateStatus?
    @Published var dictateReviewShown = false
    /// The live press is a Dictate press (its generation once capture started).
    private var dictatePress: (id: UUID, generation: UInt32?)?
    private var dictateTicker: Timer?
    /// The Mac speaks Dictate: a press in Dictate mode becomes text there, never audio.
    var dictatesToMac: Bool { features.dictates }
    /// The owner's choice on this phone (kept from the older "Dictate text" switch).
    var voiceMode: VoiceMode { tray.dictateText ? .dictate : .liveVoice }
    func setVoiceMode(_ mode: VoiceMode) { tray.dictateText = mode == .dictate }
    var isDictatePress: Bool { dictatePress != nil }

    private weak var receiver: StreamReceiver?
    private let defaults: UserDefaults
    private var features: SkydiveFeatures = []
    private var macMic: MacMicStatusMessage?
    private var micLiveSince: Date?
    /// Counts for the log, per press. Never audio or words.
    private var loggedMicState: PhoneMicState?
    private var loggedInputKind: PortKind??
    private var capturingSend = false
    private var sentDuringPerform = false
    private var cancellables = Set<AnyCancellable>()

    init(receiver: StreamReceiver, defaults: UserDefaults = .standard) {
        self.receiver = receiver
        self.defaults = defaults
        let settings = defaults.data(forKey: Self.settingsKey)
            .flatMap { try? JSONDecoder().decode(SkydiveTraySettings.self, from: $0) } ?? SkydiveTraySettings()
        tray = SkydiveTrayModel(settings: settings)
        mic = PhoneMicStreamer(defaults: defaults)
        tray.dictateText = defaults.bool(forKey: Self.dictateKey)
        wireReceiver(receiver)
        wireTray()
        wireMic()
        // Device lock (no UIKit here: the notification by name).
        NotificationCenter.default.publisher(for: Notification.Name("UIApplicationProtectedDataWillBecomeUnavailable"))
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.phoneLocked() }
            .store(in: &cancellables)
    }

    // MARK: Wiring

    private func wireReceiver(_ receiver: StreamReceiver) {
        receiver.onSkydiveMessage = { [weak self] message in self?.receive(message) }
        receiver.onSkydiveInputSent = { [weak self] type, action in self?.inputSent(type: type, action: action) }
        receiver.$connected
            .removeDuplicates()
            .sink { [weak self] connected in self?.connectionChanged(connected) }
            .store(in: &cancellables)
        receiver.$displayState
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.tray.handle(.contextChanged) }
            .store(in: &cancellables)
    }

    private func wireTray() {
        tray.perform = { [weak self] command, done in
            guard let self else { return done(false) }
            self.perform(command, done: done)
        }
        tray.requestControl = { [weak self] allowed in self?.receiver?.requestAllowInput(allowed) }
        tray.sendAvailability = { [weak self] request in
            guard let self else { return }
            if !self.send(.availability(request)) {
                self.tray.requestNote = "Not sent: the Mac isn't connected. Its availability is unchanged."
            }
        }
        tray.disconnect = { [weak self] in
            self?.mic.stop(.disconnected)
            self?.receiver?.disconnect()
        }
        tray.micStart = { [weak self] mode in self?.pressDown(.tray, mode: mode) }
        tray.micStop = { [weak self] in self?.mic.stop(.userMuted) }
        tray.micRetry = { [weak self] in self?.retryMic() }
        tray.micRelease = { [weak self] in self?.pressUp(.tray) }
        tray.micSelect = { [weak self] uid in
            guard let self, let choice = self.mic.inputs.first(where: { $0.uid == uid }) else { return }
            self.mic.select(choice)
        }
        tray.zoom = { [weak self] region in
            // The stream's own two-finger zoom does the zooming; the tray says where to look.
            self?.tray.requestNote = region.map {
                "Pinch with two fingers to zoom into the \($0.label.lowercased()) of the Mac screen, then tap Skydive's Stop button there in Control mode."
            }
        }
        tray.sendAgent = { [weak self] command in self?.send(.agentCommand(command)) ?? false }
        // Only a Mac that negotiated recovery gets the request; an older one never sees the new case.
        tray.sendRecovery = { [weak self] request in
            guard let self, self.features.contains(.listenerRecovery) else { return false }
            return self.send(.listenerRecovery(request))
        }
        tray.saveDictateText = { [weak self] on in self?.defaults.set(on, forKey: Self.dictateKey) }
        tray.saveSettings = { [weak self] settings in
            guard let self, let data = try? JSONEncoder().encode(settings) else { return }
            self.defaults.set(data, forKey: Self.settingsKey)
        }
    }

    private func wireMic() {
        mic.sendControl = { [weak self] control in
            guard let self else { return }
            // A Dictate press starts as its own message: a Mac can't take it for audio.
            if case .start(let generation, let mode) = control, let press = self.dictatePress, press.generation == nil {
                self.dictatePress = (press.id, generation)
                if !self.send(.dictateStart(DictateStart(generation: generation, mode: mode, pressID: press.id))) {
                    self.mic.stop(.disconnected)
                }
                return
            }
            if case .stop(let generation, let reason) = control, let press = self.dictatePress, press.generation == generation {
                self.dictatePress = nil
                if reason == .released {
                    self.dictate.pressReleased(press.id)
                    self.startDictateTicker() // the text gets a bounded wait
                } else {
                    self.dictate.pressCancelled(press.id, note: reason == .userMuted ? "Cancelled · nothing sent"
                                                : "\(reason.message) · nothing sent")
                }
            }
            _ = self.send(.micControl(control))
        }
        if let send = receiver?.skydiveMicSender() {
            mic.sendFrame = { data in send(SkydiveEnvelope.micMessage(encoded: data)) }
        }
        mic.macReady = { [weak self] in self?.macReadiness() ?? .failure(.notNegotiated) }
        mic.sessionWillChange = { active in SkydiveAudioSessionGate.shared.micOwnsSession = active }
        mic.pressStarted = { [weak self] generation, mode in
            guard let self else { return }
            self.talk = nil
            self.tray.talkLine = nil
            // A Dictate press touches no app: no talkBegin.
            if self.dictatePress != nil { return }
            // Only now, with the phone capturing, may the Mac act on its focused app,
            // and only once the finger stayed down past the tap guard.
            guard self.features.contains(.focusedTalk) else { return }
            let held = self.pressDownAt.map { Date().timeIntervalSince($0) } ?? Self.tapGuard
            let wait = mode == .holdToTalk ? max(0, Self.tapGuard - held) : 0
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                guard let self, case .live(_, let live) = self.mic.state, live == generation else { return }
                _ = self.send(.talkBegin(TalkBegin(generation: generation, mode: mode,
                                                   dictate: self.tray.dictateText ? true : nil)))
            }
        }
        mic.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.micChanged() }
            .store(in: &cancellables)
    }

    // MARK: From the Mac

    private func receive(_ message: [String: Any]) {
        guard let control = SkydiveEnvelope.unwrap(message) else { return }
        switch control {
        case .hello(let hello):
            // The Mac says hello once per connection. One on a session this phone already had
            // means the connection was replaced (Wi-Fi to the relay, say) with no disconnect in
            // between: what was in flight belonged to the old one, so end it as a disconnect would.
            if !features.isEmpty {
                Log.info("skydive: the Mac said hello again; the connection was replaced")
                connectionChanged(false)
            }
            features = SkydiveFeatures.negotiate(local: .all, remote: hello)
            tray.features = features
            available = !features.isEmpty
            _ = send(.hello(SkydiveHello(features: .all)))
            alertLinkReady()
            tray.handle(.connectionRestored)
            mic.refreshInputs()
            micChanged()
        case .powerStatus(let status):
            tray.power = status
        case .micStatus(let status):
            macMic = status
            macMicChanged(status)
            micChanged()
        case .requestResult(let id, let ok, let detail):
            if id == pendingSetupRequest {
                pendingSetupRequest = nil
                if ok, setupStep == .switchInput { setupStep = nil }
                setupNote = ok ? detail : "The Mac didn't change it: \(detail)"
                return
            }
            tray.requestNote = ok ? detail : "The Mac didn't do it: \(detail)"
        case .agentState(let state):
            guard features.contains(.agents) else { return }
            tray.agentStateReceived(state)
            dictate.targetChanged(to: state.selected, generation: state.generation)
        case .transcript(let generation, let text):
            guard features.contains(.agents) else { return }
            tray.transcriptReceived(generation: generation, text: text)
        case .talkStatus(let status):
            guard features.contains(.focusedTalk) else { return }
            talkStatusReceived(status)
        case .dictation(let generation, let text):
            guard features.contains(.focusedTalk) else { return }
            dictationReceived(generation: generation, text: text)
        case .dictateStatus(let status):
            guard features.dictates else { return }
            dictateStatus = status
            dictate.destinationChanged(status.destination)
        case .dictateResult(let result):
            guard features.dictates, dictate.resultReceived(result) else { return }
            if dictate.phase == .draft { dictateReviewShown = true }
        case .dictateDelivery(let status):
            guard features.dictates else { return }
            dictate.statusReceived(status)
            if !dictate.isWaitingForMac { stopDictateTicker() }
        case .alertEvent, .alertWithdraw, .alertStatus:
            guard features.contains(.agentAlerts) else { return }
            alertSink?.alertMessage(control, macID: receiver?.sessionMacPeerID)
        case .availability, .micControl, .agentCommand, .talkBegin, .listenerRecovery, .talkSetup,
             .dictateStart, .dictateDeliver, .dictateCheck, .alertPreferences, .alertReceipt, .alertSeen, .alertTest:
            break // phone → Mac only
        }
    }

    private func alertLinkReady() {
        guard features.contains(.agentAlerts) else { return }
        alertSink?.alertLinkReady(macID: receiver?.sessionMacPeerID) { [weak self] control in
            guard let self, self.features.contains(.agentAlerts) else { return false }
            return self.send(control)
        }
    }

    #if DEBUG
    /// UI tests only (`MEOW_UITEST_TALK=1` with the receiver chrome fixture):
    /// behave as if a Skydive-speaking Mac said hello. Nothing is sent or captured.
    func adoptFixtureHello() {
        guard let hello = SkydiveEnvelope.wrap(.hello(SkydiveHello(features: .all))) else { return }
        receive(hello)
    }

    /// UI tests only (`MEOW_UITEST_TALK_HELD=1`, after the fixture hello): the Mac
    /// said Skydive may still be listening and it holds the virtual microphone.
    func adoptFixtureHeldSkydive() {
        var held = TalkStatusMessage(generation: 1, phase: .ended, target: "Skydive", detail: SkydiveHold.heldDetail,
                                     verified: true, mayStillListen: true)
        held.held = true
        guard let message = SkydiveEnvelope.wrap(.talkStatus(held)) else { return }
        receive(message)
        trayShown = true
    }
    #endif

    // MARK: One-hold Talk (shared by the thumb button and the tray)

    /// Touch-down on either surface. The token is taken at once, before the
    /// microphone permission answer, so an early lift still ends this press.
    func pressDown(_ surface: TalkSurface, mode: TalkMode = .holdToTalk) {
        // A press that already ended another way (mute, the Mac) no longer counts as held.
        if let held = pressTokens[surface], held != mic.press.token { pressTokens[surface] = nil }
        guard pressTokens[surface] == nil else { return }
        // Dictate (with a Mac that speaks it) is text only and needs a held press.
        var dictateID: UUID?
        if voiceMode == .dictate, features.dictates {
            guard mode == .holdToTalk else {
                tray.requestNote = "Dictate needs a held press. Hold the mic, or choose Live Voice for hands-free."
                return
            }
            guard !mic.state.isLive else { return }
            let id = UUID()
            guard dictate.pressStarted(id) else {
                tray.requestNote = "Waiting for the Mac to answer about the last draft."
                return
            }
            dictateID = id
            dictatePress = (id, nil)
            dictateReviewShown = false
        } else if !mic.state.isLive {
            dictatePress = nil
        }
        pressDownAt = Date()
        let token = mic.start(mode)
        if token == nil, let dictateID {
            // Another press is still live: this one never started.
            dictatePress = nil
            dictate.pressCancelled(dictateID, note: nil)
        }
        // Hands-free has no lift: it ends with Mute.
        if mode == .holdToTalk, let token { pressTokens[surface] = token }
    }

    /// Try Again after a silent press. Hands-free restarts (Mute, then a new press, through
    /// the same path as any press). A held press isn't restarted by a tap: nothing would
    /// lift it, so it would stay live. It asks for a new hold instead.
    func retryMic() {
        guard mic.lastMode == .handsFree else { return mic.askForNewHold() }
        if mic.state.isLive { mic.stop(.userMuted) }
        pressDown(.tray, mode: .handsFree)
    }

    /// Lift on that surface: ends only the press it started.
    func pressUp(_ surface: TalkSurface) {
        mic.release(pressTokens.removeValue(forKey: surface))
        dropUnstartedDictatePress()
    }

    /// Slid away (Dictate): the press ends and the Mac throws its audio away. Nothing is sent.
    func cancelPress(_ surface: TalkSurface) {
        guard let token = pressTokens.removeValue(forKey: surface) else { return }
        if mic.press.token == token, mic.state.isLive {
            mic.stop(.userMuted)
        } else {
            mic.release(token)
        }
        if let press = dictatePress { dictate.pressCancelled(press.id) }
        dropUnstartedDictatePress()
    }

    /// A Dictate press that never reached capture (refused, permission, a quick tap).
    private func dropUnstartedDictatePress() {
        guard let press = dictatePress, press.generation == nil, !mic.state.isLive else { return }
        dictatePress = nil
        dictate.pressCancelled(press.id, note: mic.lastProblem)
    }

    // MARK: Dictate review and delivery

    func editDictateDraft(_ text: String) { dictate.edit(text) }

    /// The owner's one Send for the reviewed draft.
    func sendDictateDraft() {
        guard let request = dictate.send(now: Date()) else { return }
        guard send(.dictateDeliver(request)) else {
            dictate.statusReceived(DictateDeliveryStatus(requestID: request.requestID, state: .failed(draftOnMac: false),
                                                         detail: "Not sent: the Mac isn't connected."))
            return
        }
        startDictateTicker()
    }

    /// "Check Mac": asks what happened to the last delivery. Never sends it again.
    func checkDictateOnMac() {
        guard let id = dictate.checkRequestID else { return }
        if !send(.dictateCheck(requestID: id)) { tray.requestNote = "Not connected to the Mac." }
    }

    func discardDictateDraft() {
        dictate.clear(nil)
        dictateReviewShown = false
        stopDictateTicker()
    }

    private func startDictateTicker() {
        dictateTicker?.invalidate()
        dictateTicker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.dictate.tick(now: Date())
                if !self.dictate.isWaitingForMac { self.stopDictateTicker() }
            }
        }
    }

    private func stopDictateTicker() {
        dictateTicker?.invalidate()
        dictateTicker = nil
    }

    /// The iPhone locked (data protection on): drafts live in memory only and go.
    private func phoneLocked() {
        if mic.state.isLive, dictatePress != nil { mic.stop(.backgrounded) }
        guard dictate.phase != .idle else { return }
        dictate.clear("Cleared when the iPhone locked")
        dictateReviewShown = false
        stopDictateTicker()
    }

    /// The missing step's action, from the mic: one tap, then hold again.
    func performSetupAction() {
        switch setupAction {
        case .turnOnInputSwitch?:
            let id = UUID()
            guard send(.talkSetup(.enableInputSwitch(requestID: id))) else {
                setupNote = "Not sent: the Mac isn't connected."
                return
            }
            pendingSetupRequest = id
            setupNote = "Asking the Mac…"
        case .requestControl?:
            tray.requestControl(true)
            setupNote = "Asked the Mac for Control. Accept it on the Mac, then hold the mic."
        case nil:
            break
        }
    }

    /// One line for the tray and the thumb button: target, then what's happening.
    static func talkLine(_ status: TalkStatusMessage) -> String {
        let target = status.target.map { "\($0) · " } ?? ""
        switch status.phase {
        case .preparing: return "\(target)Getting ready…"
        case .listening: return "\(target)\(status.detail)"
        case .ending: return "\(target)Finishing…"
        case .ended:
            // The Mac says what it knows (left on, couldn't confirm, or what the check read).
            guard status.mayStillListen else { return "\(target)\(status.detail)" }
            return status.detail.isEmpty ? "\(target)May still be listening: check the Mac" : "\(target)\(status.detail)"
        case .blocked: return status.detail
        }
    }

    /// Only a Mac that speaks agents answers the check; an older one never sees the request.
    private func offersListenerCheck(_ status: TalkStatusMessage) -> Bool {
        status.phase == .ended && status.mayStillListen && features.contains(.agents)
    }

    /// The Mac holds its input because Skydive may still listen: Retry Mute and Restore Mac Mic.
    private func offersListenerRecovery(_ status: TalkStatusMessage) -> Bool {
        status.held == true && features.contains(.listenerRecovery)
    }

    /// Dictated text goes into the tray's draft for review: inserting it on
    /// the Mac (and any submit) stays the owner's own taps.
    private func dictationReceived(generation: UInt32, text: String) {
        tray.incomingDraft = text
        tray.requestNote = "Review the dictated text, then insert it on the Mac."
        trayShown = true
    }

    private func talkStatusReceived(_ status: TalkStatusMessage) {
        guard case .live(_, let generation) = mic.state, generation == status.generation else {
            // A late status for a press that ended: keep only its final word.
            if !mic.state.isLive, status.phase == .ended || status.phase == .blocked {
                talk = status
                tray.talkLine = Self.talkLine(status)
                tray.offersListenerCheck = offersListenerCheck(status)
                tray.offersListenerRecovery = offersListenerRecovery(status)
                // A short hold can end before the Mac's answer: the missing step still counts.
                if status.phase == .blocked {
                    setupStep = status.setup
                    setupNote = nil
                }
            }
            return
        }
        talk = status
        tray.talkLine = Self.talkLine(status)
        tray.offersListenerCheck = offersListenerCheck(status)
        tray.offersListenerRecovery = offersListenerRecovery(status)
        switch status.phase {
        case .blocked:
            setupStep = status.setup
            setupNote = nil
        case .listening:
            setupStep = nil
            setupNote = nil
        case .preparing, .ending, .ended:
            break
        }
        micChanged()
        if status.phase == .blocked || status.phase == .ended {
            mic.macEndedPress(generation: status.generation, detail: status.detail)
        }
    }

    private func macMicChanged(_ status: MacMicStatusMessage) {
        guard mic.state.isLive else { return }
        // A status sent before the Mac handled this start can still arrive: give it a second.
        if let since = micLiveSince, Date().timeIntervalSince(since) < 1 { return }
        guard !status.live else { return }
        if !status.ready {
            mic.stop(status.detail == MacMicBlock.macLocked.message ? .macLocked : .revoked)
        } else {
            mic.stop(.timeout)
        }
    }

    private func macReadiness() -> Result<Void, MacMicBlock> {
        guard receiver?.connected == true else { return .failure(.refused("Connection lost")) }
        guard features.contains(.micStream) else { return .failure(.notNegotiated) }
        if dictatePress != nil {
            // Dictate needs no virtual microphone: only what the Mac says about Dictate.
            guard let dictateStatus else { return .failure(.refused("The Mac hasn't said whether Dictate is ready")) }
            return dictateStatus.ready ? .success(()) : .failure(.refused(dictateStatus.detail))
        }
        if let macMic, !macMic.ready { return .failure(.refused(macMic.detail)) }
        return .success(())
    }

    private func connectionChanged(_ connected: Bool) {
        if connected {
            // Skydive resumes when the Mac's hello arrives on the admitted session.
            return
        }
        mic.macStateChanged(locked: false, revoked: false, connected: false)
        if features.contains(.agentAlerts) { alertSink?.alertLinkLost() }
        features = []
        macMic = nil
        dictatePress = nil
        dictateStatus = nil
        dictate.connectionLost()
        stopDictateTicker()
        talk = nil
        setupStep = nil
        setupNote = nil
        pendingSetupRequest = nil
        tray.features = []
        // The Mac keeps its own Retry and Restore; it says so again on reconnect.
        tray.offersListenerRecovery = false
        tray.agentConnectionLost()
        tray.handle(.connectionLost)
        micChanged()
    }

    /// The Mac's confirmed input decision for this session (from the receiver's control store).
    func inputGrantChanged(_ granted: Bool) {
        tray.handle(.controlAuthorized(granted))
        if !granted, dictate.hasDraft {
            dictate.clear("Control was turned off, so the draft was cleared")
            dictateReviewShown = false
        }
        if granted, setupStep == .allowControl {
            setupStep = nil
            setupNote = "Control is on. Hold the mic to talk."
        }
    }

    // MARK: To the Mac

    @discardableResult
    private func send(_ control: SkydiveControl) -> Bool {
        guard let receiver, let message = SkydiveEnvelope.wrap(control) else { return false }
        return receiver.sendSkydive(message)
    }

    /// Delivery: false when nothing left the phone, nil when it was sent
    /// (the Mac doesn't confirm key or text events).
    private func perform(_ command: TrayCommand, done: @escaping @MainActor (Bool?) -> Void) {
        guard let receiver, receiver.connected else { return done(false) }
        capturingSend = true
        sentDuringPerform = false
        switch command {
        case .sendKey(let combo):
            guard let usage = combo.hidUsage else {
                capturingSend = false
                tray.requestNote = "\(combo.label) can't be sent from here."
                return done(false)
            }
            receiver.sendKeyboardPress(usage: usage, modifiers: combo.wireModifiers, exactModifiers: true)
        case .insertText(_, let text):
            receiver.sendKeyboardText(text)
        case .escapeTwice:
            let escape = KeyCombo.escape.hidUsage ?? 0x29
            receiver.sendKeyboardPress(usage: escape, modifiers: [], exactModifiers: true)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 250_000_000)
                self?.receiver?.sendKeyboardPress(usage: escape, modifiers: [], exactModifiers: true)
            }
        }
        capturingSend = false
        done(sentDuringPerform ? nil : false)
    }

    private func inputSent(type: String, action: String?) {
        if capturingSend {
            sentDuringPerform = true
            return
        }
        // A tap or click the owner made on the stream (e.g. into Skydive's field).
        if (type == "touch" && action == "ended") || (type == "pointer" && action == "up") {
            tray.handle(.tapForwarded)
        }
    }

    // MARK: Mic view

    /// One line when the mic starts or stops, or its input route changes:
    /// the kind of input (never its name), packets sent and refused, and why it stopped.
    private func logMic() {
        let inputKind = mic.route?.inputKind
        guard mic.state != loggedMicState || inputKind != loggedInputKind else { return }
        let state: String
        switch mic.state {
        case .live(let mode, let generation): state = "live mode=\(mode) generation=\(generation)"
        case .muted(let reason): state = "stopped reason=\(reason?.rawValue ?? "none")"
        }
        let counts = mic.sendCounts
        Log.info("skydiveMic: phone \(state) input=\(inputKind?.rawValue ?? "none") sent=\(counts.sent) refused=\(counts.refused) "
                 + "macLive=\(macMic?.live ?? false) macReady=\(macMic?.ready ?? false)")
        loggedMicState = mic.state
        loggedInputKind = inputKind
    }

    private func micChanged() {
        if mic.state.isLive {
            if micLiveSince == nil { micLiveSince = Date() }
        } else {
            micLiveSince = nil
        }
        logMic()
        tray.mic = TrayMicView(
            state: mic.state, level: mic.level, routeSummary: mic.route?.summary ?? "",
            inputs: Dictionary(mic.inputs.map { ($0.uid, $0.name) }, uniquingKeysWith: { first, _ in first }),
            selectedInputUID: mic.selectedInputUID, problem: mic.lastProblem, mac: macMic,
            supported: features.contains(.micStream))
        tray.mic.silent = mic.silentInput
        tray.pathLine = pathLine()
    }

    /// How far this press's audio gets. A stall shows only after the first second (the
    /// Mac's arrival flag lags a fresh press), and a listener only from this press's status.
    private func pathLine() -> String? {
        guard case .live(_, let generation) = mic.state else { return nil }
        if dictatePress != nil { return "iPhone mic on · Dictate · turned into text on the Mac" }
        let settled = micLiveSince.map { Date().timeIntervalSince($0) >= 1 } ?? false
        let arriving = settled ? macMic?.arriving : (macMic?.arriving == true ? true : nil)
        var listener: (name: String, verified: Bool)?
        if let talk, talk.generation == generation, talk.phase == .listening, let name = talk.target {
            listener = (name, talk.verified)
        }
        return MicPathLine.describe(phoneLive: true, phoneLevel: mic.level, macArriving: arriving,
                                    macLevel: macMic?.live == true ? macMic?.level ?? 0 : 0, listener: listener)
    }
}
