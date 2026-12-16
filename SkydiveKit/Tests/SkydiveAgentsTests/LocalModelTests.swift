import Foundation
import Testing
@testable import SkydiveAgents
import SkydiveCore

/// Serves canned replies for one host so the client can be tested offline.
final class StubOllama: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var routes: [String: (Int, String)] = [:]
    nonisolated(unsafe) static var requests: [(String, String, Data?)] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        let method = request.httpMethod ?? "GET"
        var body = request.httpBody
        if body == nil, let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; data.append(buffer, count: n) }
            stream.close()
            body = data
        }
        Self.requests.append((method, path, body))
        let (status, text) = Self.routes["\(method) \(path)"] ?? (404, #"{"error":"not found"}"#)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(text.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubOllama.self]
        return URLSession(configuration: config)
    }
}

@Suite("Local models", .serialized)
struct LocalModelTests {
    @Test func onlyLoopbackEndpointsAreAccepted() {
        #expect(LoopbackEndpoint("http://127.0.0.1:11434") != nil)
        #expect(LoopbackEndpoint("http://localhost:11434") != nil)
        #expect(LoopbackEndpoint("http://[::1]:11434") != nil)
        #expect(LoopbackEndpoint("http://192.168.1.4:11434") == nil)
        #expect(LoopbackEndpoint("https://ollama.com") == nil)
        #expect(LoopbackEndpoint("http://127.0.0.1.example.com:11434") == nil)
        #expect(LoopbackEndpoint("http://user:pw@127.0.0.1:11434") == nil)
        #expect(LoopbackEndpoint.ollamaManaged.hostPort == "127.0.0.1:11435")
    }

    @Test func listsModelsAndSpotsCloudOnes() async throws {
        StubOllama.routes = [
            "GET /api/tags": (200, """
            {"models":[
              {"name":"qwen3-vl:4b","digest":"abc123","size":3300000000,"details":{"family":"qwen3vl","parameter_size":"4.4B","quantization_level":"Q4_K_M"}},
              {"name":"gpt-oss:120b-cloud","digest":"def","size":384,"remote_host":"https://ollama.com:443","remote_model":"gpt-oss:120b"},
              {"name":"llama3.2:3b","digest":"ghi","size":2000000000,"details":{"family":"llama"}}
            ]}
            """),
            "POST /api/show": (200, #"{"capabilities":["completion","vision"]}"#),
            "GET /api/version": (200, #"{"version":"0.40.22"}"#),
        ]
        let client = OllamaClient(endpoint: .ollamaDefault, session: StubOllama.session())
        #expect(try await client.version() == "0.40.22")
        let models = try await client.models()
        #expect(models.map(\.name) == ["qwen3-vl:4b", "gpt-oss:120b-cloud", "llama3.2:3b"])
        #expect(models[0].hasLocalWeights)
        #expect(!models[1].hasLocalWeights)
        #expect(models[0].deciderSpec == "ollama:qwen3-vl:4b")
        #expect(try await client.capabilities(of: "qwen3-vl:4b") == ["completion", "vision"])
    }

    @Test func pullReportsProgressAndErrors() async throws {
        StubOllama.routes = ["POST /api/pull": (200, """
        {"status":"pulling manifest"}
        {"status":"pulling abc","digest":"abc","total":100,"completed":40}
        {"status":"verifying sha256 digest"}
        {"status":"success"}
        """)]
        let client = OllamaClient(endpoint: .ollamaDefault, session: StubOllama.session())
        let seen = Box<[OllamaClient.PullProgress]>([])
        try await client.pull("qwen3-vl:4b") { seen.value.append($0) }
        #expect(seen.value.map(\.status) == ["pulling manifest", "pulling abc", "verifying sha256 digest", "success"])
        #expect(seen.value[1].fraction == 0.4)

        StubOllama.routes = ["POST /api/pull": (200, #"{"error":"pull model manifest: file does not exist"}"#)]
        await #expect(throws: ModelSetupError.self) { try await client.pull("nope:1b") { _ in } }

        StubOllama.routes = ["DELETE /api/delete": (404, #"{"error":"model 'x' not found"}"#)]
        await #expect(throws: ModelSetupError.http(404, "model 'x' not found")) { try await client.delete("x") }
    }

    @Test func modelChoiceNeedsLocalImageCapableWeights() {
        let vl = LocalModel(name: "qwen3-vl:4b", digest: "a", size: 3_300_000_000)
        let text = LocalModel(name: "llama3.2:3b", digest: "b", size: 2_000_000_000)
        let cloud = LocalModel(name: "qwen3-vl:235b-cloud", digest: "c", size: 300, remoteHost: "https://ollama.com:443")
        let caps = ["qwen3-vl:4b": ["completion", "vision"], "llama3.2:3b": ["completion"], "qwen3-vl:235b-cloud": ["completion", "vision"]]
        #expect(LocalModelPolicy.evaluate(chosen: nil, installed: [text, cloud, vl], capabilities: caps) == .ready(vl))
        #expect(LocalModelPolicy.evaluate(chosen: nil, installed: [text, cloud], capabilities: caps) == nil)
        #expect(LocalModelPolicy.evaluate(chosen: "llama3.2:3b", installed: [text], capabilities: caps)
                == .unsuitable("llama3.2:3b can't read images; choose an image-capable model"))
        #expect(LocalModelPolicy.evaluate(chosen: "qwen3-vl:235b-cloud", installed: [cloud], capabilities: caps)
                == .unsuitable("qwen3-vl:235b-cloud runs off this Mac; choose a local model"))
        #expect(LocalModelStatus.needsModel(serverVersion: "0.40").readiness == .needsSetup("Needs model"))
    }

    @Test func aDownloadNeedsRoomToSpare() {
        #expect(throws: ModelSetupError.self) {
            try LocalModelPolicy.checkSpace(download: LocalModelPolicy.recommendedDownloadBytes, free: 5_000_000_000)
        }
        #expect(throws: Never.self) {
            try LocalModelPolicy.checkSpace(download: LocalModelPolicy.recommendedDownloadBytes, free: 80_000_000_000)
        }
    }

    #if os(macOS)
    @Test func theManagedServerIsIsolatedAndCloudFree() {
        let server = ManagedModelServer(modelsDirectory: URL(fileURLWithPath: "/tmp/skydive-models"))
        let env = server.environment()
        #expect(env["OLLAMA_NO_CLOUD"] == "1")
        #expect(env["OLLAMA_HOST"] == "127.0.0.1:11435")
        #expect(env["OLLAMA_MODELS"] == "/tmp/skydive-models")
        #expect(env.keys.allSatisfy { ["PATH", "HOME", "TMPDIR", "LANG"].contains($0) || $0.hasPrefix("OLLAMA_") })
    }
    #endif
}

final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}
