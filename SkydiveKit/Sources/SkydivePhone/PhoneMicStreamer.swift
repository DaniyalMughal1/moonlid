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
    /// Sends one encoded `MicPacket`, from the capture queue (not the main thread). Returns
    /// false when there is no connection or its queue is full (the frame is dropped).
    public var sendFrame: @Sendable (Data) -> Bool = { _ in false }
    /// What the Mac last reported about its side.
    public var macReady: () -> Result<Void, MacMicBlock> = { .failure(.notNegotiated) }
    /// Called before capture starts and after it stops, so the receiver's
    /// own audio session handling (Mac sound playback) can adapt.
    public var sessionWillChange: (_ micActive: Bool) -> Void = { _ in }
    /// Capture is running and the Mac has the start: the press may now ask the
    /// Mac for its focused app (`talkBegin`). Nothing on the Mac happens earlier.
    public var pressStarted: (_ generation: UInt32, _ mode: TalkMode) -> Void = { _, _ in }

    /// The press in progress, from touch-down (before permission), shared by every surface.
    public private(set) var press = TalkPressGate()

    private var policy: PhoneMicPolicy
    private var silenceCheck = MicSilenceCheck()
    /// The kind of the last press (Try Again restarts only a hands-free one).
    public private(set) var lastMode: TalkMode = .holdToTalk
    private let defaults: UserDefaults
    private static let selectedKey = "skydive.mic.selectedInputUID"
    /// After a release (or Mute), capture runs this much longer: the microphone's last
    /// buffer still holds the end of the last word.
    static let releaseTail: TimeInterval = 0.12
    /// The press whose packets go out: while it is live, and while it finishes after a release.
    private var sending: (generation: UInt32, gate: MicSendGate)?
    /// The last press's counts stay readable after it ends, for its log line.
    private var lastGate: MicSendGate?
    #if os(iOS)
    private var capture: MicCaptureEngine?
    /// A released press still capturing its tail, then sending what's left.
    private struct Finishing {
        let generation: UInt32
        let reason: PhoneMicStop
        let engine: MicCaptureEngine
        let timer: DispatchWorkItem
        /// Capture has stopped; the last frames are on their way out.
        var flushing = false
    }
    /// Set from the release until the press has ended on the wire.
    private var finishing: Finishing?
    /// Presses that wait for `finishing` to be on the wire before they start.
    private var afterFinish: [() -> Void] = []
    private var observers: [NSObjectProtocol] = []
    #endif

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        policy = PhoneMicPolicy(selectedInputUID: defaults.string(forKey: Self.selectedKey))
        state = policy.state
    }

    public var selectedInputUID: String? { policy.selectedInputUID }

    /// Frames of the current (or last) press sent, and refused because the connection's
    /// queue was full.
    public var sendCounts: (sent: Int, refused: Int) { lastGate?.counts ?? (0, 0) }

    public func select(_ choice: MicInputChoice) {
        policy.selectedInputUID = choice.uid
        defaults.set(choice.uid, forKey: Self.selectedKey)
        if let route { _ = handleRouteChange(route) }
    }

    /// Explicit user action (press, or the hands-free toggle). Returns the
    /// press's token at once; pass it to `release` when the finger lifts. nil
    /// while another press is pending or live.
    @discardableResult
    public func start(_ mode: TalkMode) -> TalkPressGate.Token? {
        guard let token = press.begin(mode) else { return nil }
        lastProblem = nil
        silentInput = false
        lastMode = mode
        #if os(iOS)
        MicPermission.request { [weak self] granted in
            guard let self, self.press.mayStart(token) else { return }   // released meanwhile: nothing starts
            guard granted else {
                self.press.failed(token)
                self.lastProblem = "Microphone access is off for this app in Settings."
                return
            }
            self.startAuthorized(mode, token: token)
        }
        #else
        press.failed(token)
        lastProblem = "Live microphone audio needs the iPhone app."
        #endif
        return token
    }

    /// The finger lifted. Ends this press only: before capture started it
    /// cancels it, and an older press's release never ends a newer one.
    public func release(_ token: TalkPressGate.Token?) {
        guard let token else { return }
        switch press.release(token) {
        case .stopLive: stopCapture(.released)
        case .cancelledBeforeStart, .ignore: break
        }
    }

    /// Try Again after a silent held press: a tap can't be a held press (nothing would lift
    /// it), so it only asks for a new hold. Hands-free restarts go through the host's
    /// `pressDown`, like any other press.
    public func askForNewHold() {
        silentInput = false
        lastProblem = "Nothing was heard. Hold the mic to try again."
    }

    public func stop(_ reason: PhoneMicStop) {
        _ = press.endAny()
        stopCapture(reason)
    }

    private func stopCapture(_ reason: PhoneMicStop) {
        silenceCheck.end()
        guard let generation = policy.stop(reason) else {
            state = policy.state
            return
        }
        state = policy.state
        level = 0
        #if os(iOS)
        let engine = capture
        capture = nil
        if let engine, reason == .released || reason == .userMuted {
            // The end of the last word is still in the microphone's buffer: capture a
            // moment longer, then send everything, then end the press on the wire.
            let timer = DispatchWorkItem { [weak self] in self?.finishNow() }
            finishing = Finishing(generation: generation, reason: reason, engine: engine, timer: timer)
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.releaseTail, execute: timer)
            return
        }
        // Anything else (a call, route loss, disconnect, backgrounding): stop at once.
        engine?.stop()
        #endif
        endOnWire(generation: generation, reason: reason, keepSession: false)
    }

    /// The press's last packets are out: end it on the wire, then give the audio session back
    /// (`keepSession`: a press waiting to start takes it over instead).
    private func endOnWire(generation: UInt32, reason: PhoneMicStop, keepSession: Bool) {
        // End of stream, then the control stop: the Mac silences the feed on
        // either. Both go out before the audio session is torn down:
        // deactivating a Bluetooth (HFP) session can block for over half a
        // second, and the Mac would otherwise end the press on its own timer.
        // The end of stream goes through the press's gate: after its last frame, and
        // nothing of this press after it.
        let eos = try? MicPacket(endOfStream: true, generation: generation, sequence: UInt32.max, timestamp: 0, payload: Data()).encoded()
        if let current = sending, current.generation == generation {
            current.gate.close(last: eos)
            sending = nil
        } else if let eos {
            _ = sendFrame(eos)
        }
        sendControl(.stop(generation: generation, reason: reason))
        guard !keepSession else { return }
        #if os(iOS)
        AudioSessionSetup.deactivateMicMode()
        #endif
        sessionWillChange(false)
    }

    #if os(iOS)
    /// Ends a finishing press now: capture stops, the frames still queued (and the last
    /// partial one) are sent, then end-of-stream and stop. Presses waiting on it start after.
    private func finishNow() {
        guard let f = finishing, !f.flushing else { return }
        finishing?.flushing = true
        f.timer.cancel()
        let generation = f.generation, reason = f.reason
        f.engine.finish { [weak self] in
            guard let self else { return }
            self.finishing = nil
            let waiting = self.afterFinish
            self.afterFinish = []
            self.endOnWire(generation: generation, reason: reason, keepSession: !waiting.isEmpty)
            waiting.forEach { $0() }
        }
    }
    #endif

    /// One-hold Talk: the Mac ended this press (blocked, or the app changed).
    /// Shows its reason; a newer press is left alone.
    public func macEndedPress(generation: UInt32, detail: String) {
        guard case .live(_, let live) = state, live == generation else { return }
        stop(.macStopped)
        lastProblem = detail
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
    private func startAuthorized(_ mode: TalkMode, token: TalkPressGate.Token) {
        if finishing != nil {
            // The last press is still sending its end: this one starts right after it,
            // so the Mac never sees the new start before the old stop.
            afterFinish.append { [weak self] in self?.startAuthorized(mode, token: token) }
            finishNow()
            return
        }
        sessionWillChange(true)
        let routeNow: AudioRouteInfo
        do {
            routeNow = try AudioSessionSetup.activateMicMode(preferredInputUID: policy.selectedInputUID)
        } catch {
            press.failed(token)
            lastProblem = "Couldn't set up the microphone: \(error.localizedDescription)"
            // Part of the setup may have happened (the category, say): put playback back.
            AudioSessionSetup.deactivateMicMode()
            sessionWillChange(false)
            return
        }
        // The audio session can take a moment (Bluetooth): the finger may have lifted.
        guard press.mayStart(token) else {
            AudioSessionSetup.deactivateMicMode()
            sessionWillChange(false)
            return
        }
        route = routeNow
        inputs = AudioSessionSetup.availableInputs()
        switch policy.start(mode, route: routeNow, macReady: macReady()) {
        case .failure(let refusal):
            press.failed(token)
            state = policy.state
            lastProblem = Self.describe(refusal)
            AudioSessionSetup.deactivateMicMode()
            sessionWillChange(false)
        case .success(let generation):
            state = policy.state
            let gate = MicSendGate(send: sendFrame)
            sending = (generation, gate)
            lastGate = gate
            let engine = MicCaptureEngine(generation: generation, gate: gate) { [weak self] peak in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, case .live(_, let live) = self.state, live == generation else { return }
                        self.level = max(peak, self.level * 0.25)
                        self.silenceCheck.observe(peak: peak)
                    }
                }
            }
            do {
                // The engine first: the Mac hears of a press (and may press an
                // app's shortcut) only once this phone is really capturing.
                // Frames wait in the gate until the start is on the wire.
                try engine.start()
                capture = engine
                press.started(token)
                sendControl(.start(generation: generation, mode: mode))
                gate.open()
                pressStarted(generation, mode)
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
