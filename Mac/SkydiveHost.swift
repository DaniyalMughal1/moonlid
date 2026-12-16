// Skydive Remote (personal fork of MeowDisplay v2.2.0, GPL-3.0).
//
// The Mac side of the Skydive additions: availability (∞ or timed), the
// built-in panel blackout while the lid is closed, power and heat safety,
// the live phone microphone played into a loopback device, and the status
// the paired iPhone shows. Everything here is owned by `SenderController`
// and reaches phones only through MacSender's admitted-session messages.
//
// Nothing here changes a system-wide setting on its own. The closed-lid
// sleep setting stays with upstream's ClosedLidAvailability (explicit
// administrator prompt); the default input is switched only on request and
// journaled for restoration; brightness changes are journaled first.

import AppKit
import Combine
import CoreGraphics
import Foundation
import SkydiveCore
import SkydiveMac

/// Upstream's Keep Mac Available assertion, used as availability's single hold,
/// so the app never holds two idle-sleep assertions for the same purpose.
@MainActor
final class UpstreamAvailabilityHold: AvailabilityHold {
    private let assertion: KeepMacAvailableAssertion
    init(_ assertion: KeepMacAvailableAssertion) { self.assertion = assertion }
    func acquire() -> Bool { assertion.enable() }
    func release() { assertion.disable() }
    var isHeld: Bool { assertion.isActive }
}

/// A connected phone session that speaks the Skydive extension.
struct SkydivePeer: Identifiable {
    /// `DeviceSession.id`.
    let id: String
    /// The receiver's per-install identity from its hello; consent is keyed by it.
    let deviceID: String?
    let name: String
    var generation: UInt64
    /// Negotiated after the phone's own Skydive hello; empty until then.
    var features: SkydiveFeatures = []
    var send: @MainActor ([String: Any]) -> Void
}

@MainActor
final class SkydiveHost: ObservableObject {
    static let preferencesKey = "skydive.availability.preferences"
    static let darkenKey = "skydive.blackout.darkenOnLidClose"
    static let loopbackKey = "skydive.mic.loopbackUID"
    static let consentKey = "skydive.mic.consent"
    static let proofKey = "skydive.mic.proof"

    // MARK: Published state

    @Published private(set) var availability: AvailabilityState = .off
    @Published private(set) var lastEnd: AvailabilityEndReason?
    @Published private(set) var resumedAfterRestart = false
    @Published private(set) var preferences: AvailabilityPreferences
    @Published private(set) var power: PowerSnapshot
    @Published private(set) var safetyNote: String?
    @Published private(set) var lid: LidReading = .unavailable
    @Published private(set) var backlight: [OwnedChangeKind: BacklightStatus] = [:]
    @Published var darkenOnLidClose: Bool {
        didSet { defaults.set(darkenOnLidClose, forKey: Self.darkenKey) }
    }
    @Published private(set) var peers: [SkydivePeer] = []
    @Published private(set) var mic: MacMicState = .blocked(.notNegotiated)
    @Published private(set) var micLevel: Float = 0
    @Published private(set) var micOwnerName: String?
    @Published private(set) var loopbackUID: String
    @Published private(set) var loopbackDevice: AudioDevice?
    @Published private(set) var proofDates: [String: Date]
    @Published private(set) var proofPlaying = false
    @Published private(set) var micConsent: [String: Bool]
    @Published private(set) var defaultInputSwitched = false
    @Published private(set) var macLocked = false
    @Published private(set) var problem: String?

    // MARK: Collaborators

    let controller: AvailabilityController
    private let defaults: UserDefaults
    private let hold: any AvailabilityHold
    private let journal: OwnedChangeJournal
    private let blackout: PanelBlackoutController
    private let inputSwitcher: DefaultInputSwitcher
    private let lidMonitor = LidMonitor()
    private let powerMonitor = PowerMonitor()
    private var heartbeat: HostHeartbeatWriter?
    /// The optional login-item helper that recovers if this app crashes (Mac/SkydiveRecoveryHelper.swift).
    let recoveryHelper = RecoveryHelperService()
    private var gate = MacMicGate()
    private var player: LoopbackMicPlayer?
    private var micOwner: String?
    private var micTicker: Timer?
    private var micTicks = 0
    private var lastLiveAt = Date.distantPast
    /// Counts at the start of the current press, for the log line when it ends.
    private var micReportAtStart: LoopbackMicReport?
    private var micPacketsThisPress = 0
    /// The press being fed, until its end is logged, and the phone's reason when it sent one.
    private var pressGeneration: UInt32?
    private var phoneStopReason: (generation: UInt32, reason: String)?
    private var outputWatcher: DefaultOutputWatcher?
    /// Set when AirPods switched to this Mac during live speech; cleared by the next press.
    private var airPodsHandoffNote: String?
    private var slowTicker: Timer?
    private var observers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []
    private var lidOpenRetries = 0
    private var statusScheduled = false
    /// The readiness line the phones last got; status is otherwise sent only on change.
    private var lastReadinessSummary: String?
    private var readinessTicker: Timer?
    private var started = false

    // MARK: Read from SenderController (set before `start()`)

    var closedLidSetting: () -> SleepStateReport.ClosedLidSetting = { .unknown }
    var virtualDisplayLive: () -> Bool = { false }
    var ownVirtualDisplays: () -> Set<CGDirectDisplayID> = { [] }
    var streamingSummary: () -> String = { "Not streaming" }
    /// What the readiness check needs from the controller: each admitted phone's route,
    /// whether an Extend stream runs, how long since it last showed life, and how many
    /// other apps' windows sit on the phone's display (nil if unknown).
    var readinessObservation: () -> (routes: [ReadinessRoute], extendActive: Bool,
                                     secondsSinceStreamActivity: TimeInterval?, windowsOnPhoneDisplay: Int?)
        = { ([], false, nil, nil) }
    /// Keeps upstream's Keep Mac Available indicators in step.
    var onAvailabilityChange: ((Bool) -> Void)?
    /// Whether this session currently holds input control of this Mac.
    var inputAllowed: (String) -> Bool = { _ in false }

    // MARK: Agents

    /// Which agent gets work, Freefall's setup, and the local voice path.
    lazy var agents = SkydiveAgentHost(hooks: .init(
        pauseInput: {},
        stopMicrophone: { [weak self] in self?.muteForAgents("Agent changed or paused") }))
    /// The phone whose hold-to-talk press is being collected for transcription.
    private var utteranceOwner: String?

    init(hold: any AvailabilityHold, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.hold = hold
        let journal = OwnedChangeJournal(fileURL: OwnedChangeJournal.defaultURL())
        self.journal = journal
        blackout = PanelBlackoutController(
            devices: [BuiltInDisplayBacklight(), BuiltInKeyboardBacklight()],
            journal: journal,
            bootSessionID: SkydiveMac.BootSession.current,
            delay: { seconds, work in
                DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { MainActor.assumeIsolated { work() } }
            })
        inputSwitcher = DefaultInputSwitcher(journal: journal)
        controller = AvailabilityController(
            hold: hold, scheduler: WallClockScheduler(),
            store: DefaultsAvailabilityRecordStore(defaults: defaults),
            bootSessionID: SkydiveMac.BootSession.current)
        preferences = defaults.data(forKey: Self.preferencesKey)
            .flatMap { try? JSONDecoder().decode(AvailabilityPreferences.self, from: $0) } ?? AvailabilityPreferences()
        darkenOnLidClose = defaults.object(forKey: Self.darkenKey) as? Bool ?? true
        loopbackUID = defaults.string(forKey: Self.loopbackKey) ?? CoreAudioDevices.blackHole2chUID
        micConsent = defaults.dictionary(forKey: Self.consentKey) as? [String: Bool] ?? [:]
        proofDates = defaults.dictionary(forKey: Self.proofKey) as? [String: Date] ?? [:]
        power = PowerSources.snapshot()
        controller.outstandingRestorations = { [unowned self] in self.outstandingRestorations() }
        controller.onChange = { [weak self] state in self?.availabilityChanged(state) }
        blackout.onStatusChange = { [weak self] status in self?.backlightChanged(status) }
    }

    /// Launch: resume or close out a session left by a crash or restart,
    /// reconcile journaled brightness and default input, start monitors.
    /// Nothing starts availability on its own.
    func start() {
        guard !started else { return }
        started = true
        lidMonitor.ownVirtualDisplays = { [weak self] in self?.ownVirtualDisplays() ?? [] }
        lid = lidMonitor.read()
        // For as long as the app runs, so the recovery helper can tell a crash from a quit.
        startHeartbeat()
        controller.recoverAtLaunch()
        availabilityChanged(controller.state)
        blackout.reconcileAtLaunch(lidClosed: lidIsClosed)
        if inputSwitcher.isSwitchedByThisApp, !controller.state.isActive { restoreDefaultInput() }
        defaultInputSwitched = inputSwitcher.isSwitchedByThisApp
        lidMonitor.onChange = { [weak self] reading in self?.lidChanged(reading) }
        lidMonitor.start()
        powerMonitor.onChange = { [weak self] snapshot in self?.powerChanged(snapshot) }
        powerMonitor.start()
        refreshLoopback()
        observeSystem()
        agents.onStateChange = { [weak self] in self?.broadcastAgentState() }
        reconcileAgentPause()
        slowTicker = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.slowTick() }
        }
        // Readiness also changes with things no event reports (a window moved, the stream
        // went quiet): look every 5 s while a phone is connected, send only a change.
        readinessTicker = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.peers.isEmpty else { return }
                if ClosedLidReadiness.summary(self.readiness()) != self.lastReadinessSummary { self.scheduleStatus() }
            }
        }
    }

    // MARK: Availability

    func startAvailability() {
        problem = nil
        do {
            try controller.start(preferences.lastChoice, power: PowerSources.snapshot(), policy: preferences.power)
        } catch {
            problem = Self.describe(error)
        }
    }

    func choose(_ choice: DurationChoice) {
        problem = nil
        do {
            _ = try choice.duration()
        } catch {
            problem = Self.describe(error)
            return
        }
        preferences.lastChoice = choice
        savePreferences()
        guard controller.state.isActive else { return }
        do { try controller.switchDuration(to: choice) } catch { problem = Self.describe(error) }
    }

    func stopAvailability() {
        _ = controller.end(.manual)
    }

    func setPowerPolicy(_ policy: PowerPolicy) {
        preferences.power = PowerPolicy(allowBattery: policy.allowBattery, batteryReserve: policy.batteryReserve)
        savePreferences()
        powerChanged(PowerSources.snapshot())
    }

    func refreshRestorations() {
        heartbeat?.beatNow()
        if case .restorationPending = controller.state { controller.refreshRestorations() }
        scheduleStatus()
    }

    func dismissRecoveryErrors() {
        controller.dismissRecoveryErrors()
    }

    var headline: String {
        AvailabilityText.headline(availability, now: Date(), time: Self.time)
    }

    var sleepReport: SleepStateReport {
        SleepStateReport(idleHoldActive: hold.isHeld, closedLid: closedLidSetting(), lidClosed: lidClosedValue)
    }

    private func availabilityChanged(_ state: AvailabilityState) {
        let wasActive = availability.isActive
        availability = state
        lastEnd = controller.lastEnd
        resumedAfterRestart = controller.resumedAfterRestart
        if state.isActive, !wasActive {
            startHeartbeat()
            if lid == .open { blackout.sample() }
        }
        heartbeat?.beatNow()
        if wasActive, !state.isActive {
            safetyNote = nil
            // A closed lid keeps the saved level until it opens (`lidChanged`).
            if !lidIsClosed { restorePanel(reason: "availability ended") }
        }
        onAvailabilityChange?(state.isActive)
        scheduleStatus()
    }

    private func outstandingRestorations() -> [PendingRestoration] {
        var items = blackout.pendingRestorations()
        if closedLidSetting() == .disabledByThisApp { items.append(.sleepStillDisabled) }
        if inputSwitcher.isSwitchedByThisApp { items.append(.defaultInputNotRestored("still set to the loopback device")) }
        return items
    }

    private func startHeartbeat() {
        guard heartbeat == nil else { return }
        let writer = HostHeartbeatWriter(sessionID: { [weak self] in self?.controller.sessionID }, details: { [weak self] in
            guard let self else { return HostHeartbeatWriter.Details(availability: nil, sleepDisabledByHost: nil) }
            return HostHeartbeatWriter.Details(
                availability: HeartbeatAvailability(self.controller.state, power: self.preferences.power),
                sleepDisabledByHost: self.closedLidSetting() == .disabledByThisApp)
        })
        writer.start()
        heartbeat = writer
    }

    /// The recovery helper saw an overdue timed hold or an unhandled safety stop.
    /// Re-run this app's own rules; the request can't start or extend anything.
    private func recheckRequested() {
        controller.checkDeadline()
        powerChanged(PowerSources.snapshot())
        heartbeat?.beatNow()
    }

    // MARK: Panel blackout

    func restorePanel(reason: String) {
        blackout.restoreAll(reason: reason, addressable: DisplayPower.builtInDisplayIDIfOnline() != nil)
    }

    /// "Dim now and close lid": for when lid detection is unreliable. Restores
    /// by itself if the lid has not closed 20 seconds later.
    func dimNowAndCloseLid() {
        problem = nil
        let session = controller.sessionID ?? UUID()
        let refusal = blackout.dimNow(virtualDisplayLive: virtualDisplayLive(), sessionID: session) {
            LidMonitor.readClamshellClosed() == true
        }
        switch refusal {
        case nil: break
        case .noLiveVirtualDisplay?: problem = "Connect the iPhone first: dimming needs a live virtual display to work on."
        case .controlUnavailable?: problem = "Built-in brightness control isn't available on this Mac."
        }
    }

    var lidIsClosed: Bool { lid == .closed || lid == .closedAtDesk }

    private var lidClosedValue: Bool? {
        switch lid {
        case .open: false
        case .closed, .closedAtDesk: true
        case .unavailable: nil
        }
    }

    private func lidChanged(_ reading: LidReading) {
        lid = reading
        switch reading {
        case .closed:
            if controller.state.isActive, darkenOnLidClose, let session = controller.sessionID {
                _ = blackout.lidClosed(panel: DisplayPower.panelContext(), sessionID: session)
            }
        case .open:
            lidOpenRetries = 0
            restoreAfterLidOpen()
        case .closedAtDesk, .unavailable:
            break
        }
        scheduleStatus()
    }

    /// The built-in display can take a moment to rejoin the layout after the
    /// lid opens; retry for about five seconds, then leave it pending.
    private func restoreAfterLidOpen() {
        let addressable = DisplayPower.builtInDisplayIDIfOnline() != nil
        blackout.lidOpened(addressable: addressable)
        if !addressable, lidOpenRetries < 5 {
            lidOpenRetries += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.lid == .open else { return }
                    self.restoreAfterLidOpen()
                }
            }
        } else if addressable, controller.state.isActive {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.lid == .open else { return }
                    self.blackout.sample()
                }
            }
        }
    }

    private func backlightChanged(_ status: [OwnedChangeKind: BacklightStatus]) {
        backlight = status
        if case .restorationPending = controller.state { controller.refreshRestorations() }
        scheduleStatus()
    }

    // MARK: Power and heat

    private func powerChanged(_ snapshot: PowerSnapshot) {
        power = snapshot
        guard controller.state.isActive else {
            safetyNote = nil
            scheduleStatus()
            return
        }
        let decision = SafetyPolicy.evaluate(snapshot, policy: preferences.power)
        switch decision {
        case .proceed: safetyNote = nil
        // The streams cut the work themselves (MacSender.thermalStateChanged).
        case .reduceWork: safetyNote = "The Mac is running hot, so video is limited to \(StreamingFPSPolicy.seriousHeatCapFPS) fps until it cools."
        case .warn(let text): safetyNote = text
        case .end(let stop): safetyNote = stop.message
        }
        controller.handle(decision)
        scheduleStatus()
    }

    // MARK: Periodic and system events

    private func slowTick() {
        controller.checkDeadline()
        if controller.state.isActive, lid == .open { blackout.sample() }
        refreshLoopback()
        if player != nil, !gate.state.isLive, Date().timeIntervalSince(lastLiveAt) > 120 { stopPlayer() }
        scheduleStatus()
    }

    private func observeSystem() {
        outputWatcher = DefaultOutputWatcher { [weak self] isBluetooth in
            MainActor.assumeIsolated { self?.defaultOutputChanged(isBluetooth: isBluetooth) }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        observers.append(workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.controller.checkDeadline()
                self.powerMonitor.refresh()
                self.lid = self.lidMonitor.read()
                self.scheduleStatus()
            }
        })
        let distributed = DistributedNotificationCenter.default()
        distributedObservers.append(distributed.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.setMacLocked(true) }
        })
        distributedObservers.append(distributed.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.setMacLocked(false) }
        })
        distributedObservers.append(distributed.addObserver(forName: RecoveryAgent.recheckNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.recheckRequested() }
        })
    }

    private func setMacLocked(_ locked: Bool) {
        guard macLocked != locked else { return }
        macLocked = locked
        refreshGate()
        broadcastMicStatus()
        reconcileAgentPause()
    }

    /// Quit: end availability, silence and stop the mic feed, put the default
    /// input and brightness back. A closed lid keeps the journal for next launch.
    func hostWillQuit() {
        agents.hostWillQuit()
        stopMic(reason: "Mac app quit")
        stopPlayer()
        if controller.state.isActive { _ = controller.end(.hostQuit) }
        if inputSwitcher.isSwitchedByThisApp { restoreDefaultInput() }
        if !journal.outstanding(.displayBrightness).isEmpty || !journal.outstanding(.keyboardBacklight).isEmpty {
            restorePanel(reason: "app quit")
        }
        heartbeat?.stopClean()
        heartbeat = nil
        lidMonitor.stop()
        powerMonitor.stop()
        slowTicker?.invalidate()
        readinessTicker?.invalidate()
        micTicker?.invalidate()
    }

    // MARK: Phones

    /// A session was admitted (paired and accepted). Skydive messages flow
    /// only after the phone answers with its own hello.
    func peerAdmitted(id: String, deviceID: String?, name: String, generation: UInt64,
                      send: @escaping @MainActor ([String: Any]) -> Void) {
        if let index = peers.firstIndex(where: { $0.id == id }) {
            if micOwner == id { resetMic() }
            peers[index].generation = generation
            peers[index].features = []
            peers[index].send = send
        } else {
            peers.append(SkydivePeer(id: id, deviceID: deviceID, name: name, generation: generation, send: send))
        }
        if let peer = peers.first(where: { $0.id == id }) {
            self.send(.hello(SkydiveHello(features: .all)), to: peer)
        }
    }

    /// The connection changed or dropped; the session may still reconnect.
    func connectionEnded(peerID: String) {
        guard let index = peers.firstIndex(where: { $0.id == peerID }) else { return }
        peers[index].features = []
        if micOwner == peerID { resetMic() }
        if utteranceOwner == peerID { abandonUtterance("Phone disconnected") }
        reconcileAgentPause()
    }

    func sessionEnded(peerID: String) {
        if micOwner == peerID { resetMic() }
        if utteranceOwner == peerID { abandonUtterance("Phone disconnected") }
        peers.removeAll { $0.id == peerID }
        reconcileAgentPause()
    }

    /// The Mac owner granted or withdrew input control for a session. Losing
    /// it cancels that agent task and mutes; nothing resumes on its own.
    func inputGrantChanged(peerID: String, granted: Bool) {
        guard !granted, peers.contains(where: { $0.id == peerID && $0.features.contains(.agents) }) else { return }
        if utteranceOwner == peerID { abandonUtterance("Control was turned off") }
        if micOwner == peerID, micRouteForOwner != .virtualMic { stopMic(reason: "Control was turned off") }
        guard !peers.contains(where: { $0.features.contains(.agents) && inputAllowed($0.id) }) else { return }
        if let task = agents.coordinator.task, !task.state.isTerminal {
            Task { await agents.stopTask() }
        }
    }

    func receive(_ message: [String: Any], peerID: String, generation: UInt64) {
        guard let peer = peers.first(where: { $0.id == peerID && $0.generation == generation }) else { return }
        if message["type"] as? String == SkydiveEnvelope.micType {
            if let packet = SkydiveEnvelope.micPacket(message) { micPacket(packet, from: peer) }
            return
        }
        guard let control = SkydiveEnvelope.unwrap(message) else { return }
        switch control {
        case .hello(let hello):
            guard let index = peers.firstIndex(where: { $0.id == peer.id }) else { return }
            peers[index].features = SkydiveFeatures.negotiate(local: .all, remote: hello)
            sendStatus(to: peers[index])
            sendMicStatus(to: peers[index])
            if peers[index].features.contains(.agents) {
                reconcileAgentPause()
                sendAgentState(to: peers[index])
            }
        case .availability(let request):
            guard peer.features.contains(.availabilityControl) else { return }
            handle(request, from: peer)
        case .micControl(let control):
            guard peer.features.contains(.micStream) else { return }
            switch agents.micRoute(peerKnowsAgents: peer.features.contains(.agents)) {
            case .virtualMic:
                handleMic(control, from: peer)
            case .localTranscription:
                handleUtterance(control, from: peer)
            case .refused(let why):
                if case .stop = control {
                    handleMic(control, from: peer)
                    if utteranceOwner == peer.id { handleUtterance(control, from: peer) }
                } else {
                    send(.micStatus(MacMicStatusMessage(ready: false, live: false, detail: why, level: 0)), to: peer)
                }
            }
        case .agentCommand(let command):
            guard peer.features.contains(.agents) else { return }
            handleAgent(command, from: peer)
        case .powerStatus, .micStatus, .requestResult, .agentState, .transcript:
            break // Mac → phone only
        }
    }

    private func handleAgent(_ command: AgentCommand, from peer: SkydivePeer) {
        let mayControl = inputAllowed(peer.id) && !macLocked
        let peerID = peer.id
        Task {
            let outcome = await agents.handle(command, mayControl: mayControl)
            guard let requestID = command.requestID, let outcome,
                  let current = peers.first(where: { $0.id == peerID }) else {
                if let current = peers.first(where: { $0.id == peerID }) { sendAgentState(to: current) }
                return
            }
            send(.requestResult(requestID: requestID, ok: outcome.isOK, detail: outcome.detail), to: current)
        }
    }

    // MARK: Agent state and pausing

    private func broadcastAgentState() {
        for peer in peers where peer.features.contains(.agents) { sendAgentState(to: peer) }
        // A change of agent can change where an older phone's voice may go.
        broadcastMicStatus()
    }

    private func sendAgentState(to peer: SkydivePeer) {
        guard peer.features.contains(.agents) else { return }
        send(.agentState(agents.stateMessage(peerKnowsAgents: true)), to: peer)
    }

    /// Pause agents while the Mac is locked or no agent-aware phone is connected.
    private func reconcileAgentPause() {
        let reason: String? = macLocked ? "Mac locked"
            : (peers.contains { $0.features.contains(.agents) } ? nil : "No phone connected")
        let coordinator = agents.coordinator
        if let reason {
            if coordinator.suspendedReason != reason {
                abandonUtterance(reason)
                agents.suspend(reason)
            }
        } else {
            if coordinator.isSuspended { agents.resume() }
            // Launch on selection: the chosen agent starts once a phone that can drive it is here.
            if !coordinator.started { Task { await agents.startIfNeeded() } }
        }
    }

    /// The agent changed or paused: stop whatever the phone's voice was feeding.
    private func muteForAgents(_ reason: String) {
        abandonUtterance(reason)
        stopMic(reason: reason)
    }

    // MARK: Voice for agents that take text

    private var micRouteForOwner: MicRoute {
        guard let owner = ownerPeer ?? peers.first(where: { $0.id == utteranceOwner }) else { return .virtualMic }
        return agents.micRoute(peerKnowsAgents: owner.features.contains(.agents))
    }

    private func abandonUtterance(_ why: String) {
        guard let owner = utteranceOwner else { return }
        utteranceOwner = nil
        agents.abandonUtterance(why)
        if let peer = peers.first(where: { $0.id == owner }) {
            send(.micStatus(MacMicStatusMessage(ready: false, live: false, detail: why, level: 0)), to: peer)
        }
    }

    /// Hold-to-talk for an agent that takes text: collect the press, transcribe
    /// it on this Mac when released, and send the text back for review. It is
    /// never submitted from here.
    private func handleUtterance(_ control: MicControlMessage, from peer: SkydivePeer) {
        switch control {
        case .start(let generation, let mode):
            guard !macLocked else {
                send(.micStatus(MacMicStatusMessage(ready: false, live: false, detail: MacMicBlock.macLocked.message, level: 0)), to: peer)
                return
            }
            guard consent(for: peer) else {
                send(.micStatus(MacMicStatusMessage(ready: false, live: false, detail: MacMicBlock.noConsent.message, level: 0)), to: peer)
                return
            }
            guard agents.transcriberStatus == .ready else {
                send(.micStatus(MacMicStatusMessage(ready: false, live: false, detail: agents.transcriberStatus.message, level: 0)), to: peer)
                return
            }
            if let owner = utteranceOwner, owner != peer.id {
                send(.micStatus(MacMicStatusMessage(ready: false, live: false, detail: "Another device is talking to the agent", level: 0)), to: peer)
                return
            }
            switch agents.beginUtterance(generation: generation, mode: mode) {
            case .discarded(let why):
                send(.micStatus(MacMicStatusMessage(ready: true, live: false, detail: why, level: 0)), to: peer)
            default:
                utteranceOwner = peer.id
                send(.micStatus(MacMicStatusMessage(ready: true, live: true, detail: "Listening · transcribed on this Mac", level: 0)), to: peer)
            }
        case .stop(let generation, let reason):
            guard utteranceOwner == peer.id else { return }
            utteranceOwner = nil
            let peerID = peer.id
            let agentGeneration = agents.coordinator.generation
            Task {
                let result = await agents.finishUtterance(generation: generation, reason: reason)
                guard let current = peers.first(where: { $0.id == peerID }) else { return }
                switch result {
                case .success(let text)?:
                    // Bound to the agent the phone was talking to; a switch since then voids it.
                    guard agentGeneration == agents.coordinator.generation else {
                        send(.micStatus(MacMicStatusMessage(ready: true, live: false, detail: "The agent changed; speak again", level: 0)), to: current)
                        return
                    }
                    send(.transcript(generation: agentGeneration, text: text), to: current)
                    send(.micStatus(MacMicStatusMessage(ready: true, live: false, detail: "Review the text, then send it", level: 0)), to: current)
                case .failure(let error)?:
                    send(.micStatus(MacMicStatusMessage(ready: true, live: false, detail: error.localizedDescription, level: 0)), to: current)
                case nil:
                    send(.micStatus(MacMicStatusMessage(ready: true, live: false, detail: "Ready", level: 0)), to: current)
                }
            }
        }
    }

    private func handle(_ request: AvailabilityRequest, from peer: SkydivePeer) {
        switch request {
        case .endAvailability(let requestID):
            // Reaching here means an admitted session: paired and accepted on this Mac.
            switch controller.endFromRemote(deviceAuthorized: true) {
            case .success(let state):
                send(.requestResult(requestID: requestID, ok: true,
                                    detail: AvailabilityText.headline(state, now: Date(), time: Self.time)), to: peer)
            case .failure(let error):
                send(.requestResult(requestID: requestID, ok: false, detail: Self.describe(error)), to: peer)
            }
        case .restorePanel(let requestID):
            restorePanel(reason: "requested from \(peer.name)")
            send(.requestResult(requestID: requestID, ok: true,
                                detail: (backlight[.displayBrightness] ?? .normal).message), to: peer)
        case .statusRefresh:
            sendStatus(to: peer)
            sendMicStatus(to: peer)
        }
    }

    // MARK: Status to phones

    func statusMessage() -> PowerStatusMessage {
        let (mode, since, deadline, pending) = PowerStatusMessage.mode(of: availability)
        return PowerStatusMessage(
            mode: mode, since: since, deadline: deadline, pending: pending, power: power, sleep: sleepReport,
            panel: (backlight[.displayBrightness] ?? .normal).message,
            keyboard: (backlight[.keyboardBacklight] ?? .normal).message,
            display: virtualDisplayLive() ? "Virtual display live" : "No virtual display",
            streaming: streamingSummary(), mic: micSummary, lastEnd: lastEnd?.message,
            readiness: readinessSummaryForPhones())
    }

    /// "Ready to close the lid?" from what this Mac observes right now. Changes nothing.
    func readiness() -> [ReadinessItem] {
        let seen = readinessObservation()
        return ClosedLidReadiness.evaluate(ClosedLidReadinessInput(
            power: power, policy: preferences.power, phoneRoutes: seen.routes, extendActive: seen.extendActive,
            secondsSinceStreamActivity: seen.secondsSinceStreamActivity, windowsOnPhoneDisplay: seen.windowsOnPhoneDisplay,
            closedLid: closedLidSetting(), availabilityActive: availability.isActive))
    }

    private func readinessSummaryForPhones() -> String {
        let summary = ClosedLidReadiness.summary(readiness())
        lastReadinessSummary = summary
        return summary
    }

    /// Coalesces bursts of changes into one status message per run-loop turn.
    func scheduleStatus() {
        guard !statusScheduled else { return }
        statusScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.statusScheduled = false
                for peer in self.peers { self.sendStatus(to: peer) }
            }
        }
    }

    private func sendStatus(to peer: SkydivePeer) {
        guard peer.features.contains(.powerStatus) else { return }
        send(.powerStatus(statusMessage()), to: peer)
    }

    private func send(_ control: SkydiveControl, to peer: SkydivePeer) {
        guard let message = SkydiveEnvelope.wrap(control) else { return }
        peer.send(message)
    }

    // MARK: Microphone

    var proofIsCurrent: Bool { proofDates[loopbackUID] != nil }

    var micSummary: String {
        switch mic {
        case .live: return "Live from \(micOwnerName ?? "iPhone")"
        case .silenced(let why): return "Silent · \(why)"
        case .idle: return "Ready"
        case .blocked(let block):
            guard micOwner == nil else { return block.message }
            if loopbackDevice == nil { return MacMicBlock.loopbackDeviceMissing.message }
            if !proofIsCurrent { return MacMicBlock.loopbackNotProven.message }
            if macLocked { return MacMicBlock.macLocked.message }
            return "Ready · waiting for a phone"
        }
    }

    func consent(for peer: SkydivePeer) -> Bool {
        peer.deviceID.flatMap { micConsent[$0] } ?? false
    }

    /// Forget: the device's voice grant goes with its pairing, so pairing it
    /// again starts with live speech off.
    func removeMicConsent(deviceID: String) {
        guard micConsent.removeValue(forKey: deviceID) != nil else { return }
        defaults.set(micConsent, forKey: Self.consentKey)
        refreshGate()
        broadcastMicStatus()
    }

    func setMicConsent(_ allowed: Bool, deviceID: String) {
        micConsent[deviceID] = allowed
        defaults.set(micConsent, forKey: Self.consentKey)
        refreshGate()
        broadcastMicStatus()
    }

    func setLoopbackUID(_ uid: String) {
        guard uid != loopbackUID else { return }
        stopMic(reason: "loopback device changed")
        stopPlayer()
        loopbackUID = uid
        defaults.set(uid, forKey: Self.loopbackKey)
        refreshLoopback()
        broadcastMicStatus()
    }

    /// Devices with both input and output channels (where a loopback driver appears).
    var loopbackCandidates: [AudioDevice] {
        CoreAudioDevices.all().filter { $0.inputChannels > 0 && $0.outputChannels > 0 }
    }

    func refreshLoopback() {
        let device = CoreAudioDevices.usableLoopback(uid: loopbackUID)
        if device != loopbackDevice { loopbackDevice = device }
        refreshGate()
    }

    /// Plays the harmless test phrase into the loopback output only.
    func playProofPhrase() {
        guard !proofPlaying, !gate.state.isLive else { return }
        problem = nil
        proofPlaying = true
        LoopbackPhrasePlayer.play(uid: loopbackUID) { [weak self] error in
            MainActor.assumeIsolated {
                self?.proofPlaying = false
                if let error { self?.problem = error.localizedDescription }
            }
        }
    }

    /// The person confirms Skydive heard the phrase from this loopback device.
    func recordProof(_ heard: Bool) {
        if heard { proofDates[loopbackUID] = Date() } else { proofDates.removeValue(forKey: loopbackUID) }
        defaults.set(proofDates, forKey: Self.proofKey)
        refreshGate()
        broadcastMicStatus()
    }

    func useLoopbackAsDefaultInput() {
        problem = nil
        do {
            try inputSwitcher.switchToLoopback(uid: loopbackUID, sessionID: controller.sessionID ?? UUID())
        } catch {
            problem = error.localizedDescription
        }
        defaultInputSwitched = inputSwitcher.isSwitchedByThisApp
    }

    func restoreDefaultInput() {
        let pending = inputSwitcher.restore()
        if let first = pending.first { problem = first.message }
        defaultInputSwitched = inputSwitcher.isSwitchedByThisApp
        refreshRestorations()
    }

    private func handleMic(_ control: MicControlMessage, from peer: SkydivePeer) {
        switch control {
        case .start(let generation, _):
            if let owner = micOwner, owner != peer.id, gate.state.isLive {
                send(.micStatus(MacMicStatusMessage(ready: false, live: false,
                                                    detail: "Another device is using the Mac microphone", level: 0)), to: peer)
                return
            }
            if micOwner != peer.id {
                gate.connectionReset()
                micOwner = peer.id
                micOwnerName = peer.name
            }
            refreshLoopback()
            guard gate.start(generation: generation, now: Date()) else {
                mic = gate.state
                sendMicStatus(to: peer)
                return
            }
            do {
                try ensurePlayer()
            } catch {
                gate.stop(error.localizedDescription)
                problem = error.localizedDescription
                mic = gate.state
                sendMicStatus(to: peer)
                return
            }
            mic = gate.state
            lastLiveAt = Date()
            airPodsHandoffNote = nil
            if problem == AirPodsHandoff.macMessage { problem = nil }
            micReportAtStart = player?.report()
            micPacketsThisPress = 0
            pressGeneration = generation
            Log.info("skydiveMic: press started generation=\(generation) device=\(micReportAtStart?.deviceName ?? "?") "
                     + "rate=\(Int(micReportAtStart?.sampleRate ?? 0)) playing=\(micReportAtStart?.outputRunning ?? false)")
            startMicTicker()
            sendMicStatus(to: peer)
        case .stop(let generation, let reason):
            if micOwner == peer.id { phoneStopReason = (generation, "phone:" + reason.rawValue) }
            guard micOwner == peer.id, case .live(let live) = gate.state, live == generation else { return }
            gate.stop(reason.message)
            mic = gate.state
            // Let the last audio play (jitter buffer up to 80 ms, plus the device's lead), then silence and stop output.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.gate.state.isLive else { return }
                    self.player?.silence("release")
                }
            }
            sendMicStatus(to: peer)
        }
    }

    private func micPacket(_ packet: MicPacket, from peer: SkydivePeer) {
        if utteranceOwner == peer.id {
            if !agents.addUtterance(packet), agents.collectingGeneration == nil {
                abandonUtterance("That was too long; hold to talk for up to a minute")
            }
            return
        }
        guard micOwner == peer.id, gate.accept(packet, now: Date()) else { return }
        player?.receive(packet)
        micPacketsThisPress += 1
        lastLiveAt = Date()
        if packet.endOfStream {
            mic = gate.state
            sendMicStatus(to: peer)
        }
    }

    private func ensurePlayer() throws {
        if let player, player.deviceUID == loopbackUID { return }
        player?.stop()
        player = nil
        let fresh = LoopbackMicPlayer(deviceUID: loopbackUID)
        try fresh.start()
        player = fresh
    }

    /// What ended a press, as the gate saw it: end of stream, the watchdog, a block.
    private var gateEndReason: String {
        switch gate.state {
        case .silenced(let why): "mac:" + why
        case .blocked(let block): "mac:" + block.message
        case .idle: "mac:idle"
        case .live: "live"
        }
    }

    /// One line per press: counts only, never audio or words. Read once the
    /// press has ended (by any path) and its last audio has played; the
    /// phone's own reason wins if it arrives in the meantime.
    private func logPressEnded(generation: UInt32, fallback: String) {
        let packets = micPacketsThisPress
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let player = self.player else { return }
                let reason = self.phoneStopReason?.generation == generation ? self.phoneStopReason!.reason : fallback
                let now = player.report()
                let press = self.micReportAtStart.map { now - $0 } ?? now
                Log.info("skydiveMic: press ended generation=\(generation) reason=\(reason) packets=\(packets) "
                         + "played=\(press.jitter.played) concealed=\(press.jitter.concealed) late=\(press.jitter.late) "
                         + "trimmed=\(press.jitter.trimmed) underruns=\(press.jitter.underruns) "
                         + "deviceMs=\(press.playedMs) silenceMs=\(press.paddedMs) dropped=\(press.output.framesDropped) "
                         + "playing=\(now.outputRunning) device=\(now.deviceName) problem=\(now.problem ?? "none")")
                if let problem = now.problem { self.problem = problem }
            }
        }
    }

    /// macOS moved its default output to a Bluetooth device. During or just
    /// after live speech that's almost certainly the phone's AirPods
    /// switching to this Mac, which takes the phone's microphone away.
    private func defaultOutputChanged(isBluetooth: Bool) {
        let since = Date().timeIntervalSince(lastLiveAt)
        Log.info("skydiveMic: Mac default output changed bluetooth=\(isBluetooth) live=\(gate.state.isLive) secondsSinceLive=\(Int(min(since, 9999)))")
        guard AirPodsHandoff.tookAirPods(defaultOutputIsBluetooth: isBluetooth, micLive: gate.state.isLive, secondsSinceLive: since) else { return }
        airPodsHandoffNote = AirPodsHandoff.phoneMessage
        problem = AirPodsHandoff.macMessage
        if let owner = ownerPeer { sendMicStatus(to: owner) }
    }

    private func stopPlayer() {
        player?.stop()
        player = nil
        micTicker?.invalidate()
        micTicker = nil
        micLevel = 0
    }

    private func startMicTicker() {
        guard micTicker == nil else { return }
        micTicker = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.micTick() }
        }
    }

    private func micTick() {
        micTicks += 1
        if gate.checkWatchdog(now: Date()) {
            player?.silence("watchdog")
            mic = gate.state
            broadcastMicStatus()
        }
        if let generation = pressGeneration, !gate.state.isLive {
            pressGeneration = nil
            logPressEnded(generation: generation, fallback: gateEndReason)
        }
        let level = player?.level ?? 0
        if abs(level - micLevel) > 0.02 || (level == 0) != (micLevel == 0) { micLevel = level }
        if gate.state.isLive, micTicks % 3 == 0, let owner = ownerPeer { sendMicStatus(to: owner) }
    }

    private var ownerPeer: SkydivePeer? {
        micOwner.flatMap { id in peers.first { $0.id == id } }
    }

    /// Re-applies negotiation, consent, proof, device and lock to the live gate.
    private func refreshGate() {
        let wasLive = gate.state.isLive
        let owner = ownerPeer
        gate.update(negotiated: owner?.features.contains(.micStream) ?? false,
                    consent: owner.map(consent(for:)) ?? false,
                    proven: proofIsCurrent, devicePresent: loopbackDevice != nil, macLocked: macLocked)
        if wasLive, !gate.state.isLive { player?.silence("blocked") }
        if mic != gate.state { mic = gate.state }
    }

    private func stopMic(reason: String) {
        guard gate.state.isLive else { return }
        gate.stop(reason)
        player?.silence("stopped")
        mic = gate.state
        broadcastMicStatus()
    }

    private func resetMic() {
        gate.connectionReset()
        player?.silence("disconnected")
        micOwner = nil
        micOwnerName = nil
        refreshGate()
    }

    private func broadcastMicStatus() {
        for peer in peers { sendMicStatus(to: peer) }
    }

    private func sendMicStatus(to peer: SkydivePeer) {
        guard peer.features.contains(.micStream) else { return }
        let message: MacMicStatusMessage
        let route = agents.micRoute(peerKnowsAgents: peer.features.contains(.agents))
        if case .refused(let why) = route, !(micOwner == peer.id && gate.state.isLive) {
            message = MacMicStatusMessage(ready: false, live: false, detail: why, level: 0)
        } else if route == .localTranscription, utteranceOwner != peer.id {
            let status = agents.transcriberStatus
            message = MacMicStatusMessage(ready: status == .ready && consent(for: peer) && !macLocked, live: false,
                                          detail: macLocked ? MacMicBlock.macLocked.message
                                              : (consent(for: peer) ? status.message : MacMicBlock.noConsent.message), level: 0)
        } else if utteranceOwner == peer.id {
            message = MacMicStatusMessage(ready: true, live: true, detail: "Listening · transcribed on this Mac", level: 0)
        } else if micOwner == peer.id {
            let ready: Bool = { if case .blocked = gate.state { false } else { true } }()
            let detail = !gate.state.isLive ? (airPodsHandoffNote ?? micSummary) : micSummary
            message = MacMicStatusMessage(ready: ready, live: gate.state.isLive, detail: detail,
                                          level: gate.state.isLive ? (player?.level ?? 0) : 0)
        } else if let owner = micOwner, gate.state.isLive, owner != peer.id {
            message = MacMicStatusMessage(ready: false, live: false, detail: "Another device is using the Mac microphone", level: 0)
        } else {
            var probe = MacMicGate()
            probe.update(negotiated: true, consent: consent(for: peer), proven: proofIsCurrent,
                         devicePresent: loopbackDevice != nil, macLocked: macLocked)
            if case .blocked(let block) = probe.state {
                message = MacMicStatusMessage(ready: false, live: false, detail: block.message, level: 0)
            } else {
                message = MacMicStatusMessage(ready: true, live: false, detail: "Ready", level: 0)
            }
        }
        send(.micStatus(message), to: peer)
    }

    // MARK: Helpers

    private func savePreferences() {
        if let data = try? JSONEncoder().encode(preferences) { defaults.set(data, forKey: Self.preferencesKey) }
    }

    static func time(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }

    static func describe(_ error: any Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    }
}
