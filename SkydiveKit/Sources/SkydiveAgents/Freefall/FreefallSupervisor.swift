#if os(macOS)
import Darwin
import Foundation
import SkydiveCore

/// One child process with all output discarded (Freefall's processes print
/// task text, typed text and model output; none of it is kept).
final class QuietChild: @unchecked Sendable {
    let process = Process()
    private let stdin = Pipe()

    init(_ command: FreefallLaunchPlan.Command, keepStdinOpen: Bool) {
        process.executableURL = command.executable
        process.arguments = command.arguments
        process.environment = command.environment
        process.currentDirectoryURL = command.workingDirectory
        process.standardInput = keepStdinOpen ? stdin : FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
    }

    func run() throws { try process.run() }
    var isRunning: Bool { process.isRunning }
    var pid: Int32 { process.processIdentifier }

    /// Closes stdin (Freefall's brain exits with its app), then SIGTERM, then SIGKILL.
    func stop(grace: TimeInterval = 2) {
        try? stdin.fileHandleForWriting.close()
        guard process.isRunning else { return }
        process.terminate()
        let p = process
        DispatchQueue.global().asyncAfter(deadline: .now() + grace) {
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        }
    }
}

/// Asks the running brain whether exactly one executor is attached, over its
/// owner-only control socket (one JSON line in, one out). Read-only.
public enum FreefallControlProbe {
    public enum Answer: Equatable, Sendable {
        case attached
        case noExecutor
        case notRunning
        case problem(String)
    }

    public static func check(socket: URL, timeout: TimeInterval = 2) -> Answer {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .problem("socket failed") }
        defer { close(fd) }
        var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let path = Array(socket.path.utf8)
        guard path.count < MemoryLayout.size(ofValue: address.sun_path) else { return .problem("socket path too long") }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: path)
            raw[path.count] = 0
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else { return .notRunning }
        let request = Array(#"{"op": "tasks"}"#.utf8) + [0x0A]
        guard write(fd, request, request.count) == request.count else { return .problem("couldn't ask the brain") }
        var reply = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while reply.count < 1 << 20 {
            let n = read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            reply.append(buffer, count: n)
            if buffer[n - 1] == 0x0A { break }
        }
        guard let value = try? JSONValue.parse(reply) else { return .problem("unreadable reply") }
        if value["offline"]?.boolValue == true { return .noExecutor }
        if value["value"] != nil { return .attached }
        return .problem(value["error"]?.stringValue ?? "unexpected reply")
    }
}

/// Runs one Freefall session as the logged-in user: the brain (`freefall
/// serve`, loopback only), the reviewed Swift executor, and the host-managed
/// MCP bridge over stdio. Started on selection, stopped on deselection.
@MainActor
public final class FreefallSupervisor {
    public enum Phase: Equatable, Sendable {
        case stopped
        case starting(String)
        case running
        case failed(String)
    }

    public let plan: FreefallLaunchPlan
    public private(set) var phase: Phase = .stopped
    private var brain: QuietChild?
    private var executor: QuietChild?
    public private(set) var client: MCPClient?
    /// Holds Freefall's confirmations for the owner to answer.
    public private(set) var relay: FreefallApprovalRelay?
    /// Called when an approval arrives or ends (on the main actor).
    public var onApprovalChange: (@MainActor () -> Void)?
    /// Swappable in tests (a stand-in executor that never touches the Mac).
    var makeExecutor: (FreefallLaunchPlan.Command) -> QuietChild = { QuietChild($0, keepStdinOpen: false) }
    public var startTimeout: Duration = .seconds(30)

    public init(plan: FreefallLaunchPlan) { self.plan = plan }

    public var pids: [Int32] { [brain, executor].compactMap { $0?.isRunning == true ? $0?.pid : nil } }

    public func probe() -> FreefallControlProbe.Answer { FreefallControlProbe.check(socket: plan.controlSocket) }

    public func start() async throws {
        guard phase != .running else { return }
        do {
            try await launch()
            phase = .running
        } catch {
            stop()
            phase = .failed(error.localizedDescription)
            throw error
        }
    }

    private func launch() async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: plan.home.appendingPathComponent(".freefall"), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: plan.home.path)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: plan.home.appendingPathComponent(".freefall").path)
        try? fm.removeItem(at: plan.controlSocket) // a stale socket from an earlier run
        for (text, path) in [(FreefallBridgeShim.source, plan.shimPath), (FreefallPlannerShim.source, plan.serveShimPath)] {
            try Data(text.utf8).write(to: path, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        }

        phase = .starting("Starting Freefall")
        let brain = QuietChild(plan.serve, keepStdinOpen: true)
        try brain.run()
        self.brain = brain
        try await wait("Freefall's service didn't start") { [plan] in
            guard brain.isRunning else { throw AgentError.transport("Freefall's service exited (status \(brain.process.terminationStatus))") }
            return FreefallControlProbe.check(socket: plan.controlSocket) == .noExecutor
        }

        phase = .starting("Connecting Freefall's executor")
        let relay = FreefallApprovalRelay(brainPort: plan.port)
        relay.onChange = { [weak self] in Task { @MainActor in self?.onApprovalChange?() } }
        let relayPort = try await relay.start()
        self.relay = relay
        let executor = makeExecutor(plan.executor(viaRelayPort: relayPort))
        try executor.run()
        self.executor = executor
        try await wait("Freefall's executor didn't connect (check Screen Recording and Accessibility for this app)") { [plan] in
            guard executor.isRunning else { throw AgentError.transport("Freefall's executor exited (status \(executor.process.terminationStatus))") }
            return FreefallControlProbe.check(socket: plan.controlSocket) == .attached
        }

        phase = .starting("Connecting to Freefall")
        let transport = ProcessStdioTransport(.init(executable: plan.mcp.executable, arguments: plan.mcp.arguments,
                                                    environment: plan.mcp.environment, workingDirectory: plan.mcp.workingDirectory))
        let client = MCPClient(transport: transport, requestTimeout: .seconds(20))
        try await client.connect()
        self.client = client
    }

    private func wait(_ failure: String, until ready: @escaping () throws -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: startTimeout)
        while ContinuousClock.now < deadline {
            if try ready() { return }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw AgentError.timeout(failure)
    }

    public func stop() {
        relay?.stop()
        relay = nil
        client?.close()
        client = nil
        executor?.stop()
        executor = nil
        brain?.stop()
        brain = nil
        try? FileManager.default.removeItem(at: plan.controlSocket)
        try? FileManager.default.removeItem(at: plan.shimPath)
        try? FileManager.default.removeItem(at: plan.serveShimPath)
        phase = .stopped
    }

    /// A free loopback port for this session.
    public static func freePort() -> Int? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { return nil }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard named == 0 else { return nil }
        return Int(UInt16(bigEndian: address.sin_port))
    }
}
#endif
