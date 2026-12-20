// The independent recovery agent: a small user-level process the Mac app
// can register as a login item (SMAppService agent) with the owner's
// approval. It has no network listener, no command interface and no
// stored password. It reads the app's heartbeat and change journal, and:
//
// - when the app has crashed or hung past its grace period, puts back the
//   brightness and default input the app journaled (brightness once the lid
//   is open);
// - when the app is running but has left a timed hold active well past its
//   deadline, or ignored a safety stop, asks it to re-check, and ends the
//   app process if it doesn't (that releases its keep-awake hold);
// - when the app is gone and left SleepDisabled on, says so once. It cannot
//   turn sleep back on: that needs the owner's administrator password;
// - when the app crashed and the owner has Start at Login on, opens it again
//   in the background (a few times an hour at most), so the phone can reconnect.
//
// A healthy app with an indefinite hold is never touched.

import AppKit
import Darwin
import Foundation
import os
import SkydiveCore

extension SkydiveLog {
    public static let recovery = Logger(subsystem: "SkydiveRemote", category: "recovery")
}

/// Where the app and the agent meet: ~/Library/Application Support/SkydiveRemote.
public struct RecoveryPaths: Sendable {
    public var directory: URL
    public var journal: URL { directory.appendingPathComponent("owned-changes.json") }
    public var heartbeat: URL { directory.appendingPathComponent("host-heartbeat.json") }
    public var agentStatus: URL { directory.appendingPathComponent("recovery-agent.json") }

    public init(directory: URL) { self.directory = directory }

    public static var standard: RecoveryPaths {
        RecoveryPaths(directory: OwnedChangeJournal.defaultURL().deletingLastPathComponent())
    }
}

// MARK: Reading the system

public enum SleepSetting {
    /// `pmset -g` SleepDisabled. nil when pmset can't be read.
    public static func disabled() -> Bool? {
        let pmset = Process()
        pmset.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        pmset.arguments = ["-g"]
        let pipe = Pipe()
        pmset.standardOutput = pipe
        pmset.standardError = FileHandle.nullDevice
        guard (try? pmset.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        pmset.waitUntilExit()
        guard pmset.terminationStatus == 0 else { return nil }
        return parse(String(decoding: data, as: UTF8.self))
    }

    /// No SleepDisabled line means the default (sleep allowed).
    public static func parse(_ pmsetOutput: String) -> Bool {
        guard let line = pmsetOutput.split(separator: "\n").first(where: { $0.contains("SleepDisabled") }) else { return false }
        return line.split(whereSeparator: { $0 == " " || $0 == "\t" }).last == "1"
    }
}

public enum HostProcess {
    /// The executable path of a running process, or nil if it isn't running (or isn't ours to see).
    public static func executablePath(pid: Int32) -> String? {
        guard pid > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Alive and, when the heartbeat names its executable, really that executable
    /// (so a reused process ID is never mistaken for the app, or ended).
    public static func isHost(pid: Int32, expectedPath: String?) -> Bool {
        guard pid > 0, kill(pid, 0) == 0 || errno == EPERM else { return false }
        guard let expectedPath else { return true }
        guard let path = executablePath(pid: pid) else { return false }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            == URL(fileURLWithPath: expectedPath).resolvingSymlinksInPath().path
    }
}

public enum HeartbeatFile {
    public static func read(_ url: URL) -> HostHeartbeat? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(HostHeartbeat.self, from: data)
    }
}

// MARK: Restoring

/// Puts back what the journal says this app still owes: the default input
/// at once, brightness only with the lid open and the built-in panel online.
/// Shared by the agent and `skydive-check recover --apply`.
@MainActor
public final class RecoveryRunner {
    public struct Report: Sendable, Equatable {
        public var lines: [String]
        public var remaining: Int
    }

    private let journal: OwnedChangeJournal
    private var blackout: PanelBlackoutController?
    public private(set) var isRunning = false

    public init(journal: OwnedChangeJournal) {
        self.journal = journal
    }

    public func run(reason: String, completion: @escaping @MainActor (Report) -> Void) {
        guard !isRunning else { return }
        isRunning = true
        journal.reload()
        var lines: [String] = []
        if let problem = journal.loadError { lines.append("Journal: \(problem)") }

        if !journal.outstanding(.defaultInputDevice).isEmpty {
            let pending = DefaultInputSwitcher(journal: journal).restore()
            lines.append(contentsOf: pending.isEmpty ? ["Default input: put back"] : pending.map(\.message))
        }

        let backlight = journal.outstanding(.displayBrightness).count + journal.outstanding(.keyboardBacklight).count
        guard backlight > 0 else {
            finish(lines, completion)
            return
        }
        if LidMonitor.readClamshellClosed() != false {
            lines.append("Brightness: waiting for the lid to open")
            finish(lines, completion)
            return
        }
        let controller = PanelBlackoutController(
            devices: [BuiltInDisplayBacklight(), BuiltInKeyboardBacklight()], journal: journal,
            bootSessionID: BootSession.current,
            delay: { seconds, work in
                DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { MainActor.assumeIsolated { work() } }
            })
        blackout = controller
        controller.restoreAll(reason: reason, addressable: DisplayPower.builtInDisplayIDIfOnline() != nil)
        // Long enough for the read-back and its one retry.
        let settle = controller.recheckDelay * 2 + 0.5
        DispatchQueue.main.asyncAfter(deadline: .now() + settle) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                for (kind, status) in controller.status.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
                    lines.append("\(kind.rawValue): \(status.message)")
                }
                self.blackout = nil
                self.finish(lines, completion)
            }
        }
    }

    private func finish(_ lines: [String], _ completion: @MainActor (Report) -> Void) {
        journal.reload()
        isRunning = false
        completion(Report(lines: lines, remaining: journal.outstanding().count))
    }
}

// MARK: The agent

/// What the agent last saw and did, for the app's Settings.
public struct RecoveryAgentStatus: Codable, Equatable, Sendable {
    public var pid: Int32
    public var startedAt: Date
    public var checkedAt: Date
    public var hostState: String
    public var remainingChanges: Int
    public var lastAction: String?
    public var lastActionAt: Date?

    public static func read(_ url: URL) -> RecoveryAgentStatus? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(RecoveryAgentStatus.self, from: data)
    }
}

@MainActor
public final class RecoveryAgent {
    /// Posted (distributed) to ask the running app to re-check its deadline and
    /// safety rules. It can only make the app re-evaluate; it can't start or extend anything.
    public static let recheckNotification = Notification.Name("SkydiveRemote.recovery.recheck")
    public static let checkInterval: TimeInterval = 5

    public let paths: RecoveryPaths
    private let journal: OwnedChangeJournal
    private let runner: RecoveryRunner
    private var policy = RecoveryAgentPolicy()
    private var timer: Timer?
    private var status: RecoveryAgentStatus
    private var lastWrittenStatus: RecoveryAgentStatus?
    /// For tests and `--once`: prints each decision.
    public var echo: ((String) -> Void)?

    public init(paths: RecoveryPaths = .standard) {
        self.paths = paths
        try? FileManager.default.createDirectory(at: paths.directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        journal = OwnedChangeJournal(fileURL: paths.journal)
        runner = RecoveryRunner(journal: journal)
        let now = Date()
        status = RecoveryAgentStatus(pid: ProcessInfo.processInfo.processIdentifier, startedAt: now, checkedAt: now,
                                     hostState: "starting", remainingChanges: 0)
    }

    public func start() {
        SkydiveLog.recovery.info("recovery agent started, watching \(self.paths.directory.path, privacy: .public)")
        check()
        timer = Timer.scheduledTimer(withTimeInterval: Self.checkInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
    }

    /// One check. `completion` runs after any restore it started has finished.
    public func check(completion: (@MainActor () -> Void)? = nil) {
        journal.reload()
        let beat = HeartbeatFile.read(paths.heartbeat)
        let now = Date(), boot = BootSession.current()
        let alive = beat.map { HostProcess.isHost(pid: $0.pid, expectedPath: $0.hostPath) } ?? false
        // `pmset` only when the answer matters: not every 5 s while the host is fine.
        let needsSleep = RecoveryAgentPolicy.needsSleepReading(beat, now: now, currentBoot: boot, hostAlive: alive)
        let observation = RecoveryAgentObservation(
            beat: beat, now: now, currentBoot: boot,
            hostProcessAlive: alive,
            outstandingChanges: journal.outstanding().count,
            power: PowerSources.snapshot(),
            sleepDisabled: needsSleep ? SleepSetting.disabled() : nil)
        let actions = policy.check(observation)
        status.checkedAt = observation.now
        status.hostState = Self.describe(policy.health)
        status.remainingChanges = observation.outstandingChanges
        var restoring = false
        // A relaunch waits for this check's restore: the new instance starts from a clean journal.
        let relaunchPath = actions.lazy.compactMap { action -> String? in
            if case .relaunchHost(let path) = action { path } else { nil }
        }.first
        for action in actions {
            switch action {
            case .recover:
                restoring = true
                note("host \(status.hostState); putting back \(observation.outstandingChanges) journaled change(s)")
                runner.run(reason: "recovery agent") { [weak self] report in
                    guard let self else { return }
                    self.status.remainingChanges = report.remaining
                    self.note(report.lines.isEmpty ? "nothing to restore" : report.lines.joined(separator: "; "))
                    if let relaunchPath { self.relaunch(relaunchPath) }
                    self.writeStatus()
                    completion?()
                }
            case .relaunchHost(let path):
                if !actions.contains(.recover) { relaunch(path) }
            case .requestRecheck(let reason):
                note("asking the app to end its hold: \(reason)")
                DistributedNotificationCenter.default().postNotificationName(
                    Self.recheckNotification, object: nil, userInfo: ["reason": reason.description], deliverImmediately: true)
            case .terminateHost(let pid, let reason):
                // Re-verify right before acting: never signal a process that isn't the app.
                guard let beat, beat.pid == pid, HostProcess.isHost(pid: pid, expectedPath: beat.hostPath),
                      beat.hostPath != nil else {
                    note("not ending process \(pid): it isn't verifiably the app")
                    continue
                }
                note("the app ignored the request (\(reason)); ending it so its hold is released")
                kill(pid, SIGTERM)
            case .noticeSleepStillDisabled:
                note("the app is gone and sleep is still turned off")
                Self.showSleepNotice()
            }
        }
        writeStatus()
        if !restoring { completion?() }
    }

    /// Opens the app that crashed, in the background. Not if that app (or another copy of it)
    /// is already running, or if the executable no longer belongs to an app on disk.
    private func relaunch(_ executablePath: String) {
        let executable = URL(fileURLWithPath: executablePath).standardizedFileURL
        let bundleURL = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard bundleURL.pathExtension == "app", let bundle = Bundle(url: bundleURL),
              bundle.executableURL?.standardizedFileURL == executable, let bundleID = bundle.bundleIdentifier else {
            note("not opening the app again: \(executablePath) is no longer an app")
            return
        }
        guard NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).allSatisfy(\.isTerminated) else {
            note("the app is already running again")
            return
        }
        note("the app stopped unexpectedly; opening it again")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: bundleURL, configuration: configuration) { [weak self] _, error in
            guard let reason = error?.localizedDescription else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.note("couldn't open the app again: \(reason)") } }
        }
    }

    private func note(_ message: String) {
        status.lastAction = message
        status.lastActionAt = Date()
        SkydiveLog.recovery.notice("\(message, privacy: .public)")
        echo?(message)
    }

    /// Written when something changes, and at least once a minute so the app can tell the agent is alive.
    private func writeStatus() {
        if let last = lastWrittenStatus, last.hostState == status.hostState, last.lastAction == status.lastAction,
           last.remainingChanges == status.remainingChanges, status.checkedAt.timeIntervalSince(last.checkedAt) < 60 {
            return
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(status) else { return }
        try? data.write(to: paths.agentStatus, options: .atomic)
        lastWrittenStatus = status
    }

    static func describe(_ health: HostHealth) -> String {
        switch health {
        case .healthy: "running"
        case .restartGrace(let until): "not responding (waiting until \(until.formatted(date: .omitted, time: .standard)))"
        case .failed: "stopped unexpectedly"
        case .staleBoot: "from before the last restart"
        case .idle: "not running"
        }
    }

    /// A plain system notice (no notification permission needed). Non-blocking.
    static func showSleepNotice() {
        let title = "Moonlid stopped with sleep turned off" as CFString
        let message = """
        Your Mac won't sleep, even with the lid closed, until sleep is turned back on. \
        Open Moonlid ▸ Settings ▸ System ▸ Turn Sleep Back On…, or run this in Terminal: \
        sudo pmset -a disablesleep 0
        """ as CFString
        CFUserNotificationDisplayNotice(0, kCFUserNotificationCautionAlertLevel, nil, nil, nil, title, message, nil)
    }
}

/// Entry point shared by the SwiftPM executable and the Xcode agent target.
public enum RecoveryAgentMain {
    @MainActor
    public static func run(arguments: [String] = Array(CommandLine.arguments.dropFirst())) -> Never {
        var paths = RecoveryPaths.standard
        if let i = arguments.firstIndex(of: "--dir"), i + 1 < arguments.count {
            paths = RecoveryPaths(directory: URL(fileURLWithPath: arguments[i + 1], isDirectory: true))
        }
        let agent = RecoveryAgent(paths: paths)
        if arguments.contains("--verbose") || arguments.contains("--once") {
            agent.echo = { print("[\(Date().formatted(date: .omitted, time: .standard))] \($0)"); fflush(stdout) }
        }
        if arguments.contains("--once") {
            agent.check { exit(0) }
            RunLoop.main.run()
            exit(0)
        }
        agent.start()
        RunLoop.main.run()
        exit(0)
    }
}
