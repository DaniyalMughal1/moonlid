import Foundation

// Switch Macs from Session Actions: tap the current Mac's name, then another
// paired Mac. Only paired Macs (PairedMacList) are listed; nothing nearby
// that isn't paired, no names as trust, no implicit pairing. One session at a
// time: the old one is left completely (input, Talk, transfers, the kept
// session) before the new one starts. On failure the person picks Retry or
// Return; nothing falls back by itself. Pure values, unit-tested on macOS
// (MacSwitchTests).

enum MacSwitchReach: Equatable, Sendable {
    case current
    /// Seen on this network.
    case nearby
    /// Through its saved private address (Tailscale or similar).
    case remote
    case unavailable
}

struct MacSwitchChoice: Equatable, Identifiable, Sendable {
    let peerID: String
    let name: String
    let reach: MacSwitchReach
    var id: String { peerID }
}

enum MacSwitchPolicy {
    static func choices(rows: [(peerID: String, name: String)], currentPeerID: String?, nearby: Set<String>,
                        remote: Set<String>, switchedOut: Set<String>) -> [MacSwitchChoice] {
        rows.map { row in
            let reach: MacSwitchReach
            if row.peerID == currentPeerID {
                reach = .current
            } else if nearby.contains(row.peerID), !switchedOut.contains(row.peerID) {
                reach = .nearby
            } else if remote.contains(row.peerID) {
                reach = .remote
            } else {
                reach = .unavailable
            }
            return MacSwitchChoice(peerID: row.peerID, name: row.name, reach: reach)
        }
    }

    static func selectable(_ choice: MacSwitchChoice) -> Bool { choice.reach == .nearby || choice.reach == .remote }

    /// What leaving would stop, said before it happens. nil: nothing to ask.
    static func interruption(activeTransfers: Int, talking: Bool) -> String? {
        var parts: [String] = []
        if activeTransfers > 0 { parts.append(String(localized: "\(activeTransfers) file transfers stop")) }
        if talking { parts.append(String(localized: "Talk ends")) }
        return parts.isEmpty ? nil : parts.joined(separator: String(localized: " and ")) + "."
    }

    static func reachLabel(_ reach: MacSwitchReach) -> String {
        switch reach {
        case .current: String(localized: "Connected")
        case .nearby: String(localized: "Nearby")
        case .remote: String(localized: "Away · private address")
        case .unavailable: String(localized: "Not available")
        }
    }
}

struct MacSwitchFlow: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case idle
        case confirming(target: String, from: String)
        case leaving(target: String, from: String)
        /// `from`: where Return would go (nil once returning).
        case connecting(target: String, from: String?)
        case failed(target: String, from: String?)
    }

    enum Effect: Equatable, Sendable {
        /// End the old session completely, then call `left()`.
        case leave(from: String)
        case connect(String)
    }

    private(set) var phase: Phase = .idle

    var isBusy: Bool { phase != .idle }

    mutating func choose(target: String, from: String, needsConfirmation: Bool) -> Effect? {
        guard phase == .idle, target != from else { return nil }
        if needsConfirmation {
            phase = .confirming(target: target, from: from)
            return nil
        }
        phase = .leaving(target: target, from: from)
        return .leave(from: from)
    }

    mutating func confirm() -> Effect? {
        guard case .confirming(let target, let from) = phase else { return nil }
        phase = .leaving(target: target, from: from)
        return .leave(from: from)
    }

    mutating func cancel() { if case .confirming = phase { phase = .idle } }

    /// The old session is gone (its disconnect finished).
    mutating func left() -> Effect? {
        guard case .leaving(let target, let from) = phase else { return nil }
        phase = .connecting(target: target, from: from)
        return .connect(target)
    }

    mutating func connected(peerID: String) {
        if case .connecting(let target, _) = phase, target == peerID { phase = .idle }
    }

    mutating func connectFailed(peerID: String) {
        if case .connecting(let target, let from) = phase, target == peerID { phase = .failed(target: target, from: from) }
    }

    mutating func retry() -> Effect? {
        guard case .failed(let target, let from) = phase else { return nil }
        phase = .connecting(target: target, from: from)
        return .connect(target)
    }

    mutating func returnToPrevious() -> Effect? {
        guard case .failed(_, let from?) = phase else { return nil }
        phase = .connecting(target: from, from: nil)
        return .connect(from)
    }

    mutating func dismiss() { if case .failed = phase { phase = .idle } }
}
