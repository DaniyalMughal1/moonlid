import Foundation

/// A user-level setting this app may change and must put back.
public enum OwnedChangeKind: String, Codable, Sendable, CaseIterable {
    case displayBrightness
    case keyboardBacklight
    case defaultInputDevice
}

public enum OwnedValue: Codable, Equatable, Sendable, CustomStringConvertible {
    case level(Float)
    case deviceUID(String)

    public var description: String {
        switch self {
        case .level(let v): String(format: "%.3f", v)
        case .deviceUID(let uid): uid
        }
    }

    /// Brightness reads back with small float noise.
    public func matches(_ other: OwnedValue, tolerance: Float = 0.01) -> Bool {
        switch (self, other) {
        case (.level(let a), .level(let b)): abs(a - b) <= tolerance
        case (.deviceUID(let a), .deviceUID(let b)): a == b
        default: false
        }
    }
}

/// One journaled change. Written before the side effect, updated after a
/// verifying read, removed only after a verified restore.
public struct OwnedChange: Codable, Equatable, Identifiable, Sendable {
    public enum Phase: Codable, Equatable, Sendable {
        /// Written before the change; the change may or may not have happened.
        case intended
        /// The change was made and read back.
        case applied
        /// A restore was attempted and refused or did not read back.
        case restoreFailed(String)
    }

    public var id: UUID
    public var kind: OwnedChangeKind
    /// Which device: display ID, keyboard ID, or "system-default-input".
    public var deviceIdentity: String
    public var original: OwnedValue
    public var target: OwnedValue
    public var sessionID: UUID
    public var bootSessionID: String
    public var createdAt: Date
    public var phase: Phase

    public init(id: UUID = UUID(), kind: OwnedChangeKind, deviceIdentity: String, original: OwnedValue, target: OwnedValue,
                sessionID: UUID, bootSessionID: String, createdAt: Date, phase: Phase = .intended) {
        self.id = id
        self.kind = kind
        self.deviceIdentity = deviceIdentity
        self.original = original
        self.target = target
        self.sessionID = sessionID
        self.bootSessionID = bootSessionID
        self.createdAt = createdAt
        self.phase = phase
    }
}

/// What to do with a journal entry given the value read now.
public enum ReconcileDecision: Equatable, Sendable {
    /// The value is still ours: write `original` back.
    case restore(OwnedValue)
    /// Nothing to do; remove the entry. The string says why (logged, no content).
    case drop(String)
    /// Leave the entry; try again later (e.g. lid closed, device absent).
    case keep(String)
}

public enum Reconciler {
    /// Pure decision for one entry. `current` nil = could not read.
    /// `lidClosed` keeps built-in brightness restores pending until the lid opens.
    public static func decide(_ entry: OwnedChange, current: OwnedValue?, lidClosed: Bool) -> ReconcileDecision {
        let builtInBacklight = entry.kind == .displayBrightness || entry.kind == .keyboardBacklight
        if builtInBacklight && lidClosed {
            return .keep("lid closed; restoring when it opens")
        }
        guard let current else {
            return .keep("value unreadable now")
        }
        if current.matches(entry.target) {
            // Still exactly what we set (or, for `intended`, the write landed
            // before we could record it): ours to restore.
            return .restore(entry.original)
        }
        if current.matches(entry.original) {
            return .drop("already back to the original value")
        }
        // Someone (the owner, another app, macOS) changed it since: the newer value wins.
        return .drop("changed since; leaving the newer value")
    }
}

/// File-backed journal (JSON, written atomically, owner-only permissions).
/// Main-actor confined: every mutation is a read-modify-write of the file.
@MainActor
public final class OwnedChangeJournal {
    public let fileURL: URL
    public private(set) var entries: [OwnedChange] = []
    public private(set) var loadError: String?

    public init(fileURL: URL) {
        self.fileURL = fileURL
        reload()
    }

    public nonisolated static func defaultURL(appSupportFolder: String = "SkydiveRemote") -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent(appSupportFolder, isDirectory: true).appendingPathComponent("owned-changes.json")
    }

    public func reload() {
        loadError = nil
        guard let data = try? Data(contentsOf: fileURL) else {
            entries = []
            return
        }
        do {
            entries = try JSONDecoder.journal.decode([OwnedChange].self, from: data)
        } catch {
            // Keep the unreadable file aside for local review rather than lose it.
            let aside = fileURL.appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970))")
            try? FileManager.default.moveItem(at: fileURL, to: aside)
            loadError = "journal unreadable; kept at \(aside.lastPathComponent)"
            entries = []
        }
    }

    public func outstanding(_ kind: OwnedChangeKind? = nil) -> [OwnedChange] {
        entries.filter { kind == nil || $0.kind == kind }
    }

    /// Records the intent before the side effect. Throws if it can't be persisted:
    /// callers must not make the change then.
    @discardableResult
    public func recordIntent(_ change: OwnedChange) throws -> UUID {
        var next = entries
        // One live entry per device: an older one for the same device keeps the original.
        if let existing = next.firstIndex(where: { $0.kind == change.kind && $0.deviceIdentity == change.deviceIdentity }) {
            var merged = next[existing]
            merged.target = change.target
            merged.phase = .intended
            merged.sessionID = change.sessionID
            next[existing] = merged
            try write(next)
            return merged.id
        }
        next.append(change)
        try write(next)
        return change.id
    }

    public func markApplied(_ id: UUID) throws {
        try update(id) { $0.phase = .applied }
    }

    public func markRestoreFailed(_ id: UUID, reason: String) throws {
        try update(id) { $0.phase = .restoreFailed(reason) }
    }

    /// Removes an entry after a verified restore, or a decision to drop it.
    public func remove(_ id: UUID) throws {
        try write(entries.filter { $0.id != id })
    }

    private func update(_ id: UUID, _ body: (inout OwnedChange) -> Void) throws {
        var next = entries
        guard let index = next.firstIndex(where: { $0.id == id }) else { return }
        body(&next[index])
        try write(next)
    }

    private func write(_ next: [OwnedChange]) throws {
        let folder = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        if next.isEmpty {
            if FileManager.default.fileExists(atPath: fileURL.path) { try FileManager.default.removeItem(at: fileURL) }
        } else {
            let data = try JSONEncoder.journal.encode(next)
            try data.write(to: fileURL, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        }
        entries = next
    }
}

extension JSONEncoder {
    static var journal: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}

extension JSONDecoder {
    static var journal: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
