import CoreGraphics
import Foundation

/// The alpha's Auto pacing (e50c95d), unchanged, so the simulation can put
/// it next to the new one. Not used by the app.
struct AlphaAutoFramePacing {
    enum Activity: String { case interactive, changing, quiet }

    static let interactiveHold: TimeInterval = 1.5
    static let quietAfter: TimeInterval = 3
    static let changingFPS = 15
    static let quietFPS = 5
    static let meaningfulAreaShare = 0.001

    private(set) var activity: Activity = .interactive
    private var lastInputAt: TimeInterval
    private var lastChangeAt: TimeInterval?

    init(now: TimeInterval) { lastInputAt = now }

    static func isMeaningful(dirtyArea: Double, frameArea: Double) -> Bool {
        guard frameArea > 0 else { return true }
        return dirtyArea / frameArea >= meaningfulAreaShare
    }

    func fps(ceiling: Int) -> Int {
        let ceiling = max(ceiling, 1)
        switch activity {
        case .interactive: return ceiling
        case .changing: return min(ceiling, Self.changingFPS)
        case .quiet: return min(ceiling, Self.quietFPS)
        }
    }

    mutating func noteInput(now: TimeInterval) -> Activity? {
        lastInputAt = now
        return set(.interactive)
    }

    mutating func noteChange(now: TimeInterval) -> Activity? {
        lastChangeAt = now
        if let stepped = tick(now: now) { return stepped }
        return activity == .quiet ? set(.changing) : nil
    }

    mutating func tick(now: TimeInterval) -> Activity? {
        switch activity {
        case .interactive:
            guard now - lastInputAt >= Self.interactiveHold else { return nil }
            return set(recentlyChanged(now) ? .changing : .quiet)
        case .changing:
            return recentlyChanged(now) ? nil : set(.quiet)
        case .quiet:
            return nil
        }
    }

    private func recentlyChanged(_ now: TimeInterval) -> Bool {
        now - (lastChangeAt ?? -.infinity) < Self.quietAfter
    }

    private mutating func set(_ next: Activity) -> Activity? {
        guard next != activity else { return nil }
        activity = next
        return next
    }
}

/// SIMULATED, not measured. A scripted screen drawn at 60 Hz, a stand-in for
/// ScreenCaptureKit (a frame only when something changed, no closer together
/// than the stream's minimum frame interval, dirty rectangles as the scenario
/// reports them) and the sender's admission, all on a virtual clock. It runs
/// the same pacing, change detection and admission types the sender uses,
/// with the sender's frame handling around them, so alpha Auto, new Auto and a
/// fixed 60 can be compared on identical input. It says nothing about energy,
/// bitrate or what a real ScreenCaptureKit reports.
struct PacingSimulation {
    enum Mode: String, CaseIterable, Sendable {
        case alphaAuto = "alpha Auto"
        case newAuto = "new Auto"
        case fixed60 = "fixed 60"
    }

    struct Scenario: Sendable {
        var name: String
        var seconds: Double = 32
        /// Steady-state rates are taken from here to `steadyUntil` (the end when nil).
        var steadyFrom: Double = 20
        var steadyUntil: Double?
        var width = 1_512
        var height = 982
        /// The encoder's rate: the default cap, or lower under heat.
        var ceilingFPS = StreamingFPSPolicy.defaultCapFPS
        /// The fixed run's rate: 60, or lower under heat.
        var fixedFPS = 60
        /// Input from the receiver.
        var inputTimes: [Double] = []
        /// Draws display refresh `tick` (at `now`) and returns the rectangles
        /// ScreenCaptureKit would report dirty; empty when nothing changed.
        var step: @Sendable (inout TestPicture, _ now: Double, _ tick: Int) -> [CGRect]
    }

    struct Result: Sendable {
        var mode: Mode
        var captured = 0
        var encoded = 0
        var duplicates = 0
        var meaningful = 0
        var repeating = 0
        var steadyCaptured = 0
        var steadyEncoded = 0
        var steadySeconds = 0.0
        /// Longest wait, in the steady state, between a captured change and
        /// the next frame going out.
        var steadyMaxDelay = 0.0
        var paces: [(at: Double, pace: String)] = []
        /// The last frame sent is the screen as it ended.
        var endsCurrent = false

        var steadyCaptureFPS: Double { Double(steadyCaptured) / steadySeconds }
        var steadyEncodeFPS: Double { Double(steadyEncoded) / steadySeconds }
        var finalPace: String { paces.last?.pace ?? "-" }
    }

    static func run(_ scenario: Scenario, mode: Mode) -> Result {
        var result = Result(mode: mode)
        let steadyUntil = scenario.steadyUntil ?? scenario.seconds
        result.steadySeconds = steadyUntil - scenario.steadyFrom
        func steady(_ t: Double) -> Bool { t >= scenario.steadyFrom && t < steadyUntil }
        var screen = TestPicture(width: scenario.width, height: scenario.height)
        var lastCaptured: TestPicture?
        var reference: TestPicture?
        let frameArea = Double(scenario.width * scenario.height)
        let ceiling = mode == .fixed60 ? scenario.fixedFPS : scenario.ceilingFPS
        var newPacing = AutoFramePacing(now: 0)
        var alphaPacing = AlphaAutoFramePacing(now: 0)
        var classifier = ScreenChangeClassifier()
        var retryAt: Double?
        var lastDelivered = -Double.infinity
        var pendingDirty: [CGRect] = []
        var changed = false
        var nextPing = 2.0
        var inputs = scenario.inputTimes.sorted()[...]
        // A captured change not yet sent: since when.
        var waitingSince: Double?

        func pacedFPS() -> Int {
            switch mode {
            case .fixed60: return ceiling
            case .alphaAuto: return alphaPacing.fps(ceiling: ceiling)
            case .newAuto: return newPacing.fps(ceiling: ceiling)
            }
        }
        func pace() -> String {
            switch mode {
            case .fixed60: return "fixed"
            case .alphaAuto: return "\(alphaPacing.activity.rawValue)@\(pacedFPS())fps"
            case .newAuto: return "\(newPacing.activity.rawValue)@\(pacedFPS())fps"
            }
        }
        var admission = FrameAdmission(fps: pacedFPS())
        result.paces.append((0, pace()))

        func paced(_ changed: Bool, at t: Double) {
            guard changed else { return }
            admission.reconfigure(fps: pacedFPS())
            result.paces.append((t, pace()))
        }
        func captureInterval() -> Double {
            let capture = mode == .newAuto
                ? DisplayCaptureSettings.captureFPS(targetFPS: ceiling, pacedFPS: newPacing.captureFPS)
                : ceiling
            return 1 / Double(2 * capture)
        }
        func encode(_ frame: TestPicture, at t: Double) {
            result.encoded += 1
            if steady(t) {
                result.steadyEncoded += 1
                if let waitingSince { result.steadyMaxDelay = max(result.steadyMaxDelay, t - waitingSince) }
            }
            waitingSince = nil
            reference = frame
            admission.clearHold()
            retryAt = nil
        }
        func offer(_ frame: TestPicture, at t: Double) {
            switch admission.offer(now: t) {
            case .send:
                encode(frame, at: t)
            case .hold(let at):
                if let at { retryAt = at }
            }
        }
        func tickPacing(_ t: Double) {
            switch mode {
            case .fixed60: break
            case .alphaAuto: paced(alphaPacing.tick(now: t) != nil, at: t)
            case .newAuto: paced(newPacing.tick(now: t) != nil, at: t)
            }
        }
        func handle(_ frame: TestPicture, dirty: [CGRect], at t: Double) {
            switch mode {
            case .fixed60:
                break
            case .alphaAuto:
                let area = dirty.reduce(0.0) { $0 + Double($1.width * $1.height) }
                if AlphaAutoFramePacing.isMeaningful(dirtyArea: area, frameArea: frameArea) {
                    paced(alphaPacing.noteChange(now: t) != nil, at: t)
                } else {
                    tickPacing(t)
                }
            case .newAuto:
                // The sender's order: compare with the picture last sent, skip
                // an exact repeat, otherwise let the change steer the pace.
                guard let reference else {
                    result.meaningful += 1
                    paced(newPacing.noteChange(now: t) != nil, at: t)
                    break
                }
                let regions = frame.withPlane { a in
                    reference.withPlane { b in
                        FrameChangeProbe.changedRegions(current: a, reference: b,
                                                        rowStride: FrameChangeProbe.rowStride(height: a.height))
                    }
                }
                if regions == [], TestPicture.identical(frame, reference) {
                    result.duplicates += 1
                    admission.clearHold()
                    retryAt = nil
                    waitingSince = nil
                    tickPacing(t)
                    return
                }
                let verdict = regions.map { classifier.classify($0, frameArea: frameArea, now: t) } ?? .meaningful
                if verdict == .meaningful {
                    result.meaningful += 1
                    paced(newPacing.noteChange(now: t) != nil, at: t)
                } else {
                    result.repeating += 1
                    tickPacing(t)
                }
            }
            if waitingSince == nil { waitingSince = t }
            offer(frame, at: t)
        }

        let ticks = Int((scenario.seconds * 60).rounded())
        for tick in 0..<ticks {
            // Display refreshes land within ±0.5 ms of their slot, as real ones do.
            let t = Double(tick) / 60 + Double((tick * 37) % 11 - 5) * 0.000_1
            while let at = retryAt, at <= t {
                retryAt = nil
                if admission.retryFired(), let frame = lastCaptured { offer(frame, at: at) }
            }
            while nextPing <= t {
                tickPacing(nextPing)
                nextPing += 2
            }
            while let input = inputs.first, input <= t {
                inputs.removeFirst()
                switch mode {
                case .fixed60: break
                case .alphaAuto: paced(alphaPacing.noteInput(now: input) != nil, at: input)
                case .newAuto: paced(newPacing.noteInput(now: input) != nil, at: input)
                }
            }
            let dirty = scenario.step(&screen, t, tick)
            if !dirty.isEmpty {
                changed = true
                pendingDirty += dirty
            }
            // 2 ms of tolerance: a 60 Hz source fills a 60 fps request, as the
            // alpha run's log shows (57.7 captured a second).
            guard changed, t - lastDelivered >= captureInterval() - 0.002 else { continue }
            lastDelivered = t
            changed = false
            result.captured += 1
            if steady(t) { result.steadyCaptured += 1 }
            let frame = screen
            lastCaptured = frame
            let frameDirty = pendingDirty
            pendingDirty = []
            handle(frame, dirty: frameDirty, at: t)
        }
        // Let the trailing edge finish, then check the receiver ended current.
        let end = scenario.seconds
        while let at = retryAt, at <= end + 2 {
            retryAt = nil
            if admission.retryFired(), let frame = lastCaptured { offer(frame, at: at) }
        }
        result.endsCurrent = reference.map { TestPicture.identical($0, screen) } ?? false
        return result
    }
}
