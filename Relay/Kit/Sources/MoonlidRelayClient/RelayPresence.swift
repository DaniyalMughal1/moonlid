// The Mac's presence: one outbound control channel proving every enrolled
// pair, kept up while Connect from Anywhere is on and the Mac is available,
// re-established with bounded backoff and jitter, and immediately when the
// network changes. Its only job is to receive iPhones' sealed requests (and
// revocations); it never carries screen data.
import Foundation
import Network
import MoonlidRelayProtocol

/// Exponential backoff with ±20 % jitter, capped. Pure, so it's testable.
public struct RelayBackoff: Sendable, Equatable {
    public var attempt = 0
    public let base: TimeInterval
    public let cap: TimeInterval

    public init(base: TimeInterval = 1, cap: TimeInterval = 60) {
        self.base = base
        self.cap = cap
    }

    /// The next delay; `unit` in 0...1 picks the jitter (random in production).
    public mutating func next(unit: Double = Double.random(in: 0...1)) -> TimeInterval {
        let raw = min(cap, base * pow(2, Double(attempt)))
        attempt = min(attempt + 1, 16)
        let jitter = 0.8 + 0.4 * min(max(unit, 0), 1)
        return min(cap, raw * jitter)
    }

    public mutating func reset() { attempt = 0 }
}

public final class RelayPresence: @unchecked Sendable {
    public enum State: Equatable, Sendable {
        case off
        case connecting
        /// Authenticated; `pairs` the service accepted.
        case online(pairs: Int)
        /// Lost or refused; retrying after `retryIn`.
        case waiting(retryIn: TimeInterval, reason: String)
    }

    public let queue: DispatchQueue
    public var onState: ((State) -> Void)?
    public var onIncoming: ((RelayIncoming) -> Void)?
    public var onRevoked: ((RelayPairID) -> Void)?
    public var onRejected: ((RelayPairRejection) -> Void)?
    /// The control channel's network path, for logs and status.
    public var onPath: ((NWPath) -> Void)?
    /// Whether the service delivers agent alerts, each time presence comes
    /// online (and false when it goes away). On `queue`.
    public var onAlertsAvailable: ((Bool) -> Void)?

    private var endpoint: RelayEndpoint?
    private var credentials: [RelayCredential] = []
    private var enabled = false
    private var channel: RelayControlChannel?
    private var retry: DispatchWorkItem?
    private var backoff = RelayBackoff()
    private var onlineSince: Date?
    private let monitor = NWPathMonitor()
    private var lastPathSignature: String?
    private let pingInterval: TimeInterval
    private var pendingAlerts: [PendingAlertKey: PendingAlert] = [:]
    public private(set) var state: State = .off
    /// True while online with a service that delivers agent alerts (an APNs
    /// provider is configured there). Read on `queue`.
    public private(set) var alertsAvailable = false

    public init(queue: DispatchQueue, pingInterval: TimeInterval = RelayLimits.pingInterval) {
        self.queue = queue
        self.pingInterval = pingInterval
        monitor.pathUpdateHandler = { [weak self] path in self?.pathChanged(path) }
        monitor.start(queue: queue)
    }

    deinit { monitor.cancel() }

    /// Sets what to prove and whether to be present. Reconnects only when the
    /// endpoint or the set of pairs actually changes.
    public func update(endpoint: RelayEndpoint?, credentials: [RelayCredential], enabled: Bool) {
        queue.async { [self] in
            let limited = Array(credentials.prefix(RelayLimits.maxPairsPerControl))
            let changed = endpoint != self.endpoint
                || Set(limited.map(\.pair)) != Set(self.credentials.map(\.pair))
                || enabled != self.enabled
            self.endpoint = endpoint
            self.credentials = limited
            self.enabled = enabled
            guard changed else { return }
            backoff.reset()
            reconnect(reason: "configuration")
        }
    }

    /// Reconnect now (for example after the Mac wakes).
    public func kick(reason: String) {
        queue.async { [self] in
            if case .online = state { return }
            backoff.reset()
            reconnect(reason: reason)
        }
    }

    public func stop() {
        update(endpoint: nil, credentials: [], enabled: false)
    }

    private var wanted: Bool { enabled && endpoint != nil && !credentials.isEmpty }

    // MARK: - Agent alerts

    /// Mac: ask the service to push one agent alert to `pair`'s iPhone.
    /// `completion` runs exactly once, on `queue`: `.unavailable` at once when
    /// presence isn't online or the service has no APNs provider, `.rejected`
    /// for a pair this presence doesn't prove, otherwise the service's answer
    /// (or `.unavailable` after `timeout`, or if presence drops first).
    public func sendAlert(_ alert: RelayAlert, pair: RelayPairID,
                          timeout: TimeInterval = RelayLimits.alertResultTimeout,
                          completion: @escaping (RelayAlertResult) -> Void) {
        nonisolated(unsafe) let completion = completion
        queue.async { [self] in
            guard case .online = state, let channel, alertsAvailable else { return completion(.unavailable) }
            guard credentials.contains(where: { $0.pair == pair }) else { return completion(.rejected) }
            let key = PendingAlertKey(pair: pair, id: alert.id, reminder: alert.reminder)
            // The same notice sent again before the first answer: the first
            // one's answer can't be told apart, so it settles as unavailable.
            pendingAlerts.removeValue(forKey: key)?.finish(.unavailable)
            let timer = DispatchWorkItem { [weak self] in
                self?.pendingAlerts.removeValue(forKey: key)?.finish(.unavailable)
            }
            pendingAlerts[key] = PendingAlert(completion: completion, timer: timer)
            queue.asyncAfter(deadline: .now() + timeout, execute: timer)
            channel.sendAlert(pair: pair, alert: alert)
        }
    }

    private func failPendingAlerts() {
        let pending = pendingAlerts
        pendingAlerts.removeAll()
        for alert in pending.values { alert.finish(.unavailable) }
    }

    private func setAlertsAvailable(_ available: Bool) {
        guard available != alertsAvailable else { return }
        alertsAvailable = available
        onAlertsAvailable?(available)
    }

    private func reconnect(reason: String) {
        retry?.cancel()
        retry = nil
        let old = channel
        channel = nil
        old?.close()
        failPendingAlerts()
        setAlertsAvailable(false)
        guard wanted, let endpoint else {
            setState(.off)
            return
        }
        setState(.connecting)
        let channel = RelayControlChannel(endpoint: endpoint, role: .mac, credentials: credentials,
                                          queue: queue, pingInterval: pingInterval)
        self.channel = channel
        channel.start { [weak self, weak channel] event in
            guard let self, let channel, self.channel === channel else { return }
            self.handle(event, from: channel)
        }
    }

    private func handle(_ event: RelayControlChannel.Event, from channel: RelayControlChannel) {
        switch event {
        case .ready(let accepted, let rejected):
            onlineSince = Date()
            for rejection in rejected { onRejected?(rejection) }
            if accepted.isEmpty {
                scheduleRetry(reason: "no pairs accepted")
            } else {
                setState(.online(pairs: accepted.count))
                setAlertsAvailable(channel.alertsAvailable)
            }
        case .incoming(let incoming):
            onIncoming?(incoming)
        case .revoked(let pair):
            onRevoked?(pair)
        case .path(let path):
            onPath?(path)
        case .betterPath:
            // Move presence to the better network (for example home Wi-Fi).
            backoff.reset()
            reconnect(reason: "better path")
        case .alertResult(let pair, let alert, let result):
            let key = PendingAlertKey(pair: pair, id: alert.id, reminder: alert.reminder)
            pendingAlerts.removeValue(forKey: key)?.finish(result)
        case .closed(let reason):
            self.channel = nil
            failPendingAlerts()
            setAlertsAvailable(false)
            if let since = onlineSince, Date().timeIntervalSince(since) > 30 { backoff.reset() }
            onlineSince = nil
            scheduleRetry(reason: reason.description)
        case .presence, .attempt, .unavailable, .pushRegistration:
            break
        }
    }

    private func scheduleRetry(reason: String) {
        failPendingAlerts()
        setAlertsAvailable(false)
        guard wanted else { setState(.off); return }
        channel?.close()
        channel = nil
        let delay = backoff.next()
        setState(.waiting(retryIn: delay, reason: reason))
        let work = DispatchWorkItem { [weak self] in self?.reconnect(reason: "retry") }
        retry = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func pathChanged(_ path: NWPath) {
        let signature = path.status == .satisfied
            ? path.availableInterfaces.map { "\($0.type)\($0.index)" }.joined(separator: ",") : "unsatisfied"
        defer { lastPathSignature = signature }
        guard lastPathSignature != nil, signature != lastPathSignature, path.status == .satisfied, wanted else { return }
        // A usable network appeared or changed: don't sit out a long backoff.
        if case .online = state { return }
        backoff.reset()
        reconnect(reason: "network changed")
    }

    private func setState(_ new: State) {
        guard new != state else { return }
        state = new
        onState?(new)
    }
}

/// One-shot jobs on a short-lived control channel.
public enum RelayOneShot {
    public enum ConnectOutcome: Sendable, Equatable {
        case granted(RelayGrant)
        case unavailable(RelayReason)
        case revoked
        case failed(RelaySocketClose)
    }

    /// iPhone: authenticate, send one sealed request, and wait for the
    /// attempt. With `waitForPresence`, an offline Mac that comes online
    /// within that time gets a freshly sealed request (`makeRequest`) — the
    /// "authenticated Mac availability" signal.
    public static func connect(endpoint: RelayEndpoint, credential: RelayCredential, queue: DispatchQueue,
                               timeout: TimeInterval = 12, waitForPresence: TimeInterval = 0,
                               makeRequest: @escaping () -> String?,
                               completion: @escaping (ConnectOutcome) -> Void) -> RelayControlChannel {
        let channel = RelayControlChannel(endpoint: endpoint, role: .phone, credentials: [credential], queue: queue)
        // Everything below runs on `queue`; the box only makes that explicit.
        let state = OneShotState()
        nonisolated(unsafe) let completion = completion
        nonisolated(unsafe) let makeRequest = makeRequest
        let finish: @Sendable (ConnectOutcome) -> Void = { outcome in
            guard !state.done else { return }
            state.done = true
            channel.close()
            completion(outcome)
        }
        let send: @Sendable () -> Void = {
            guard let sealed = makeRequest() else { finish(.failed(.local)); return }
            channel.connect(pair: credential.pair, sealedRequest: sealed)
        }
        queue.asyncAfter(deadline: .now() + timeout + waitForPresence) {
            finish(state.waitingForPresence ? .unavailable(.offline) : .failed(.timeout))
        }
        channel.start { event in
            switch event {
            case .ready(let accepted, let rejected):
                if rejected.contains(where: { $0.pair == credential.pair.rawValue && $0.reason == .revoked }) {
                    finish(.revoked)
                } else if accepted.isEmpty {
                    finish(.failed(.remote(rejected.first?.reason)))
                } else {
                    send()
                }
            case .attempt(let grant):
                finish(.granted(grant))
            case .unavailable(_, let reason):
                if reason == .offline, waitForPresence > 0, !state.waitingForPresence {
                    state.waitingForPresence = true
                } else {
                    finish(.unavailable(reason))
                }
            case .presence(_, let online):
                if online && state.waitingForPresence {
                    state.waitingForPresence = false
                    send()
                }
            case .revoked:
                finish(.revoked)
            case .closed(let reason):
                finish(.failed(reason))
            case .incoming, .path, .betterPath, .pushRegistration, .alertResult:
                break
            }
        }
        return channel
    }

    public enum PushRegistrationOutcome: Sendable, Equatable {
        /// The service answered: `.registered`, `.unregistered`, or why not
        /// (`.unavailable` also when the service has no APNs provider).
        case answered(RelayPushRegistrationResult)
        /// The pair is revoked on this service.
        case revoked
        /// Couldn't reach the service or authenticate in time: try again later.
        case failed(RelaySocketClose)
    }

    /// iPhone: register (or replace, when the token rotates) the APNs token
    /// for `credential`'s pair on a short-lived control channel. Call it at
    /// each launch once the app has a token and Connect from Anywhere is on
    /// for that Mac: a relay keeps registrations in memory only.
    public static func registerPush(endpoint: RelayEndpoint, credential: RelayCredential, device: RelayPushDevice,
                                    queue: DispatchQueue, timeout: TimeInterval = 12,
                                    completion: @escaping (PushRegistrationOutcome) -> Void) {
        pushRegistrationJob(endpoint: endpoint, credential: credential, queue: queue, timeout: timeout,
                            request: { $0.registerPush(pair: credential.pair, device: device) },
                            completion: completion)
    }

    /// iPhone: drop the APNs token for `credential`'s pair (notifications off
    /// for that Mac). Revoking the pair drops it too.
    public static func unregisterPush(endpoint: RelayEndpoint, credential: RelayCredential,
                                      queue: DispatchQueue, timeout: TimeInterval = 12,
                                      completion: @escaping (PushRegistrationOutcome) -> Void) {
        pushRegistrationJob(endpoint: endpoint, credential: credential, queue: queue, timeout: timeout,
                            request: { $0.unregisterPush(pair: credential.pair) },
                            completion: completion)
    }

    private static func pushRegistrationJob(endpoint: RelayEndpoint, credential: RelayCredential,
                                            queue: DispatchQueue, timeout: TimeInterval,
                                            request: @escaping (RelayControlChannel) -> Void,
                                            completion: @escaping (PushRegistrationOutcome) -> Void) {
        let channel = RelayControlChannel(endpoint: endpoint, role: .phone, credentials: [credential], queue: queue)
        let state = OneShotState()
        nonisolated(unsafe) let completion = completion
        nonisolated(unsafe) let request = request
        let finish: @Sendable (PushRegistrationOutcome) -> Void = { outcome in
            guard !state.done else { return }
            state.done = true
            channel.close()
            completion(outcome)
        }
        queue.asyncAfter(deadline: .now() + timeout) { finish(.failed(.timeout)) }
        channel.start { event in
            switch event {
            case .ready(let accepted, let rejected):
                if rejected.contains(where: { $0.pair == credential.pair.rawValue && $0.reason == .revoked }) {
                    finish(.revoked)
                } else if accepted.isEmpty {
                    finish(.failed(.remote(rejected.first?.reason)))
                } else if !channel.alertsAvailable {
                    // No APNs provider there (or an older service): nothing to ask.
                    finish(.answered(.unavailable))
                } else {
                    request(channel)
                }
            case .pushRegistration(let pair, let result) where pair == credential.pair:
                finish(.answered(result))
            case .revoked:
                finish(.revoked)
            case .closed(let reason):
                finish(.failed(reason))
            default:
                break
            }
        }
    }

    /// Either device: end `credential`'s pair on the service. Completes with
    /// true once the service confirms (or reports it already revoked).
    public static func revoke(endpoint: RelayEndpoint, credential: RelayCredential, role: RelayRole,
                              queue: DispatchQueue, timeout: TimeInterval = 10,
                              completion: @escaping (Bool) -> Void) {
        let channel = RelayControlChannel(endpoint: endpoint, role: role, credentials: [credential], queue: queue)
        let state = OneShotState()
        nonisolated(unsafe) let completion = completion
        let finish: @Sendable (Bool) -> Void = { ok in
            guard !state.done else { return }
            state.done = true
            channel.close()
            completion(ok)
        }
        queue.asyncAfter(deadline: .now() + timeout) { finish(false) }
        channel.start { event in
            switch event {
            case .ready(let accepted, let rejected):
                if rejected.contains(where: { $0.pair == credential.pair.rawValue && $0.reason == .revoked }) {
                    finish(true)
                } else if accepted.isEmpty {
                    finish(false)
                } else {
                    channel.revoke(pair: credential.pair)
                }
            case .revoked:
                finish(true)
            case .closed:
                finish(false)
            default:
                break
            }
        }
    }
}

private struct PendingAlertKey: Hashable {
    let pair: RelayPairID
    let id: UUID
    let reminder: Int
}

/// One alert waiting for the service's answer; touched only on the presence's queue.
private struct PendingAlert {
    let completion: (RelayAlertResult) -> Void
    let timer: DispatchWorkItem

    func finish(_ result: RelayAlertResult) {
        timer.cancel()
        completion(result)
    }
}

/// Mutable flags of one one-shot job, only touched on its channel's queue.
private final class OneShotState: @unchecked Sendable {
    var done = false
    var waitingForPresence = false
}
