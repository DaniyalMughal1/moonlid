import Foundation
import SkydiveCore

// A small Model Context Protocol client: JSON-RPC 2.0, one message per line
// over a local stdio child. Only what the Mac needs to drive approved tools:
// initialize, tools/list, tools/call, and answering the server's pings.

/// Sends and receives newline-delimited JSON-RPC messages.
public protocol MCPTransport: AnyObject, Sendable {
    /// Starts delivery. `onLine` gets each complete line; `onClose` once, when the peer goes away.
    func start(onLine: @escaping @Sendable (Data) -> Void, onClose: @escaping @Sendable (String) -> Void) throws
    func send(_ line: Data) throws
    func close()
}

public struct MCPTool: Codable, Equatable, Sendable {
    public var name: String
    public var description: String?
    public var inputSchema: JSONValue?
    public var outputSchema: JSONValue?

    public init(name: String, description: String? = nil, inputSchema: JSONValue? = nil, outputSchema: JSONValue? = nil) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
        self.outputSchema = outputSchema
    }
}

public struct MCPToolResult: Equatable, Sendable {
    public var content: [JSONValue]
    public var structuredContent: JSONValue?
    public var isError: Bool

    /// `structuredContent` if the server sent an object, else the first text item parsed as a JSON object.
    public var object: [String: JSONValue]? {
        if let o = structuredContent?.objectValue { return o }
        for item in content where item["type"]?.stringValue == "text" {
            if let text = item["text"]?.stringValue, let value = try? JSONValue.parse(Data(text.utf8)), let o = value.objectValue {
                return o
            }
        }
        return nil
    }

    public var text: String {
        content.compactMap { $0["type"]?.stringValue == "text" ? $0["text"]?.stringValue : nil }.joined(separator: "\n")
    }
}

public struct MCPServerInfo: Equatable, Sendable {
    public var protocolVersion: String
    public var name: String
    public var version: String
    public var hasTools: Bool
}

public enum MCPError: Error, Equatable, Sendable, LocalizedError {
    case closed(String)
    case timeout(String)
    case server(code: Int, message: String)
    case malformed(String)
    case unsupportedVersion(String)

    public var errorDescription: String? {
        switch self {
        case .closed(let why): "The agent service stopped: \(why)"
        case .timeout(let method): "The agent service didn't answer \(method) in time"
        case .server(let code, let message): "The agent service refused it (\(code)): \(message)"
        case .malformed(let why): "The agent service sent something unexpected: \(why)"
        case .unsupportedVersion(let v): "The agent service speaks MCP \(v), which this Mac doesn't support"
        }
    }

    public var asAgentError: AgentError {
        switch self {
        case .timeout: .timeout(localizedDescription)
        case .server: .rejected(localizedDescription)
        case .closed, .malformed, .unsupportedVersion: .transport(localizedDescription)
        }
    }
}

public final class MCPClient: @unchecked Sendable {
    public static let supportedVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    public static let preferredVersion = "2025-06-18"

    private let transport: MCPTransport
    private let lock = NSLock()
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<JSONValue, Error>] = [:]
    private var closedReason: String?
    public var requestTimeout: Duration
    public private(set) var server: MCPServerInfo?

    public init(transport: MCPTransport, requestTimeout: Duration = .seconds(15)) {
        self.transport = transport
        self.requestTimeout = requestTimeout
    }

    deinit { transport.close() }

    public var isClosed: Bool { lock.withLock { closedReason != nil } }

    /// Starts the transport and performs the MCP handshake.
    @discardableResult
    public func connect(clientName: String = "SkydiveRemote", clientVersion: String = "1") async throws -> MCPServerInfo {
        try transport.start(
            onLine: { [weak self] line in self?.received(line) },
            onClose: { [weak self] why in self?.failAll(why) })
        let result = try await request("initialize", params: .object([
            "protocolVersion": .string(Self.preferredVersion),
            "capabilities": .object([:]),
            "clientInfo": .object(["name": .string(clientName), "version": .string(clientVersion)]),
        ]))
        guard let version = result["protocolVersion"]?.stringValue else { throw MCPError.malformed("no protocolVersion") }
        guard Self.supportedVersions.contains(version) else { throw MCPError.unsupportedVersion(version) }
        let info = MCPServerInfo(protocolVersion: version,
                                 name: result["serverInfo"]?["name"]?.stringValue ?? "?",
                                 version: result["serverInfo"]?["version"]?.stringValue ?? "?",
                                 hasTools: result["capabilities"]?["tools"] != nil)
        try notify("notifications/initialized")
        server = info
        return info
    }

    public func listTools() async throws -> [MCPTool] {
        var tools: [MCPTool] = []
        var cursor: String?
        for _ in 0..<50 {
            var params: [String: JSONValue] = [:]
            if let cursor { params["cursor"] = .string(cursor) }
            let result = try await request("tools/list", params: .object(params))
            guard let page = result["tools"]?.arrayValue else { throw MCPError.malformed("tools/list without tools") }
            for item in page {
                guard let data = try? item.data(), let tool = try? JSONDecoder().decode(MCPTool.self, from: data) else {
                    throw MCPError.malformed("a tool without a name")
                }
                tools.append(tool)
            }
            cursor = result["nextCursor"]?.stringValue
            if cursor == nil { break }
        }
        return tools
    }

    public func callTool(_ name: String, arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let result = try await request("tools/call", params: .object(["name": .string(name), "arguments": .object(arguments)]))
        return MCPToolResult(content: result["content"]?.arrayValue ?? [],
                             structuredContent: result["structuredContent"],
                             isError: result["isError"]?.boolValue ?? false)
    }

    public func close() {
        transport.close()
        failAll("closed by this Mac")
    }

    // MARK: JSON-RPC

    private func request(_ method: String, params: JSONValue) async throws -> JSONValue {
        let id: Int = try lock.withLock {
            if let closedReason { throw MCPError.closed(closedReason) }
            defer { nextID += 1 }
            return nextID
        }
        let message = JSONValue.object(["jsonrpc": .string("2.0"), "id": .number(Double(id)), "method": .string(method), "params": params])
        let timeout = requestTimeout
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            self?.resolve(id, with: .failure(MCPError.timeout(method)))
        }
        defer { timer.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            let closed: String? = lock.withLock {
                if let closedReason { return closedReason }
                pending[id] = continuation
                return nil
            }
            if let closed {
                continuation.resume(throwing: MCPError.closed(closed))
                return
            }
            do {
                try transport.send(message.data())
            } catch {
                resolve(id, with: .failure(MCPError.closed(error.localizedDescription)))
            }
        }
    }

    private func notify(_ method: String) throws {
        try transport.send(JSONValue.object(["jsonrpc": .string("2.0"), "method": .string(method)]).data())
    }

    private func resolve(_ id: Int, with result: Result<JSONValue, Error>) {
        let continuation = lock.withLock { pending.removeValue(forKey: id) }
        continuation?.resume(with: result)
    }

    private func received(_ line: Data) {
        guard let message = try? JSONValue.parse(line), let object = message.objectValue else { return }
        let method = object["method"]?.stringValue
        let id = object["id"]
        if let method {
            // A request from the server: answer pings, decline everything else.
            guard let id, id != .null else { return } // notifications are ignored
            let reply: JSONValue = method == "ping"
                ? .object(["jsonrpc": .string("2.0"), "id": id, "result": .object([:])])
                : .object(["jsonrpc": .string("2.0"), "id": id,
                           "error": .object(["code": .number(-32601), "message": .string("Not supported by this client")])])
            try? transport.send(reply.data())
            return
        }
        guard let number = id?.numberValue, number.rounded() == number else { return }
        if let error = object["error"] {
            resolve(Int(number), with: .failure(MCPError.server(code: Int(error["code"]?.numberValue ?? 0),
                                                                message: error["message"]?.stringValue ?? "error")))
        } else {
            resolve(Int(number), with: .success(object["result"] ?? .null))
        }
    }

    private func failAll(_ why: String) {
        let waiting: [CheckedContinuation<JSONValue, Error>] = lock.withLock {
            if closedReason == nil { closedReason = why }
            defer { pending.removeAll() }
            return Array(pending.values)
        }
        for continuation in waiting { continuation.resume(throwing: MCPError.closed(why)) }
    }
}

/// Splits a byte stream into lines (for transports reading a pipe).
public struct LineSplitter: Sendable {
    private var buffer = Data()
    /// Lines longer than this are dropped (an MCP server can't flood the host).
    public var maxLine = 4 * 1024 * 1024

    public init() {}

    public mutating func append(_ chunk: Data) -> [Data] {
        buffer.append(chunk)
        var lines: [Data] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            var line = buffer[buffer.startIndex..<newline]
            buffer.removeSubrange(buffer.startIndex...newline)
            if line.last == 0x0D { line = line.dropLast() }
            if !line.isEmpty, line.count <= maxLine { lines.append(Data(line)) }
        }
        if buffer.count > maxLine { buffer.removeAll() }
        return lines
    }
}

/// Connects a client to an in-process server, for tests and fixtures.
public final class InMemoryMCPTransport: MCPTransport, @unchecked Sendable {
    public typealias Server = @Sendable (Data, @escaping @Sendable (Data) -> Void) -> Void
    private let server: Server
    private let lock = NSLock()
    private var onLine: (@Sendable (Data) -> Void)?
    private var onClose: (@Sendable (String) -> Void)?
    public private(set) var sent: [Data] = []

    /// `server` gets each client line and a function to reply with.
    public init(server: @escaping Server) { self.server = server }

    public func start(onLine: @escaping @Sendable (Data) -> Void, onClose: @escaping @Sendable (String) -> Void) throws {
        lock.withLock {
            self.onLine = onLine
            self.onClose = onClose
        }
    }

    public func send(_ line: Data) throws {
        let deliver: (@Sendable (Data) -> Void)? = lock.withLock {
            sent.append(line)
            return onLine
        }
        guard let deliver else { throw MCPError.closed("not started") }
        server(line) { reply in deliver(reply) }
    }

    public func close() {
        let closing = lock.withLock {
            defer { onLine = nil; onClose = nil }
            return onClose
        }
        closing?("closed")
    }
}
