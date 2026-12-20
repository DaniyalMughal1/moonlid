import Foundation

// Sleep Mac (PROTOCOL.md 6.16b), beside Lock Mac in Session Actions. The
// owner turns it on on the Mac (off by default); a device asks with an
// explicit confirmation; the Mac checks again and answers before it sleeps.
// Pure values, unit-tested on macOS (SleepMacFlowTests).

enum SleepMacWire {
    /// Advertised by Macs that understand the request (an older Mac never gets it).
    static let welcomeFeature = "sleepMac"
    static let request = "sleepMac"          // receiver -> Mac: {req}
    static let result = "sleepMacResult"     // Mac -> receiver: {req, result}
}

/// What the Mac answers to `sleepMac`. `accepted` is sent before the Mac
/// sleeps; `failed` may follow it if macOS then refuses.
enum SleepMacResult: String, Sendable, CaseIterable {
    case accepted
    /// The Mac's owner hasn't turned on Sleep from paired devices.
    case notAllowed
    /// This device doesn't have control of the Mac.
    case control
    /// Moonlid isn't in the Mac's active user session (another user is in front).
    case notConsole
    /// Sleep is turned off on the Mac (closed-lid mode or another app). Moonlid doesn't change it.
    case sleepDisabled
    /// A file transfer is under way.
    case busy
    case failed
}

/// The Mac's side: which answer a request gets. The checks run on the Mac,
/// whatever the device thinks.
enum SleepMacPolicy {
    struct Inputs: Equatable, Sendable {
        var admitted: Bool
        var ownerAllows: Bool
        var controlAllowed: Bool
        var onConsole: Bool
        var sleepDisabled: Bool
        var transfersActive: Bool
    }

    static let allowKey = "sleepMac.allowFromDevices"

    static func ownerAllows(_ defaults: UserDefaults = .standard) -> Bool { defaults.bool(forKey: allowKey) }

    /// nil: no answer at all (the session isn't admitted).
    static func decide(_ i: Inputs) -> SleepMacResult? {
        guard i.admitted else { return nil }
        guard i.ownerAllows else { return .notAllowed }
        guard i.controlAllowed else { return .control }
        guard i.onConsole else { return .notConsole }
        guard !i.sleepDisabled else { return .sleepDisabled }
        guard !i.transfersActive else { return .busy }
        return .accepted
    }

    /// The acceptance goes out this long before the sleep request, so it
    /// reaches the device before the link drops.
    static let acknowledgeLead: TimeInterval = 0.6
}

/// The device's side: confirm, send once, then only the Mac's word counts.
struct SleepMacFlow: Equatable, Sendable {
    enum Outcome: Equatable, Sendable {
        case result(SleepMacResult)
        /// No answer before the link dropped or the timeout: never success.
        case noAnswer
    }

    enum Phase: Equatable, Sendable {
        case idle
        case confirming
        case sending(req: Int)
        case done(Outcome)
    }

    static let timeout: TimeInterval = 8

    private(set) var phase: Phase = .idle
    /// The request the last answer belongs to (a later `failed` may follow `accepted`).
    private var answeredReq: Int?

    var isConfirming: Bool { phase == .confirming }
    var isSending: Bool { if case .sending = phase { true } else { false } }

    /// Sleep Mac was tapped. Nothing is sent yet.
    mutating func begin(canSleep: Bool, controlGranted: Bool) {
        guard canSleep, !isSending else { return }
        answeredReq = nil
        phase = controlGranted ? .confirming : .done(.result(.control))
    }

    mutating func cancel() { if isConfirming { phase = .idle } }

    /// The owner confirmed: the request to send, once.
    mutating func confirm(req: Int) -> Int? {
        guard isConfirming else { return nil }
        phase = .sending(req: req)
        return req
    }

    mutating func received(req: Int, result: SleepMacResult) {
        switch phase {
        case .sending(let pending) where pending == req:
            phase = .done(.result(result))
            answeredReq = req
        case .done(.result(.accepted)) where answeredReq == req && result == .failed:
            phase = .done(.result(.failed))
        default:
            break
        }
    }

    mutating func timedOut(req: Int) {
        if case .sending(let pending) = phase, pending == req { phase = .done(.noAnswer) }
    }

    /// The link dropped while waiting: the Mac didn't say, so it didn't happen as far as we know.
    mutating func connectionLost() {
        if isSending { phase = .done(.noAnswer) }
    }

    mutating func clear() { if !isSending { phase = .idle; answeredReq = nil } }

    static let confirmTitle = "Put the Mac to sleep?"

    static func confirmMessage(macName: String) -> String {
        "\(macName) goes to sleep. The stream ends, and so does any Talk or file transfer from this device. "
            + "It stays asleep until it's woken, by Wake & Connect if that's set up."
    }

    static func text(_ outcome: Outcome) -> String {
        switch outcome {
        case .noAnswer:
            return "The Mac didn't confirm. It may still be awake: check before trying again."
        case .result(let result):
            switch result {
            case .accepted: return "The Mac accepted and is going to sleep."
            case .notAllowed: return "Sleep from this device is off on the Mac. Turn on Allow Paired Devices to Sleep This Mac in Moonlid on the Mac."
            case .control: return "The Mac didn't sleep because this device doesn't have control of it."
            case .notConsole: return "The Mac didn't sleep: another user is using it."
            case .sleepDisabled: return "The Mac didn't sleep: sleep is turned off on it, by closed-lid mode or another app. Moonlid doesn't change that for you."
            case .busy: return "The Mac didn't sleep: a file transfer is under way. Let it finish or cancel it, then try again."
            case .failed: return "macOS didn't put the Mac to sleep."
            }
        }
    }
}
