import Foundation
@testable import SkydiveCore

// A fake clock, a scripted `claude agents --json`, a fake link and a fake
// phone presenter around the production monitor and inbox. Everything runs
// on the main actor, in order, with no real time passing.

@MainActor
final class AlertClock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    let start: Date
    init() { start = now }
    var t: TimeInterval { now.timeIntervalSince(start) }
    func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }
}

@MainActor
final class FakePresenter: PhoneAlertPresenting {
    struct Shown: Equatable {
        var alert: AgentAlert
        var macID: String?
        var presentation: PhonePresentation
        var at: TimeInterval
    }
    var shown: [Shown] = []
    var withdrawn: [String] = []
    var alreadyOnScreen: Set<String> = []
    let clock: AlertClock
    init(clock: AlertClock) { self.clock = clock }

    func present(_ alert: AgentAlert, macID: String?, presentation: PhonePresentation) {
        shown.append(Shown(alert: alert, macID: macID, presentation: presentation, at: clock.t))
    }
    func withdraw(ids: [String]) { withdrawn += ids }
    func shownPresentationIDs() async -> Set<String> { alreadyOnScreen }
}

@MainActor
final class FakePush: AlertPushing {
    var enabledFor: Set<String> = []
    var sent: [(alert: AgentAlert, sound: AlertPushSound, at: TimeInterval)] = []
    let clock: AlertClock
    init(clock: AlertClock) { self.clock = clock }
    func canPush(to deviceID: String) -> Bool { enabledFor.contains(deviceID) }
    func push(_ alert: AgentAlert, sound: AlertPushSound, to deviceID: String) async -> AlertPushOutcome {
        sent.append((alert, sound, clock.t))
        return .sent
    }
}

/// The opening story's world: one Mac monitor, one phone inbox, a link between them.
@MainActor
final class AlertWorld {
    let clock = AlertClock()
    var monitor: AgentAlertMonitor!
    var inbox: PhoneAlertInbox!
    let presenter: FakePresenter
    let push: FakePush
    /// What `claude agents --json` would print now (per session ID); nil: the CLI fails.
    var listing: [String: ObservedActivity]? = [:]
    var listingCalls = 0
    var codexHasListing = false
    var timer: Date?
    var log: [String] = []
    var context = PhoneAlertContext(appActive: false, pictureInPicture: true, headphones: .verified)
    var linkUp = false
    /// Messages the Mac sent to the phone (all of them, in order).
    var toPhone: [SkydiveControl] = []
    var phoneToMac: [SkydiveControl] = []
    private var pending: [SkydiveControl] = []
    let phoneID = "phone-1"
    let macID = "mac-A"

    init(preferences: AlertPreferences = AlertPreferences(level: .needsMeAndFinished)) {
        presenter = FakePresenter(clock: clock)
        push = FakePush(clock: clock)
        let counter = IDCounter()
        monitor = AgentAlertMonitor(env: .init(
            now: { [unowned self] in self.clock.now },
            listing: { [unowned self] source in
                self.listingCalls += 1
                switch source {
                case .claudeCode:
                    guard let listing = self.listing else { return .failed }
                    return .snapshot(SourceSnapshot(source: .claudeCode, at: self.clock.now, sessions: listing.map {
                        ObservedSession(id: $0.key, activity: $0.value)
                    }.sorted { $0.id < $1.id }))
                case .codex:
                    return .none
                default:
                    return .none
                }
            },
            setTimer: { [unowned self] date in self.timer = date },
            log: { [unowned self] line in self.log.append(line) }),
            makeID: { counter.next() })
        inbox = PhoneAlertInbox(preferences: preferences, context: { [unowned self] in self.context },
                                now: { [unowned self] in self.clock.now })
        inbox.presenter = presenter
        monitor.monitoring = true
        monitor.sourceEnabled = { $0 == .claudeCode || $0 == .codex }
        monitor.push = push
    }

    // MARK: Link

    func connectPhone(preferences: AlertPreferences? = nil) async {
        linkUp = true
        await monitor.phoneConnected(deviceID: phoneID, name: "iPhone", send: { [unowned self] message in
            guard self.linkUp else { return false }
            self.toPhone.append(message)
            self.pending.append(message)
            return true
        })
        if let preferences {
            inbox.preferences = preferences
            await monitor.preferences(preferences, from: phoneID, name: "iPhone")
        }
        await pump()
    }

    func disconnectPhone() {
        linkUp = false
        pending = []
        monitor.phoneDisconnected(deviceID: phoneID)
        inbox.connectionLost()
    }

    var phoneSend: @MainActor (SkydiveControl) -> Bool {
        { [unowned self] message in
            guard self.linkUp else { return false }
            self.phoneToMac.append(message)
            switch message {
            case .alertReceipt(let receipt): self.monitor.receipt(receipt, from: self.phoneID)
            case .alertSeen(let seen): self.monitor.seen(seen, from: self.phoneID)
            default: break
            }
            return true
        }
    }

    /// Deliver what the Mac sent to the phone's inbox.
    func pump() async {
        while !pending.isEmpty {
            let message = pending.removeFirst()
            switch message {
            case .alertEvent(let alert): await inbox.receive(alert, macID: macID, send: phoneSend)
            case .alertWithdraw(let withdrawal): inbox.withdraw(withdrawal.ids)
            default: break
            }
        }
    }

    // MARK: Time and input

    /// Advance the clock to `seconds`, firing every armed timer on the way.
    func run(to seconds: TimeInterval) async {
        let end = clock.at(seconds)
        var guardCount = 0
        while let next = timer, next <= end, guardCount < 500 {
            guardCount += 1
            clock.now = max(clock.now, next)
            timer = nil
            await monitor.tick()
            await pump()
        }
        clock.now = max(clock.now, end)
    }

    func hook(_ event: String, session: String = "S1", turn: String? = "p1", tool: String? = nil,
              notification: String? = nil, subagent: Bool = false, interruptSource: String? = nil,
              source: String = "claude", at seconds: TimeInterval? = nil) async {
        if let seconds { await run(to: seconds) }
        var object: [String: Any] = ["hook_event_name": event, "session_id": session, "cwd": "/Users/someone/secret-project",
                                     "transcript_path": "/Users/someone/.claude/projects/x.jsonl", "prompt": "deploy to prod",
                                     "tool_input": ["command": "rm -rf /tmp/x"], "message": "Claude needs your permission"]
        if let turn { object[source == "codex" ? "turn_id" : "prompt_id"] = turn }
        if let tool { object["tool_name"] = tool }
        if let notification { object["notification_type"] = notification }
        if subagent { object["agent_id"] = "agent-7" }
        if let interruptSource { object["source"] = interruptSource }
        let data = try! JSONSerialization.data(withJSONObject: object)
        let payload = AgentHookPayload.extract(source: source, stdin: data,
                                               environment: ["__CFBundleIdentifier": "com.apple.Terminal"], now: clock.now)!
        await monitor.hook(payload)
        await pump()
    }

    // MARK: Reading results

    var alerts: [FakePresenter.Shown] { presenter.shown }
    func alerts(_ kind: AlertKind) -> [FakePresenter.Shown] { presenter.shown.filter { $0.alert.kind == kind } }
    var sentEvents: [AgentAlert] {
        toPhone.compactMap { if case .alertEvent(let alert) = $0 { alert } else { nil } }
    }
    var withdrawals: [String] {
        toPhone.flatMap { message -> [String] in if case .alertWithdraw(let w) = message { w.ids } else { [] } }
    }
}

final class IDCounter: @unchecked Sendable {
    private var value = 0
    private let lock = NSLock()
    func next() -> String {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return "id\(value)"
    }
}
