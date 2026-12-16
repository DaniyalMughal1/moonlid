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

@MainActor
final class SkydivePhoneHost: ObservableObject {
    static let settingsKey = "skydive.tray.settings"

    let tray: SkydiveTrayModel
    let mic: PhoneMicStreamer
    /// The connected Mac speaks Skydive (shows the tray button).
    @Published private(set) var available = false
    @Published var trayShown = false

    private weak var receiver: StreamReceiver?
    private let defaults: UserDefaults
    private var features: SkydiveFeatures = []
    private var macMic: MacMicStatusMessage?
    private var micLiveSince: Date?
    /// Counts for the log, per press. Never audio or words.
    private var micSent = 0
    private var micRefused = 0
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
        wireReceiver(receiver)
        wireTray()
        wireMic()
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
        tray.micStart = { [weak self] mode in self?.mic.start(mode) }
        tray.micStop = { [weak self] in self?.mic.stop(.userMuted) }
        tray.micRetry = { [weak self] in self?.mic.retry() }
        tray.micRelease = { [weak self] in self?.mic.stop(.released) }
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
        tray.saveSettings = { [weak self] settings in
            guard let self, let data = try? JSONEncoder().encode(settings) else { return }
            self.defaults.set(data, forKey: Self.settingsKey)
        }
    }

    private func wireMic() {
        mic.sendControl = { [weak self] control in _ = self?.send(.micControl(control)) }
        mic.sendPacket = { [weak self] data in
            guard let self else { return false }
            let sent = self.receiver?.sendSkydiveMic(SkydiveEnvelope.micMessage(encoded: data)) ?? false
            if sent { self.micSent += 1 } else { self.micRefused += 1 }
            return sent
        }
        mic.macReady = { [weak self] in self?.macReadiness() ?? .failure(.notNegotiated) }
        mic.sessionWillChange = { active in SkydiveAudioSessionGate.shared.micOwnsSession = active }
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
            features = SkydiveFeatures.negotiate(local: .all, remote: hello)
            tray.features = features
            available = !features.isEmpty
            _ = send(.hello(SkydiveHello(features: .all)))
            tray.handle(.connectionRestored)
            mic.refreshInputs()
            micChanged()
        case .powerStatus(let status):
            tray.power = status
        case .micStatus(let status):
            macMic = status
            macMicChanged(status)
            micChanged()
        case .requestResult(_, let ok, let detail):
            tray.requestNote = ok ? detail : "The Mac didn't do it: \(detail)"
        case .agentState(let state):
            guard features.contains(.agents) else { return }
            tray.agentStateReceived(state)
        case .transcript(let generation, let text):
            guard features.contains(.agents) else { return }
            tray.transcriptReceived(generation: generation, text: text)
        case .availability, .micControl, .agentCommand:
            break // phone → Mac only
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
        if let macMic, !macMic.ready { return .failure(.refused(macMic.detail)) }
        return .success(())
    }

    private func connectionChanged(_ connected: Bool) {
        if connected {
            // Skydive resumes when the Mac's hello arrives on the admitted session.
            return
        }
        mic.macStateChanged(locked: false, revoked: false, connected: false)
        features = []
        macMic = nil
        tray.features = []
        tray.agentConnectionLost()
        tray.handle(.connectionLost)
        micChanged()
    }

    /// The Mac's confirmed input decision for this session (from the receiver's control store).
    func inputGrantChanged(_ granted: Bool) {
        tray.handle(.controlAuthorized(granted))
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
        let starting = mic.state.isLive && loggedMicState?.isLive != true
        if starting {
            micSent = 0
            micRefused = 0
        }
        let state: String
        switch mic.state {
        case .live(let mode, let generation): state = "live mode=\(mode) generation=\(generation)"
        case .muted(let reason): state = "stopped reason=\(reason?.rawValue ?? "none")"
        }
        Log.info("skydiveMic: phone \(state) input=\(inputKind?.rawValue ?? "none") sent=\(micSent) refused=\(micRefused) "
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
    }
}
