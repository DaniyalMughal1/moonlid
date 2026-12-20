import Darwin
import Foundation
import SkydiveCore

/// Reads `claude agents --json --all`: the state of every Claude Code session
/// on this Mac, as the CLI itself reports it. Read-only: it starts, stops or
/// keeps nothing alive. A fixed command from a trusted path, a minimal
/// environment, a 5 s limit, a 1 MB cap, one run at a time and a backoff
/// after failures. Only state fields are kept (`ClaudeAgentsListing`).
@MainActor
final class ClaudeAgentsReader {
    enum Outcome {
        case snapshot(SourceSnapshot)
        case failed(String)
        case notInstalled
    }

    private(set) var executable: URL?
    private var inFlight: Task<Outcome, Never>?
    private var failures = 0
    private var retryAfter: Date?
    private(set) var lastProblem: String?

    nonisolated static let timeout: TimeInterval = 5
    static let backoff: [TimeInterval] = [10, 30, 60, 120, 300]

    init() { executable = Self.locate() }

    /// The CLI where its installers put it, owned by this user or root and not writable by others.
    /// Never a shell, a PATH lookup or a working-directory file.
    static func locate(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL? {
        let candidates = [
            home.appendingPathComponent(".local/bin/claude"),
            home.appendingPathComponent(".claude/local/claude"),
            URL(fileURLWithPath: "/opt/homebrew/bin/claude"),
            URL(fileURLWithPath: "/usr/local/bin/claude"),
            home.appendingPathComponent(".npm-global/bin/claude"),
        ]
        for candidate in candidates {
            let resolved = candidate.resolvingSymlinksInPath()
            var info = stat()
            guard stat(resolved.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_uid == getuid() || info.st_uid == 0, info.st_mode & 0o022 == 0,
                  access(resolved.path, X_OK) == 0 else { continue }
            return candidate
        }
        return nil
    }

    func read(now: Date) async -> Outcome {
        if executable == nil { executable = Self.locate() }
        guard let executable else { return .notInstalled }
        if let retryAfter, now < retryAfter { return .failed(lastProblem ?? "Retrying later") }
        if let inFlight { return await inFlight.value }
        let task = Task.detached(priority: .utility) { Self.run(executable) }
        inFlight = task
        let outcome = await task.value
        inFlight = nil
        switch outcome {
        case .snapshot:
            failures = 0
            retryAfter = nil
            lastProblem = nil
        case .failed(let why):
            failures += 1
            lastProblem = why
            retryAfter = now.addingTimeInterval(Self.backoff[min(failures, Self.backoff.count) - 1])
        case .notInstalled:
            self.executable = nil
        }
        return outcome
    }

    nonisolated private static func run(_ executable: URL) -> Outcome {
        let process = Process()
        process.executableURL = executable
        process.arguments = ["agents", "--json", "--all"]
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var environment = [
            "HOME": home,
            "PATH": "\(executable.deletingLastPathComponent().path):/usr/bin:/bin:/usr/sbin:/sbin",
            "LANG": "en_US.UTF-8",
            // A status read only: no update check or other traffic from it.
            "DISABLE_AUTOUPDATER": "1",
            "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
        ]
        let inherited = ProcessInfo.processInfo.environment
        for key in ["USER", "LOGNAME", "TMPDIR"] { environment[key] = inherited[key] }
        process.environment = environment
        process.currentDirectoryURL = URL(fileURLWithPath: home)
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return .failed("Couldn't run claude") }

        let collected = OutputBox()
        let done = DispatchSemaphore(value: 0)
        output.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                done.signal()
            } else if !collected.append(chunk, limit: ClaudeAgentsListing.maxBytes) {
                process.terminate()
            }
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            output.fileHandleForReading.readabilityHandler = nil
            process.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
            return .failed("claude agents took too long")
        }
        process.waitUntilExit()
        guard !collected.overflowed else { return .failed("claude agents printed too much") }
        guard process.terminationStatus == 0 else { return .failed("claude agents exited with \(process.terminationStatus)") }
        guard let snapshot = ClaudeAgentsListing.parse(collected.data, at: Date()) else {
            return .failed("claude agents printed something unexpected")
        }
        return .snapshot(snapshot)
    }
}

private final class OutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var data = Data()
    private(set) var overflowed = false
    func append(_ chunk: Data, limit: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        data.append(chunk)
        if data.count > limit { overflowed = true }
        return !overflowed
    }
}
