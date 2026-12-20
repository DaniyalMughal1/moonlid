// All of the relay's state, confined to one event loop: present Macs, waiting
// iPhones, issued attempts and tickets, joined streams, revoked pairs and
// per-pair budgets. Every handler calls in on that loop, so there are no locks.
//
// What is kept, and for how long:
// - Presence and watchers: only while their control connection is open.
// - Attempts: until both sides join or the ticket and setup window pass
//   (about 40 s at most). Tickets are stored only as SHA-256 digests.
// - Live streams: while both sides are connected.
// - Revoked pair IDs: forever, in the revocation file if one is configured.
//   A pair ID is a hash of two public keys, never an identity or address.
// - Only with an APNs provider configured: one APNs registration per pair, in
//   memory (RelayAlertPush.swift).
// Nothing else: no addresses, no request contents, no stream bytes.
import Foundation
import NIOCore
import MoonlidRelayProtocol

public struct RelayServerConfiguration {
    public var host = "127.0.0.1"
    public var port = 8787
    /// One revoked pair ID per line. nil keeps revocations in memory only.
    public var revocationFile: URL?
    public var maxConnections = 2048
    public var ticketLifetime: TimeAmount = .seconds(Int64(RelayLimits.ticketLifetime))
    public var streamSetupTimeout: TimeAmount = .seconds(Int64(RelayLimits.streamSetupTimeout))
    public var streamIdleTimeout: TimeAmount = .seconds(Int64(RelayLimits.streamIdleTimeout))
    public var authTimeout: TimeAmount = .seconds(Int64(RelayLimits.authTimeout))
    public var controlIdleTimeout: TimeAmount = .seconds(Int64(RelayLimits.controlIdleTimeout))
    public var pingInterval: TimeAmount = .seconds(Int64(RelayLimits.pingInterval))
    public var perPairBytesPerSecond = RelayLimits.perPairBytesPerSecond
    public var perPairBurstBytes = RelayLimits.perPairBurstBytes
    public var maxConnectRequestsPerMinute = RelayLimits.maxConnectRequestsPerMinute
    public var writeHighWater = RelayLimits.streamWriteHighWater
    public var writeLowWater = RelayLimits.streamWriteLowWater
    /// Event lines (no addresses, tickets or contents). nil is silent.
    public var log: ((String) -> Void)? = { line in
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }
    /// Tests only: every forwarded binary message, to prove it's ciphertext.
    public var forwardTap: ((Data) -> Void)?

    /// Agent alert push through APNs. nil (the default): no push at all; the
    /// service answers registrations and alerts "unavailable".
    public var apns: RelayAPNsConfiguration?
    /// Replaces the URLSession transport (tests).
    public var apnsTransport: APNsTransport?
    public var maxAlertsPerMinute = RelayLimits.maxAlertsPerMinute
    public var alertBurst = RelayLimits.alertBurst
    public var maxPushRegistrationChangesPerMinute = RelayLimits.maxPushRegistrationChangesPerMinute
    public var maxPushRegistrations = RelayLimits.maxPushRegistrations
    public var maxPushInFlight = RelayLimits.maxPushInFlight
    /// The provider token's and `apns-expiration`'s clock (tests move it).
    var apnsClock: @Sendable () -> Date = { Date() }

    public init() {}
}

public struct RelayStats: Equatable, Sendable {
    public var connections = 0
    public var presentPairs = 0
    public var watchingPhones = 0
    public var pendingAttempts = 0
    public var liveStreams = 0
    public var revokedPairs = 0
    public var attemptsIssued = 0
    public var streamsOpened = 0
    public var ticketsRejected = 0
    public var bytesForwarded = 0
    public var pushRegistrations = 0
    public var pushesSent = 0
}

final class RelayAttempt {
    let id: String
    let pair: RelayPairID
    let ticketDigests: [RelayRole: Data]
    let expires: NIODeadline
    var used: Set<RelayRole> = []
    var streams: [RelayRole: StreamHandler] = [:]
    var cleanup: Scheduled<Void>?

    init(id: String, pair: RelayPairID, ticketDigests: [RelayRole: Data], expires: NIODeadline) {
        self.id = id
        self.pair = pair
        self.ticketDigests = ticketDigests
        self.expires = expires
    }
}

struct RelayTokenBucket {
    var tokens: Double
    var last: NIODeadline
    let rate: Double
    let burst: Double

    init(rate: Int, burst: Int, now: NIODeadline) {
        self.rate = Double(rate)
        self.burst = Double(burst)
        tokens = Double(burst)
        last = now
    }

    /// Spends `bytes`; returns how long to pause reading if over budget.
    mutating func spend(_ bytes: Int, now: NIODeadline) -> TimeAmount? {
        let elapsed = Double((now - last).nanoseconds) / 1e9
        last = now
        tokens = min(burst, tokens + elapsed * rate)
        tokens -= Double(bytes)
        guard tokens < 0 else { return nil }
        return .nanoseconds(Int64(-tokens / rate * 1e9) + 1_000_000)
    }
}

public final class RelayHub {
    let loop: EventLoop
    let configuration: RelayServerConfiguration
    private var presences: [RelayPairID: ControlHandler] = [:]
    private var watchers: [RelayPairID: [ObjectIdentifier: ControlHandler]] = [:]
    private var attempts: [String: RelayAttempt] = [:]
    private var live: [RelayPairID: [ObjectIdentifier: StreamHandler]] = [:]
    private var revoked: Set<RelayPairID> = []
    private var connectTimes: [RelayPairID: [NIODeadline]] = [:]
    private var buckets: [RelayPairID: RelayTokenBucket] = [:]
    private var throttledUntil: [RelayPairID: NIODeadline] = [:]
    /// nil without an APNs provider.
    let alerts: RelayAlertPush?
    private(set) var stats = RelayStats()

    init(loop: EventLoop, configuration: RelayServerConfiguration) {
        self.loop = loop
        self.configuration = configuration
        alerts = configuration.apns.map { RelayAlertPush(loop: loop, apns: $0, configuration: configuration) }
        loadRevocations()
        if alerts != nil { log("agent alert push on") }
    }

    func log(_ line: String) { configuration.log?(line) }

    // MARK: - Connections

    func admitConnection() -> Bool {
        loop.preconditionInEventLoop()
        guard stats.connections < configuration.maxConnections else { return false }
        stats.connections += 1
        return true
    }

    func connectionClosed() {
        loop.preconditionInEventLoop()
        stats.connections = max(0, stats.connections - 1)
    }

    func snapshot() -> RelayStats {
        var copy = stats
        copy.presentPairs = presences.count
        copy.watchingPhones = watchers.values.reduce(0) { $0 + $1.count }
        copy.pendingAttempts = attempts.count
        copy.liveStreams = live.values.reduce(0) { $0 + $1.count }
        copy.revokedPairs = revoked.count
        copy.pushRegistrations = alerts?.registrationCount ?? 0
        copy.pushesSent = alerts?.sent ?? 0
        return copy
    }

    // MARK: - Control: authentication and presence

    func authenticate(_ handler: ControlHandler, role: RelayRole, proofs: [RelayPairProof], nonce: String)
        -> (accepted: [RelayPairStatus], rejected: [RelayPairRejection]) {
        loop.preconditionInEventLoop()
        var accepted: [RelayPairStatus] = []
        var rejected: [RelayPairRejection] = []
        var seen: Set<RelayPairID> = []
        for proof in proofs.prefix(RelayLimits.maxPairsPerControl) where seen.insert(proof.pair).inserted {
            guard RelayAuth.verify(proof, nonce: nonce, role: role) else {
                rejected.append(RelayPairRejection(pair: proof.pair.rawValue, reason: .badProof))
                continue
            }
            guard !revoked.contains(proof.pair) else {
                rejected.append(RelayPairRejection(pair: proof.pair.rawValue, reason: .revoked))
                continue
            }
            handler.pairs.insert(proof.pair)
            switch role {
            case .mac:
                if let previous = presences[proof.pair], previous !== handler {
                    previous.pairs.remove(proof.pair)
                    if previous.pairs.isEmpty { previous.close(.replaced) }
                }
                presences[proof.pair] = handler
                notifyWatchers(proof.pair, online: true)
                log("presence on \(proof.pair)")
                accepted.append(RelayPairStatus(pair: proof.pair, peerOnline: !(watchers[proof.pair]?.isEmpty ?? true)))
            case .phone:
                watchers[proof.pair, default: [:]][ObjectIdentifier(handler)] = handler
                accepted.append(RelayPairStatus(pair: proof.pair, peerOnline: presences[proof.pair] != nil))
            }
        }
        return (accepted, rejected)
    }

    func controlClosed(_ handler: ControlHandler) {
        loop.preconditionInEventLoop()
        for pair in handler.pairs {
            switch handler.role {
            case .mac?:
                if presences[pair] === handler {
                    presences[pair] = nil
                    notifyWatchers(pair, online: false)
                    log("presence off \(pair)")
                }
            case .phone?:
                watchers[pair]?[ObjectIdentifier(handler)] = nil
                if watchers[pair]?.isEmpty == true { watchers[pair] = nil }
            case nil:
                break
            }
        }
        handler.pairs.removeAll()
    }

    private func notifyWatchers(_ pair: RelayPairID, online: Bool) {
        var message = RelayControlMessage(.presence)
        message.pair = pair
        message.online = online
        for watcher in (watchers[pair] ?? [:]).values { watcher.send(message) }
    }

    // MARK: - Control: connect requests

    func connect(from phone: ControlHandler, pair: RelayPairID, request: String) {
        loop.preconditionInEventLoop()
        guard phone.role == .phone, phone.pairs.contains(pair) else {
            phone.close(.notAuthenticated)
            return
        }
        let now = NIODeadline.now()
        var times = (connectTimes[pair] ?? []).filter { now - $0 < .seconds(60) }
        guard times.count < configuration.maxConnectRequestsPerMinute else {
            connectTimes[pair] = times
            unavailable(phone, pair, .rateLimited)
            return
        }
        times.append(now)
        connectTimes[pair] = times
        guard request.count <= 2048 else {
            unavailable(phone, pair, .tooLarge)
            return
        }
        guard let mac = presences[pair] else {
            unavailable(phone, pair, .offline)
            return
        }
        let pending = attempts.values.filter { $0.pair == pair }.count
        guard pending < RelayLimits.maxPendingAttemptsPerPair else {
            unavailable(phone, pair, .busy)
            return
        }
        let id = RelayRandom.token(16)
        let macTicket = RelayRandom.token(32)
        let phoneTicket = RelayRandom.token(32)
        let attempt = RelayAttempt(id: id, pair: pair,
                                   ticketDigests: [.mac: Self.digest(macTicket), .phone: Self.digest(phoneTicket)],
                                   expires: now + configuration.ticketLifetime)
        attempt.cleanup = loop.scheduleTask(in: configuration.ticketLifetime + configuration.streamSetupTimeout) { [weak self] in
            self?.expire(attempt)
        }
        attempts[id] = attempt
        stats.attemptsIssued += 1
        let lifetime = Int(configuration.ticketLifetime.nanoseconds / 1_000_000_000)

        var incoming = RelayControlMessage(.incoming)
        incoming.pair = pair
        incoming.attempt = id
        incoming.ticket = macTicket
        incoming.request = request
        incoming.expiresIn = lifetime
        mac.send(incoming)

        var grant = RelayControlMessage(.attempt)
        grant.pair = pair
        grant.attempt = id
        grant.ticket = phoneTicket
        grant.expiresIn = lifetime
        phone.send(grant)
        log("attempt \(pair)")
    }

    private func unavailable(_ phone: ControlHandler, _ pair: RelayPairID, _ reason: RelayReason) {
        var message = RelayControlMessage(.unavailable)
        message.pair = pair
        message.reason = reason
        phone.send(message)
    }

    private func expire(_ attempt: RelayAttempt) {
        guard attempts[attempt.id] === attempt else { return }
        attempts[attempt.id] = nil
        for stream in attempt.streams.values { stream.close(.timeout) }
    }

    // MARK: - Control: revocation

    func revoke(from handler: ControlHandler, pair: RelayPairID) {
        loop.preconditionInEventLoop()
        guard handler.pairs.contains(pair) else {
            handler.close(.notAuthenticated)
            return
        }
        revoked.insert(pair)
        persistRevocation(pair)
        log("revoked \(pair)")
        var message = RelayControlMessage(.revoked)
        message.pair = pair
        var holders: [ControlHandler] = []
        if let mac = presences.removeValue(forKey: pair) { holders.append(mac) }
        if let phones = watchers.removeValue(forKey: pair) { holders.append(contentsOf: phones.values) }
        if !holders.contains(where: { $0 === handler }) { holders.append(handler) }
        for holder in holders {
            holder.pairs.remove(pair)
            holder.send(message)
            if holder.pairs.isEmpty, holder !== handler { holder.close(.revoked) }
        }
        for attempt in attempts.values where attempt.pair == pair {
            attempts[attempt.id] = nil
            attempt.cleanup?.cancel()
            for stream in attempt.streams.values { stream.close(.revoked) }
        }
        for stream in (live.removeValue(forKey: pair) ?? [:]).values { stream.close(.revoked) }
        connectTimes[pair] = nil
        buckets[pair] = nil
        alerts?.drop(pair)
    }

    // MARK: - Control: agent alert push

    /// iPhone: register (`device`) or drop (nil) its APNs token for `pair`.
    /// Only a connection that proved the iPhone role of that very pair may.
    func registerPush(from handler: ControlHandler, pair: RelayPairID, device: RelayPushDevice?) {
        loop.preconditionInEventLoop()
        let result: RelayPushRegistrationResult
        if let alerts {
            if handler.role == .phone, handler.pairs.contains(pair) {
                result = device.map { alerts.register(pair, device: $0) } ?? alerts.unregister(pair)
            } else {
                log("push refused \(pair) not proven")
                result = .rejected
            }
        } else {
            result = .unavailable
        }
        var reply = RelayControlMessage(.pushRegistration)
        reply.pair = pair
        reply.registration = result
        handler.send(reply)
    }

    /// Mac: push one alert to `pair`'s registered iPhone. Only a connection
    /// that proved the Mac role of that very pair may; the answer goes back on it.
    func sendAlert(from handler: ControlHandler, pair: RelayPairID, alert: RelayAlert) {
        loop.preconditionInEventLoop()
        let answer: (RelayAlert, RelayAlertResult) -> Void = { [weak handler] alert, result in
            var reply = RelayControlMessage(.alertResult)
            reply.pair = pair
            reply.alert = alert
            reply.result = result
            handler?.send(reply)
        }
        guard let alerts else { return answer(alert, .unavailable) }
        guard handler.role == .mac, handler.pairs.contains(pair) else {
            log("push refused \(pair) not proven")
            return answer(alert, .rejected)
        }
        alerts.send(pair, alert: alert, reply: answer)
    }

    // MARK: - Streams

    enum JoinResult {
        case waiting
        case opened(peer: StreamHandler)
        case rejected(RelayReason)
    }

    func join(_ stream: StreamHandler, attempt id: String, ticket: String, role: RelayRole) -> JoinResult {
        loop.preconditionInEventLoop()
        guard let attempt = attempts[id], let expected = attempt.ticketDigests[role] else {
            stats.ticketsRejected += 1
            return .rejected(.badTicket)
        }
        guard !attempt.used.contains(role), relayConstantTimeEqual(Self.digest(ticket), expected) else {
            stats.ticketsRejected += 1
            return .rejected(.badTicket)
        }
        guard NIODeadline.now() < attempt.expires else {
            stats.ticketsRejected += 1
            return .rejected(.expired)
        }
        guard !revoked.contains(attempt.pair) else { return .rejected(.revoked) }
        guard (live[attempt.pair]?.count ?? 0) + 2 <= 2 * RelayLimits.maxLiveStreamsPerPair else {
            return .rejected(.busy)
        }
        attempt.used.insert(role)
        attempt.streams[role] = stream
        stream.pair = attempt.pair
        stream.attemptID = id
        guard let mac = attempt.streams[.mac], let phone = attempt.streams[.phone] else { return .waiting }
        // Both in: the tickets are spent and the attempt is done.
        attempts[id] = nil
        attempt.cleanup?.cancel()
        mac.peer = phone
        phone.peer = mac
        live[attempt.pair, default: [:]][ObjectIdentifier(mac)] = mac
        live[attempt.pair, default: [:]][ObjectIdentifier(phone)] = phone
        stats.streamsOpened += 1
        log("stream open \(attempt.pair)")
        return .opened(peer: role == .mac ? phone : mac)
    }

    func streamClosed(_ stream: StreamHandler) {
        loop.preconditionInEventLoop()
        if let id = stream.attemptID, let attempt = attempts[id],
           attempt.streams.values.contains(where: { $0 === stream }) {
            // Left before the other side came: its ticket is spent, so the
            // attempt can never open. End it now (freeing the pair's pending
            // slot) instead of at the setup deadline.
            attempts[id] = nil
            attempt.cleanup?.cancel()
            for other in attempt.streams.values where other !== stream { other.close(.peerLeft) }
            log("attempt abandoned \(attempt.pair)")
        }
        if let pair = stream.pair, live[pair]?.removeValue(forKey: ObjectIdentifier(stream)) != nil {
            if live[pair]?.isEmpty == true { live[pair] = nil }
            log("stream closed \(pair) up=\(stream.bytesIn)B")
        }
        if let peer = stream.peer {
            stream.peer = nil
            peer.peer = nil
            peer.close(.peerLeft)
        }
    }

    /// Spends the pair's budget; pauses both directions of the pair if over.
    func account(_ bytes: Int, pair: RelayPairID) {
        stats.bytesForwarded += bytes
        let now = NIODeadline.now()
        var bucket = buckets[pair] ?? RelayTokenBucket(rate: configuration.perPairBytesPerSecond,
                                                       burst: configuration.perPairBurstBytes, now: now)
        let pause = bucket.spend(bytes, now: now)
        buckets[pair] = bucket
        guard let pause else { return }
        let until = now + pause
        if let current = throttledUntil[pair], current >= until { return }
        throttledUntil[pair] = until
        loop.scheduleTask(deadline: until) { [weak self] in
            guard let self, self.throttledUntil[pair] == until else { return }
            self.throttledUntil[pair] = nil
            for stream in (self.live[pair] ?? [:]).values { stream.resumeIfPossible() }
        }
    }

    func isThrottled(_ pair: RelayPairID) -> Bool {
        guard let until = throttledUntil[pair] else { return false }
        return NIODeadline.now() < until
    }

    // MARK: - Revocation file

    private func loadRevocations() {
        guard let file = configuration.revocationFile,
              let text = try? String(contentsOf: file, encoding: .utf8) else { return }
        for line in text.split(whereSeparator: \.isNewline) {
            if let pair = RelayPairID(rawValue: line.trimmingCharacters(in: .whitespaces)) { revoked.insert(pair) }
        }
        log("loaded \(revoked.count) revoked pairs")
    }

    private func persistRevocation(_ pair: RelayPairID) {
        guard let file = configuration.revocationFile else { return }
        // Rare and tiny: a blocking append on the loop is acceptable here.
        let line = Data((pair.rawValue + "\n").utf8)
        if let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
        } else {
            try? line.write(to: file, options: .atomic)
        }
    }

    static func digest(_ ticket: String) -> Data { relaySHA256(Data(ticket.utf8)) }
}
