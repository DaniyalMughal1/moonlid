import Foundation
import MoonlidRelayClient
import MoonlidRelayProtocol

// Connect from Anywhere: between the request the Mac verified
// (`RelayMacService`) and the sender that dials it (`MacSender.connectRelay`).

/// Hands each relay grant to the one dial for that peer. A grant is good for
/// one stream: a sender already waiting (a reconnect) takes it, or the next
/// dial does before it expires.
final class RelayGrantBroker: @unchecked Sendable {
    static let shared = RelayGrantBroker()
    /// How long a relay dial waits for the device to ask.
    static let waitTimeout: TimeInterval = 30

    final class Wait: @unchecked Sendable {
        fileprivate let id = UUID()
        fileprivate let peerID: String
        fileprivate weak var broker: RelayGrantBroker?

        fileprivate init(peerID: String, broker: RelayGrantBroker) {
            self.peerID = peerID
            self.broker = broker
        }

        func cancel() { broker?.cancel(self) }
    }

    private struct Waiter {
        let wait: Wait
        let queue: DispatchQueue
        let deliver: (RelayGrant?) -> Void
    }

    private let lock = NSLock()
    private var pending: [String: RelayGrant] = [:]
    private var waiters: [String: Waiter] = [:]

    /// True when a waiting dial took it; otherwise it is kept for the next one.
    @discardableResult
    func offer(_ grant: RelayGrant, peerID: String) -> Bool {
        lock.lock()
        if let waiter = waiters.removeValue(forKey: peerID) {
            lock.unlock()
            nonisolated(unsafe) let deliver = waiter.deliver
            waiter.queue.async { deliver(grant) }
            return true
        }
        pending[peerID] = grant
        lock.unlock()
        return false
    }

    func hasWaiter(peerID: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return waiters[peerID] != nil
    }

    /// `deliver` runs on `queue` once: with a grant, or nil after `timeout`
    /// or when a newer wait for the same peer replaces this one.
    func take(peerID: String, timeout: TimeInterval, queue: DispatchQueue,
              deliver: @escaping (RelayGrant?) -> Void) -> Wait {
        let wait = Wait(peerID: peerID, broker: self)
        nonisolated(unsafe) let deliver = deliver
        lock.lock()
        if let grant = pending.removeValue(forKey: peerID), grant.expiresAt.timeIntervalSinceNow > 1 {
            lock.unlock()
            queue.async { deliver(grant) }
            return wait
        }
        let previous = waiters[peerID]
        waiters[peerID] = Waiter(wait: wait, queue: queue, deliver: deliver)
        lock.unlock()
        if let previous {
            nonisolated(unsafe) let old = previous.deliver
            previous.queue.async { old(nil) }
        }
        queue.asyncAfter(deadline: .now() + timeout) { [weak self] in self?.expire(wait) }
        return wait
    }

    /// Forget, block or turn-off: nothing waiting or kept for this peer survives.
    func discard(peerID: String) {
        lock.lock()
        pending[peerID] = nil
        let waiter = waiters.removeValue(forKey: peerID)
        lock.unlock()
        if let waiter {
            nonisolated(unsafe) let deliver = waiter.deliver
            waiter.queue.async { deliver(nil) }
        }
    }

    private func expire(_ wait: Wait) {
        lock.lock()
        guard let waiter = waiters[wait.peerID], waiter.wait.id == wait.id else { lock.unlock(); return }
        waiters[wait.peerID] = nil
        lock.unlock()
        nonisolated(unsafe) let deliver = waiter.deliver
        waiter.queue.async { deliver(nil) }
    }

    fileprivate func cancel(_ wait: Wait) {
        lock.lock(); defer { lock.unlock() }
        if waiters[wait.peerID]?.wait.id == wait.id { waiters[wait.peerID] = nil }
    }
}

/// The Mac's check of a relayed request: the seal by the device's enrolled
/// key, the replay window, and the exact current pin. Only a request that
/// passes all three is acted on, and acting on it is only a dial: the
/// session still needs the usual approval, input grants and locks.
final class RelayIncomingVerifier: @unchecked Sendable {
    private let lock = NSLock()
    private var byPair: [RelayPairID: RelayEnrollment] = [:]
    private var replay = RelayReplayGuard()

    func set(_ enrollments: [RelayEnrollment]) {
        lock.lock(); defer { lock.unlock() }
        byPair = Dictionary(enrollments.compactMap { e in e.pair.map { ($0, e) } }, uniquingKeysWith: { a, _ in a })
    }

    func open(_ incoming: RelayIncoming) -> Result<(RelayEnrollment, RelayConnectRequest), RelayRequestRejection> {
        lock.lock(); defer { lock.unlock() }
        guard let enrollment = byPair[incoming.grant.pair] else { return .failure(.wrongPair) }
        return RelayRequestSeal.open(incoming.sealedRequest, phoneKey: enrollment.phoneKey,
                                     expectedPair: incoming.grant.pair, replay: &replay)
            .map { (enrollment, $0) }
    }

    /// The device and what it asked for, or nil (logged) when any check fails.
    func verify(_ incoming: RelayIncoming,
                currentPin: (String) -> Data?) -> (peerID: String, intent: SessionInvitationIntent)? {
        switch open(incoming) {
        case .failure(let rejection):
            Log.info("relay: request refused (\(rejection))")
            return nil
        case .success(let (enrollment, request)):
            // The exact current pin, again: a pairing replaced since the
            // snapshot above must not be dialed.
            guard enrollment.matches(pin: currentPin(enrollment.peerID)) else {
                Log.info("relay: request refused (pairing changed)")
                return nil
            }
            Log.info("relay: authenticated request from \(enrollment.peerID) intent=\(request.intent.rawValue)"
                + " recovering=\(request.recovering)")
            return (enrollment.peerID, request.intent == .manual ? .manual : .automatic)
        }
    }
}
