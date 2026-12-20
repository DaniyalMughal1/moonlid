import AppKit
import Combine
import Foundation
import MoonlidRelayProtocol
import SkydiveCore

/// Agent alerts on the Mac: watches Claude Code and Codex sessions the owner
/// runs anywhere on this Mac (Terminal, an editor, the Claude app) and tells
/// the enrolled iPhone when one needs a decision or finishes.
///
/// Created at app launch and on only while the owner turns it on in Settings.
/// It owns its monitor, its local socket and its status reads; it is not part
/// of Skydive, the agent picker, Talk, Dictate, the microphone or the stream,
/// and a phone connection is only one way to deliver. It never starts an
/// agent, opens a window, answers, approves, types, records the screen, reads
/// transcripts or terminal history, or changes power settings.
@MainActor
final class AgentAlertService: ObservableObject {
    static let shared = AgentAlertService()

    struct Settings: Codable, Equatable {
        var monitoring = false
        var claudeCode = true
        var codex = true
        /// Polling-only sessions (no hooks): a "looks idle" note when one goes quiet. Off by default.
        var looksIdle = false
        /// All sessions, or only those in `followed`.
        var followAll = true
        var followed: [String] = []
        /// Optional short labels the owner gave sessions (by `SessionKey.storageKey`).
        var labels: [String: String]? = nil
    }

    static let maxLabelLength = 24

    enum HookState: Equatable {
        case unknown
        case notInstalled
        case enabled
        /// Moonlid's entry is there but differs from what Moonlid would write.
        case changed
        /// Managed settings or policy don't allow user hooks.
        case blocked(String)
        case notFound
    }

    @Published private(set) var settings: Settings
    @Published private(set) var sourceStatuses: [AlertSourceStatus] = []
    struct PhoneRow: Identifiable, Equatable {
        var deviceID: String
        var name: String
        var connected: Bool
        var delivery: String
        var id: String { deviceID }
    }
    struct SessionRow: Identifiable, Equatable {
        var key: SessionKey
        var name: String?
        var present: Bool
        var id: String { key.storageKey }
    }
    @Published private(set) var phones: [PhoneRow] = []
    @Published private(set) var socketProblem: String?
    @Published private(set) var lastHookAt: [AlertSource: Date] = [:]
    @Published var hookState: [AlertSource: HookState] = [.claudeCode: .unknown, .codex: .unknown] {
        didSet { refreshStatus() }
    }
    @Published private(set) var sessions: [SessionRow] = []

    static let folderName = "Alerts"
    /// The Test button's event: it reaches the socket and is never announced.
    static let testSessionID = "moonlid-hook-test"
    @Published private(set) var hookNote: [AlertSource: String] = [:]
    @Published private(set) var hookBusy = false
    let folder: URL
    private(set) var monitor: AgentAlertMonitor!
    private let reader = ClaudeAgentsReader()
    private var listener: AgentHookListener?
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var cancellables = Set<AnyCancellable>()
    private let defaults: UserDefaults
    private static let settingsKey = "agentAlerts.mac.settings.v1"
    private static let enrollmentKey = "agentAlerts.mac.enrolled.v1"

    init(defaults: UserDefaults = .standard, folder: URL? = nil) {
        self.defaults = defaults
        self.folder = folder ?? Self.defaultFolder()
        settings = defaults.data(forKey: Self.settingsKey).flatMap { try? JSONDecoder().decode(Settings.self, from: $0) } ?? Settings()
        monitor = AgentAlertMonitor(env: .init(
            now: { Date() },
            listing: { [weak self] source in await self?.listing(source) ?? .none },
            setTimer: { [weak self] date in self?.arm(date) },
            frontmostApp: { NSWorkspace.shared.frontmostApplication?.bundleIdentifier },
            macLocked: { MacScreenLock.isLocked },
            log: { Log.info($0) }))
        monitor.push = self
        monitor.sourceEnabled = { [weak self] source in self?.isEnabled(source) ?? false }
        monitor.follows = { [weak self] key in
            guard let self else { return false }
            return self.settings.followAll || self.settings.followed.contains(key.storageKey)
        }
        monitor.label = { [weak self] key in self?.label(for: key) ?? self?.monitor.tracker.name(of: key) }
        monitor.looksIdleHint = { [weak self] source in source == .claudeCode && (self?.settings.looksIdle ?? false) }
        monitor.idlePollInterval = { [weak self] source in self?.idlePollInterval(source) }
        monitor.onChange = { [weak self] in self?.monitorChanged() }
        if let data = defaults.data(forKey: Self.enrollmentKey),
           let enrolled = try? JSONDecoder().decode([AgentAlertMonitor.EnrolledPhone].self, from: data) {
            monitor.restore(enrolled)
        }
        RelayMacService.shared.$alertPushAvailable
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.monitor.broadcastStatus() }
            .store(in: &cancellables)
        observe()
        refreshStatus()
        monitorChanged()
    }

    /// At app launch (from a cold start: no phone, no stream, no Skydive needed).
    func start() {
        guard settings.monitoring else { return }
        refreshHooks()
        startMonitoring(reason: "launch")
    }

    // MARK: Hooks (only when the owner presses a button)

    var hookSetup: AgentHookSetup { AgentHookSetup(folder: folder) }

    func refreshHooks() {
        let setup = hookSetup
        hookState = [.claudeCode: setup.state(.claudeCode), .codex: setup.state(.codex)]
    }

    func previewHooks(_ source: AlertSource, removing: Bool) -> AgentHookSetup.Preview? {
        do {
            return removing ? try hookSetup.previewRemove(source) : try hookSetup.previewEnable(source)
        } catch {
            hookNote[source] = "Can't change the settings file: \(error)"
            return nil
        }
    }

    func enableHooks(_ source: AlertSource) {
        do {
            let result = try hookSetup.enable(source)
            hookNote[source] = result.needsTrust
                ? "Hooks added to \(result.file). In Codex, run /hooks and trust Moonlid's hook, then start a new session."
                : "Hooks added to \(result.file). New and resumed sessions use them."
            Log.info("alerts: hooks enabled for \(source.rawValue)")
        } catch {
            hookNote[source] = "Not changed: \(error)"
        }
        refreshHooks()
    }

    func removeHooks(_ source: AlertSource) {
        do {
            let result = try hookSetup.remove(source)
            hookNote[source] = result.changed ? "Moonlid's hooks were removed from \(result.file)." : "No Moonlid hooks were there."
            Log.info("alerts: hooks removed for \(source.rawValue)")
        } catch {
            hookNote[source] = "Not changed: \(error)"
        }
        refreshHooks()
    }

    /// Runs the installed helper with a test event and waits for it to reach this app.
    func testHooks(_ source: AlertSource) {
        guard settings.monitoring, listener != nil else {
            hookNote[source] = "Turn on agent alerts first."
            return
        }
        hookBusy = true
        let before = lastHookAt[source]
        Task {
            let ran = await hookSetup.test(source)
            try? await Task.sleep(for: .milliseconds(400))
            hookBusy = false
            if !ran {
                hookNote[source] = "The hook helper didn't run. Enable hooks again."
            } else if lastHookAt[source] != before {
                hookNote[source] = "Test reached Moonlid. Hooks from \(source.setupName) will too."
            } else {
                hookNote[source] = "The helper ran but nothing reached Moonlid."
            }
        }
    }

    static func defaultFolder() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent(Bundle.main.bundleIdentifier ?? "Moonlid", isDirectory: true)
            .appendingPathComponent(folderName, isDirectory: true)
    }

    // MARK: Owner's switches

    func setMonitoring(_ on: Bool) {
        guard settings.monitoring != on else { return }
        settings.monitoring = on
        save()
        if on {
            startMonitoring(reason: "turned on")
        } else {
            monitor.monitoring = false
            listener?.stop()
            listener = nil
            Task { await monitor.monitoringTurnedOff() }
            arm(nil)
            Log.info("alerts: monitoring off")
        }
        refreshStatus()
    }

    func setSource(_ source: AlertSource, enabled: Bool) {
        switch source {
        case .claudeCode: settings.claudeCode = enabled
        case .codex: settings.codex = enabled
        default: return
        }
        save()
        if !enabled { Task { await monitor.sourceTurnedOff(source) } }
        refreshStatus()
    }

    func setLooksIdle(_ on: Bool) {
        settings.looksIdle = on
        save()
    }

    func setFollowAll(_ all: Bool) {
        settings.followAll = all
        save()
    }

    func setFollowed(_ key: SessionKey, _ follow: Bool) {
        var set = Set(settings.followed)
        if follow { set.insert(key.storageKey) } else { set.remove(key.storageKey) }
        settings.followed = set.sorted()
        save()
    }

    func isFollowed(_ key: SessionKey) -> Bool { settings.followAll || settings.followed.contains(key.storageKey) }

    func label(for key: SessionKey) -> String? { settings.labels?[key.storageKey] }

    /// A short label shown with this session's alerts on the iPhone (not on the lock screen). Empty removes it.
    func setLabel(_ key: SessionKey, _ text: String) {
        let trimmed = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxLabelLength))
        var labels = settings.labels ?? [:]
        labels[key.storageKey] = trimmed.isEmpty ? nil : trimmed
        settings.labels = labels.isEmpty ? nil : labels
        save()
    }

    /// Forget a phone here (also called when the device is forgotten on this Mac).
    func revoke(deviceID: String) {
        monitor.revoke(deviceID: deviceID)
        saveEnrollment()
    }

    func isEnabled(_ source: AlertSource) -> Bool {
        switch source {
        case .claudeCode: settings.claudeCode
        case .codex: settings.codex
        default: false
        }
    }

    private func startMonitoring(reason: String) {
        monitor.monitoring = true
        if listener == nil {
            let listener = AgentHookListener(folder: folder) { [weak self] payload in
                Task { @MainActor in self?.received(payload) }
            }
            do {
                try listener.start()
                self.listener = listener
                socketProblem = nil
            } catch {
                socketProblem = String(describing: error)
                Log.info("alerts: hook socket unavailable (\(error))")
            }
        }
        Log.info("alerts: monitoring on (\(reason))")
        Task { await monitor.reconcile(baseline: true, reason: reason) }
        refreshStatus()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(settings) { defaults.set(data, forKey: Self.settingsKey) }
    }

    private func saveEnrollment() {
        if let data = try? JSONEncoder().encode(monitor.enrollment) { defaults.set(data, forKey: Self.enrollmentKey) }
    }

    // MARK: Inputs

    private func received(_ payload: AgentHookPayload) {
        let source: AlertSource = payload.source == "codex" ? .codex : .claudeCode
        lastHookAt[source] = Date()
        guard payload.session != Self.testSessionID, settings.monitoring, isEnabled(source) else { return }
        Task { await monitor.hook(payload) }
    }

    private func listing(_ source: AlertSource) async -> AgentAlertMonitor.Listing {
        guard source == .claudeCode, isEnabled(.claudeCode) else { return .none }
        switch await reader.read(now: Date()) {
        case .snapshot(let snapshot): return .snapshot(snapshot)
        case .failed: return .failed
        case .notInstalled: return .none
        }
    }

    /// With hooks, a status read only while something is pending; without
    /// them, a light read every 20 s (needs-you only, and "looks idle" if chosen).
    private func idlePollInterval(_ source: AlertSource) -> TimeInterval? {
        guard source == .claudeCode, !monitor.enrollment.isEmpty else { return nil }
        return hookState[.claudeCode] == .enabled ? nil : 20
    }

    private func arm(_ date: Date?) {
        timer?.invalidate()
        timer = nil
        guard let date, monitor.monitoring else { return }
        let timer = Timer(fire: max(date, Date().addingTimeInterval(0.05)), interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor in await self?.monitor.tick() }
        }
        timer.tolerance = 0.25
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func observe() {
        let workspace = NSWorkspace.shared.notificationCenter
        // After sleep: read state again before anything is announced.
        observers.append(workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.monitor.monitoring else { return }
                await self.monitor.reconcile(baseline: false, reason: "wake")
            }
        })
    }

    private func monitorChanged() {
        phones = monitor.enrolledPhones.map {
            PhoneRow(deviceID: $0.deviceID, name: $0.name, connected: $0.connected,
                     delivery: Self.describe($0.delivery, connected: $0.connected))
        }
        sessions = monitor.tracker.knownSessions
            .filter { ($0.key.source == .claudeCode || $0.key.source == .codex) && $0.key.id != Self.testSessionID }
            .map { SessionRow(key: $0.key, name: $0.name, present: $0.present) }
    }

    static func describe(_ state: AgentAlertMonitor.DeliveryState, connected: Bool) -> String {
        let time = { (date: Date) in date.formatted(date: .omitted, time: .shortened) }
        switch state {
        case .none: return connected ? "Connected · nothing sent yet" : "Delivery unavailable · not connected"
        case .sentDirect(let at): return "Sent at \(time(at)) · waiting for the iPhone"
        case .confirmedDirect(let at): return "Delivered at \(time(at))"
        case .pushed(let at): return "Pushed at \(time(at)) · delivery is up to Apple"
        case .unconfirmed(let at): return "Not confirmed by the iPhone (\(time(at)))"
        case .unavailable(let why): return "Delivery unavailable · \(why)"
        }
    }

    // MARK: Status

    func refreshStatus() {
        var statuses: [AlertSourceStatus] = []
        statuses.append(claudeStatus())
        statuses.append(codexStatus())
        statuses.append(AlertSourceStatus(source: .claudeChat, support: .unavailable,
                                          detail: "Chats have no local signal. Code sessions in the Claude app use Claude Code's hooks."))
        statuses.append(AlertSourceStatus(source: .chatGPT, support: .unavailable,
                                          detail: "No supported local signal. Moonlid doesn't read ChatGPT."))
        statuses.append(AlertSourceStatus(source: .skydive, support: .unavailable,
                                          detail: "Skydive has no status Moonlid may read."))
        sourceStatuses = statuses
        monitor.sourceStatuses = statuses
        monitor.broadcastStatus()
    }

    private func claudeStatus() -> AlertSourceStatus {
        guard settings.claudeCode else { return .init(source: .claudeCode, support: .off, detail: "Turned off") }
        let cli = reader.executable != nil
        switch hookState[.claudeCode] ?? .unknown {
        case .enabled:
            return .init(source: .claudeCode, support: .live,
                         detail: cli ? "Hooks on · status checks with claude agents" : "Hooks on · claude CLI not found for status checks")
        case .blocked(let why):
            return cli ? .init(source: .claudeCode, support: .limited, detail: "Hooks blocked (\(why)) · status checks only, every 20 s")
                       : .init(source: .claudeCode, support: .unavailable, detail: "Hooks blocked (\(why)) and the claude CLI wasn't found")
        case .notFound where !cli:
            return .init(source: .claudeCode, support: .unavailable, detail: "Claude Code wasn't found on this Mac")
        default:
            return cli ? .init(source: .claudeCode, support: .limited,
                               detail: "Status checks only, every 20 s · turn on hooks for instant alerts and finished turns")
                       : .init(source: .claudeCode, support: .unavailable, detail: "Claude Code wasn't found on this Mac")
        }
    }

    private func codexStatus() -> AlertSourceStatus {
        guard settings.codex else { return .init(source: .codex, support: .off, detail: "Turned off") }
        switch hookState[.codex] ?? .unknown {
        case .enabled:
            return .init(source: .codex, support: .live,
                         detail: "Hooks on · approvals, questions and finished turns (no status listing to verify reminders)")
        case .blocked(let why):
            return .init(source: .codex, support: .unavailable, detail: "Hooks blocked (\(why))")
        case .notFound:
            return .init(source: .codex, support: .unavailable, detail: "Codex wasn't found on this Mac")
        default:
            return .init(source: .codex, support: .limited, detail: "Turn on hooks (and trust them in Codex with /hooks)")
        }
    }
}

// MARK: - Transport over the Skydive link (no monitoring there)

extension AgentAlertService: SkydiveAlertLink {
    func alertPeerReady(deviceID: String, name: String, send: @escaping @MainActor (SkydiveControl) -> Bool) {
        Task { await monitor.phoneConnected(deviceID: deviceID, name: name, send: send) }
    }

    func alertPeerGone(deviceID: String) {
        monitor.phoneDisconnected(deviceID: deviceID)
    }

    func alertMessage(_ control: SkydiveControl, deviceID: String, name: String) {
        switch control {
        case .alertPreferences(let preferences):
            Task {
                await monitor.preferences(preferences, from: deviceID, name: name)
                saveEnrollment()
            }
        case .alertReceipt(let receipt): monitor.receipt(receipt, from: deviceID)
        case .alertSeen(let seen): monitor.seen(seen, from: deviceID)
        case .alertTest(let request): Task { await monitor.test(request, from: deviceID) }
        default: break
        }
    }
}

// MARK: - Optional push (the relay's APNs provider)

extension AgentAlertService: AlertPushing {
    func canPush(to deviceID: String) -> Bool {
        guard let phone = monitor.enrollment.first(where: { $0.deviceID == deviceID }), phone.preferences.pushReady else { return false }
        return RelayMacService.shared.canPushAgentAlert(peerID: deviceID)
    }

    func push(_ alert: AgentAlert, sound: AlertPushSound, to deviceID: String) async -> AlertPushOutcome {
        guard let id = UUID(uuidString: alert.id) else { return .unavailable("Not a push-safe ID") }
        let kind: RelayAlertKind
        switch alert.kind {
        case .test: kind = .test
        case .ready, .looksIdle: kind = .ready
        case .failed, .interrupted: kind = .failed
        case .permission, .question, .plan, .input: kind = .needsYou
        }
        let relaySound: RelayAlertSound = switch sound {
        case .needsYou: .needsYou
        case .ready: .ready
        case .customNeedsYou: .customNeedsYou
        case .customReady: .customReady
        case .none: .none
        }
        let expiresIn = Int(max(10, min(900, alert.expiresAt.timeIntervalSinceNow)))
        let result = await RelayMacService.shared.sendAgentAlert(
            peerID: deviceID, alert: RelayAlert(id: id, reminder: alert.reminder, kind: kind, sound: relaySound, expiresIn: expiresIn))
        switch result {
        case .sent: return .sent
        case .noRegistration: return .unavailable("Push isn't registered on the iPhone")
        case .rateLimited: return .unavailable("Push rate-limited")
        case .unavailable: return .unavailable("Push unavailable")
        case .rejected: return .unavailable("Push refused")
        }
    }
}
