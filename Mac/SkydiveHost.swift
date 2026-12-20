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
import ApplicationServices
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

/// Allow Display Sleep, unchecked: a separate display-awake assertion for the session only.
@MainActor
final class DisplayAwakeHold: AvailabilityHold {
    private let assertion: DisplayAwakeAssertion
    init(_ assertion: DisplayAwakeAssertion = DisplayAwakeAssertion()) { self.assertion = assertion }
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
    /// One-hold Talk: the Mac-side profile's shortcut, through this session's
    /// injector and its keyboard gates (`MacSender.postTalkKey`).
    var postKey: @MainActor (MacSender.TalkKeyStroke, Int, [String]) -> Bool = { _, _, _ in false }
}

/// Agent alerts use a phone's Skydive link only to carry messages. Monitoring
/// lives in `AgentAlertService`, created at app launch; nothing here starts,
/// pauses or keeps it alive.
@MainActor
protocol SkydiveAlertLink: AnyObject {
    func alertPeerReady(deviceID: String, name: String, send: @escaping @MainActor (SkydiveControl) -> Bool)
    func alertPeerGone(deviceID: String)
    func alertMessage(_ control: SkydiveControl, deviceID: String, name: String)
}

/// One-hold Talk's keys go to the session of the phone that is talking.
@MainActor
private final class HostTalkKeys: TalkKeySink {
    weak var host: SkydiveHost?
    func press(_ combo: KeyCombo, peerID: String) -> Bool { post(.press, combo, peerID) }
    func down(_ combo: KeyCombo, peerID: String) -> Bool { post(.down, combo, peerID) }
    func up(_ combo: KeyCombo, peerID: String) -> Bool { post(.up, combo, peerID) }
    private func post(_ stroke: MacSender.TalkKeyStroke, _ combo: KeyCombo, _ peerID: String) -> Bool {
        guard let usage = combo.hidUsage, let peer = host?.peers.first(where: { $0.id == peerID }) else { return false }
        return peer.postKey(stroke, usage, combo.wireModifiers)
    }
}

@MainActor
final class SkydiveHost: ObservableObject {
    static let preferencesKey = "skydive.availability.preferences"
    static let darkenKey = "skydive.blackout.darkenOnLidClose"
    static let loopbackKey = "skydive.mic.loopbackUID"
    static let consentKey = "skydive.mic.consent"
    static let proofKey = "skydive.mic.proof"
    /// Per phone (install ID): "Switch Mac input while talking".
    static let borrowKey = "skydive.mic.borrowInput"
    /// The normal microphone the owner approved in the one-time picker.
    static let normalInputKey = "skydive.mic.normalInputUID"
    /// The owner keeps the virtual microphone as their input on purpose.
    static let loopbackIntentionalKey = "skydive.mic.loopbackIntentional"
    /// Talk to the focused app: most packets held while the app starts (2 s).
    static let preRollLimit = 100

    // MARK: Published state

    @Published private(set) var availability: AvailabilityState = .off
    @Published private(set) var lastEnd: AvailabilityEndReason?
    @Published private(set) var resumedAfterRestart = false
    /// What also ends the session (an app quitting, a download), and where it started.
    @Published private(set) var sessionCondition: SessionCondition?
    @Published private(set) var sessionTrigger: SessionTrigger?
    @Published private(set) var displayHoldRefused = false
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
    /// Per phone (install ID): borrow the virtual microphone as the Mac's
    /// default input only while that phone is talking.
    @Published private(set) var borrowInput: [String: Bool]
    @Published private(set) var inputStatus: InputBorrower.Status = .idle
    /// The Mac's actual default input, as Core Audio reports it now.
    @Published private(set) var currentInputName = ""
    @Published private(set) var currentInputIsLoopback = false
    /// What launch, turning the mode on, or Restore found (the one-time picker, a pending restore).
    @Published private(set) var inputRepair: InputBorrower.Repair = .clean
    /// Talk to the focused app: the owner's profiles (this Mac only).
    @Published private(set) var talkProfiles: TalkProfileStore
    /// The last Talk press's outcome, for Mac settings (never a window title).
    @Published private(set) var talkNote: String?
    /// Each phone's last final Talk line, for its "Check Skydive Mic".
    private var lastTalkStatus: [String: TalkStatusMessage] = [:]
    /// Skydive may still be listening after a release: the Mac keeps the virtual
    /// microphone and shows Retry Mute / Restore here, with or without a phone.
    @Published private(set) var skydiveHold: SkydiveHold?
    /// Skydive's own microphone control (Accessibility, bounded, labels only).
    let skydiveReader = SkydiveMicReader()
    /// Phones whose Control the owner turned off on this Mac: no Skydive press on their behalf.
    private var controlWithdrawn: Set<String> = []
    /// From the app's one lock monitor (`MacPrivacyGate`): locked, switched out or unknown all
    /// count, as they do for the screen and input. Read at start, never assumed unlocked.
    @Published private(set) var macLocked = MacPrivacyGate.shared.state.stopsTalk
    @Published private(set) var problem: String?

    // MARK: Collaborators

    let controller: AvailabilityController
    let defaults: UserDefaults
    private let hold: any AvailabilityHold
    private let journal: OwnedChangeJournal
    private let blackout: PanelBlackoutController
    private let inputBorrower: InputBorrower
    /// The press that borrowed the input through the virtual-mic route.
    private var micBorrow: InputBorrower.Owner?
    private let talkKeys = HostTalkKeys()
    private(set) lazy var talk = FocusedTalkCoordinator(
        keys: talkKeys, borrower: inputBorrower, delays: MainQueueDelays(), hooks: talkHooks())
    /// A focused-route press waiting for its `talkBegin` (sent right after the start).
    private var pendingTalk: InputBorrower.Owner?
    // Any change to where a press's audio goes closes the player's direct route; the next
    // frame the main actor plays itself opens it again (`micPacket`).
    private var talkAudio: TalkAudioCommand = .flow { didSet { player?.closeRoute() } }
    private var talkPreRoll: [MicPacket] = []
    /// The live press on the focused-app route: its packets go by `talkAudio`, even after Talk ended.
    private var focusedPress: InputBorrower.Owner? { didSet { player?.closeRoute() } }
    /// A "Dictate text" press: collected here (bounded), transcribed on this Mac when released.
    private var dictation: (owner: InputBorrower.Owner, assembler: UtteranceAssembler)? {
        didSet { if (oldValue == nil) != (dictation == nil) { player?.closeRoute() } }
    }
    private let lidMonitor = LidMonitor()
    private let powerMonitor = PowerMonitor()
    private var heartbeat: HostHeartbeatWriter?
    /// The optional login-item helper that recovers if this app crashes (Mac/SkydiveRecoveryHelper.swift).
    let recoveryHelper = RecoveryHelperService()
    private var gate = MacMicGate()
    private var player: LoopbackMicPlayer? { didSet { micRoute.set(player) } }
    /// Hands a press's frames from the network queue straight to `player` once it is playing them.
    nonisolated let micRoute = LoopbackMicRoute()
    private(set) var micOwner: String? { didSet { player?.closeRoute() } }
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
    /// The current session's app or download watch (one at a time, tied to its generation).
    let conditionWatcher = KeepAwakeConditionWatcher()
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
    var utteranceOwner: String? { didSet { player?.closeRoute() } }
    /// Dictate: the one press being turned into text, deliveries already carried
    /// out (by request id), and the owner's Skydive delivery checks.
    var dictatePress: DictatePressRecord? { didSet { player?.closeRoute() } }
    var dictateLedger = DictateLedger()
    let skydiveWriter = SkydivePanelWriter()
    @Published var dictateCheck = DictateCheckState()
    var lastDictateStatus: [String: DictateStatus] = [:]

    init(hold: any AvailabilityHold, displayHold: (any AvailabilityHold)? = nil, defaults: UserDefaults = .standard) {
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
        inputBorrower = InputBorrower(journal: journal, backend: CoreAudioInputBackend(), scheduler: MainQueueDelays(),
                                      bootSessionID: SkydiveMac.BootSession.current)
        inputBorrower.approvedFallbackUID = defaults.string(forKey: Self.normalInputKey)
        inputBorrower.loopbackIsIntentional = defaults.bool(forKey: Self.loopbackIntentionalKey)
        borrowInput = defaults.dictionary(forKey: Self.borrowKey) as? [String: Bool] ?? [:]
        talkProfiles = TalkProfileStore(data: defaults.data(forKey: TalkProfileStore.defaultsKey))
        controller = AvailabilityController(
            hold: hold, displayHold: displayHold, scheduler: WallClockScheduler(),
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
        inputBorrower.onStatusChange = { [weak self] status in
            self?.inputStatus = status
            self?.refreshInputReadout()
        }
        inputBorrower.onInputChanged = { [weak self] in self?.refreshInputReadout() }
        inputBorrower.onOwnerOverride = { [weak self] owner in self?.inputChosenDuringPress(owner) }
        talkKeys.host = self
        // Before launch recovery, so a resumed session gets the display it had.
        controller.setAllowDisplaySleep(preferences.allowDisplaySleep)
        conditionWatcher.onEnded = { [weak self] generation, reason in
            _ = self?.controller.conditionEnded(generation: generation, reason: reason)
        }
    }

    /// Launch: resume or close out a session left by a crash or restart,
    /// reconcile journaled brightness and default input, start monitors.
    /// Nothing starts availability on its own.
    func start() {
        guard !started else { return }
        started = true
        lidMonitor.ownVirtualDisplays = { [weak self] in self?.ownVirtualDisplays() ?? [] }
        lid = lidMonitor.read()
        // While the recovery helper is on, so it can tell a crash from a quit.
        startHeartbeat()
        controller.recoverAtLaunch()
        availabilityChanged(controller.state)
        // A session that resumed with a condition: watch it again, or end it if it's already over.
        rearmConditionAtLaunch()
        blackout.reconcileAtLaunch(lidClosed: lidIsClosed)
        // Independent of availability, the lid and any phone: put back an
        // input Moonlid switched, or ask once when nothing proves who did.
        reconcileInput(reason: "launch")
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

    /// The menu's Start New Session: starts one, or replaces the running one in place (the same
    /// hold, never a second). A plain duration is remembered as Settings' choice; a condition
    /// (an app instance, a download) also ends it. Returns false, with `problem` set, if refused.
    @discardableResult
    func startSession(_ choice: DurationChoice, condition: SessionCondition? = nil) -> Bool {
        problem = nil
        do {
            _ = try choice.duration()
        } catch {
            problem = Self.describe(error)
            return false
        }
        // A download that can't be watched is refused before anything changes.
        if case .fileDownloading(let watch) = condition, let refusal = DownloadFileWatcher.refusal(for: watch) {
            problem = refusal.localizedDescription
            return false
        }
        do {
            if controller.state.isActive {
                try controller.replace(with: choice, condition: condition)
            } else {
                try controller.start(choice, condition: condition, trigger: .mac, power: PowerSources.snapshot(),
                                     policy: preferences.power)
            }
        } catch {
            problem = Self.describe(error)
            return false
        }
        guard let condition else {
            conditionWatcher.cancel()
            preferences.lastChoice = choice
            savePreferences()
            return true
        }
        // Watched under the session's new generation: the old watch can no longer end it. A
        // condition already over (the app quit meanwhile, the file vanished) ends it at once.
        do {
            try conditionWatcher.arm(condition, generation: controller.generation)
        } catch {
            controller.conditionEnded(generation: controller.generation, reason: DownloadOutcome.trackingLost.endMessage)
        }
        return true
    }

    /// Allow Display Sleep (remembered, so the next session starts the same way).
    func setAllowDisplaySleep(_ allow: Bool) {
        preferences.allowDisplaySleep = allow
        savePreferences()
        controller.setAllowDisplaySleep(allow)
        displayHoldRefused = controller.displayHoldRefused
    }

    /// Relaunch: the watcher left with the last process. A running app (the same instance) or a
    /// download still in progress is watched again; otherwise the session ends, saying why.
    private func rearmConditionAtLaunch() {
        guard controller.state.isActive, let condition = controller.condition else { return }
        do {
            try conditionWatcher.arm(condition, generation: controller.generation)
            conditionWatcher.revalidate()
        } catch {
            controller.conditionEnded(generation: controller.generation, reason: DownloadOutcome.trackingLost.endMessage)
        }
    }

    /// The menu's tick: a timer due while the run loop was tracking the menu ends the session now.
    func checkDeadline() {
        controller.checkDeadline()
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
        sessionCondition = controller.condition
        sessionTrigger = controller.trigger
        displayHoldRefused = controller.displayHoldRefused
        // Ended for any reason (a timer, a safety stop, the phone, quit): its watch goes with it.
        if !state.isActive || controller.condition == nil { conditionWatcher.cancel() }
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
        // The Mac's input is restored on its own terms (Live Speech settings), not availability's.
        return items
    }

    private func startHeartbeat() {
        guard heartbeat == nil else { return }
        let writer = HostHeartbeatWriter(sessionID: { [weak self] in self?.controller.sessionID }, details: { [weak self] in
            guard let self else { return HostHeartbeatWriter.Details(availability: nil, sleepDisabledByHost: nil) }
            return HostHeartbeatWriter.Details(
                availability: HeartbeatAvailability(self.controller.state, power: self.preferences.power),
                sleepDisabledByHost: self.closedLidSetting() == .disabledByThisApp,
                relaunchAfterCrash: self.startsAtLogin())
        })
        heartbeat = writer
        recoveryHelper.onSwitched = { [weak self] in self?.syncHeartbeat() }
        syncHeartbeat()
    }

    /// The heartbeat is only for the recovery helper: every few seconds while it is on. Off
    /// (the default), one beat says there's nothing to watch and nothing more is written.
    /// Checked at launch, when the helper is switched here, and every 30 s (it can also be
    /// switched in System Settings).
    private func syncHeartbeat() {
        guard let heartbeat else { return }
        if recoveryHelper.isOn { heartbeat.start() } else { heartbeat.pause() }
    }

    /// Start at Login, read at most once a minute for the heartbeat: with it on, the recovery
    /// helper opens Moonlid again after a crash.
    private var startAtLoginRead: (on: Bool, at: Date)?
    private func startsAtLogin() -> Bool {
        if let read = startAtLoginRead, Date().timeIntervalSince(read.at) < 60 { return read.on }
        let on = StartAtLoginPolicy.isEnabled()
        startAtLoginRead = (on, Date())
        return on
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
        syncHeartbeat()
        controller.checkDeadline()
        conditionWatcher.revalidate()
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
        observers.append(workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.stopMic(reason: "Mac is going to sleep")
                self.pressEnded(reason: "sleep", safe: false, message: "The Mac is going to sleep")
            }
        })
        observers.append(workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.controller.checkDeadline()
                self.conditionWatcher.revalidate()
                self.powerMonitor.refresh()
                self.lid = self.lidMonitor.read()
                self.scheduleStatus()
                self.reconcileInput(reason: "wake")
            }
        })
        let distributed = DistributedNotificationCenter.default()
        distributedObservers.append(distributed.addObserver(forName: RecoveryAgent.recheckNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.recheckRequested() }
        })
    }

    /// The app's lock monitor saw the Mac lock, unlock, switch users or become unreadable.
    func macPrivacyChanged(_ state: MacScreenPrivacy) {
        setMacLocked(state.stopsTalk)
    }

    private func setMacLocked(_ locked: Bool) {
        guard macLocked != locked else { return }
        macLocked = locked
        refreshGate()
        broadcastMicStatus()
        if locked { abandonDictate(peerID: nil, "The Mac locked") }
        reconcileAgentPause()
        broadcastDictateStatus()
    }

    /// Quit: end availability, silence and stop the mic feed, put the default
    /// input and brightness back. A closed lid keeps the journal for next launch.
    func hostWillQuit() {
        // Skydive still held as possibly listening: one protective mute before the input goes back.
        talk.prepareForQuit()
        agents.hostWillQuit()
        stopMic(reason: "Mac app quit")
        stopPlayer()
        if controller.state.isActive { _ = controller.end(.hostQuit) }
        conditionWatcher.cancel()
        pressEnded(reason: "quit", safe: false, message: "Moonlid quit on the Mac")
        _ = inputBorrower.endAny()
        _ = inputBorrower.reconcile(loopbackUID: loopbackUID)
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

    weak var alertLink: SkydiveAlertLink?

    /// A session was admitted (paired and accepted). Skydive messages flow
    /// only after the phone answers with its own hello.
    func peerAdmitted(id: String, deviceID: String?, name: String, generation: UInt64,
                      send: @escaping @MainActor ([String: Any]) -> Void,
                      postKey: @escaping @MainActor (MacSender.TalkKeyStroke, Int, [String]) -> Bool = { _, _, _ in false }) {
        if let index = peers.firstIndex(where: { $0.id == id }) {
            alertPeerGone(peers[index])
            if micOwner == id { resetMic() }
            endTalk(peerID: id, "The phone reconnected")
            peers[index].generation = generation
            peers[index].features = []
            peers[index].send = send
            peers[index].postKey = postKey
        } else {
            var peer = SkydivePeer(id: id, deviceID: deviceID, name: name, generation: generation, send: send)
            peer.postKey = postKey
            peers.append(peer)
        }
        if let peer = peers.first(where: { $0.id == id }) {
            self.send(.hello(SkydiveHello(features: .all)), to: peer)
        }
    }

    /// The connection changed or dropped; the session may still reconnect.
    func connectionEnded(peerID: String) {
        guard let index = peers.firstIndex(where: { $0.id == peerID }) else { return }
        alertPeerGone(peers[index])
        peers[index].features = []
        if micOwner == peerID { resetMic() }
        endTalk(peerID: peerID, "Connection lost")
        if utteranceOwner == peerID { abandonUtterance("Phone disconnected") }
        abandonDictate(peerID: peerID, "Phone disconnected")
        lastDictateStatus[peerID] = nil
        reconcileAgentPause()
    }

    func sessionEnded(peerID: String) {
        if let peer = peers.first(where: { $0.id == peerID }) { alertPeerGone(peer) }
        if micOwner == peerID { resetMic() }
        endTalk(peerID: peerID, "The phone disconnected")
        if utteranceOwner == peerID { abandonUtterance("Phone disconnected") }
        abandonDictate(peerID: peerID, "Phone disconnected")
        lastDictateStatus[peerID] = nil
        peers.removeAll { $0.id == peerID }
        reconcileAgentPause()
    }

    /// The Mac owner granted or withdrew input control for a session. Losing
    /// it cancels that agent task and mutes; nothing resumes on its own.
    func inputGrantChanged(peerID: String, granted: Bool) {
        if granted { controlWithdrawn.remove(peerID) } else { controlWithdrawn.insert(peerID) }
        // Control off: a Talk press that sends keys can't go on (audio-only presses can).
        if !granted, talk.activeOwner?.peerID == peerID { endTalk(peerID: peerID, "Control was turned off") }
        guard !granted, peers.contains(where: { $0.id == peerID && $0.features.contains(.agents) }) else { return }
        if utteranceOwner == peerID { abandonUtterance("Control was turned off") }
        if micOwner == peerID, micRouteForOwner != .virtualMic { stopMic(reason: "Control was turned off") }
        guard !peers.contains(where: { $0.features.contains(.agents) && inputAllowed($0.id) }) else { return }
        if let task = agents.coordinator.task, !task.state.isTerminal {
            Task { await agents.stopTask() }
        }
    }

    /// `played`: a microphone frame the network queue already handed to the player (`micRoute`).
    func receive(_ message: [String: Any], peerID: String, generation: UInt64, played: Bool = false) {
        guard let peer = peers.first(where: { $0.id == peerID && $0.generation == generation }) else { return }
        if message["type"] as? String == SkydiveEnvelope.micType {
            if let packet = SkydiveEnvelope.micPacket(message) { micPacket(packet, from: peer, played: played) }
            return
        }
        guard let control = SkydiveEnvelope.unwrap(message) else { return }
        switch control {
        case .hello(let hello):
            guard let index = peers.firstIndex(where: { $0.id == peer.id }) else { return }
            peers[index].features = SkydiveFeatures.negotiate(local: .all, remote: hello)
            sendStatus(to: peers[index])
            sendMicStatus(to: peers[index])
            // Back after a drop with Skydive still unconfirmed: say so again. Nothing restarts.
            if peers[index].features.contains(.focusedTalk), let held = talk.heldStatus(for: peers[index].id) {
                send(.talkStatus(held), to: peers[index])
            }
            if peers[index].features.contains(.agents) {
                reconcileAgentPause()
                sendAgentState(to: peers[index])
            }
            if peers[index].features.dictates { sendDictateStatus(to: peers[index], force: true) }
            alertPeerReady(peers[index])
        case .availability(let request):
            guard peer.features.contains(.availabilityControl) else { return }
            handle(request, from: peer)
        case .micControl(let control):
            guard peer.features.contains(.micStream) else { return }
            // A Dictate press ends here: never on an audio route.
            if case .stop(let generation, let reason) = control, let press = dictatePress, press.peerID == peer.id {
                if press.generation == generation { dictateStopped(press, reason: reason) }
                return
            }
            switch micRoute(for: peer) {
            case .virtualMic:
                handleMic(control, from: peer)
            case .focusedApp:
                handleMic(control, from: peer, focused: true)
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
        case .talkBegin(let begin):
            guard peer.features.contains(.focusedTalk) else { return }
            talkBegan(begin, from: peer)
        case .listenerRecovery(let request):
            guard peer.features.contains(.listenerRecovery) else { return }
            handleRecovery(request, from: peer)
        case .talkSetup(let request):
            guard peer.features.contains(.talkSetup) else { return }
            handleTalkSetup(request, from: peer)
        case .dictateStart(let start):
            guard peer.features.dictates else { return }
            dictateStarted(start, from: peer)
        case .dictateDeliver(let request):
            guard peer.features.dictates else { return }
            dictateDeliver(request, from: peer)
        case .dictateCheck(let requestID):
            guard peer.features.dictates else { return }
            dictateCheckRequested(requestID, from: peer)
        case .alertPreferences, .alertReceipt, .alertSeen, .alertTest:
            guard peer.features.contains(.agentAlerts), let deviceID = peer.deviceID else { return }
            alertLink?.alertMessage(control, deviceID: deviceID, name: peer.name)
        case .powerStatus, .micStatus, .requestResult, .agentState, .transcript, .talkStatus, .dictation,
             .dictateStatus, .dictateResult, .dictateDelivery, .alertEvent, .alertWithdraw, .alertStatus:
            break // Mac → phone only
        }
    }

    // MARK: Agent alerts (transport only)

    private func alertPeerReady(_ peer: SkydivePeer) {
        guard peer.features.contains(.agentAlerts), let deviceID = peer.deviceID else { return }
        let peerID = peer.id, generation = peer.generation
        alertLink?.alertPeerReady(deviceID: deviceID, name: peer.name) { [weak self] control in
            // Only this connection, while it still speaks alerts; never a broadcast.
            guard let self, let current = self.peers.first(where: { $0.id == peerID && $0.generation == generation }),
                  current.features.contains(.agentAlerts) else { return false }
            self.send(control, to: current)
            return true
        }
    }

    private func alertPeerGone(_ peer: SkydivePeer) {
        guard peer.features.contains(.agentAlerts), let deviceID = peer.deviceID else { return }
        alertLink?.alertPeerGone(deviceID: deviceID)
    }

    private func handleAgent(_ command: AgentCommand, from peer: SkydivePeer) {
        let mayControl = inputAllowed(peer.id) && !macLocked
        let peerID = peer.id
        Task {
            let outcome = await agents.handle(command, mayControl: mayControl)
            if case .refresh = command { answerSkydiveMicCheck(peerID: peerID, mayControl: mayControl) }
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
        broadcastDictateStatus()
    }

    private func sendAgentState(to peer: SkydivePeer) {
        guard peer.features.contains(.agents) else { return }
        send(.agentState(agents.stateMessage(peerKnowsAgents: true, focusedTalk: peer.features.contains(.focusedTalk))), to: peer)
    }

    /// Where this phone's held press goes now. The one rule for both the press and what the phone is told.
    private func micRoute(for peer: SkydivePeer) -> MicRoute {
        agents.micRoute(peerKnowsAgents: peer.features.contains(.agents), focusedTalk: peer.features.contains(.focusedTalk))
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
        abandonDictate(peerID: nil, reason)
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
            readiness: readinessSummaryForPhones(), condition: sessionCondition?.phoneSummary)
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

    func send(_ control: SkydiveControl, to peer: SkydivePeer) {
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
        broadcastDictateStatus()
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

    // MARK: Mac input while talking

    func borrowsInput(for peer: SkydivePeer) -> Bool {
        peer.deviceID.flatMap { borrowInput[$0] } ?? false
    }

    /// "Switch Mac input while talking" for one phone. Turning it on repairs
    /// anything left over first; nothing switches until that phone talks.
    func setBorrowInput(_ enabled: Bool, deviceID: String) {
        borrowInput[deviceID] = enabled
        defaults.set(borrowInput, forKey: Self.borrowKey)
        if enabled { reconcileInput(reason: "mode on") }
        else if micBorrow.map({ owner in peers.first { $0.id == owner.peerID }?.deviceID == deviceID }) == true {
            endMicBorrow(reason: "mode off", drain: false)
        }
    }

    /// Forget: the setting goes with the pairing.
    func removeBorrowInput(deviceID: String) {
        guard borrowInput.removeValue(forKey: deviceID) != nil else { return }
        defaults.set(borrowInput, forKey: Self.borrowKey)
    }

    /// Restore Mac microphone now (works with no phone connected): ends a
    /// live borrow and puts back what Moonlid owes; asks for the normal
    /// microphone when nothing proves who chose the virtual one.
    func restoreMacMicrophoneNow() {
        // Skydive may still be listening: every Restore button asks first (the hold banner asks in place).
        if skydiveHold?.inputHeld == true {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "Restore the Mac microphone while Skydive may still be listening?"
            alert.informativeText = SkydiveHoldBanner.restoreWarning
            alert.addButton(withTitle: "Keep the Virtual Microphone")
            alert.addButton(withTitle: "Restore Mac Microphone")
            if alert.runModal() == .alertSecondButtonReturn { restoreMacMicrophoneOverSkydive() }
            return
        }
        restoreBorrowedInputNow()
    }

    private func restoreBorrowedInputNow() {
        problem = nil
        if micBorrow != nil { stopMic(reason: "Mac microphone restored") }
        micBorrow = nil
        inputRepair = inputBorrower.restoreNow(loopbackUID: loopbackUID)
        if case .pending(let why) = inputRepair { problem = why }
        refreshInputReadout()
        Log.info("skydiveMic: restore requested outcome=\(Self.label(inputRepair))")
    }

    /// The one-time picker: the owner's normal microphone, remembered as the fallback.
    func chooseNormalMicrophone(uid: String) {
        guard inputBorrower.chooseNormalMicrophone(uid: uid, loopbackUID: loopbackUID) else { return }
        defaults.set(uid, forKey: Self.normalInputKey)
        defaults.set(false, forKey: Self.loopbackIntentionalKey)
        inputRepair = .clean
        refreshInputReadout()
    }

    /// The one-time picker: the virtual microphone is the owner's own choice; never ask again at launch.
    func keepLoopbackAsInput() {
        inputBorrower.loopbackIsIntentional = true
        defaults.set(true, forKey: Self.loopbackIntentionalKey)
        inputRepair = .clean
    }

    /// Input devices the owner can pick as their normal microphone (never the virtual one).
    var normalMicrophoneCandidates: [InputDeviceInfo] {
        inputBorrower.devices.filter { $0.uid != loopbackUID }
    }

    private func reconcileInput(reason: String) {
        let repair = inputBorrower.reconcile(loopbackUID: loopbackUID)
        if repair != .clean || inputRepair != .clean { inputRepair = repair }
        refreshInputReadout()
        if repair != .clean { Log.info("skydiveMic: input reconciled reason=\(reason) outcome=\(Self.label(repair))") }
    }

    private func refreshInputReadout() {
        let uid = inputBorrower.currentInputUID
        let name = uid.flatMap { uid in inputBorrower.devices.first { $0.uid == uid }?.name } ?? "Unknown"
        if currentInputName != name { currentInputName = name }
        let isLoopback = uid == loopbackUID
        if currentInputIsLoopback != isLoopback { currentInputIsLoopback = isLoopback }
        // The input moved off the virtual mic by other means: nothing left to ask.
        if case .askForNormalMicrophone = inputRepair, !isLoopback { inputRepair = .clean }
    }

    /// Diagnostics: a fixed word, never a device name.
    private static func label(_ repair: InputBorrower.Repair) -> String {
        switch repair {
        case .clean: "clean"
        case .restored: "restored"
        case .pending: "pending"
        case .askForNormalMicrophone: "ask"
        }
    }

    /// A press on the virtual-mic route borrows the input when the phone has
    /// the mode on. Only after the gate accepted a live press: never on
    /// pairing, connection, idle viewing or reconnection.
    private func beginMicBorrowIfEnabled(for peer: SkydivePeer, generation: UInt32) {
        guard borrowsInput(for: peer), loopbackDevice != nil else { return }
        let owner = InputBorrower.Owner(peerID: peer.id, connectionGeneration: peer.generation, press: generation)
        micBorrow = owner
        inputBorrower.begin(owner, loopbackUID: loopbackUID) { [weak self] outcome in
            guard let self, self.micBorrow == owner else { return }
            switch outcome {
            case .ready, .alreadySelected:
                // The press may have ended while the switch was landing.
                if !(self.micOwner == owner.peerID && self.gate.state.isLive) {
                    self.endMicBorrow(reason: "ended while switching", drain: false)
                }
            case .failed(let why):
                self.micBorrow = nil
                self.problem = why
                Log.info("skydiveMic: input switch failed generation=\(generation)")
                if let peer = self.ownerPeer { self.sendMicStatus(to: peer) }
            }
        }
    }

    /// Every terminal path ends the borrow. A normal finish lets the last
    /// audio play first; an unsafe exit (link lost, watchdog, lock, sleep,
    /// quit) restores at once. Owner-scoped: a newer press that took the
    /// borrow over is never undone by an older press's end.
    private func endMicBorrow(reason: String, drain: Bool) {
        guard let owner = micBorrow else { return }
        micBorrow = nil
        let finish: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            let outcome = self.inputBorrower.end(owner: owner)
            if case .pending(let why) = outcome { self.problem = why }
            self.refreshInputReadout()
            Log.info("skydiveMic: input returned reason=\(reason) generation=\(owner.press)")
        }
        if drain {
            // After the queued speech has played into the virtual mic, so the app hears all of it.
            let wait = FocusedTalkCoordinator.releaseDrain(pending: pendingSpeechSeconds()) + 0.05
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { MainActor.assumeIsolated { finish() } }
        } else {
            finish()
        }
    }

    /// Seconds of the phone's speech received but not yet played into the virtual mic.
    private func pendingSpeechSeconds() -> TimeInterval {
        player?.pendingSeconds() ?? 0
    }

    /// The owner chose another microphone mid-press: theirs wins. Stop that
    /// press; nothing switches back.
    private func inputChosenDuringPress(_ owner: InputBorrower.Owner) {
        // A held Skydive restore is the owner's to drop: their microphone stays.
        talk.inputOverridden(owner)
        if talk.activeOwner == owner {
            talk.end(owner, .unsafe("You chose another microphone on the Mac"))
            stopMic(reason: "You chose another microphone on the Mac")
            return
        }
        guard micBorrow == owner else { return }
        micBorrow = nil
        stopMic(reason: "You chose another microphone on the Mac")
        problem = "You chose another microphone, so live speech stopped. Press again to talk."
    }

    // MARK: Talk to the focused app

    /// Every way a press ends comes here, once per path: the virtual-mic
    /// borrow and a Talk press both end. `safe`: a normal release (the last
    /// audio plays, then what Moonlid started is closed); otherwise silence
    /// now and restore now.
    private func pressEnded(reason: String, safe: Bool, message: String? = nil) {
        endMicBorrow(reason: reason, drain: safe)
        pendingTalk = nil
        if let taken = dictation {
            dictation = nil
            finishDictation(taken.owner, taken.assembler, released: safe)
        }
        if let owner = talk.activeOwner {
            talk.end(owner, safe ? .released : .unsafe(message ?? "Talk stopped on the Mac"))
        } else {
            // Released before Talk began (a quick tap): its held audio goes nowhere.
            talkAudio = .discard
            talkPreRoll = []
        }
    }

    private func endTalk(peerID: String, _ why: String) {
        if pendingTalk?.peerID == peerID { pendingTalk = nil }
        if dictation?.owner.peerID == peerID { dictation = nil }
        if let owner = talk.activeOwner, owner.peerID == peerID { talk.end(owner, .unsafe(why)) }
    }

    /// A press on the focused-app route: its `talkBegin` follows at once.
    /// Until then (and until the app is ready) its audio is held, not played.
    private func beginFocusedPress(peer: SkydivePeer, generation: UInt32, mode: TalkMode) {
        let owner = InputBorrower.Owner(peerID: peer.id, connectionGeneration: peer.generation, press: generation)
        focusedPress = owner
        talkAudio = .hold
        talkPreRoll = []
        pendingTalk = owner
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.pendingTalk == owner else { return }
                // No talkBegin came (the tray's hands-free, say): an audio-only press.
                self.pendingTalk = nil
                self.talk.begin(owner, mode: mode, legacy: true)
            }
        }
    }

    private func talkBegan(_ begin: TalkBegin, from peer: SkydivePeer) {
        let owner = InputBorrower.Owner(peerID: peer.id, connectionGeneration: peer.generation, press: begin.generation)
        guard focusedPress == owner, micOwner == peer.id, case .live(let live) = gate.state, live == begin.generation else {
            // Not the live press (it already ended, or never started here).
            send(.talkStatus(TalkStatusMessage(generation: begin.generation, phase: .ended, target: nil,
                                               detail: micSummary)), to: peer)
            return
        }
        pendingTalk = nil
        if begin.dictate == true {
            // A begin that came late finds an audio-only press already playing: Dictate replaces it.
            talk.withdrawLegacy(owner)
            beginDictation(owner, mode: begin.mode, peer: peer)
            return
        }
        // Hands-free stays audio-only: keys go only with a held press.
        talk.begin(owner, mode: begin.mode, legacy: begin.mode == .handsFree)
    }

    // MARK: Dictate text

    /// No app, key or input switch: the press is collected and turned into
    /// text on this Mac (on-device recognition only), then returned to the
    /// phone for review. Words are never logged or kept.
    private func beginDictation(_ owner: InputBorrower.Owner, mode: TalkMode, peer: SkydivePeer) {
        talkAudio = .discard
        let held = talkPreRoll
        talkPreRoll = []
        let generation = owner.press
        guard agents.transcriberStatus == .ready else {
            let detail = "Dictate text: \(agents.transcriberStatus.message)"
            send(.talkStatus(TalkStatusMessage(generation: generation, phase: .blocked, target: "Dictate text",
                                               detail: detail, setup: .unsupported)), to: peer)
            stopMic(reason: detail)
            return
        }
        var assembler = UtteranceAssembler()
        if case .discarded(let why) = assembler.begin(generation: generation, mode: mode) {
            send(.talkStatus(TalkStatusMessage(generation: generation, phase: .blocked, target: "Dictate text",
                                               detail: why)), to: peer)
            stopMic(reason: why)
            return
        }
        for packet in held { _ = assembler.add(packet) }
        dictation = (owner, assembler)
        send(.talkStatus(TalkStatusMessage(generation: generation, phase: .listening, target: "Dictate text",
                                           detail: "Listening · turned into text on this Mac")), to: peer)
    }

    private func finishDictation(_ owner: InputBorrower.Owner, _ collected: UtteranceAssembler, released: Bool) {
        var assembler = collected
        let outcome = assembler.finish(generation: owner.press, reason: released ? .released : .interruption)
        guard released, case .utterance(_, let frames) = outcome else {
            if let peer = peers.first(where: { $0.id == owner.peerID }) {
                let detail: String
                if case .discarded(let why) = outcome { detail = why } else { detail = "Nothing to dictate" }
                send(.talkStatus(TalkStatusMessage(generation: owner.press, phase: .ended, target: "Dictate text",
                                                   detail: detail)), to: peer)
            }
            return
        }
        let transcriber = agents.transcriber
        Task { @MainActor [weak self] in
            let result: Result<String, Error>
            do { result = .success(try await transcriber.transcribe(frames: frames)) } catch { result = .failure(error) }
            guard let self, let peer = self.peers.first(where: { $0.id == owner.peerID }),
                  peer.generation == owner.connectionGeneration else { return }   // that session is gone: drop it
            switch result {
            case .success(let text):
                self.send(.dictation(generation: owner.press, text: text), to: peer)
                self.send(.talkStatus(TalkStatusMessage(generation: owner.press, phase: .ended, target: "Dictate text",
                                                        detail: "Review the text on your iPhone")), to: peer)
            case .failure(let error):
                self.send(.talkStatus(TalkStatusMessage(generation: owner.press, phase: .ended, target: "Dictate text",
                                                        detail: error.localizedDescription)), to: peer)
            }
        }
    }

    private func talkHooks() -> FocusedTalkCoordinator.Hooks {
        FocusedTalkCoordinator.Hooks(
            focus: { FocusedAppReader.snapshot() },
            profile: { [weak self] focus in
                guard let self else { return nil }
                // Skydive's panel (its own app, or ChatGPT's in older builds) uses the one Skydive profile.
                return self.talkProfiles.profile(for: focus.bundleID)
                    ?? (SkydiveApp.isSkydive(focus.bundleID) ? self.skydiveTalkProfile : nil)
            },
            // nil (ready) must reach the coordinator as nil: `self?.check() ?? .unsupported`
            // turned every ready press into "update" and blocked all one-hold Talk.
            precondition: TalkPrecondition.hook(self) { host, peerID in host.talkFacts(peerID: peerID) },
            borrowsInput: { [weak self] peerID in
                guard let self, let peer = self.peers.first(where: { $0.id == peerID }) else { return false }
                return self.borrowsInput(for: peer)
            },
            inputIsLoopback: { [weak self] in
                guard let self, let current = CoreAudioDevices.defaultInput() else { return false }
                return current.uid == self.loopbackUID
            },
            micState: { focus, _ in AppAudioInputReader.state(bundleID: focus.bundleID, pid: focus.pid) },
            loopbackUID: { [weak self] in self?.loopbackUID ?? CoreAudioDevices.blackHole2chUID },
            status: { [weak self] peerID, message in self?.sendTalkStatus(message, to: peerID) },
            audio: { [weak self] command in self?.talkAudioCommand(command) },
            log: { Log.info($0) },
            skydive: skydiveReader,
            agentProfile: { [weak self] in
                // Once Skydive's Talk is set up, the phone's Talk button is for Skydive with any app
                // in front (Manual included), unless that app has its own Talk setup. Freefall and
                // other voice agents never reach here: they keep their own microphone route.
                self?.skydiveTalkProfile
            },
            mayAct: { [weak self] owner in
                guard let self, !self.macLocked, AXIsProcessTrusted() else { return false }
                return owner.map { !self.controlWithdrawn.contains($0.peerID) } ?? true
            },
            holdChanged: { [weak self] hold in self?.skydiveHoldChanged(hold) },
            // Which microphone the app is really recording from (UIDs only, never logged).
            appInputDevices: { focus in AppAudioInputReader.inputDeviceUIDs(bundleID: focus.bundleID, pid: focus.pid) },
            pendingAudio: { [weak self] in self?.pendingSpeechSeconds() ?? 0 })
    }

    // MARK: Skydive restoration hold

    private func skydiveHoldChanged(_ hold: SkydiveHold?) {
        skydiveHold = hold
        // Never silently: the Mac says why its input is still the virtual microphone.
        if let hold { talkNote = hold.detail }
        refreshInputReadout()
        Log.info("focusedTalk: skydive hold=\(hold == nil ? "none" : (hold!.inputHeld ? "input" : "warning"))")
    }

    /// Retry Mute on the Mac (works with no phone connected): one off press, never start, then verify.
    func retrySkydiveMute() -> String {
        switch talk.retrySkydiveMute(by: nil) {
        case .pressed: "Pressed Skydive's mute once. Checking it stays off…"
        case .checking: "Skydive reports its microphone off. Checking before the Mac microphone comes back…"
        case .refused(let why): why
        }
    }

    /// Before quitting with the input held for Skydive: one protective mute, a short
    /// check (about a second), then, only if Skydive still isn't confirmed off, a
    /// warning that quitting gives the Mac its microphone back. false: stay open.
    func confirmQuitWithSkydiveHold() -> Bool {
        guard let hold = skydiveHold, hold.inputHeld else { return true }
        talk.prepareForQuit()
        for _ in 0..<8 {
            if talk.heldSkydiveConfirmedOff() { return true }
            Thread.sleep(forTimeInterval: SkydiveOffVerifier.interval)
        }
        if talk.heldSkydiveConfirmedOff() { return true }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Skydive may still be listening"
        alert.informativeText = "Moonlid kept your Mac on the virtual microphone because it couldn't confirm Skydive's microphone is off. Quitting puts your Mac microphone back, so Skydive could hear the room and keep using your allowance until you turn its microphone off in its panel."
        alert.addButton(withTitle: "Keep Moonlid Open")
        alert.addButton(withTitle: "Quit and Restore Microphone")
        let quit = alert.runModal() == .alertSecondButtonReturn
        Log.info("focusedTalk: quit with skydive unconfirmed → \(quit ? "quit" : "stay")")
        return quit
    }

    /// Restore Mac Microphone Now, after the owner saw the warning.
    func restoreMacMicrophoneOverSkydive() {
        if !talk.restoreHeldInput() { restoreBorrowedInputNow() }
        talkNote = "Mac microphone restored. Skydive may still be listening until you turn it off in its panel."
    }

    private func handleRecovery(_ request: ListenerRecoveryRequest, from peer: SkydivePeer) {
        // From the phone: only with this phone's Control, never while locked.
        guard inputAllowed(peer.id), !macLocked else {
            send(.requestResult(requestID: request.requestID, ok: false,
                                detail: macLocked ? "The Mac is locked." : "Turn on Control for this phone first."), to: peer)
            return
        }
        switch request {
        case .retryMute(let id):
            let owner = InputBorrower.Owner(peerID: peer.id, connectionGeneration: peer.generation, press: 0)
            let detail: String
            let ok: Bool
            switch talk.retrySkydiveMute(by: owner) {
            case .pressed: (ok, detail) = (true, "Pressed Skydive's mute once. Checking it stays off…")
            case .checking: (ok, detail) = (true, "Skydive reports its microphone off. Checking…")
            case .refused(let why): (ok, detail) = (false, why)
            }
            send(.requestResult(requestID: id, ok: ok, detail: detail), to: peer)
        case .restoreMacMicrophone(let id):
            let restored = talk.restoreHeldInput()
            send(.requestResult(requestID: id, ok: restored,
                                detail: restored ? "Mac microphone restored. Skydive may still be listening." : "Nothing was held."), to: peer)
        }
    }

    /// What the Mac checks again at dispatch: the session's Talk features, lock,
    /// the virtual microphone and its check, this phone's voice grant, and for
    /// keys Control and Accessibility. nil: this phone's session is gone.
    private func talkFacts(peerID: String) -> TalkPreconditionFacts? {
        guard let peer = peers.first(where: { $0.id == peerID }) else { return nil }
        return TalkPreconditionFacts(
            negotiated: peer.features.talksToFocusedApp, macLocked: macLocked,
            loopbackPresent: loopbackDevice != nil, loopbackProven: proofIsCurrent,
            liveSpeechAllowed: consent(for: peer), controlAllowed: inputAllowed(peerID),
            accessibilityTrusted: AXIsProcessTrusted())
    }

    // MARK: One-time Talk setup from the phone

    /// Only what this phone could already do: it needs live speech and
    /// Control, the Mac unlocked, and the owner not having turned the switch
    /// off for it here. Everything else stays on the Mac.
    private func handleTalkSetup(_ request: TalkSetupRequest, from peer: SkydivePeer) {
        switch request {
        case .enableInputSwitch(let id):
            let refusal: String?
            if macLocked {
                refusal = "The Mac is locked."
            } else if peer.deviceID == nil {
                refusal = "Update Moonlid on this iPhone, then try again."
            } else if peer.deviceID.flatMap({ borrowInput[$0] }) == false {
                refusal = "Switch Mac input while talking is turned off for this iPhone on the Mac. Turn it on there to use it."
            } else if !consent(for: peer) {
                refusal = "Allow live speech from this iPhone on the Mac first."
            } else if !inputAllowed(peer.id) {
                refusal = "Turn on Control for this iPhone first."
            } else {
                refusal = nil
            }
            guard let deviceID = peer.deviceID, refusal == nil else {
                send(.requestResult(requestID: id, ok: false, detail: refusal ?? "Not changed."), to: peer)
                return
            }
            setBorrowInput(true, deviceID: deviceID)
            talkNote = "Switch Mac input while talking was turned on from \(peer.name)."
            Log.info("focusedTalk: input switch turned on from the phone")
            send(.requestResult(requestID: id, ok: true,
                                detail: "Switch Mac input while talking is on. Hold the mic to talk."), to: peer)
        }
    }

    private func talkAudioCommand(_ command: TalkAudioCommand) {
        talkAudio = command
        switch command {
        case .hold:
            talkPreRoll = []
        case .flow:
            // The pre-roll once, in order, then packets straight through.
            let preRoll = talkPreRoll
            talkPreRoll = []
            if !preRoll.isEmpty { player?.receivePreRoll(preRoll) }
        case .discard:
            talkPreRoll = []
            player?.silence("talk ended")
        }
    }

    /// The phone's "Check Skydive Mic" after a press that may have left Skydive
    /// listening: read Skydive's microphone (never a key) and answer with that
    /// press's final line. Re-arming the toggle needs this phone's Control grant.
    private func answerSkydiveMicCheck(peerID: String, mayControl: Bool) {
        guard let last = lastTalkStatus[peerID], last.phase == .ended, last.mayStillListen,
              let profile = skydiveTalkProfile, last.target == profile.targetLabel else { return }
        let mic = skydiveMicState()
        let finding = ListenerCheck.check(running: mic.running, state: mic.state)
        var detail = checkSkydiveMic(rearm: mayControl)
        if !mayControl, isTalkDisarmed(profile.id) { detail += " Allow Control for this phone to use the shortcut again." }
        var reply = last
        reply.detail = detail
        reply.verified = finding != .unreadable
        reply.mayStillListen = !ListenerCheck.rearms(finding)
        reply.setup = nil
        sendTalkStatus(reply, to: peerID)
    }

    private func sendTalkStatus(_ message: TalkStatusMessage, to peerID: String) {
        if message.phase == .ended || message.phase == .blocked { lastTalkStatus[peerID] = message }
        // Counts and states only: never a window title or what was said.
        Log.info("focusedTalk: generation=\(message.generation) phase=\(message.phase.rawValue) verified=\(message.verified) "
                 + "mayStillListen=\(message.mayStillListen) setup=\(message.setup?.rawValue ?? "none")")
        if message.phase == .ended || message.phase == .blocked {
            talkNote = message.detail
            // The press can't go on (blocked, or Talk ended while the phone still holds): stop feeding it.
            if micOwner == peerID, case .live(let live) = gate.state, live == message.generation {
                stopMic(reason: message.detail)
            }
        }
        guard let peer = peers.first(where: { $0.id == peerID }), peer.features.contains(.focusedTalk) else { return }
        var outgoing = message
        outgoing.setup = message.setup?.compatible(with: peer.features)
        send(.talkStatus(outgoing), to: peer)
    }

    // MARK: Talk profiles (this Mac only)

    func saveTalkProfile(_ profile: TalkProfile) {
        talkProfiles.save(profile)
        defaults.set(talkProfiles.data, forKey: TalkProfileStore.defaultsKey)
    }

    func removeTalkProfile(id: UUID) {
        talkProfiles.remove(id: id)
        defaults.set(talkProfiles.data, forKey: TalkProfileStore.defaultsKey)
    }

    func setTalkPairTested(_ tested: Bool, id: UUID, windowKind: FocusWindowKind? = nil) {
        talkProfiles.setPairTested(tested, id: id, windowKind: windowKind)
        defaults.set(talkProfiles.data, forKey: TalkProfileStore.defaultsKey)
        if tested { talk.resetVoiceState(profileID: id) }
    }

    func isTalkDisarmed(_ id: UUID) -> Bool { talk.disarmed.contains(id) }

    /// "Reset voice state": the owner checked the app's voice is off.
    func resetVoiceState(id: UUID) {
        objectWillChange.send()
        talk.resetVoiceState(profileID: id)
        talkNote = nil
    }

    private func handleMic(_ control: MicControlMessage, from peer: SkydivePeer, focused: Bool = false) {
        switch control {
        case .start(let generation, let mode):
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
            if focused {
                beginFocusedPress(peer: peer, generation: generation, mode: mode)
            } else {
                focusedPress = nil
                beginMicBorrowIfEnabled(for: peer, generation: generation)
            }
            Log.info("skydiveMic: press started generation=\(generation) device=\(micReportAtStart?.deviceName ?? "?") "
                     + "rate=\(Int(micReportAtStart?.sampleRate ?? 0)) playing=\(micReportAtStart?.outputRunning ?? false)")
            startMicTicker()
            sendMicStatus(to: peer)
        case .stop(let generation, let reason):
            if micOwner == peer.id { phoneStopReason = (generation, "phone:" + reason.rawValue) }
            guard micOwner == peer.id, case .live(let live) = gate.state, live == generation else { return }
            gate.stop(reason.message)
            mic = gate.state
            let drain = FocusedTalkCoordinator.releaseDrain(pending: pendingSpeechSeconds())
            pressEnded(reason: "stop", safe: true)
            // Let the last audio play (what's queued, bounded), then silence and stop output.
            DispatchQueue.main.asyncAfter(deadline: .now() + drain) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.gate.state.isLive else { return }
                    self.player?.silence("release")
                }
            }
            sendMicStatus(to: peer)
        }
    }

    private func micPacket(_ packet: MicPacket, from peer: SkydivePeer, played: Bool = false) {
        if played {
            // Already playing (handed over on the network queue): only the watchdog and counts.
            if micOwner == peer.id { _ = gate.accept(packet, now: Date()) }
            micPacketsThisPress += 1
            lastLiveAt = Date()
            return
        }
        if let press = dictatePress, press.peerID == peer.id {
            // Dictate: collected for text only, never played.
            guard packet.generation == press.generation else { return }
            if !agents.addUtterance(packet), agents.collectingGeneration == nil {
                abandonDictate(peerID: peer.id, "That was too long; hold to talk for up to a minute")
            }
            return
        }
        if utteranceOwner == peer.id {
            if !agents.addUtterance(packet), agents.collectingGeneration == nil {
                abandonUtterance("That was too long; hold to talk for up to a minute")
            }
            return
        }
        guard micOwner == peer.id, gate.accept(packet, now: Date()) else { return }
        if let press = dictation?.owner, press.peerID == peer.id, press.press == packet.generation {
            // Dictation never reaches the virtual microphone.
            if dictation?.assembler.add(packet) == false { stopMic(reason: "That was too long to dictate in one go") }
        } else if let press = focusedPress, press.peerID == peer.id, press.press == packet.generation {
            // Talk to the focused app: nothing reaches the app until it's ready.
            switch talkAudio {
            case .hold: if talkPreRoll.count < Self.preRollLimit { talkPreRoll.append(packet) }
            case .flow: play(packet, from: peer)
            case .discard: break
            }
        } else {
            play(packet, from: peer)
        }
        micPacketsThisPress += 1
        lastLiveAt = Date()
        if packet.endOfStream {
            mic = gate.state
            if !gate.state.isLive { pressEnded(reason: "end of stream", safe: true) }
            sendMicStatus(to: peer)
        }
    }

    /// Plays a frame, and lets the press's next frames reach the player without waiting for
    /// the main thread (until where its audio goes changes, or the player is silenced).
    private func play(_ packet: MicPacket, from peer: SkydivePeer) {
        guard let player else { return }
        player.receive(packet)
        if !packet.endOfStream { player.openRoute(session: peer.id, generation: packet.generation) }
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
            pressEnded(reason: "watchdog", safe: false, message: "The phone's audio stopped arriving")
            broadcastMicStatus()
        }
        // Backstop: whatever ended the press, neither the borrow nor Talk outlives it.
        if micBorrow != nil, !gate.state.isLive { endMicBorrow(reason: gateEndReason, drain: false) }
        if let owner = talk.activeOwner, !gate.state.isLive, talk.phase != .ending {
            talk.end(owner, .unsafe("Talk stopped on the Mac"))
        }
        if let generation = pressGeneration, !gate.state.isLive {
            pressGeneration = nil
            logPressEnded(generation: generation, fallback: gateEndReason)
        }
        let level = player?.level ?? 0
        if abs(level - micLevel) > 0.02 || (level == 0) != (micLevel == 0) { micLevel = level }
        if gate.state.isLive, micTicks % 3 == 0, let owner = ownerPeer { sendMicStatus(to: owner) }
        // The press is over and everything it started has finished: stop ticking until the
        // next one (`handleMic` starts it again), instead of 10 times a second for minutes.
        if !gate.state.isLive, micBorrow == nil, talk.activeOwner == nil, pressGeneration == nil, micLevel == 0 {
            micTicker?.invalidate()
            micTicker = nil
        }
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
        if wasLive, !gate.state.isLive {
            player?.silence("blocked")
            pressEnded(reason: "blocked", safe: false, message: gateEndReason.replacingOccurrences(of: "mac:", with: ""))
        }
        if mic != gate.state { mic = gate.state }
    }

    private func stopMic(reason: String) {
        guard gate.state.isLive else { return }
        gate.stop(reason)
        player?.silence("stopped")
        mic = gate.state
        pressEnded(reason: "stopped", safe: false, message: reason)
        broadcastMicStatus()
    }

    private func resetMic() {
        gate.connectionReset()
        player?.silence("disconnected")
        // The link is gone: restore here, never wait for the phone's stop.
        pressEnded(reason: "disconnected", safe: false, message: "Connection lost")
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
        // The same route a press takes: with Manual desktop a focused-Talk phone
        // talks to the focused app, so it must not be told speech is refused.
        let route = micRoute(for: peer)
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
            var live = MacMicStatusMessage(ready: ready, live: gate.state.isLive, detail: detail,
                                           level: gate.state.isLive ? (player?.level ?? 0) : 0)
            // Packets within the last 300 ms: tells a quiet room from a stalled path (same cadence, no new telemetry).
            if gate.state.isLive { live.arriving = Date().timeIntervalSince(lastLiveAt) < 0.3 }
            message = live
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
