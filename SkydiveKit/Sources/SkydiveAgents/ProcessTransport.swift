#if os(macOS)
import CryptoKit
import Foundation
import SkydiveCore

/// The environment a host-managed child gets: nothing inherited. Cloud keys,
/// proxies and tokens in the app's own environment never reach an agent.
public enum ChildEnvironment {
    public static func minimal(home: String = NSHomeDirectory(), tmp: String = NSTemporaryDirectory(),
                               extra: [String: String] = [:]) -> [String: String] {
        var env = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": home,
            "TMPDIR": tmp,
            "LANG": "en_US.UTF-8",
        ]
        env.merge(extra) { _, new in new }
        return env
    }
}

/// Runs one local MCP server as a child over stdin/stdout, as the logged-in
/// user. stderr is drained and discarded (it can contain prompts).
public final class ProcessStdioTransport: MCPTransport, @unchecked Sendable {
    public struct Launch: Equatable, Sendable {
        public var executable: URL
        public var arguments: [String]
        /// The complete environment (see `ChildEnvironment`); nothing is inherited.
        public var environment: [String: String]
        public var workingDirectory: URL?

        public init(executable: URL, arguments: [String], environment: [String: String], workingDirectory: URL? = nil) {
            self.executable = executable
            self.arguments = arguments
            self.environment = environment
            self.workingDirectory = workingDirectory
        }
    }

    public let launch: Launch
    private let lock = NSLock()
    private var process: Process?
    private var input: FileHandle?
    private var splitter = LineSplitter()
    private var closing = false

    public init(_ launch: Launch) { self.launch = launch }

    deinit { close() }

    public var processIdentifier: Int32? { lock.withLock { process?.isRunning == true ? process?.processIdentifier : nil } }

    public func start(onLine: @escaping @Sendable (Data) -> Void, onClose: @escaping @Sendable (String) -> Void) throws {
        let p = Process()
        p.executableURL = launch.executable
        p.arguments = launch.arguments
        p.environment = launch.environment
        if let dir = launch.workingDirectory { p.currentDirectoryURL = dir }
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        // A dead child must not kill the host with SIGPIPE.
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        p.standardInput = stdin
        p.standardOutput = stdout
        p.standardError = stderr
        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            guard let self else { return }
            let lines = self.lock.withLock { self.splitter.append(chunk) }
            for line in lines { onLine(line) }
        }
        stderr.fileHandleForReading.readabilityHandler = { handle in
            if handle.availableData.isEmpty { handle.readabilityHandler = nil }
        }
        p.terminationHandler = { proc in
            let why = proc.terminationReason == .uncaughtSignal
                ? "ended by signal \(proc.terminationStatus)" : "exited with status \(proc.terminationStatus)"
            onClose(why)
        }
        try p.run()
        lock.withLock {
            process = p
            input = stdin.fileHandleForWriting
        }
    }

    public func send(_ line: Data) throws {
        guard let input = lock.withLock({ closing ? nil : input }) else { throw MCPError.closed("not running") }
        do {
            try input.write(contentsOf: line + Data([0x0A]))
        } catch {
            throw MCPError.closed("couldn't write to the agent service")
        }
    }

    /// Closes stdin, asks the child to exit, and kills it if it hasn't after 2 s.
    public func close() {
        let (p, handle): (Process?, FileHandle?) = lock.withLock {
            guard !closing else { return (nil, nil) }
            closing = true
            return (process, input)
        }
        try? handle?.close()
        guard let p, p.isRunning else { return }
        p.terminate()
        let pid = p.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
            if p.isRunning { kill(pid, SIGKILL) }
        }
    }
}

/// A local program the Mac owner approved for an agent. Its bytes are pinned
/// at approval; if the program or a file it's given changes, it won't run
/// until the owner approves it again.
public struct RegisteredService: Codable, Equatable, Sendable {
    public var executablePath: String
    public var arguments: [String]
    /// SHA-256 of the executable and of every argument that names an existing file.
    public var pins: [String: String]

    public static func approve(executablePath: String, arguments: [String]) throws(AgentError) -> RegisteredService {
        var service = RegisteredService(executablePath: executablePath, arguments: arguments, pins: [:])
        try service.checkShape()
        service.pins = try service.currentPins()
        return service
    }

    func checkShape() throws(AgentError) {
        guard executablePath.hasPrefix("/") else { throw .rejected("Choose the program with its full path") }
        guard arguments.count <= 32, arguments.allSatisfy({ $0.count <= 1024 && !$0.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) } }) else {
            throw .rejected("Too many or unusual arguments")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: executablePath, isDirectory: &isDirectory), !isDirectory.boolValue,
              FileManager.default.isExecutableFile(atPath: executablePath) else {
            throw .rejected("\(executablePath) isn't an executable file")
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: executablePath)
        if let mode = (attributes?[.posixPermissions] as? NSNumber)?.uint16Value, mode & 0o022 != 0 {
            throw .rejected("\((executablePath as NSString).lastPathComponent) can be changed by other users; fix its permissions first")
        }
    }

    func currentPins() throws(AgentError) -> [String: String] {
        var pins: [String: String] = [:]
        for path in [executablePath] + arguments where path.hasPrefix("/") {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue else { continue }
            guard let data = FileManager.default.contents(atPath: path) else { throw .rejected("Can't read \(path)") }
            pins[path] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        return pins
    }

    /// Ready only if everything approved is still present and unchanged.
    public func check() -> AgentReadiness {
        do {
            try checkShape()
            let now = try currentPins()
            if let changed = pins.keys.sorted().first(where: { now[$0] != pins[$0] }) {
                return .needsFix("\((changed as NSString).lastPathComponent) changed since you approved it. Approve it again on the Mac.")
            }
            return .ready
        } catch {
            return .unavailable(error.localizedDescription)
        }
    }

    public func launch(home: URL) -> ProcessStdioTransport.Launch {
        ProcessStdioTransport.Launch(executable: URL(fileURLWithPath: executablePath), arguments: arguments,
                                     environment: ChildEnvironment.minimal(home: NSHomeDirectory(), tmp: home.path),
                                     workingDirectory: home)
    }
}

/// Agents the Mac owner added, stored on the Mac only.
public struct AgentRegistrations: Codable, Equatable, Sendable {
    public struct Adapter: Codable, Equatable, Sendable {
        public var profile: AgentProfile
        public var service: RegisteredService

        public init(profile: AgentProfile, service: RegisteredService) {
            self.profile = profile
            self.service = service
        }
    }

    public var adapters: [Adapter] = []
    public var apps: [AppProfileAgent.Profile] = []

    public init() {}

    public static func load(from url: URL) -> AgentRegistrations {
        guard let data = try? Data(contentsOf: url), let value = try? JSONDecoder().decode(AgentRegistrations.self, from: data) else {
            return AgentRegistrations()
        }
        // Re-validate on load: a hand-edited file gets no more than the UI allows.
        var clean = AgentRegistrations()
        clean.adapters = value.adapters.filter { (try? $0.profile.validate()) != nil }
        clean.apps = value.apps.filter { $0.id.isWellFormed && !AgentProfile.reservedIDs.contains($0.id) }
        return clean
    }

    public func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: [.atomic])
    }

    public var ids: Set<AgentID> { Set(adapters.map(\.profile.id) + apps.map(\.id)) }
}
#endif
