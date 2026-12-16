import Foundation
import SkydiveCore

/// A model server address that must stay on this Mac.
public struct LoopbackEndpoint: Equatable, Hashable, Sendable, CustomStringConvertible {
    public let url: URL

    public init?(_ url: URL) {
        guard url.scheme == "http", let host = url.host?.lowercased(),
              ["127.0.0.1", "::1", "[::1]", "localhost"].contains(host),
              url.user == nil, url.password == nil, url.query == nil else { return nil }
        self.url = url
    }

    public init?(_ string: String) {
        guard let url = URL(string: string) else { return nil }
        self.init(url)
    }

    public static func port(_ port: Int) -> LoopbackEndpoint { LoopbackEndpoint(URL(string: "http://127.0.0.1:\(port)")!)! }

    /// Ollama's default address.
    public static let ollamaDefault = port(11434)
    /// The app-managed server's address, so it never collides with the owner's own server.
    public static let ollamaManaged = port(11435)

    public var hostPort: String { "\(url.host ?? "127.0.0.1"):\(url.port ?? 80)" }
    public var description: String { url.absoluteString }
}

public struct LocalModel: Equatable, Hashable, Sendable, Identifiable {
    public var name: String
    public var digest: String
    public var size: Int64
    public var family: String?
    public var parameterSize: String?
    public var quantization: String?
    /// Set when the server lists a model that actually runs somewhere else (Ollama cloud models).
    public var remoteHost: String?
    public var id: String { name }

    /// Weights stored on this Mac, not a pointer to a remote service.
    public var hasLocalWeights: Bool { remoteHost == nil && size > 0 && !digest.isEmpty && !name.hasSuffix("-cloud") && !name.hasSuffix(":cloud") }

    /// The decider string Freefall's parser takes, e.g. `ollama:qwen3-vl:4b`.
    public var deciderSpec: String { "ollama:\(name)" }
}

public enum ModelSetupError: Error, Equatable, LocalizedError {
    case noServer(String)
    case http(Int, String)
    case malformed(String)
    case notEnoughSpace(needed: Int64, free: Int64)
    case notLocal(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .noServer(let why): "No model server answered: \(why)"
        case .http(let code, let message): "The model server refused it (\(code)): \(message)"
        case .malformed(let what): "Unexpected reply from the model server: \(what)"
        case .notEnoughSpace(let needed, let free):
            "Needs about \(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)) free; \(ByteCountFormatter.string(fromByteCount: free, countStyle: .file)) available"
        case .notLocal(let name): "\(name) doesn't run on this Mac"
        case .cancelled: "Cancelled"
        }
    }
}

/// Ollama's local HTTP API, loopback only.
public struct OllamaClient: Sendable {
    public struct PullProgress: Equatable, Sendable {
        public var status: String
        public var completed: Int64?
        public var total: Int64?
        public var fraction: Double? {
            guard let completed, let total, total > 0 else { return nil }
            return min(1, Double(completed) / Double(total))
        }
    }

    public let endpoint: LoopbackEndpoint
    private let session: URLSession

    public init(endpoint: LoopbackEndpoint, session: URLSession = OllamaClient.loopbackSession()) {
        self.endpoint = endpoint
        self.session = session
    }

    /// No proxies, no cookies, no cache: requests go straight to the loopback port.
    public static func loopbackSession(timeout: TimeInterval = 10) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = timeout
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }

    public func version() async throws -> String {
        let object = try await json("GET", "api/version")
        guard let v = object["version"]?.stringValue else { throw ModelSetupError.malformed("no version") }
        return v
    }

    public func models() async throws -> [LocalModel] {
        let object = try await json("GET", "api/tags")
        guard let list = object["models"]?.arrayValue else { throw ModelSetupError.malformed("no model list") }
        return list.compactMap { item in
            guard let name = item["name"]?.stringValue ?? item["model"]?.stringValue else { return nil }
            return LocalModel(name: name, digest: item["digest"]?.stringValue ?? "",
                              size: Int64(item["size"]?.numberValue ?? 0),
                              family: item["details"]?["family"]?.stringValue,
                              parameterSize: item["details"]?["parameter_size"]?.stringValue,
                              quantization: item["details"]?["quantization_level"]?.stringValue,
                              remoteHost: item["remote_host"]?.stringValue)
        }
    }

    /// What the model can do ("completion", "vision", "tools", …).
    public func capabilities(of model: String) async throws -> [String] {
        let object = try await json("POST", "api/show", body: .object(["model": .string(model)]))
        return object["capabilities"]?.arrayValue?.compactMap(\.stringValue) ?? []
    }

    /// Downloads a model the owner approved. Cancel the surrounding task to stop it.
    public func pull(_ model: String, progress: @Sendable (PullProgress) -> Void) async throws {
        var request = try makeRequest("POST", "api/pull", body: .object(["model": .string(model), "stream": .bool(true)]))
        request.timeoutInterval = 3600
        let (bytes, response) = try await session.bytes(for: request)
        try check(response, body: nil)
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard let value = try? JSONValue.parse(Data(line.utf8)) else { continue }
            if let error = value["error"]?.stringValue { throw ModelSetupError.http(500, error) }
            let update = PullProgress(status: value["status"]?.stringValue ?? "",
                                      completed: value["completed"]?.numberValue.map { Int64($0) },
                                      total: value["total"]?.numberValue.map { Int64($0) })
            progress(update)
            if update.status == "success" { return }
        }
        throw ModelSetupError.malformed("the download ended early")
    }

    public func delete(_ model: String) async throws {
        _ = try await data("DELETE", "api/delete", body: .object(["model": .string(model)]))
    }

    // MARK: HTTP

    private func makeRequest(_ method: String, _ path: String, body: JSONValue? = nil) throws -> URLRequest {
        var request = URLRequest(url: endpoint.url.appendingPathComponent(path))
        request.httpMethod = method
        if let body {
            request.httpBody = try body.data()
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private func data(_ method: String, _ path: String, body: JSONValue? = nil) async throws -> Data {
        let request = try makeRequest(method, path, body: body)
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw ModelSetupError.cancelled
        } catch {
            throw ModelSetupError.noServer(error.localizedDescription)
        }
        try check(response, body: data)
        return data
    }

    private func json(_ method: String, _ path: String, body: JSONValue? = nil) async throws -> JSONValue {
        let raw = try await data(method, path, body: body)
        guard let value = try? JSONValue.parse(raw), value.objectValue != nil else { throw ModelSetupError.malformed(path) }
        return value
    }

    private func check(_ response: URLResponse, body: Data?) throws {
        guard let http = response as? HTTPURLResponse else { throw ModelSetupError.malformed("not HTTP") }
        guard (200..<300).contains(http.statusCode) else {
            let message = body.flatMap { try? JSONValue.parse($0) }?["error"]?.stringValue ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            throw ModelSetupError.http(http.statusCode, message)
        }
    }
}

/// What Freefall shows for its model: "Needs model", "Ready", or a specific fix.
public enum LocalModelStatus: Equatable, Sendable {
    case checking
    case noServer
    case needsModel(serverVersion: String)
    /// Installed, but not image-capable or not local.
    case unsuitable(String)
    case downloading(model: String, fraction: Double?, status: String)
    case ready(LocalModel)
    case failed(String)

    public var readiness: AgentReadiness {
        switch self {
        case .checking: .checking
        case .noServer: .needsSetup("Needs model · set up a local model")
        case .needsModel: .needsSetup("Needs model")
        case .unsuitable(let why): .needsFix(why)
        case .downloading(let model, let fraction, _):
            .needsSetup("Downloading \(model)\(fraction.map { " · \(Int($0 * 100))%" } ?? "")")
        case .ready: .ready
        case .failed(let why): .needsFix(why)
        }
    }
}

/// Picks and checks the model Freefall reasons with. Pure policy; the Mac app
/// supplies the client, the disk check and the owner's approval.
public enum LocalModelPolicy {
    /// The starting recommendation: small, image-capable, about a 3.3 GB download.
    public static let recommended = "qwen3-vl:4b"
    public static let recommendedDownloadBytes: Int64 = 3_300_000_000
    /// Headroom for runtime caches and the OS beyond the download itself.
    public static let freeSpaceMargin: Int64 = 4_000_000_000

    public static func checkSpace(download: Int64, free: Int64) throws(ModelSetupError) {
        let needed = download + freeSpaceMargin
        if free < needed { throw .notEnoughSpace(needed: needed, free: free) }
    }

    /// The chosen model if it's installed locally and image-capable, else why not.
    public static func evaluate(chosen: String?, installed: [LocalModel], capabilities: [String: [String]]) -> LocalModelStatus? {
        let local = installed.filter(\.hasLocalWeights)
        let imageCapable = local.filter { capabilities[$0.name]?.contains("vision") == true }
        if let chosen {
            guard let model = installed.first(where: { $0.name == chosen }) else { return nil }
            guard model.hasLocalWeights else { return .unsuitable("\(chosen) runs off this Mac; choose a local model") }
            guard capabilities[chosen]?.contains("vision") == true else { return .unsuitable("\(chosen) can't read images; choose an image-capable model") }
            return .ready(model)
        }
        return imageCapable.first(where: { $0.name == recommended }).map(LocalModelStatus.ready) ?? imageCapable.first.map(LocalModelStatus.ready)
    }
}
