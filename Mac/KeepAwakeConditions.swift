import AppKit
import Foundation
import SkydiveCore

// Keep-awake sessions that end with something on this Mac: one app instance quitting, or one
// download finishing, being cancelled or stalling. Each watch belongs to the session generation
// that armed it (`AvailabilityController.generation`) and reports with it, so a watcher left over
// from a replaced or ended session can never end the current one.

// MARK: Running apps

enum RunningApps {
    /// The user's running apps (Dock apps), by name, without Moonlid.
    @MainActor
    static func userApps(excluding own: pid_t = getpid()) -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && !$0.isTerminated && $0.processIdentifier != own }
            .sorted { name(of: $0).localizedStandardCompare(name(of: $1)) == .orderedAscending }
    }

    static func name(of app: NSRunningApplication) -> String {
        app.localizedName ?? app.bundleURL?.deletingPathExtension().lastPathComponent ?? "App \(app.processIdentifier)"
    }

    static func instance(of app: NSRunningApplication) -> RunningAppInstance {
        RunningAppInstance(name: name(of: app), bundleID: app.bundleIdentifier, processID: app.processIdentifier,
                           launchDate: app.launchDate)
    }

    /// Whether that very instance still runs (not a later one with a reused process ID).
    static func isRunning(_ instance: RunningAppInstance) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: instance.processID), !app.isTerminated else { return false }
        return instance.isSameInstance(as: Self.instance(of: app))
    }
}

// MARK: Downloads

/// Follows one download by the partial file its browser writes (`DownloadSource`), with no
/// directory listing: an open file descriptor reports the partial file's rename (completion,
/// or Chromium naming an unconfirmed download), removal, and growth. Safari's `.download`
/// package is followed through the largest file inside it, which Safari moves out when done.
/// No growth for `stallLimit` ends it as stalled, never as finished.
@MainActor
final class DownloadFileWatcher {
    private let watch: DownloadWatch
    private let now: () -> Date
    private let onOutcome: (DownloadOutcome) -> Void
    /// The selected item (a file, or Safari's package).
    private var itemFD: Int32 = -1
    /// The file whose bytes grow (the item itself, or the file inside Safari's package).
    private var dataFD: Int32 = -1
    private var sources: [DispatchSourceFileSystemObject] = []
    private var lastSize: Int64 = -1
    private var lastProgress: Date
    private var reported = false

    init(_ watch: DownloadWatch, now: @escaping () -> Date = Date.init,
         onOutcome: @escaping (DownloadOutcome) -> Void) throws(DownloadWatchRefusal) {
        self.watch = watch
        self.now = now
        self.onOutcome = onOutcome
        lastProgress = now()
        itemFD = open(watch.partialPath, O_EVTONLY)
        guard itemFD >= 0 else { throw .unreadable }
        if watch.source == .safari {
            guard let inner = Self.largestFile(inPackage: watch.partialPath) else {
                close(itemFD)
                itemFD = -1
                throw .unreadable
            }
            dataFD = open(inner, O_EVTONLY)
            guard dataFD >= 0 else {
                close(itemFD)
                itemFD = -1
                throw .unreadable
            }
        } else {
            dataFD = itemFD
        }
        lastSize = Self.size(dataFD) ?? -1
        observe(itemFD)
        if dataFD != itemFD { observe(dataFD) }
    }

    /// Why `watch` can't be followed right now, or nil: checked before a session changes.
    nonisolated static func refusal(for watch: DownloadWatch) -> DownloadWatchRefusal? {
        let fd = open(watch.partialPath, O_EVTONLY)
        guard fd >= 0 else { return .unreadable }
        defer { close(fd) }
        if watch.source == .safari, largestFile(inPackage: watch.partialPath) == nil { return .unreadable }
        return outcome(of: fd, item: watch) == nil ? nil : .notInProgress
    }

    /// Polled (and on wake): growth since the last look is progress; too long without any ends it.
    func check() {
        guard !reported else { return }
        guard let size = Self.size(dataFD) else { return finish(.trackingLost) }
        if size != lastSize {
            lastSize = size
            lastProgress = now()
        }
        if let outcome = Self.outcome(of: dataFD, item: watch) { return finish(outcome) }
        if now().timeIntervalSince(lastProgress) >= watch.stallLimit { finish(.stalled(watch.stallLimit)) }
    }

    func cancel() {
        sources.forEach { $0.cancel() }
        sources.removeAll()
        reported = true
    }

    private func observe(_ fd: Int32) {
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.delete, .rename, .revoke, .write, .extend, .attrib, .link], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.event(source.data) }
        }
        sources.append(source)
        source.resume()
        // The descriptors close with the last source, once each.
        if sources.count == 1 {
            let item = itemFD, data = dataFD
            source.setCancelHandler {
                close(item)
                if data != item { close(data) }
            }
        }
    }

    private func event(_ flags: DispatchSource.FileSystemEvent) {
        guard !reported else { return }
        if flags.contains(.revoke) { return finish(.trackingLost) }
        if flags.contains(.write) || flags.contains(.extend) {
            lastProgress = now()
            lastSize = Self.size(dataFD) ?? lastSize
        }
        if flags.contains(.rename) || flags.contains(.delete) || flags.contains(.link) {
            if let outcome = Self.outcome(of: dataFD, item: watch) { finish(outcome) }
        }
    }

    private func finish(_ outcome: DownloadOutcome) {
        guard !reported else { return }
        cancel()
        onOutcome(outcome)
    }

    // MARK: Reading the file

    /// Where the data file stands now: finished (moved to a name no browser writes to, outside
    /// a `.download` package and the Trash), cancelled or failed (removed, or put in the Trash),
    /// or nil while it is still being written.
    nonisolated static func outcome(of fd: Int32, item: DownloadWatch) -> DownloadOutcome? {
        var info = stat()
        guard fstat(fd, &info) == 0 else { return .trackingLost }
        if info.st_nlink == 0 { return .cancelledOrFailed }
        guard let path = path(of: fd) else { return .trackingLost }
        if path.contains("/.Trash/") { return .cancelledOrFailed }
        let url = URL(fileURLWithPath: path)
        if url.pathComponents.contains(where: { $0.lowercased().hasSuffix(".download") }) { return nil }
        if DownloadSource.of(url) != nil { return nil }   // still partial (Chromium names an unconfirmed one)
        return .finished
    }

    nonisolated static func path(of fd: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buffer) == 0 else { return nil }
        return String(cString: buffer)
    }

    nonisolated static func size(_ fd: Int32) -> Int64? {
        var info = stat()
        guard fstat(fd, &info) == 0 else { return nil }
        return Int64(info.st_size)
    }

    /// The download's own data inside a Safari `.download` package: its largest file other
    /// than the package's Info.plist.
    nonisolated static func largestFile(inPackage path: String) -> String? {
        let url = URL(fileURLWithPath: path)
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey], options: []) else { return nil }
        return items
            .filter { $0.lastPathComponent != "Info.plist" && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .max { (($0.fileSizeValue) ?? 0) < (($1.fileSizeValue) ?? 0) }?
            .path
    }
}

private extension URL {
    var fileSizeValue: Int? { try? resourceValues(forKeys: [.fileSizeKey]).fileSize }
}

// MARK: One watcher per session

/// The current session's condition watch. Arming a new one (or none) cancels the last.
@MainActor
final class KeepAwakeConditionWatcher {
    /// (generation, reason): the condition ended the session armed in that generation.
    var onEnded: ((UInt64, String) -> Void)?
    private(set) var armed: (generation: UInt64, condition: SessionCondition)?
    private var appObserver: NSObjectProtocol?
    private var download: DownloadFileWatcher?
    private let now: () -> Date

    init(now: @escaping () -> Date = Date.init) {
        self.now = now
    }

    /// Watches `condition` for the session in `generation`. A download that can't be opened is
    /// refused here (the caller then explains and offers a timed session).
    func arm(_ condition: SessionCondition?, generation: UInt64) throws(DownloadWatchRefusal) {
        if let armed, armed.generation == generation, armed.condition == condition { return }
        cancel()
        guard let condition else { return }
        switch condition {
        case .appRunning(let app):
            armed = (generation, condition)
            appObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                let quit = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                MainActor.assumeIsolated {
                    guard let quit, quit.processIdentifier == app.processID else { return }
                    self?.ended(generation, "\(app.name) quit")
                }
            }
            // Gone already (it quit while the menu was open): end now rather than hold for nothing.
            if !RunningApps.isRunning(app) { ended(generation, "\(app.name) quit") }
        case .fileDownloading(let watch):
            armed = (generation, condition)
            do {
                download = try DownloadFileWatcher(watch, now: now) { [weak self] outcome in
                    self?.ended(generation, outcome.endMessage)
                }
            } catch {
                armed = nil
                throw error
            }
        }
    }

    /// After wake, on the slow tick and after a relaunch: what ended while nothing watched.
    func revalidate() {
        guard let armed else { return }
        switch armed.condition {
        case .appRunning(let app):
            if !RunningApps.isRunning(app) { ended(armed.generation, "\(app.name) quit") }
        case .fileDownloading:
            download?.check()
        }
    }

    func cancel() {
        if let appObserver { NSWorkspace.shared.notificationCenter.removeObserver(appObserver) }
        appObserver = nil
        download?.cancel()
        download = nil
        armed = nil
    }

    private func ended(_ generation: UInt64, _ reason: String) {
        guard armed?.generation == generation else { return }
        cancel()
        onEnded?(generation, reason)
    }
}
