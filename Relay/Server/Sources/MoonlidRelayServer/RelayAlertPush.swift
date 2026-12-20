// Agent alert push: the iPhones' APNs registrations and each Mac's alerts,
// confined to the hub's event loop like the rest of the relay's state. Only
// exists when the relay has an APNs provider configured (RelayAPNsConfiguration).
//
// What is kept, and for how long:
// - One registration per pair (APNs token, environment, optional tag), in
//   memory only, until the iPhone replaces or drops it, the pair is revoked,
//   APNs says the token is dead, or the relay restarts.
// - Per-pair budgets (timestamps and counters), no contents.
// Nothing about an alert outlives its APNs request.
import Foundation
import NIOCore
import MoonlidRelayProtocol

/// A steady rate per minute after a small burst; refused events don't spend.
struct RelayEventBudget {
    private var tokens: Double
    private var last: NIODeadline
    private let perSecond: Double
    private let burst: Double

    init(perMinute: Int, burst: Int, now: NIODeadline) {
        perSecond = Double(max(0, perMinute)) / 60
        self.burst = Double(max(1, burst))
        tokens = self.burst
        last = now
    }

    mutating func take(now: NIODeadline) -> Bool {
        refill(now: now)
        guard tokens >= 1 else { return false }
        tokens -= 1
        return true
    }

    mutating func isFull(now: NIODeadline) -> Bool {
        refill(now: now)
        return tokens >= burst
    }

    private mutating func refill(now: NIODeadline) {
        let elapsed = max(0, Double((now - last).nanoseconds) / 1e9)
        last = now
        tokens = min(burst, tokens + elapsed * perSecond)
    }
}

final class RelayAlertPush {
    private let loop: EventLoop
    private let apns: RelayAPNsConfiguration
    private let transport: APNsTransport
    private let configuration: RelayServerConfiguration
    private var registrations: [RelayPairID: RelayPushDevice] = [:]
    private var sendBudgets: [RelayPairID: RelayEventBudget] = [:]
    private var changeTimes: [RelayPairID: [NIODeadline]] = [:]
    private var tokens: APNsTokenCache
    private(set) var inFlight = 0
    private(set) var sent = 0

    init(loop: EventLoop, apns: RelayAPNsConfiguration, configuration: RelayServerConfiguration) {
        self.loop = loop
        self.apns = apns
        self.configuration = configuration
        transport = configuration.apnsTransport ?? URLSessionAPNsTransport(timeout: apns.requestTimeout)
        tokens = APNsTokenCache(refreshInterval: apns.tokenRefreshInterval)
    }

    var registrationCount: Int { registrations.count }

    private func log(_ line: String) { configuration.log?(line) }
    private var now: Date { configuration.apnsClock() }

    // MARK: - Registrations (the hub has checked the iPhone proved the pair)

    func register(_ pair: RelayPairID, device: RelayPushDevice) -> RelayPushRegistrationResult {
        loop.preconditionInEventLoop()
        guard admitChange(pair) else {
            log("push refused \(pair) rate-limited")
            return .rateLimited
        }
        guard device.isValid else {
            log("push refused \(pair) invalid registration")
            return .rejected
        }
        let replacing = registrations[pair] != nil
        guard replacing || registrations.count < configuration.maxPushRegistrations else {
            log("push refused \(pair) registrations full")
            return .unavailable
        }
        // One per pair: a new token (rotation) replaces the old one.
        registrations[pair] = device
        log("push \(replacing ? "re-registered" : "registered") \(pair) \(device.environment.rawValue)")
        return .registered
    }

    func unregister(_ pair: RelayPairID) -> RelayPushRegistrationResult {
        loop.preconditionInEventLoop()
        guard admitChange(pair) else {
            log("push refused \(pair) rate-limited")
            return .rateLimited
        }
        if registrations.removeValue(forKey: pair) != nil { log("push unregistered \(pair)") }
        return .unregistered
    }

    /// The pair was revoked: forget everything about it.
    func drop(_ pair: RelayPairID) {
        loop.preconditionInEventLoop()
        if registrations.removeValue(forKey: pair) != nil { log("push dropped \(pair) revoked") }
        sendBudgets[pair] = nil
        changeTimes[pair] = nil
    }

    private func admitChange(_ pair: RelayPairID) -> Bool {
        let now = NIODeadline.now()
        var times = (changeTimes[pair] ?? []).filter { now - $0 < .seconds(60) }
        defer { changeTimes[pair] = times }
        guard times.count < configuration.maxPushRegistrationChangesPerMinute else { return false }
        times.append(now)
        pruneIfLarge(now: now)
        return true
    }

    /// Keeps the per-pair budgets bounded when many pairs come and go.
    private func pruneIfLarge(now: NIODeadline) {
        if changeTimes.count > 4096 {
            changeTimes = changeTimes.filter { $0.value.contains { now - $0 < .seconds(60) } }
        }
        if sendBudgets.count > 4096 {
            sendBudgets = sendBudgets.filter { entry in
                var budget = entry.value
                return !budget.isFull(now: now)
            }
        }
    }

    // MARK: - Alerts (the hub has checked the Mac proved the pair)

    /// Pushes `alert` to the pair's registered iPhone. `reply` runs once, on
    /// the loop, with the alert as read (expiry clamped) and the result.
    func send(_ pair: RelayPairID, alert received: RelayAlert, reply: @escaping (RelayAlert, RelayAlertResult) -> Void) {
        loop.preconditionInEventLoop()
        var alert = received
        alert.expiresIn = RelayAlert.clampedExpiry(alert.expiresIn)
        guard alert.isValid else {
            log("push refused \(pair) invalid alert")
            return reply(alert, .rejected)
        }
        let deadline = NIODeadline.now()
        var budget = sendBudgets[pair] ?? RelayEventBudget(perMinute: configuration.maxAlertsPerMinute,
                                                           burst: configuration.alertBurst, now: deadline)
        let admitted = budget.take(now: deadline)
        sendBudgets[pair] = budget
        pruneIfLarge(now: deadline)
        guard admitted else {
            log("push refused \(pair) rate-limited")
            return reply(alert, .rateLimited)
        }
        guard let device = registrations[pair] else { return reply(alert, .noRegistration) }
        guard inFlight < configuration.maxPushInFlight else {
            log("push refused \(pair) busy")
            return reply(alert, .rateLimited)
        }
        let request: APNsRequest
        do {
            request = try APNsAlertNotification.request(for: alert, device: device, configuration: apns, now: now)
        } catch {
            return reply(alert, .rejected)
        }
        inFlight += 1
        deliver(request, pair: pair, device: device, retried: false) { [weak self] result in
            self?.inFlight -= 1
            reply(alert, result)
        }
    }

    private func deliver(_ request: APNsRequest, pair: RelayPairID, device: RelayPushDevice, retried: Bool,
                         done: @escaping (RelayAlertResult) -> Void) {
        let apns = self.apns
        let providerToken: String
        do {
            providerToken = try tokens.current(now: now) {
                try APNsProviderToken.make(keyID: apns.keyID, teamID: apns.teamID, issuedAt: $0, signer: apns.signer)
            }
        } catch {
            log("push failed \(pair) provider token")
            return done(.unavailable)
        }
        var authorized = request
        authorized.headers["authorization"] = "bearer " + providerToken
        let loop = self.loop
        // Only touched on the loop; the bound wrapper lets it cross the
        // transport's queue without being used there.
        let pending = NIOLoopBound(PendingDelivery(push: self, done: done), eventLoop: loop)
        transport.send(authorized) { outcome in
            // Back on the relay's loop for every piece of state.
            loop.execute {
                let pending = pending.value
                guard let push = pending.push else { return }
                push.finish(outcome, request: request, pair: pair, device: device, retried: retried, done: pending.done)
            }
        }
    }

    private func finish(_ outcome: Result<APNsResponse, Error>, request: APNsRequest, pair: RelayPairID,
                        device: RelayPushDevice, retried: Bool, done: @escaping (RelayAlertResult) -> Void) {
        guard case .success(let response) = outcome else {
            log("push failed \(pair) no answer")
            return done(.unavailable)
        }
        let status = "\(response.status)" + (response.reason.map { " " + $0 } ?? "")
        switch APNsDisposition.of(response) {
        case .sent:
            sent += 1
            log("push sent \(pair) \(response.status)")
            done(.sent)
        case .dropRegistration:
            // Unless the iPhone registered a new token meanwhile.
            if registrations[pair] == device { registrations[pair] = nil }
            log("push dropped \(pair) \(status)")
            done(.noRegistration)
        case .refreshProviderToken:
            if !retried, tokens.invalidate(now: now) {
                log("push provider token refreshed")
                deliver(request, pair: pair, device: device, retried: true, done: done)
            } else {
                log("push failed \(pair) \(status)")
                done(.unavailable)
            }
        case .result(let result):
            log("push failed \(pair) \(status)")
            done(result)
        }
    }
}

/// One APNs request's way back to the provider (weakly: a relay that shut
/// down drops the answer).
private final class PendingDelivery {
    weak var push: RelayAlertPush?
    let done: (RelayAlertResult) -> Void

    init(push: RelayAlertPush, done: @escaping (RelayAlertResult) -> Void) {
        self.push = push
        self.done = done
    }
}
