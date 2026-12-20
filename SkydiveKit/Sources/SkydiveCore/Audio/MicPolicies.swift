import Foundation

// MARK: Mac side

/// Why the Mac is not feeding phone audio into the loopback device.
public enum MacMicBlock: Error, Equatable, Sendable {
    case notNegotiated
    /// The owner has not allowed microphone audio from this phone.
    case noConsent
    /// The owner has not yet recorded that Skydive accepts the loopback input (setup step).
    case loopbackNotProven
    case loopbackDeviceMissing
    case macLocked
    /// The Mac's own explanation (another device is talking, the player failed).
    case refused(String)

    public var message: String {
        switch self {
        case .notNegotiated: "This phone's app doesn't support live microphone audio."
        case .noConsent: "Allow microphone audio from this phone on the Mac first."
        case .loopbackNotProven: "Run the virtual microphone check on the Mac first."
        case .loopbackDeviceMissing: "The loopback audio device (BlackHole 2ch) isn't installed or was removed."
        case .macLocked: "The Mac is locked."
        case .refused(let why): why
        }
    }
}

public enum MacMicState: Equatable, Sendable {
    case blocked(MacMicBlock)
    /// Ready; silent until the phone explicitly starts a new generation.
    case idle
    case live(generation: UInt32)
    /// Stopped for a reason; the next start must be a new, explicit activation.
    case silenced(String)

    public var isLive: Bool { if case .live = self { true } else { false } }
}

/// Mac-side gate: which packets reach the loopback device. A watchdog
/// silences the feed when the phone goes quiet, and a generation that was
/// silenced can never resume; only a newer, explicit start can.
public struct MacMicGate: Sendable {
    public static let watchdogTimeout: TimeInterval = 0.6

    public private(set) var state: MacMicState
    private var highestGeneration: UInt32?
    private var lastPacketAt: Date?
    private var liveSince: Date?

    public init(initial block: MacMicBlock? = .notNegotiated) {
        state = block.map { .blocked($0) } ?? .idle
    }

    /// Re-evaluates preconditions (negotiation, consent, proof, device, lock).
    public mutating func update(negotiated: Bool, consent: Bool, proven: Bool, devicePresent: Bool, macLocked: Bool) {
        let block: MacMicBlock? =
            !negotiated ? .notNegotiated :
            !consent ? .noConsent :
            !proven ? .loopbackNotProven :
            !devicePresent ? .loopbackDeviceMissing :
            macLocked ? .macLocked : nil
        if let block {
            state = .blocked(block)
            lastPacketAt = nil
        } else if case .blocked = state {
            state = .idle
        }
    }

    /// Phone asked to start. Accepted only when ready and the generation is new.
    public mutating func start(generation: UInt32, now: Date) -> Bool {
        if case .blocked = state { return false }
        if let highest = highestGeneration, generation <= highest { return false }
        highestGeneration = generation
        state = .live(generation: generation)
        lastPacketAt = now
        liveSince = now
        return true
    }

    /// Whether to play this packet.
    public mutating func accept(_ packet: MicPacket, now: Date) -> Bool {
        guard case .live(let generation) = state, packet.generation == generation else { return false }
        lastPacketAt = now
        if packet.endOfStream {
            state = .silenced("talk ended")
        }
        return true
    }

    public mutating func stop(_ reason: String) {
        if case .blocked = state { return }
        state = .silenced(reason)
        lastPacketAt = nil
    }

    /// Call every ~100 ms. Returns true when the feed was just silenced.
    public mutating func checkWatchdog(now: Date) -> Bool {
        guard case .live = state, let last = lastPacketAt else { return false }
        guard now.timeIntervalSince(last) > Self.watchdogTimeout else { return false }
        state = .silenced("phone audio stopped arriving")
        return true
    }

    /// New connection: forget generations from the old one.
    public mutating func connectionReset() {
        highestGeneration = nil
        lastPacketAt = nil
        if case .blocked = state { return }
        state = .idle
    }
}

// MARK: Phone side

public enum PortKind: String, Codable, Sendable {
    case bluetoothHFP, bluetoothLE, builtInMic, headsetMic, usbAudio, carAudio, other
}

/// The route as AVAudioSession reports it after activation.
public struct AudioRouteInfo: Equatable, Sendable {
    public var inputUID: String?
    public var inputName: String?
    public var inputKind: PortKind?
    public var outputName: String?

    public init(inputUID: String?, inputName: String?, inputKind: PortKind?, outputName: String?) {
        self.inputUID = inputUID
        self.inputName = inputName
        self.inputKind = inputKind
        self.outputName = outputName
    }

    public var summary: String {
        "Mic: \(inputName ?? "none") · Sound: \(outputName ?? "none")"
    }
}

public enum PhoneMicStop: String, Codable, Sendable {
    case userMuted, routeChanged, interruption, backgrounded, macLocked, disconnected, timeout, revoked, wrongRoute, released
    /// One-hold Talk: the Mac ended the press (`talkStatus` says why). Only sent to a Mac that speaks `.focusedTalk`.
    case macStopped

    public var message: String {
        switch self {
        case .userMuted: "Muted"
        case .routeChanged: "The AirPods left this iPhone (taken out, or switched to the Mac). Tap to reconnect the mic."
        case .interruption: "Paused by a call or another app"
        case .backgrounded: "Stopped when the app left the screen"
        case .macLocked: "The Mac is locked"
        case .disconnected: "Connection lost"
        case .timeout: "Stopped after no response from the Mac"
        case .revoked: "The Mac turned off microphone access"
        case .wrongRoute: "The selected microphone isn't active; not using another one"
        case .released: "Muted"
        case .macStopped: "Stopped by the Mac"
        }
    }
}

public enum TalkMode: String, Codable, Sendable { case holdToTalk, handsFree }

public enum PhoneMicState: Equatable, Sendable {
    case muted(PhoneMicStop?)
    case live(TalkMode, generation: UInt32)

    public var isLive: Bool { if case .live = self { true } else { false } }
}

/// Phone-side rules: starts muted, needs an explicit press or toggle each
/// time, refuses to go live on any input other than the one the owner
/// picked (never a silent fallback to the iPhone mic), and stops on route
/// loss, calls, backgrounding, Mac lock, disconnect, timeout or revocation.
public struct PhoneMicPolicy: Sendable {
    public private(set) var state: PhoneMicState = .muted(nil)
    /// The AVAudioSessionPortDescription.uid the owner selected (AirPods normally).
    public var selectedInputUID: String?
    private var nextGeneration: UInt32

    public init(selectedInputUID: String? = nil, seed: UInt32 = UInt32(truncatingIfNeeded: Int(Date().timeIntervalSince1970))) {
        self.selectedInputUID = selectedInputUID
        self.nextGeneration = max(seed, 1)
    }

    public enum StartRefusal: Error, Equatable, Sendable {
        case noInputSelected
        case wrongRoute(actual: String?)
        case alreadyLive
        case macNotReady(String)
    }

    /// Explicit user action. Returns the new generation to send as a start.
    public mutating func start(_ mode: TalkMode, route: AudioRouteInfo, macReady: Result<Void, MacMicBlock>) -> Result<UInt32, StartRefusal> {
        if state.isLive { return .failure(.alreadyLive) }
        guard let selected = selectedInputUID else { return .failure(.noInputSelected) }
        guard route.inputUID == selected else {
            state = .muted(.wrongRoute)
            return .failure(.wrongRoute(actual: route.inputName))
        }
        if case .failure(let block) = macReady { return .failure(.macNotReady(block.message)) }
        let generation = nextGeneration
        nextGeneration &+= 1
        state = .live(mode, generation: generation)
        return .success(generation)
    }

    /// Stops capture. The caller empties buffers and sends end-of-stream.
    @discardableResult
    public mutating func stop(_ reason: PhoneMicStop) -> UInt32? {
        guard case .live(_, let generation) = state else {
            if case .muted(nil) = state, reason != .userMuted, reason != .released { state = .muted(reason) }
            return nil
        }
        state = .muted(reason)
        return generation
    }

    /// The route changed while live: stop unless it's still the selected input.
    public mutating func routeChanged(_ route: AudioRouteInfo) -> UInt32? {
        guard state.isLive, route.inputUID != selectedInputUID else { return nil }
        return stop(.routeChanged)
    }
}

/// macOS tells Bluetooth whenever an app on the Mac starts audio, even audio
/// going only into a loopback device, and AirPods set to connect to the Mac
/// automatically may then leave the iPhone. No public macOS API opts an app
/// out, so the Mac notices it happening and says how to prevent it.
public enum AirPodsHandoff {
    /// How long after live speech a switch is still blamed on it.
    public static let window: TimeInterval = 20

    public static func tookAirPods(defaultOutputIsBluetooth: Bool, micLive: Bool, secondsSinceLive: TimeInterval) -> Bool {
        defaultOutputIsBluetooth && (micLive || secondsSinceLive <= window)
    }

    public static let macMessage = "Your AirPods switched to this Mac during live speech, so the iPhone lost its microphone. To stop this, open your AirPods in System Settings on this Mac and set Connect to This Mac to When Last Connected to This Mac, then reconnect them to the iPhone."
    public static let phoneMessage = "Your AirPods switched to the Mac. On the Mac, set the AirPods' Connect to This Mac to When Last Connected to This Mac, then reconnect them here."
}
