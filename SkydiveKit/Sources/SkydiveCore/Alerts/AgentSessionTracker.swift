import Foundation

/// An event the tracker established: a wait that needs the owner, or a turn
/// that ended. `id` is stable for the whole wait (all its reminders).
public struct AlertEventInfo: Equatable, Sendable {
    public var id: String
    public var kind: AlertKind
    public var key: SessionKey
    /// Opaque, per session, local to this Mac's tracker. Safe to send.
    public var routingID: String
    public var at: Date
    public var hostApp: String?
    /// The tracker's turn counter for the session when this happened.
    public var turnIndex: Int = 0
    public var source: AlertSource { key.source }
}

public enum AlertFact: Equatable, Sendable {
    /// A confirmed wait began: first alert now.
    case opened(AlertEventInfo)
    /// That wait ended (answered anywhere, superseded, cancelled, the turn or session ended).
    case resolved(id: String, key: SessionKey, why: String)
    /// A main turn ended: ready, failed, interrupted, or the opt-in "looks idle" hint.
    case finished(AlertEventInfo)
}

/// Result of confirming a Stop.
public enum StopCheck: Equatable, Sendable {
    case observed(ObservedActivity)
    /// A fresh listing that has listed this session before no longer does (its process ended).
    case missing
    /// The source has no status to check (Codex hooks), or the session was never listed.
    case unverifiable
}

/// What a listing says about a reminder that's due.
public enum WaitVerdict: Equatable, Sendable {
    case stillWaiting
    case ended
    case unverifiable
}

/// Every followed session's state, from hook signals and status listings.
/// A value type driven by the caller's clock: no timers, no I/O.
public struct AgentSessionTracker: Sendable {
    public struct Timing: Sendable {
        /// After a Stop, wait this long for a continuation before checking the status.
        public var stopSettle: TimeInterval = 1.5
        /// Claude's `permission_prompt` notification arrives about 6 s after its prompt:
        /// one that arrives this long after an already-answered wait began repeats it.
        public var hintEcho: ClosedRange<TimeInterval> = 2...10
        /// A `PreToolUse` and a `PermissionRequest` for one question merge within this window.
        public var mergeWindow: TimeInterval = 10
        /// A listing this soon after a wait began may predate the prompt: it can't end the wait.
        public var listingGrace: TimeInterval = 3
        /// A wait nobody answered stops being reminded and is withdrawn after this.
        public var waitExpiry: TimeInterval = 30 * 60
        /// A session silent this long is forgotten.
        public var forgetAfter: TimeInterval = 12 * 3600
        public init() {}
    }

    struct Wait: Equatable, Sendable {
        var id: String
        var kind: AlertKind
        var origins: Set<String>
        var began: Date
        var turnIndex: Int
        /// Already open at baseline: tracked, never announced.
        var silent: Bool
    }

    struct PendingStop: Equatable, Sendable {
        var at: Date
        var turnIndex: Int
        var due: Date
        var checking = false
    }

    struct Track: Equatable, Sendable {
        var key: SessionKey
        var routingID: String
        var hostApp: String?
        var name: String?
        var turnIndex = 0
        var turnID: String?
        var running = false
        var wait: Wait?
        /// The last wait that ended: late reports of it are recognized.
        var lastResolvedBegan: Date?
        var lastResolvedAt: Date?
        var stop: PendingStop?
        var lastFinishedTurn: Int?
        /// The "looks idle" hint has its own slot: it never uses up a turn's real ending.
        var lastIdleHintTurn: Int?
        var lastSignalAt: Date
        var observed: ObservedActivity?
        /// The source's listing has shown this session at least once.
        var listed = false
        /// The latest listing shows it.
        var present = false
        /// For the "looks idle" hint: busy seen in a listing, with no Stop for that turn.
        var busySinceIdle = false
        var stoppedThisTurn = false
    }

    public var timing = Timing()
    private(set) var tracks: [SessionKey: Track] = [:]
    private let makeID: @Sendable () -> String

    public init(timing: Timing = Timing(), makeID: @escaping @Sendable () -> String = { UUID().uuidString }) {
        self.timing = timing
        self.makeID = makeID
    }

    // MARK: Queries

    public var sessions: [SessionKey] { Array(tracks.keys) }
    public func routingID(_ key: SessionKey) -> String? { tracks[key]?.routingID }
    public func key(forRouting routingID: String) -> SessionKey? { tracks.values.first { $0.routingID == routingID }?.key }
    public func hostApp(_ key: SessionKey) -> String? { tracks[key]?.hostApp }
    public func name(_ key: SessionKey) -> String? { tracks[key]?.name }
    public func observed(_ key: SessionKey) -> ObservedActivity? { tracks[key]?.observed }
    /// Sessions seen recently, for the Mac's session picker: key, the source's name, what it's doing.
    public var knownSessions: [(key: SessionKey, name: String?, activity: ObservedActivity?, present: Bool)] {
        tracks.values.sorted { $0.lastSignalAt > $1.lastSignalAt }.map { ($0.key, $0.name, $0.observed, $0.present) }
    }
    public func name(of key: SessionKey) -> String? { tracks[key]?.name }

    /// The source's listing has shown this session before (so its absence means its process ended).
    public func wasListed(_ key: SessionKey) -> Bool { tracks[key]?.listed ?? false }

    /// The open wait with this ID, if it is still open.
    public func openWait(_ id: String) -> (key: SessionKey, kind: AlertKind)? {
        for track in tracks.values { if let wait = track.wait, wait.id == id { return (track.key, wait.kind) } }
        return nil
    }

    public var openWaitIDs: [String] { tracks.values.compactMap { $0.wait?.id } }
    public var hasOpenWaits: Bool { tracks.values.contains { $0.wait != nil } }
    public var hasRunningTurns: Bool { tracks.values.contains { $0.running || $0.stop != nil } }

    /// A finished turn is still the session's latest state: no new turn, wait or Stop since.
    public func isCurrentFinish(_ info: AlertEventInfo) -> Bool {
        guard let track = tracks[info.key] else { return false }
        return track.turnIndex == info.turnIndex && !track.running && track.wait == nil && track.stop == nil
    }

    /// The next time `due(now:)` has something.
    public var nextDeadline: Date? {
        tracks.values.compactMap { track -> Date? in
            guard let stop = track.stop, !stop.checking else { return nil }
            return stop.due
        }.min()
    }

    // MARK: Signals

    public mutating func apply(_ signal: AgentSignal) -> [AlertFact] {
        var track = tracks[signal.session] ?? Track(key: signal.session, routingID: makeID(), lastSignalAt: signal.at)
        defer { tracks[signal.session] = track }
        if let host = signal.hostApp { track.hostApp = host }
        var facts: [AlertFact] = []
        switch signal.event {
        case .turnStarted:
            if let wait = track.wait, signal.at >= wait.began { facts += resolve(&track, at: signal.at, "new work started") }
            // The same prompt reported twice, or a late report of an older one (hooks run concurrently).
            if let id = signal.turn, id == track.turnID { break }
            if signal.at < track.lastSignalAt.addingTimeInterval(-2) { break }
            if let stop = track.stop, signal.at >= stop.at { track.stop = nil }
            track.turnIndex += 1
            track.turnID = signal.turn
            track.running = true
            track.stoppedThisTurn = false
            track.busySinceIdle = false
        case .waitBegan(let kind, let origin):
            facts += begin(&track, kind: kind, origin: origin.rawValue, at: signal.at)
        case .waitHint(let kind):
            if track.wait != nil { break } // the open wait, reported again
            if let began = track.lastResolvedBegan {
                // A late report of a wait that already began (and ended): not a new request.
                if signal.at <= began || timing.hintEcho.contains(signal.at.timeIntervalSince(began)) { break }
            }
            facts += begin(&track, kind: kind, origin: AgentSignal.Origin.notification.rawValue, at: signal.at)
        case .waitResolved:
            if let wait = track.wait, signal.at >= wait.began { facts += resolve(&track, at: signal.at, "answered") }
        case .turnStopped:
            if let stop = track.stop, signal.at <= stop.at { break }
            if let wait = track.wait, signal.at >= wait.began { facts += resolve(&track, at: signal.at, "the turn ended") }
            track.stop = PendingStop(at: signal.at, turnIndex: track.turnIndex, due: signal.at.addingTimeInterval(timing.stopSettle))
            track.running = false
            track.stoppedThisTurn = true
        case .turnFailed:
            if track.wait != nil { facts += resolve(&track, at: signal.at, "the turn failed") }
            track.stop = nil
            track.running = false
            track.stoppedThisTurn = true
            facts += finish(&track, .failed, at: signal.at)
        case .turnInterrupted(let byUser):
            if track.wait != nil { facts += resolve(&track, at: signal.at, byUser ? "declined or stopped" : "interrupted") }
            track.stop = nil
            track.running = false
            track.stoppedThisTurn = true
            // Stopped at the Mac by its owner: a status, never a banner.
            if !byUser { facts += finish(&track, .interrupted, at: signal.at) }
        case .subagentStopped, .sessionStarted:
            break
        case .sessionEnded:
            if track.wait != nil { facts += resolve(&track, at: signal.at, "the session ended") }
            track.stop = nil
            track.running = false
        }
        track.lastSignalAt = max(track.lastSignalAt, signal.at)
        return facts
    }

    private mutating func begin(_ track: inout Track, kind: AlertKind, origin: String, at: Date) -> [AlertFact] {
        var facts: [AlertFact] = []
        if let wait = track.wait {
            if at < wait.began { return [] } // older than the open wait: late
            // A listing or a delayed notification reports the open wait again; so does the
            // other hook of the same request (PreToolUse and PermissionRequest of one question).
            let merges = origin == AgentSignal.Origin.poll.rawValue
                || origin == AgentSignal.Origin.notification.rawValue
                || (!wait.origins.contains(origin) && wait.kind == kind
                    && at.timeIntervalSince(wait.began) <= timing.mergeWindow)
            if merges {
                track.wait?.origins.insert(origin)
                return []
            }
            // A second, distinct request: the first was answered.
            facts += resolve(&track, at: at, "answered (a new request followed)")
        } else if let began = track.lastResolvedBegan, at <= began {
            return [] // predates a wait that already ended
        } else if origin == AgentSignal.Origin.poll.rawValue, let resolved = track.lastResolvedAt,
                  at.timeIntervalSince(resolved) < timing.listingGrace {
            return [] // a listing lagging behind an answer
        }
        if let stop = track.stop, at >= stop.at { track.stop = nil } // the turn went on
        track.running = true
        let wait = Wait(id: makeID(), kind: kind, origins: [origin], began: at, turnIndex: track.turnIndex, silent: false)
        track.wait = wait
        facts.append(.opened(info(track, id: wait.id, kind: kind, at: at)))
        return facts
    }

    private mutating func resolve(_ track: inout Track, at: Date, _ why: String) -> [AlertFact] {
        guard let wait = track.wait else { return [] }
        track.wait = nil
        track.lastResolvedBegan = wait.began
        track.lastResolvedAt = at
        return wait.silent ? [] : [.resolved(id: wait.id, key: track.key, why: why)]
    }

    private mutating func finish(_ track: inout Track, _ kind: AlertKind, at: Date, turn: Int? = nil) -> [AlertFact] {
        let turn = turn ?? track.turnIndex
        guard track.lastFinishedTurn != turn else { return [] } // one ending per turn
        track.lastFinishedTurn = turn
        return [.finished(info(track, id: makeID(), kind: kind, at: at))]
    }

    private func info(_ track: Track, id: String, kind: AlertKind, at: Date) -> AlertEventInfo {
        AlertEventInfo(id: id, kind: kind, key: track.key, routingID: track.routingID, at: at, hostApp: track.hostApp,
                       turnIndex: track.turnIndex)
    }

    // MARK: Ending a turn

    /// Stops whose settle time has passed, now marked as being checked.
    public mutating func dueStops(now: Date) -> [SessionKey] {
        var due: [SessionKey] = []
        for (key, track) in tracks {
            guard let stop = track.stop, !stop.checking, stop.due <= now else { continue }
            tracks[key]?.stop?.checking = true
            due.append(key)
        }
        return due.sorted { $0.id < $1.id }
    }

    /// Decides a Stop: ready only on positive evidence the main turn ended.
    public mutating func confirmStop(_ key: SessionKey, _ check: StopCheck, at: Date) -> [AlertFact] {
        guard var track = tracks[key], let stop = track.stop else { return [] }
        defer { tracks[key] = track }
        track.stop = nil
        switch check {
        case .observed(.idle), .unverifiable:
            // `.unverifiable`: no status to read; the Stop stood for the whole settle time.
            return finish(&track, .ready, at: stop.at, turn: stop.turnIndex)
        case .observed(.busy), .observed(.waiting):
            track.running = true // a hook continued the turn
            return []
        case .observed(.failed):
            return finish(&track, .failed, at: stop.at, turn: stop.turnIndex)
        case .observed(.stopped), .observed(.unknown), .missing:
            return [] // a stopped process proves nothing
        }
    }

    // MARK: Listings

    /// Reconciles with a source's complete listing. `baseline`: record what's
    /// already waiting without announcing it (enrollment, launch).
    public mutating func apply(_ snapshot: SourceSnapshot, baseline: Bool = false) -> [AlertFact] {
        var facts: [AlertFact] = []
        var seen = Set<SessionKey>()
        for observed in snapshot.sessions {
            let key = SessionKey(snapshot.source, observed.id)
            seen.insert(key)
            var track = tracks[key] ?? Track(key: key, routingID: makeID(), lastSignalAt: snapshot.at)
            track.listed = true
            track.present = true
            track.observed = observed.activity
            // A listing taken right after a hook may not show what the hook reported yet.
            let settled = snapshot.at.timeIntervalSince(track.lastSignalAt) >= timing.listingGrace
            if let name = observed.name { track.name = name }
            let graceOver = track.wait.map { snapshot.at.timeIntervalSince($0.began) >= timing.listingGrace } ?? true
            switch observed.activity {
            case .waiting(let kind):
                if baseline {
                    if track.wait == nil {
                        track.wait = Wait(id: makeID(), kind: kind, origins: ["baseline"], began: snapshot.at,
                                          turnIndex: track.turnIndex, silent: true)
                    }
                } else {
                    facts += begin(&track, kind: kind, origin: AgentSignal.Origin.poll.rawValue, at: snapshot.at)
                }
                track.busySinceIdle = true
            case .busy:
                if track.wait != nil, graceOver { facts += resolve(&track, at: snapshot.at, "answered") }
                if let stop = track.stop, snapshot.at.timeIntervalSince(stop.at) > 0.25 { track.stop = nil }
                track.running = true
                track.busySinceIdle = true
            case .idle:
                if track.wait != nil, graceOver { facts += resolve(&track, at: snapshot.at, "answered or cancelled") }
                if track.busySinceIdle, !track.stoppedThisTurn, !baseline, track.stop == nil, settled,
                   track.lastIdleHintTurn != track.turnIndex || track.turnIndex == 0 {
                    track.lastIdleHintTurn = track.turnIndex
                    facts.append(.finished(info(track, id: makeID(), kind: .looksIdle, at: snapshot.at)))
                }
                if track.busySinceIdle || settled { track.busySinceIdle = false }
                if track.stop == nil, settled { track.running = false }
            case .failed, .stopped, .unknown:
                if track.wait != nil, graceOver { facts += resolve(&track, at: snapshot.at, "the session stopped") }
                if settled { track.running = false }
                track.busySinceIdle = false
            }
            tracks[key] = track
        }
        // Listed before, gone now: its process ended.
        for (key, track) in tracks where key.source == snapshot.source && !seen.contains(key) && track.present {
            var gone = track
            if let wait = gone.wait, snapshot.at.timeIntervalSince(wait.began) >= timing.listingGrace {
                facts += resolve(&gone, at: snapshot.at, "the session ended")
            }
            gone.running = false
            gone.observed = nil
            gone.present = false
            tracks[key] = gone
        }
        return facts
    }

    /// Whether a due reminder's wait is still open according to a fresh listing
    /// (applied first with `apply(_:)`). nil listing: the source has none.
    public func verdict(for id: String, listing: SourceSnapshot?, listingFailed: Bool) -> WaitVerdict {
        guard let (key, _) = openWait(id) else { return .ended }
        if listingFailed { return .unverifiable }
        guard let listing else { return .stillWaiting } // hooks only (Codex): no answer reported
        switch listing.activity(of: key.id) {
        case .waiting?: return .stillWaiting
        // Never listed (hooks only): no answer reported, so still waiting. Listed before and gone: ended.
        case nil: return tracks[key]?.listed == true ? .ended : .stillWaiting
        default: return .ended
        }
    }

    // MARK: Housekeeping

    /// Waits past their expiry are withdrawn; long-silent sessions are forgotten.
    public mutating func expire(now: Date) -> [AlertFact] {
        var facts: [AlertFact] = []
        for (key, var track) in tracks {
            if let wait = track.wait, now.timeIntervalSince(wait.began) >= timing.waitExpiry {
                facts += resolve(&track, at: now, "expired")
            }
            if track.wait == nil, track.stop == nil, !track.present,
               now.timeIntervalSince(track.lastSignalAt) >= timing.forgetAfter {
                tracks[key] = nil
                continue
            }
            tracks[key] = track
        }
        return facts
    }

    /// Forget everything for one source (turned off).
    public mutating func drop(_ source: AlertSource) -> [AlertFact] {
        var facts: [AlertFact] = []
        for (key, var track) in tracks where key.source == source {
            facts += resolve(&track, at: track.lastSignalAt, "the source was turned off")
            tracks[key] = nil
        }
        return facts
    }
}
