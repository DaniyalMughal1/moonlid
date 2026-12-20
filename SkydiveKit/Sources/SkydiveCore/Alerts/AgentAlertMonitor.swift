import Foundation

/// What a push path (APNs through the relay's provider) can do for one phone.
@MainActor
public protocol AlertPushing: AnyObject {
    /// The phone registered for push with this Mac's pair and the provider is configured.
    func canPush(to deviceID: String) -> Bool
    func push(_ alert: AgentAlert, sound: AlertPushSound, to deviceID: String) async -> AlertPushOutcome
}

/// Validated presets only: the provider maps each to a fixed file name.
public enum AlertPushSound: String, Codable, Sendable, CaseIterable {
    case needsYou, ready, customNeedsYou, customReady, none

    public static func choose(for alert: AgentAlert, preferences: AlertPreferences) -> AlertPushSound {
        // Headphones only: the system can't promise the route, so its sound stays silent.
        guard preferences.sound != .silent, !preferences.headphonesOnly, let cue = alert.cue else { return .none }
        switch cue {
        case .needsYou: return preferences.customNeedsYou ? .customNeedsYou : .needsYou
        case .ready: return preferences.customReady ? .customReady : .ready
        }
    }
}

public enum AlertPushOutcome: Equatable, Sendable {
    case sent
    case unavailable(String)
}

/// The production monitor: hook signals and status listings in, one
/// presentation per event (plus verified reminders) out, to each enrolled
/// phone over whatever path reaches it. Runs from app launch while the owner
/// has it on; never tied to Talk, an agent choice, the microphone, the stream
/// or a connected phone. All input is processed in order, one at a time.
@MainActor
public final class AgentAlertMonitor {
    public enum Listing: Sendable {
        case snapshot(SourceSnapshot)
        /// The source has a status listing but reading it failed (timeout, backoff).
        case failed
        /// The source has no status listing (Codex hooks, or the CLI isn't found).
        case none
    }

    public struct Environment {
        public var now: @MainActor () -> Date
        public var listing: @MainActor (AlertSource) async -> Listing
        /// Arm the single timer (nil: none needed). It calls `tick()`.
        public var setTimer: @MainActor (Date?) -> Void
        public var frontmostApp: @MainActor () -> String?
        public var macLocked: @MainActor () -> Bool
        /// One short line per event, never a payload.
        public var log: @MainActor (String) -> Void

        public init(now: @escaping @MainActor () -> Date, listing: @escaping @MainActor (AlertSource) async -> Listing,
                    setTimer: @escaping @MainActor (Date?) -> Void, frontmostApp: @escaping @MainActor () -> String? = { nil },
                    macLocked: @escaping @MainActor () -> Bool = { false }, log: @escaping @MainActor (String) -> Void = { _ in }) {
            self.now = now
            self.listing = listing
            self.setTimer = setTimer
            self.frontmostApp = frontmostApp
            self.macLocked = macLocked
            self.log = log
        }
    }

    /// How the last presentation to a phone went, for the Mac's settings.
    public enum DeliveryState: Equatable, Sendable {
        case none
        case sentDirect(Date)
        case confirmedDirect(Date)
        case pushed(Date)
        case unconfirmed(Date)
        case unavailable(String)
    }

    final class Phone {
        let deviceID: String
        var name: String
        var send: (@MainActor (SkydiveControl) -> Bool)?
        var planner: AlertPlanner
        /// presentationID → (alert, deadline) awaiting the phone's receipt.
        var awaiting: [String: (alert: AgentAlert, deadline: Date)] = [:]
        var pushedPresentations: Set<String> = []
        var delivery: DeliveryState = .none

        init(deviceID: String, name: String, preferences: AlertPreferences) {
            self.deviceID = deviceID
            self.name = name
            self.planner = AlertPlanner(preferences: preferences)
        }
    }

    public private(set) var tracker: AgentSessionTracker
    private var phones: [String: Phone] = [:]
    /// Connected phones that speak alerts but aren't enrolled (for status only).
    private var unenrolledLinks: [String: @MainActor (SkydiveControl) -> Bool] = [:]
    private let env: Environment
    public weak var push: AlertPushing?

    /// The owner's switches. Changing them takes effect on the next input.
    public var monitoring = false
    public var sourceEnabled: @MainActor (AlertSource) -> Bool = { _ in true }
    /// All sessions, or only those the owner selected.
    public var follows: @MainActor (SessionKey) -> Bool = { _ in true }
    public var label: @MainActor (SessionKey) -> String? = { _ in nil }
    public var looksIdleHint: @MainActor (AlertSource) -> Bool = { _ in false }
    /// Status listing interval while nothing is pending (nil: only on demand). Per source.
    public var idlePollInterval: @MainActor (AlertSource) -> TimeInterval? = { _ in nil }
    public var sourceStatuses: [AlertSourceStatus] = []
    public var onChange: (@MainActor () -> Void)?

    public var receiptTimeout: TimeInterval = 4
    /// Status listing interval while a wait is open or a turn runs.
    public var activePollInterval: TimeInterval = 10
    private var lastPoll: [AlertSource: Date] = [:]
    private var queueTail: Task<Void, Never>?

    public init(env: Environment, timing: AgentSessionTracker.Timing = .init(),
                makeID: @escaping @Sendable () -> String = { UUID().uuidString }) {
        self.env = env
        self.tracker = AgentSessionTracker(timing: timing, makeID: makeID)
    }

    // MARK: Inputs

    public func hook(_ payload: AgentHookPayload) async {
        guard let signal = AgentSignal.from(payload) else { return }
        await self.signal(signal)
    }

    public func signal(_ signal: AgentSignal) async {
        await serial { [self] in
            guard monitoring, sourceEnabled(signal.session.source) else { return }
            handle(tracker.apply(signal))
            await settle()
        }
    }

    /// Reads each enabled source's listing now. `baseline`: record what's already
    /// waiting without announcing it (launch, enrollment).
    public func reconcile(baseline: Bool, reason: String) async {
        await serial { [self] in
            guard monitoring else { return }
            for source in AlertSource.allCases where sourceEnabled(source) {
                if case .snapshot(let snapshot) = await env.listing(source) {
                    lastPoll[source] = env.now()
                    handle(tracker.apply(snapshot, baseline: baseline))
                }
            }
            env.log("alerts: reconciled (\(reason))\(baseline ? ", baseline" : "")")
            await settle()
        }
    }

    /// The timer fired.
    public func tick() async {
        await serial { [self] in
            guard monitoring else { return }
            await settle()
        }
    }

    // MARK: Phones

    /// A phone negotiated alerts on an admitted session.
    public func phoneConnected(deviceID: String, name: String, send: @escaping @MainActor (SkydiveControl) -> Bool) async {
        await serial { [self] in
            if let phone = phones[deviceID] {
                phone.send = send
                phone.name = name
                _ = send(.alertStatus(status(for: deviceID)))
                guard monitoring else { return }
                // Back from away: catch up on what is still current, once.
                for source in AlertSource.allCases where sourceEnabled(source) {
                    if case .snapshot(let snapshot) = await env.listing(source) {
                        lastPoll[source] = env.now()
                        handle(tracker.apply(snapshot))
                    }
                }
                _ = phone.planner.reconnected(now: env.now())
                env.log("alerts: \(phone.name) reconnected")
                await settle()
            } else {
                unenrolledLinks[deviceID] = send
                _ = send(.alertStatus(status(for: deviceID)))
            }
        }
    }

    public func phoneDisconnected(deviceID: String) {
        unenrolledLinks[deviceID] = nil
        guard let phone = phones[deviceID] else { return }
        phone.send = nil
        // Unconfirmed presentations: the phone may not have them. Hold one for its return.
        for (_, pending) in phone.awaiting { phone.planner.missed(pending.alert.id) }
        phone.awaiting = [:]
        phone.delivery = .unavailable("Not connected")
        changed()
    }

    /// The phone's settings: enrolls it (Notify me not Off), updates it, or unenrolls it.
    public func preferences(_ preferences: AlertPreferences, from deviceID: String, name: String) async {
        await serial { [self] in
            let now = env.now()
            if preferences.level == .off {
                if let phone = phones.removeValue(forKey: deviceID) {
                    if let send = phone.send {
                        let ids = phone.planner.entries.values.filter(\.presented).map(\.info.id)
                        if !ids.isEmpty { _ = send(.alertWithdraw(AlertWithdrawal(ids: ids.sorted()))) }
                        unenrolledLinks[deviceID] = send
                        _ = send(.alertStatus(status(for: deviceID)))
                    }
                    env.log("alerts: \(name) unenrolled")
                }
                changed()
                return
            }
            if let phone = phones[deviceID] {
                let withdrawn = phone.planner.update(preferences, now: now)
                if !withdrawn.isEmpty { _ = phone.send?(.alertWithdraw(AlertWithdrawal(ids: withdrawn))) }
                _ = phone.send?(.alertStatus(status(for: deviceID)))
            } else {
                let phone = Phone(deviceID: deviceID, name: name, preferences: preferences)
                phone.send = unenrolledLinks.removeValue(forKey: deviceID)
                phones[deviceID] = phone
                env.log("alerts: \(name) enrolled")
                // Enrollment starts from now: what is already waiting is recorded, not announced.
                if monitoring {
                    for source in AlertSource.allCases where sourceEnabled(source) {
                        if case .snapshot(let snapshot) = await env.listing(source) {
                            lastPoll[source] = env.now()
                            handle(tracker.apply(snapshot, baseline: true))
                        }
                    }
                }
                _ = phone.send?(.alertStatus(status(for: deviceID)))
            }
            await settle()
        }
    }

    /// Transport receipt: the phone has it. Not "seen".
    public func receipt(_ receipt: AlertReceipt, from deviceID: String) {
        guard let phone = phones[deviceID] else { return }
        let key = "\(receipt.id).\(receipt.reminder)"
        guard phone.awaiting.removeValue(forKey: key) != nil else { return }
        phone.delivery = .confirmedDirect(env.now())
        changed()
    }

    /// Opened or acknowledged on the phone: that event's reminders stop. Nothing is approved.
    public func seen(_ seen: AlertSeen, from deviceID: String) {
        // Seen on one phone is seen: the owner is looking at it.
        for phone in phones.values { phone.planner.seen(seen.id) }
        env.log("alerts: \(seen.how.rawValue) on the phone")
        changed()
        armTimer()
    }

    /// A test alert through one path, to the asking phone only.
    public func test(_ request: AlertTestRequest, from deviceID: String) async {
        await serial { [self] in
            let now = env.now()
            // A plain UUID, like every event: the push path carries nothing else.
            var alert = AgentAlert(id: UUID().uuidString, reminder: 0, kind: .test, source: .claudeCode,
                                   session: "test", createdAt: now, expiresAt: now.addingTimeInterval(120))
            alert.cueOverride = request.cue
            let send = phones[deviceID]?.send ?? unenrolledLinks[deviceID]
            switch request.path {
            case .direct:
                let ok = send?(.alertEvent(alert)) ?? false
                env.log("alerts: test sent directly: \(ok ? "sent" : "not connected")")
            case .push:
                guard let push, push.canPush(to: deviceID) else {
                    env.log("alerts: test push unavailable (push isn't set up for this phone)")
                    return
                }
                let preferences = phones[deviceID]?.planner.preferences ?? AlertPreferences(level: .needsMe)
                let outcome = await push.push(alert, sound: .choose(for: alert, preferences: preferences), to: deviceID)
                env.log("alerts: test push: \(outcome == .sent ? "sent" : "unavailable")")
            }
        }
    }

    // MARK: Enrollment (kept by the Mac app across launches)

    public struct EnrolledPhone: Codable, Equatable, Sendable {
        public var deviceID: String
        public var name: String
        public var preferences: AlertPreferences
        public init(deviceID: String, name: String, preferences: AlertPreferences) {
            self.deviceID = deviceID
            self.name = name
            self.preferences = preferences
        }
    }

    public var enrollment: [EnrolledPhone] {
        phones.values.sorted { $0.deviceID < $1.deviceID }
            .map { EnrolledPhone(deviceID: $0.deviceID, name: $0.name, preferences: $0.planner.preferences) }
    }

    /// At launch: phones enrolled before, not connected yet.
    public func restore(_ enrolled: [EnrolledPhone]) {
        for phone in enrolled where phones[phone.deviceID] == nil && phone.preferences.level != .off {
            phones[phone.deviceID] = Phone(deviceID: phone.deviceID, name: phone.name, preferences: phone.preferences)
        }
    }

    /// The phone was forgotten or blocked on this Mac: it gets nothing more.
    public func revoke(deviceID: String) {
        phones[deviceID] = nil
        unenrolledLinks[deviceID] = nil
        changed()
    }

    // MARK: Status

    public var enrolledPhones: [(deviceID: String, name: String, connected: Bool, delivery: DeliveryState)] {
        phones.values.sorted { $0.name < $1.name }.map { ($0.deviceID, $0.name, $0.send != nil, $0.delivery) }
    }

    public func isEnrolled(_ deviceID: String) -> Bool { phones[deviceID] != nil }

    public func status(for deviceID: String) -> AlertMacStatus {
        let phone = phones[deviceID]
        var paths: [AlertDeliveryPath] = []
        if phone?.send != nil || unenrolledLinks[deviceID] != nil { paths.append(.direct) }
        if push?.canPush(to: deviceID) == true { paths.append(.push) }
        let delivery: String = paths.contains(.push) ? "Connected or away (push)" : "While connected"
        return AlertMacStatus(monitoring: monitoring, enrolled: phone != nil, sources: sourceStatuses, paths: paths,
                              delivery: delivery)
    }

    /// Tell every connected phone the current status (sources or switches changed).
    public func broadcastStatus() {
        for phone in phones.values { _ = phone.send?(.alertStatus(status(for: phone.deviceID))) }
        for (deviceID, send) in unenrolledLinks { _ = send(.alertStatus(status(for: deviceID))) }
    }

    /// Monitoring or a source was turned off: withdraw and forget what it tracked.
    public func sourceTurnedOff(_ source: AlertSource) async {
        await serial { [self] in
            handle(tracker.drop(source))
            armTimer()
        }
    }

    public func monitoringTurnedOff() async {
        await serial { [self] in
            for source in AlertSource.allCases { handle(tracker.drop(source)) }
            armTimer()
        }
    }

    // MARK: Engine

    private func serial(_ work: @escaping @MainActor () async -> Void) async {
        let previous = queueTail
        let task = Task { @MainActor in
            await previous?.value
            await work()
        }
        queueTail = task
        await task.value
    }

    private func changed() { onChange?() }

    private func handle(_ facts: [AlertFact]) {
        let now = env.now()
        for fact in facts {
            switch fact {
            case .opened(let info), .finished(let info):
                if info.kind == .looksIdle, !looksIdleHint(info.source) { continue }
                guard follows(info.key) else { continue }
                env.log("alerts: \(info.kind.title(info.source)) · \(info.key)")
                for phone in phones.values { phone.planner.add(info, now: now) }
            case .resolved(let id, let key, let why):
                env.log("alerts: closed \(key): \(why)")
                for phone in phones.values where phone.planner.resolve(id) {
                    _ = phone.send?(.alertWithdraw(AlertWithdrawal(ids: [id])))
                }
            }
        }
        if !facts.isEmpty { changed() }
    }

    /// Everything due: Stop checks, presentations and reminders, receipt
    /// timeouts, expiry and periodic listings. Then re-arm the timer.
    private func settle() async {
        var now = env.now()
        var listings: [AlertSource: Listing] = [:]
        func fresh(_ source: AlertSource) async -> Listing {
            if let cached = listings[source] { return cached }
            let listing = await env.listing(source)
            listings[source] = listing
            // Attempts count too: a failing listing is retried at the interval, never in a loop.
            lastPoll[source] = env.now()
            if case .snapshot(let snapshot) = listing { handle(tracker.apply(snapshot)) }
            return listing
        }

        // 1. Stops past their settle time: ready only if the main turn really ended.
        for key in tracker.dueStops(now: now) {
            let wasListed = tracker.wasListed(key)
            let check: StopCheck
            switch await fresh(key.source) {
            case .snapshot(let snapshot):
                if let activity = snapshot.activity(of: key.id) { check = .observed(activity) }
                else { check = wasListed ? .missing : .unverifiable }
            case .failed, .none:
                check = .unverifiable
            }
            handle(tracker.confirmStop(key, check, at: env.now()))
        }

        // 2. Periodic listings while anything is pending, or at the source's idle interval.
        now = env.now()
        for source in AlertSource.allCases where sourceEnabled(source) && listings[source] == nil {
            let interval = tracker.hasOpenWaits || tracker.hasRunningTurns ? activePollInterval : idlePollInterval(source)
            guard let interval, now.timeIntervalSince(lastPoll[source] ?? .distantPast) >= interval else { continue }
            _ = await fresh(source)
        }

        // 3. Expiry.
        now = env.now()
        handle(tracker.expire(now: now))
        for phone in phones.values {
            let withdrawn = phone.planner.expire(now: now)
            if !withdrawn.isEmpty { _ = phone.send?(.alertWithdraw(AlertWithdrawal(ids: withdrawn))) }
        }

        // 4. Due presentations, each revalidated immediately before it's sent.
        for phone in phones.values.sorted(by: { $0.deviceID < $1.deviceID }) {
            for id in phone.planner.due(now: env.now()) {
                guard let entry = phone.planner.entries[id] else { continue }
                let info = entry.info
                if info.kind.needsYou {
                    guard tracker.openWait(id) != nil else { phone.planner.resolve(id); continue }
                    if entry.next > 0 {
                        // A reminder: only for the same, still-open wait, verified now.
                        let listing = await fresh(info.source)
                        let verdict: WaitVerdict = switch listing {
                        case .snapshot(let snapshot): tracker.verdict(for: id, listing: snapshot, listingFailed: false)
                        case .failed: tracker.verdict(for: id, listing: nil, listingFailed: true)
                        case .none: tracker.verdict(for: id, listing: nil, listingFailed: false)
                        }
                        switch verdict {
                        case .stillWaiting: break
                        case .ended:
                            if phone.planner.resolve(id) { _ = phone.send?(.alertWithdraw(AlertWithdrawal(ids: [id]))) }
                            continue
                        case .unverifiable:
                            env.log("alerts: reminder skipped, the wait couldn't be checked · \(info.key)")
                            phone.planner.skipped(id, now: env.now())
                            continue
                        }
                    }
                } else if info.kind == .ready || info.kind == .looksIdle, !tracker.isCurrentFinish(info) {
                    // A ready alert (first, caught up or reminder) only while it's still the session's latest state.
                    phone.planner.resolve(id)
                    continue
                }
                guard phone.planner.preferences.wants(info.kind), !phone.planner.preferences.isMuted(at: env.now()) else {
                    phone.planner.resolve(id)
                    continue
                }
                await present(id, to: phone)
            }
        }

        // 5. Direct presentations the phone never confirmed: reconcile, then push if possible.
        now = env.now()
        for phone in phones.values {
            for (pid, pending) in phone.awaiting where pending.deadline <= now {
                phone.awaiting[pid] = nil
                let stillCurrent = pending.alert.kind.needsYou ? tracker.openWait(pending.alert.id) != nil : true
                if stillCurrent, let push, push.canPush(to: phone.deviceID), !phone.pushedPresentations.contains(pid) {
                    phone.pushedPresentations.insert(pid)
                    let sound = AlertPushSound.choose(for: pending.alert, preferences: phone.planner.preferences)
                    let outcome = await push.push(pending.alert, sound: sound, to: phone.deviceID)
                    phone.delivery = outcome == .sent ? .pushed(env.now()) : .unconfirmed(now)
                } else {
                    phone.delivery = .unconfirmed(now)
                }
                changed()
            }
        }
        armTimer()
    }

    private func present(_ id: String, to phone: Phone) async {
        guard let entry = phone.planner.entries[id] else { return }
        let info = entry.info
        let now = env.now()
        let visible = !env.macLocked() && info.hostApp != nil && env.frontmostApp() == info.hostApp
        let alert = AgentAlert(id: id, reminder: entry.next, kind: info.kind, source: info.source, session: info.routingID,
                               label: label(info.key), createdAt: info.at,
                               expiresAt: entry.expiresAt, visibleOnMac: visible)
        if let send = phone.send, send(.alertEvent(alert)) {
            _ = phone.planner.presented(id, now: now)
            phone.awaiting[alert.presentationID] = (alert, now.addingTimeInterval(receiptTimeout))
            phone.delivery = .sentDirect(now)
            env.log("alerts: \(alert.title) #\(alert.reminder) → \(phone.name) directly")
        } else if let push, push.canPush(to: phone.deviceID) {
            _ = phone.planner.presented(id, now: now)
            phone.pushedPresentations.insert(alert.presentationID)
            let outcome = await push.push(alert, sound: .choose(for: alert, preferences: phone.planner.preferences),
                                          to: phone.deviceID)
            phone.delivery = outcome == .sent ? .pushed(env.now()) : .unavailable("Push failed")
            env.log("alerts: \(alert.title) #\(alert.reminder) → \(phone.name) by push: \(outcome == .sent ? "sent" : "failed")")
        } else {
            phone.planner.missed(id)
            phone.delivery = .unavailable("Not connected")
            env.log("alerts: \(alert.title) held: \(phone.name) isn't connected")
        }
        changed()
    }

    private func armTimer() {
        var deadlines: [Date] = []
        if let stop = tracker.nextDeadline { deadlines.append(stop) }
        for phone in phones.values {
            if let next = phone.planner.nextDeadline { deadlines.append(next) }
            if let receipt = phone.awaiting.values.map(\.deadline).min() { deadlines.append(receipt) }
        }
        if monitoring {
            let now = env.now()
            for source in AlertSource.allCases where sourceEnabled(source) {
                let interval = tracker.hasOpenWaits || tracker.hasRunningTurns ? activePollInterval : idlePollInterval(source)
                if let interval { deadlines.append(max((lastPoll[source] ?? now).addingTimeInterval(interval), now)) }
            }
        }
        env.setTimer(monitoring ? deadlines.min() : nil)
    }
}
