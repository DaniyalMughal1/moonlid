import Combine
import Foundation
import SkydiveCore

/// An input the owner can pick (AirPods normally).
public struct MicInputChoice: Identifiable, Equatable, Sendable {
    public var id: String { uid }
    public var uid: String
    public var name: String
    public var kind: PortKind
}

/// Live microphone streaming from the phone to the Mac's loopback input.
///
/// Starts muted. Each hold-to-talk press or hands-free toggle is an explicit
/// activation with a new generation. Capture stops, buffers empty and an
/// end-of-stream is sent on route loss, calls, backgrounding, Mac lock,
/// disconnect, timeout or revocation; restarting needs another explicit
/// action. Speech is never written to disk or logged.
@MainActor
public final class PhoneMicStreamer: ObservableObject {
    @Published public private(set) var state: PhoneMicState
    @Published public private(set) var route: AudioRouteInfo?
    @Published public private(set) var inputs: [MicInputChoice] = []
    @Published public private(set) var level: Float = 0
    @Published public private(set) var lastProblem: String?
    /// The last press delivered no sound (MicSilenceCheck); the tray offers Try Again.
    @Published public private(set) var silentInput = false

    /// Sends a control message on the paired session.
    public var sendControl: (MicControlMessage) -> Void = { _ in }
    /// Sends one encoded `MicPacket`. Returns false when the send queue is full (the frame is dropped).
    public var sendPacket: (Data) -> Bool = { _ in false }
    /// What the Mac last reported about its side.
    public var macReady: () -> Result<Void, MacMicBlock> = { .failure(.notNegotiated) }
    /// Called before capture starts and after it stops, so the receiver's
    /// own audio session handling (Mac sound playback) can adapt.
    public var sessionWillChange: (_ micActive: Bool) -> Void = { _ in }

    private var policy: PhoneMicPolicy
    private var silenceCheck = MicSilenceCheck()
    private var lastMode: TalkMode = .holdToTalk
    private let defaults: UserDefaults
    private static let selectedKey = "skydive.mic.selectedInputUID"
    #if os(iOS)
    private var capture: MicCaptureEngine?
    private var observers: [NSObjectProtocol] = []
    #endif

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        policy = PhoneMicPolicy(selectedInputUID: defaults.string(forKey: Self.selectedKey))
        state = policy.state
    }

    public var selectedInputUID: String? { policy.selectedInputUID }

    public func select(_ choice: MicInputChoice) {
        policy.selectedInputUID = choice.uid
        defaults.set(choice.uid, forKey: Self.selectedKey)
        if let route { _ = handleRouteChange(route) }
    }

    /// Explicit user action (press, or the hands-free toggle).
    public func start(_ mode: TalkMode) {
        lastProblem = nil
        silentInput = false
        lastMode = mode
        #if os(iOS)
        MicPermission.request { [weak self] granted in
            guard let self else { return }
            guard granted else {
                self.lastProblem = "Microphone access is off for this app in Settings."
                return
            }
            self.startAuthorized(mode)
        }
        #else
        lastProblem = "Live microphone audio needs the iPhone app."
        #endif
    }

    /// Try Again after silence: an explicit tap, so it restarts the same kind of press.
    public func retry() {
        if state.isLive { stop(.userMuted) }
        start(lastMode)
    }

    public func stop(_ reason: PhoneMicStop) {
        silenceCheck.end()
        guard let generation = policy.stop(reason) else {
            state = policy.state
            return
        }
        state = policy.state
        #if os(iOS)
        capture?.stop()
        capture = nil
        #endif
        level = 0
        // End of stream, then the control stop: the Mac silences the feed on
        // either. Both go out before the audio session is torn down:
        // deactivating a Bluetooth (HFP) session can block for over half a
        // second, and the Mac would otherwise end the press on its own timer.
        if let eos = try? MicPacket(endOfStream: true, generation: generation, sequence: UInt32.max, timestamp: 0, payload: Data()).encoded() {
            _ = sendPacket(eos)
        }
        sendControl(.stop(generation: generation, reason: reason))
        #if os(iOS)
        AudioSessionSetup.deactivateMicMode()
        #endif
        sessionWillChange(false)
    }

    /// The Mac reported lock, revocation, or the session dropped.
    public func macStateChanged(locked: Bool, revoked: Bool, connected: Bool) {
        guard state.isLive else { return }
        if !connected { stop(.disconnected) } else if revoked { stop(.revoked) } else if locked { stop(.macLocked) }
    }

    /// Re-reads the inputs (call when the panel opens).
    public func refreshInputs() {
        #if os(iOS)
        inputs = AudioSessionSetup.availableInputs()
        route = AudioSessionSetup.currentRoute()
        #endif
    }

    @discardableResult
    private func handleRouteChange(_ newRoute: AudioRouteInfo) -> Bool {
        route = newRoute
        if policy.routeChanged(newRoute) != nil {
            state = policy.state
            stop(.routeChanged)
            return true
        }
        return false
    }

    #if os(iOS)
    private func startAuthorized(_ mode: TalkMode) {
        sessionWillChange(true)
        let routeNow: AudioRouteInfo
        do {
            routeNow = try AudioSessionSetup.activateMicMode(preferredInputUID: policy.selectedInputUID)
        } catch {
            lastProblem = "Couldn't set up the microphone: \(error.localizedDescription)"
            sessionWillChange(false)
            return
        }
        route = routeNow
        inputs = AudioSessionSetup.availableInputs()
        switch policy.start(mode, route: routeNow, macReady: macReady()) {
        case .failure(let refusal):
            state = policy.state
            lastProblem = Self.describe(refusal)
            AudioSessionSetup.deactivateMicMode()
            sessionWillChange(false)
        case .success(let generation):
            state = policy.state
            let engine = MicCaptureEngine(generation: generation) { [weak self] data, peak in
                Task { @MainActor in
                    guard let self, case .live(_, let live) = self.state, live == generation else { return }
                    self.level = max(peak, self.level * 0.6)
                    self.silenceCheck.observe(peak: peak)
                    _ = self.sendPacket(data)
                }
            }
            do {
                sendControl(.start(generation: generation, mode: mode))
                try engine.start()
                capture = engine
                observe()
                watchForSilence(generation)
            } catch {
                lastProblem = "Microphone failed to start: \(error.localizedDescription)"
                stop(.interruption)
            }
        }
    }

    private func watchForSilence(_ generation: UInt32) {
        silenceCheck.begin(at: Date())
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((MicSilenceCheck.window + 0.2) * 1_000_000_000))
            guard let self, case .live(_, let live) = self.state, live == generation else { return }
            let verdict = self.silenceCheck.verdict(now: Date())
            guard let message = MicSilenceCheck.message(verdict, input: self.route?.inputName) else { return }
            self.silentInput = true
            self.lastProblem = message
        }
    }

    private func observe() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AudioSessionSetup.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            // Read the notification here; only the Bool crosses into the main-actor block.
            let began = AudioSessionSetup.isInterruptionBegan(note)
            MainActor.assumeIsolated {
                if began { self?.stop(.interruption) }
            }
        })
        observers.append(center.addObserver(forName: AudioSessionSetup.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.handleRouteChange(AudioSessionSetup.currentRoute())
            }
        })
        observers.append(center.addObserver(forName: AudioSessionSetup.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop(.backgrounded) }
        })
        observers.append(center.addObserver(forName: AudioSessionSetup.mediaServicesResetNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop(.interruption) }
        })
    }

    private static func describe(_ refusal: PhoneMicPolicy.StartRefusal) -> String {
        switch refusal {
        case .noInputSelected: "Pick a microphone first (your AirPods)."
        case .wrongRoute(let actual): "The selected microphone isn't active (now: \(actual ?? "none")). Not using another one."
        case .alreadyLive: "Already live."
        case .macNotReady(let why): why
        }
    }
    #endif
}
