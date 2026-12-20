import Foundation
import Testing

/// Static tripwires over this package's own sources (not the optional Bridge).
/// The offline picker, the adapter and the demo must not reach the network, a
/// microphone, the screen, global input, the Keychain or the environment.
@Suite("Isolation tripwires")
struct IsolationTests {
    private static let package = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// Code lines only: comments may name what the code avoids.
    private static func code(in folder: String) throws -> [(file: String, line: String)] {
        let root = package.appendingPathComponent(folder)
        let files = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        #expect(!files.isEmpty, "no sources found under \(folder)")
        return try files.flatMap { url in
            try String(contentsOf: url, encoding: .utf8).components(separatedBy: .newlines)
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                .map { (url.lastPathComponent, $0) }
        }
    }

    @Test func noNetworkMicrophoneScreenInputOrSecretsAPIs() throws {
        let forbidden = [
            "URLSession", "URLRequest", "NWConnection", "WebSocket",
            "import AVFoundation", "import AVFAudio", "import Speech", "AVAudioEngine", "AudioUnit",
            "SCShareableContent", "SCStream", "CGDisplayCreateImage", "CGWindowListCreateImage",
            "CGEvent", "NSEvent.addGlobalMonitor", "AXIsProcessTrusted", "CGPreflightScreenCaptureAccess",
            "SecItem", "kSecClass", "import Security", "ProcessInfo.processInfo.environment", "UserDefaults.standard",
            "Process(", "NSWorkspace.shared.open", "startVoice", ".exec(", "import DiveKit", "GeminiLive",
        ]
        // The demo's tripwire only counts requests that something tries to make.
        let allowed = [("DemoScript.swift", "override class func canInit(with request: URLRequest) -> Bool {")]
        var hits: [String] = []
        for (file, line) in try Self.code(in: "Sources") {
            if allowed.contains(where: { $0.0 == file && line.trimmingCharacters(in: .whitespaces) == $0.1 }) { continue }
            for word in forbidden where line.contains(word) { hits.append("\(file): \(word)") }
        }
        #expect(hits.isEmpty, "\(hits)")
    }

    @Test func thePhoneSideNeverImportsTheMacSide() throws {
        for folder in ["Sources/AgentPickerCore", "Sources/AgentPickerUI"] {
            for (file, line) in try Self.code(in: folder) {
                for word in ["import SkydiveAgents", "import AgentPickerMac", "import AppKit", "import DiveKit", "OpenDiveDiveKitBridge"] {
                    #expect(!line.contains(word), "\(file) in \(folder): \(word)")
                }
            }
        }
    }

    @Test func theDefaultPackageHasNoRemoteDependency() throws {
        let manifest = try String(contentsOf: Self.package.appendingPathComponent("Package.swift"), encoding: .utf8)
        #expect(!manifest.contains("url:"))
        #expect(!manifest.contains("github.com"))
        #expect(manifest.contains(#".package(path: "../../SkydiveKit")"#))
    }
}
