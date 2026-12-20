import Foundation

/// What, besides its duration, ends a keep-awake session. A condition belongs to the session
/// generation that set it (`AvailabilityController.generation`): replacing the session or ending
/// it makes its watcher stale, and only the generation that armed a watcher can end the session.
public enum SessionCondition: Codable, Equatable, Hashable, Sendable {
    /// While one running instance of an app keeps running (not any later instance of the same app).
    case appRunning(RunningAppInstance)
    /// While a browser writes one file in progress, until it completes, is cancelled or stops
    /// making progress (`DownloadWatch.stallLimit`).
    case fileDownloading(DownloadWatch)

    /// "While Xcode Is Running", "While a Download Finishes": the session's own title.
    public var title: String {
        switch self {
        case .appRunning(let app): "While \(app.name) Is Running"
        case .fileDownloading: "While a Download Finishes"
        }
    }

    /// For the paired phone: no file names leave the Mac.
    public var phoneSummary: String {
        switch self {
        case .appRunning(let app): "While \(app.name) is running"
        case .fileDownloading: "While a download finishes"
        }
    }
}

/// One app instance: a process ID is reused after it exits, so the bundle and the launch time
/// must match too.
public struct RunningAppInstance: Codable, Equatable, Hashable, Sendable {
    public var name: String
    public var bundleID: String?
    public var processID: Int32
    public var launchDate: Date?

    public init(name: String, bundleID: String?, processID: Int32, launchDate: Date?) {
        self.name = name
        self.bundleID = bundleID
        self.processID = processID
        self.launchDate = launchDate
    }

    /// Whether `other` (read now for the same process ID) is still this instance.
    public func isSameInstance(as other: RunningAppInstance) -> Bool {
        guard other.processID == processID, other.bundleID == bundleID else { return false }
        guard let launchDate, let otherLaunch = other.launchDate else { return launchDate == nil && other.launchDate == nil }
        return abs(launchDate.timeIntervalSince(otherLaunch)) < 1
    }
}

/// The browsers whose in-progress files Moonlid can follow, by the partial file each writes
/// next to the finished one: Chromium browsers `name.crdownload`, Firefox `name.part`, Safari a
/// `name.download` package. Completion is the partial file giving way to the finished file
/// (`name`); anything else that removes it is a cancellation or failure.
public enum DownloadSource: String, Codable, Hashable, Sendable, CaseIterable {
    case chromium, firefox, safari

    public var partialExtension: String {
        switch self {
        case .chromium: "crdownload"
        case .firefox: "part"
        case .safari: "download"
        }
    }

    public var browsers: String {
        switch self {
        case .chromium: "Chrome, Edge, Brave and other Chromium browsers"
        case .firefox: "Firefox"
        case .safari: "Safari"
        }
    }

    /// The source writing `url`, or nil for a file no supported browser is writing.
    public static func of(_ url: URL) -> DownloadSource? {
        let ext = url.pathExtension.lowercased()
        return allCases.first { $0.partialExtension == ext }
    }

    /// The finished file's name: the partial name without its extension (Chromium's unnamed
    /// "Unconfirmed 123.crdownload" has none until it's renamed, so it can't be predicted).
    public func finishedName(forPartial name: String) -> String? {
        let url = URL(fileURLWithPath: name)
        guard url.pathExtension.lowercased() == partialExtension else { return nil }
        let base = url.deletingPathExtension().lastPathComponent
        if self == .chromium, base.hasPrefix("Unconfirmed ") { return nil }
        return base.isEmpty ? nil : base
    }
}

/// A download in progress, watched by its partial file.
public struct DownloadWatch: Codable, Equatable, Hashable, Sendable {
    /// The longest a download may go without visible progress before the hold ends (tracking
    /// lost or the transfer stalled): never counted as a success.
    public static let defaultStallLimit: TimeInterval = 30 * 60

    public var partialPath: String
    public var finishedName: String?
    public var source: DownloadSource
    public var stallLimit: TimeInterval

    public init(partialPath: String, finishedName: String?, source: DownloadSource,
                stallLimit: TimeInterval = DownloadWatch.defaultStallLimit) {
        self.partialPath = partialPath
        self.finishedName = finishedName
        self.source = source
        self.stallLimit = stallLimit
    }

    /// A watch for `url`, or why it can't be followed (and a timed session is the way instead).
    public static func make(for url: URL) -> Result<DownloadWatch, DownloadWatchRefusal> {
        guard let source = DownloadSource.of(url) else { return .failure(.notInProgress) }
        return .success(DownloadWatch(partialPath: url.path, finishedName: source.finishedName(forPartial: url.lastPathComponent),
                                      source: source))
    }
}

public enum DownloadWatchRefusal: Error, Equatable, Sendable, LocalizedError {
    /// Not a file a supported browser is still writing.
    case notInProgress
    /// The file can't be opened to watch (gone, or no access).
    case unreadable

    public var errorDescription: String? {
        switch self {
        case .notInProgress:
            "Moonlid can follow downloads in progress from Safari (.download), Chrome, Edge and other Chromium browsers (.crdownload) and Firefox (.part). For anything else, start a timed session instead."
        case .unreadable:
            "Moonlid can't watch that file. Choose the download again, or start a timed session instead."
        }
    }
}

/// How a watched download ended, as its watcher saw it.
public enum DownloadOutcome: Equatable, Sendable {
    case finished
    case cancelledOrFailed
    case stalled(TimeInterval)
    case trackingLost

    /// The reason shown when the session ends.
    public var endMessage: String {
        switch self {
        case .finished: "Download finished"
        case .cancelledOrFailed: "Download was cancelled or failed"
        case .stalled(let limit): "Download made no progress for \(Int(limit / 60)) min"
        case .trackingLost: "Lost track of the download"
        }
    }
}

/// Where a session was started, shown only when known.
public enum SessionTrigger: String, Codable, Hashable, Sendable {
    case mac
}

/// "Other Time / Until…": a duration, or a local end time (tomorrow when that time has passed
/// today), checked against `DurationChoice.customRange`.
public enum CustomSessionEnd: Equatable, Sendable {
    case duration(hours: Int, minutes: Int)
    case until(hour: Int, minute: Int)

    public struct Resolved: Equatable, Sendable {
        public var minutes: Int
        public var end: Date
        public var isTomorrow: Bool
    }

    public enum Problem: Error, Equatable, Sendable, LocalizedError {
        case tooShort
        case tooLong
        case invalidTime

        public var errorDescription: String? {
            switch self {
            case .tooShort: "Choose at least 1 minute."
            case .tooLong: "Choose 24 hours or less."
            case .invalidTime: "Choose a valid time."
            }
        }
    }

    /// The session's length in whole minutes and its end, from `now` in `calendar`'s time zone.
    /// An end time already past today (or exactly now) means tomorrow.
    public func resolve(now: Date, calendar: Calendar) -> Result<Resolved, Problem> {
        switch self {
        case .duration(let h, let m):
            guard h >= 0, m >= 0 else { return .failure(.invalidTime) }
            let total = h * 60 + m
            guard total >= DurationChoice.customRange.lowerBound else { return .failure(.tooShort) }
            guard total <= DurationChoice.customRange.upperBound else { return .failure(.tooLong) }
            let end = now.addingTimeInterval(TimeInterval(total * 60))
            return .success(Resolved(minutes: total, end: end, isTomorrow: !calendar.isDate(end, inSameDayAs: now)))
        case .until(let hour, let minute):
            guard (0..<24).contains(hour), (0..<60).contains(minute),
                  var end = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: now) else { return .failure(.invalidTime) }
            if end <= now, let next = calendar.date(byAdding: .day, value: 1, to: end) { end = next }
            // Whole minutes from now, rounded up, so the session never ends early.
            let total = Int((end.timeIntervalSince(now) / 60).rounded(.up))
            guard total >= DurationChoice.customRange.lowerBound else { return .failure(.tooShort) }
            guard total <= DurationChoice.customRange.upperBound else { return .failure(.tooLong) }
            return .success(Resolved(minutes: total, end: now.addingTimeInterval(TimeInterval(total * 60)),
                                     isTomorrow: !calendar.isDate(end, inSameDayAs: now)))
        }
    }
}
