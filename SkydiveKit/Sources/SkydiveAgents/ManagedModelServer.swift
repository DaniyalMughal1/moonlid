#if os(macOS)
import Foundation
import SkydiveCore

/// An Ollama server this app starts for Freefall when the owner chooses it:
/// its own loopback port, its own models folder, cloud models off
/// (`OLLAMA_NO_CLOUD=1`) and nothing inherited from the app's environment.
/// The owner's own Ollama server, if any, is left exactly as it is.
public final class ManagedModelServer: @unchecked Sendable {
    public static let candidates = [
        "/Applications/Ollama.app/Contents/Resources/ollama",
        "/opt/homebrew/bin/ollama",
        "/usr/local/bin/ollama",
    ]

    public let endpoint: LoopbackEndpoint
    public let modelsDirectory: URL
    private let lock = NSLock()
    private var process: Process?

    public init(endpoint: LoopbackEndpoint = .ollamaManaged, modelsDirectory: URL) {
        self.endpoint = endpoint
        self.modelsDirectory = modelsDirectory
    }

    public static func findExecutable(fileManager: FileManager = .default) -> URL? {
        candidates.lazy.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() }
            .first { fileManager.isExecutableFile(atPath: $0.path) }
    }

    /// The exact environment the child gets.
    public func environment() -> [String: String] {
        ChildEnvironment.minimal(extra: [
            "OLLAMA_HOST": endpoint.hostPort,
            "OLLAMA_NO_CLOUD": "1",
            "OLLAMA_MODELS": modelsDirectory.path,
            // Loopback only: no other origins may call it from a browser.
            "OLLAMA_ORIGINS": "http://127.0.0.1,http://localhost",
        ])
    }

    public var isRunning: Bool { lock.withLock { process?.isRunning == true } }

    /// Starts the server and waits until it answers.
    public func start(executable: URL, timeout: Duration = .seconds(20)) async throws {
        if isRunning { return }
        try FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
        let client = OllamaClient(endpoint: endpoint, session: OllamaClient.loopbackSession(timeout: 1))
        if (try? await client.version()) != nil {
            throw ModelSetupError.noServer("something else is already using \(endpoint.hostPort)")
        }
        let p = Process()
        p.executableURL = executable
        p.arguments = ["serve"]
        p.environment = environment()
        p.currentDirectoryURL = modelsDirectory
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        lock.withLock { process = p }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if (try? await client.version()) != nil { return }
            guard p.isRunning else { throw ModelSetupError.noServer("the model server exited (status \(p.terminationStatus))") }
            try await Task.sleep(for: .milliseconds(250))
        }
        stop()
        throw ModelSetupError.noServer("the model server didn't start in time")
    }

    public func stop() {
        guard let p = lock.withLock({ () -> Process? in defer { process = nil }; return process }), p.isRunning else { return }
        p.terminate()
        let pid = p.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            if p.isRunning { kill(pid, SIGKILL) }
        }
    }

    deinit { stop() }
}

/// Free space on the volume holding `url`, as the system counts it for important downloads.
public func availableCapacity(for url: URL) -> Int64? {
    let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
    return values?.volumeAvailableCapacityForImportantUsage
}
#endif
