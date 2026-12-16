import Foundation

/// Small, transport-agnostic gate for automatic connection attempts.
/// `SenderController` remains the session owner; this type only answers
/// whether a discovered logical receiver may start a new attempt.
struct AutoConnectPolicy {
    struct Attempt: Equatable {
        let logicalID: String
        let generation: UInt64
    }

    private(set) var knownIdentifiers: Set<String>
    private(set) var suppressedIdentifiers: Set<String> = []
    private(set) var pairingIdentifiers: Set<String> = []
    private var attempts: [String: UInt64] = [:]
    private var nextGeneration: UInt64 = 0
    /// The Auto-Reconnect preference (Settings toggle). Gates only automatic
    /// attempts — `beginExplicitAttempt`/`beginContinuationAttempt` (manual
    /// Connect/Reconnect, Wake & Connect, settings rebuilds of an owned
    /// session) are unaffected, matching the app-wide manual/automatic split.
    private(set) var autoReconnectEnabled = true

    init(knownIdentifiers: Set<String> = []) {
        self.knownIdentifiers = knownIdentifiers
    }

    mutating func setAutoReconnectEnabled(_ enabled: Bool) {
        autoReconnectEnabled = enabled
    }

    mutating func remember(_ identifiers: Set<String>) {
        knownIdentifiers.formUnion(identifiers)
    }

    /// Forget: never an automatic attempt for these again until a new
    /// pairing and session teach them back. Suppression stays too, so a
    /// discovery already on its way can't beat the Forget.
    mutating func forget(_ identifiers: Set<String>) {
        knownIdentifiers.subtract(identifiers)
        suppressedIdentifiers.formUnion(identifiers)
    }

    /// Manual disconnect lasts for the current availability cycle. The
    /// controller supplies all known route/install aliases for the receiver.
    mutating func suppress(_ identifiers: Set<String>) {
        suppressedIdentifiers.formUnion(identifiers)
    }

    mutating func allowExplicitConnection(_ identifiers: Set<String>) {
        remember(identifiers)
        suppressedIdentifiers.subtract(identifiers)
    }

    /// How long a pairing may hold off automatic connection without reporting
    /// back. Every ceremony ends well inside this (its own timeouts are about a
    /// minute), so only a path that forgot to finish ever reaches it.
    static let pairingSuppressionLimit: TimeInterval = 180
    private var pairingStartedAt: [String: Date] = [:]

    mutating func beginPairing(_ identifiers: Set<String>, now: Date = Date()) {
        pairingIdentifiers.formUnion(identifiers)
        for identifier in identifiers where pairingStartedAt[identifier] == nil {
            pairingStartedAt[identifier] = now
        }
    }

    mutating func finishPairing(_ identifiers: Set<String>) {
        pairingIdentifiers.subtract(identifiers)
        for identifier in identifiers { pairingStartedAt[identifier] = nil }
    }

    /// Pairing suppressions that have lasted `maxAge` or longer.
    func stalePairings(now: Date, maxAge: TimeInterval = pairingSuppressionLimit) -> Set<String> {
        Set(pairingStartedAt.filter { pairingIdentifiers.contains($0.key) && now.timeIntervalSince($0.value) >= maxAge }.keys)
    }

    func isPairing(_ identifiers: Set<String>) -> Bool {
        !pairingIdentifiers.isDisjoint(with: identifiers)
    }

    /// Called after discovery has been stable for the controller's debounce.
    /// Once every alias for a suppressed receiver disappears, its suppression
    /// naturally falls away and a later appearance is a new availability cycle.
    mutating func updateAvailableIdentifiers(_ identifiers: Set<String>) {
        suppressedIdentifiers.formIntersection(identifiers)
    }

    mutating func beginAutomaticAttempt(
        logicalID: String,
        identifiers: Set<String>,
        hasSessionOwner: Bool
    ) -> Attempt? {
        guard autoReconnectEnabled,
              !hasSessionOwner,
              attempts[logicalID] == nil,
              !knownIdentifiers.isDisjoint(with: identifiers),
              pairingIdentifiers.isDisjoint(with: identifiers),
              suppressedIdentifiers.isDisjoint(with: identifiers) else { return nil }
        return beginAttempt(logicalID: logicalID)
    }

    mutating func beginExplicitAttempt(logicalID: String, identifiers: Set<String>) -> Attempt {
        allowExplicitConnection(identifiers)
        attempts.removeValue(forKey: logicalID)
        return beginAttempt(logicalID: logicalID)
    }

    /// An explicit attempt for a logical receiver that another live session
    /// already owns on a different route. The owner decides the outcome
    /// (route migration or ignore), so it must keep its own attempt: taking
    /// its slot would leave it running with every controller callback
    /// ignored, never visible, never failing, and still blocking every later
    /// connect for that device (issue #128). The returned attempt is never
    /// current, so finishing it releases nothing. Suppression is still
    /// cleared: this is an explicit action.
    mutating func beginExplicitAttempt(logicalID: String, identifiers: Set<String>,
                                       besideOwner owner: Attempt?) -> Attempt {
        guard let owner, owner.logicalID == logicalID, isCurrent(owner) else {
            return beginExplicitAttempt(logicalID: logicalID, identifiers: identifiers)
        }
        allowExplicitConnection(identifiers)
        nextGeneration &+= 1
        return Attempt(logicalID: logicalID, generation: nextGeneration)
    }

    /// Rebuilds requested by an already-owned session (wake, settings) do not
    /// change trust or suppression; they only replace attempt ownership.
    mutating func beginContinuationAttempt(logicalID: String) -> Attempt {
        attempts.removeValue(forKey: logicalID)
        return beginAttempt(logicalID: logicalID)
    }

    func isCurrent(_ attempt: Attempt) -> Bool {
        attempts[attempt.logicalID] == attempt.generation
    }

    mutating func finish(_ attempt: Attempt) {
        guard isCurrent(attempt) else { return }
        attempts.removeValue(forKey: attempt.logicalID)
    }

    private mutating func beginAttempt(logicalID: String) -> Attempt {
        nextGeneration &+= 1
        let attempt = Attempt(logicalID: logicalID, generation: nextGeneration)
        attempts[logicalID] = attempt.generation
        return attempt
    }
}
