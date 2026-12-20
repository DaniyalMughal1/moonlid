import Foundation
import SkydiveCore

/// The Freefall revision this integration was reviewed and tested against.
public enum FreefallPin {
    public static let repository = "https://github.com/walidboulanouar/freefall"
    public static let commit = "a6bd2ef7f8ec3f9546e16b10a73d0e1864678286"
    public static let version = "0.2.0"
    public static let license = "MIT · Copyright (c) 2026 Freefall contributors"
    /// Tools the host maps; anything else the server offers is never called.
    public static let runTask = "freefall_run_task"
    public static let taskStatus = "freefall_task_status"
    public static let stop = "freefall_stop"
}

/// The owner's Freefall choices, stored on the Mac.
public struct FreefallSettings: Codable, Equatable, Sendable {
    public enum Planner: Codable, Equatable, Hashable, Sendable {
        /// An Ollama model with local weights.
        case local(model: String)
        /// Upstream's scripted demo planner: Dry-run only, no model.
        case demo
        /// An optional cloud provider; needs the owner's consent first.
        case cloud(provider: String, model: String)
    }

    public enum ModelServer: String, Codable, Sendable {
        /// The owner's own Ollama on 127.0.0.1:11434, used as it is.
        case existing
        /// A private server this app runs with OLLAMA_NO_CLOUD=1.
        case managed
    }

    public enum Mode: String, Codable, Sendable {
        /// Plans and reports, posts nothing to the Mac.
        case dryRun = "dry-run"
        /// Acts on the target app's windows (Freefall's background mode).
        case live = "background"

        public var label: String { self == .dryRun ? "Dry run" : "Live" }
    }

    public enum Capture: Codable, Equatable, Hashable, Sendable {
        case screen
        /// One app's windows only (preferred for cloud models).
        case app(String)
    }

    public var planner: Planner?
    public var server: ModelServer = .existing
    public var mode: Mode = .dryRun
    public var capture: Capture = .screen
    /// The owner watched a dry run land on a harmless fixture and confirmed the target.
    public var liveConfirmedOnFixture = false

    public init() {}

    /// A new model or provider starts over in Dry-run.
    public mutating func choose(_ planner: Planner?) {
        guard planner != self.planner else { return }
        self.planner = planner
        mode = .dryRun
        liveConfirmedOnFixture = false
    }

    /// Live needs the owner's fixture check and a model whose reliability is
    /// established for these exact weights (`FreefallReliability`).
    public mutating func setMode(_ mode: Mode, modelDigest: String?,
                                 records: [FreefallReliabilityRecord] = FreefallReliability.records) throws(AgentError) {
        if mode == .live {
            guard planner != .demo else { throw .rejected("The demo only runs as a dry run") }
            if let why = FreefallReliability.verdict(for: planner, digest: modelDigest, records: records).reason { throw .rejected(why) }
            guard liveConfirmedOnFixture else { throw .rejected("Run a dry run on a harmless fixture and confirm the target first") }
        }
        self.mode = mode
    }

    /// Back to Dry run if Live is no longer allowed (new weights, or a stored
    /// setting from before the check). Returns why, when it changed anything.
    public mutating func enforceReliability(modelDigest: String?,
                                            records: [FreefallReliabilityRecord] = FreefallReliability.records) -> String? {
        guard mode == .live, let why = FreefallReliability.verdict(for: planner, digest: modelDigest, records: records).reason else { return nil }
        mode = .dryRun
        return why
    }

    public var location: AgentLocation {
        switch planner {
        case .cloud(let provider, let model): .cloud(provider: provider, model: model)
        default: .thisMac
        }
    }
}

/// What the owner accepted before the first cloud transfer.
public struct CloudConsent: Codable, Equatable, Sendable {
    public var provider: String
    public var model: String
    public var acceptedAt: Date
    public var capture: FreefallSettings.Capture

    /// Shown on the Mac before consent: who gets what.
    public static func disclosure(provider: String, model: String, capture: FreefallSettings.Capture) -> [String] {
        let scope = switch capture {
        case .screen: "every window on the captured display"
        case .app(let app): "\(app)'s windows only"
        }
        return [
            "\(provider) receives screenshots of \(scope), the task text and accessibility text it reads.",
            "Speech is still transcribed on this Mac; only the resulting text is sent.",
            "Safety checks stay on this Mac (offline decider).",
            "\(provider) may charge your account for \(model).",
            "Your key stays in this Mac's Keychain and is given only to the Freefall service.",
        ]
    }

    public func covers(_ planner: FreefallSettings.Planner?, capture: FreefallSettings.Capture) -> Bool {
        guard case .cloud(let p, let m) = planner else { return false }
        return p == provider && m == model && capture == self.capture
    }
}

/// Where a Freefall runtime lives: bundled in the Mac app, or a development checkout.
public struct FreefallInstallation: Equatable, Sendable {
    public var python: URL
    public var executor: URL
    public var origin: String

    public init(python: URL, executor: URL, origin: String) {
        self.python = python
        self.executor = executor
        self.origin = origin
    }

    /// `Contents/Resources/Freefall/{python/bin/python3, freefall-client}`.
    public static func bundled(resources: URL) -> FreefallInstallation {
        let root = resources.appendingPathComponent("Freefall")
        return FreefallInstallation(python: root.appendingPathComponent("python/bin/python3"),
                                    executor: root.appendingPathComponent("freefall-client"), origin: "Built in")
    }

    /// A pinned checkout with `.venv` (`uv pip install -e .`) and `app/build/freefall-client` (`make app`).
    public static func checkout(_ root: URL) -> FreefallInstallation {
        FreefallInstallation(python: root.appendingPathComponent(".venv/bin/python"),
                             executor: root.appendingPathComponent("app/build/freefall-client"), origin: "Development checkout")
    }

    public func problems(fileManager: FileManager = .default) -> [String] {
        var problems: [String] = []
        if !fileManager.isExecutableFile(atPath: python.path) { problems.append("Freefall's Python runtime is missing (\(origin))") }
        if !fileManager.isExecutableFile(atPath: executor.path) { problems.append("Freefall's Mac executor is missing (\(origin))") }
        return problems
    }
}

/// The exact processes for one Freefall session. Pure: built and checked
/// before anything runs.
public struct FreefallLaunchPlan: Equatable, Sendable {
    public struct Command: Equatable, Sendable {
        public var executable: URL
        public var arguments: [String]
        public var environment: [String: String]
        public var workingDirectory: URL
    }

    public static let maxSocketPath = 103

    public var port: Int
    public var home: URL
    public var serve: Command
    public var executor: Command

    /// The executor's command, pointed at the approval relay instead of the service.
    public func executor(viaRelayPort relay: Int) -> Command {
        var command = executor
        if let index = command.arguments.firstIndex(of: "--brain"), index + 1 < command.arguments.count {
            command.arguments[index + 1] = "ws://127.0.0.1:\(relay)/v1/session"
        }
        return command
    }
    public var mcp: Command
    public var shimPath: URL
    /// Freefall's service with Moonlid's planner adjustments (`FreefallPlannerShim`).
    public var serveShimPath: URL

    public var brainURL: String { "ws://127.0.0.1:\(port)/v1/session" }
    public var controlSocket: URL { home.appendingPathComponent(".freefall/control-\(port).sock") }

    /// - Parameters:
    ///   - home: a private, short directory (it holds the control socket).
    ///   - modelEndpoint: loopback Ollama for local planners.
    ///   - secrets: only for an approved cloud planner, e.g. `["OPENROUTER_API_KEY": …]`.
    public static func make(installation: FreefallInstallation, settings: FreefallSettings, port: Int, home: URL,
                            modelEndpoint: LoopbackEndpoint, secrets: [String: String] = [:]) throws(AgentError) -> FreefallLaunchPlan {
        try make(installation: installation, settings: settings, port: port, home: home, modelEndpoint: modelEndpoint,
                 secrets: secrets, modelDigest: nil, testEnvironment: [:], testProvider: nil)
    }

    /// With the installed model's digest, which Live needs.
    public static func make(installation: FreefallInstallation, settings: FreefallSettings, port: Int, home: URL,
                            modelEndpoint: LoopbackEndpoint, secrets: [String: String] = [:],
                            modelDigest: String?) throws(AgentError) -> FreefallLaunchPlan {
        try make(installation: installation, settings: settings, port: port, home: home, modelEndpoint: modelEndpoint,
                 secrets: secrets, modelDigest: modelDigest, testEnvironment: [:], testProvider: nil)
    }

    /// Tests only: upstream's scripted `fake:` planners and their script file.
    static func make(installation: FreefallInstallation, settings: FreefallSettings, port: Int, home: URL,
                     modelEndpoint: LoopbackEndpoint, secrets: [String: String], modelDigest: String? = nil,
                     testEnvironment: [String: String], testProvider: String?,
                     reliability: [FreefallReliabilityRecord] = FreefallReliability.records) throws(AgentError) -> FreefallLaunchPlan {
        guard (1024...65535).contains(port) else { throw .rejected("Bad port") }
        guard let planner = settings.planner else { throw .notReady("Needs model") }
        // Live never launches for a model that hasn't shown it's reliable,
        // whatever the stored setting says.
        if settings.mode == .live, let why = FreefallReliability.verdict(for: planner, digest: modelDigest, records: reliability).reason {
            throw .rejected(why)
        }
        let socket = home.appendingPathComponent(".freefall/control-\(port).sock").path
        guard socket.utf8.count <= maxSocketPath else { throw .rejected("Freefall's working folder path is too long for its control socket") }

        var provider: String
        switch planner {
        case .local(let model):
            guard !model.isEmpty, !model.contains(where: { $0.isWhitespace }) else { throw .rejected("Choose a model") }
            provider = "ollama:\(model)"
        case .demo:
            guard settings.mode == .dryRun else { throw .rejected("The demo only runs as a dry run") }
            provider = "fake:demo"
        case .cloud(let vendor, let model):
            guard !secrets.isEmpty else { throw .notReady("Add your \(vendor) key on the Mac") }
            provider = "\(vendor):\(model)"
        }
        if let testProvider {
            guard testProvider.hasPrefix("fake:"), settings.mode == .dryRun else { throw .rejected("test planners are dry-run fakes only") }
            provider = testProvider
        }
        // Keys reach the service only for a cloud planner, and only the ones given.
        let keys = (planner == .demo || { if case .local = planner { true } else { false } }()) ? [:] : secrets

        var base = ChildEnvironmentBuilder.minimal(home: home.path)
        base["FREEFALL_PORT"] = String(port)
        base["PYTHONUNBUFFERED"] = "1"
        base["PYTHONDONTWRITEBYTECODE"] = "1"
        base.merge(testEnvironment) { _, new in new }

        var serveEnv = base
        serveEnv["FREEFALL_EXIT_WITH_APP"] = "1"
        serveEnv["FREEFALL_OLLAMA_BASE_URL"] = modelEndpoint.url.appendingPathComponent("v1").absoluteString
        serveEnv["FREEFALL_GROUNDER"] = "" // element lookups use Accessibility only, no remote grounder
        serveEnv["FREEFALL_MODELS_DIR"] = home.appendingPathComponent("speech-models").path
        // How Freefall reads this model's clicks (Freefall's coordinate_space setting),
        // and Moonlid's notes for a model on this Mac (FreefallPlannerShim).
        if case .local(let model) = planner {
            let space = FreefallModelProfile.profile(for: model).coordinateSpace
            if space != .auto { serveEnv["FREEFALL_COORDINATE_SPACE"] = space.rawValue }
            serveEnv[FreefallPlannerShim.notesVariable] = "local"
        }
        serveEnv.merge(keys) { _, new in new }

        let python = installation.python
        // `freefall serve`, through the planner shim (it runs Freefall's own CLI after its adjustments).
        let serveShim = home.appendingPathComponent(FreefallPlannerShim.fileName)
        let serve = Command(executable: python,
                            arguments: ["-I", "-B", "-u", serveShim.path, "serve", "--host", "127.0.0.1", "--port", String(port),
                                        "--provider", provider, "--decider", "local", "--stt", "whisper-local"],
                            environment: serveEnv, workingDirectory: home)

        var executorArgs = ["connect", "--brain", "ws://127.0.0.1:\(port)/v1/session", "--mode", settings.mode.rawValue,
                            "--confirmations", "on", "--interrupt-on-input", "yes"]
        switch settings.capture {
        case .screen: executorArgs += ["--capture", "screen"]
        case .app(let name): executorArgs += ["--capture", "app", "--target-app", name]
        }
        let executor = Command(executable: installation.executor, arguments: executorArgs, environment: base, workingDirectory: home)

        let shim = home.appendingPathComponent("skydive_freefall_mcp.py")
        let mcp = Command(executable: python, arguments: ["-I", "-B", "-u", shim.path], environment: base, workingDirectory: home)
        return FreefallLaunchPlan(port: port, home: home, serve: serve, executor: executor, mcp: mcp, shimPath: shim,
                                  serveShimPath: serveShim)
    }
}

/// Platform-neutral copy of the child environment rule (nothing inherited).
public enum ChildEnvironmentBuilder {
    public static func minimal(home: String, tmp: String? = nil) -> [String: String] {
        ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": home, "TMPDIR": tmp ?? home, "LANG": "en_US.UTF-8"]
    }
}

/// `freefall mcp` with one change: if it can't reach the session the Mac
/// started (no executor attached), it fails instead of silently starting its
/// own session that would capture the screen itself. Everything else is
/// upstream's bridge. Written next to the control socket at launch.
public enum FreefallBridgeShim {
    public static let source = #"""
    """Skydive Remote: `freefall mcp`, fail-closed.

    Upstream's bridge falls back to an in-process Session (with its own screen
    capture) when the control socket is offline. Here that fallback raises, so
    every tool either reaches the session Skydive Remote started or errors.
    """
    import sys

    import freefall.mcp as bridge


    class _NoLocalSession:
        def __init__(self, *args, **kwargs):
            raise RuntimeError("executor not attached: nothing was run")


    bridge.Session = _NoLocalSession

    from freefall.cli import main  # noqa: E402

    sys.exit(main(["mcp"]))
    """#
}

/// Reads Freefall task objects (`{"task_id", "state", "notes", …}`).
public enum FreefallTaskState {
    public static func read(_ object: [String: JSONValue]?) -> AgentTaskState {
        guard let object, let state = object["state"]?.stringValue else { return .unknown("no task state") }
        let notes = object["notes"]?.arrayValue?.compactMap(\.stringValue) ?? []
        switch state {
        case "active", "queued": return .running(notes.last)
        case "done": return .completed(notes.first)
        // Upstream reports every failure as "stopped" with the reason in notes.
        case "stopped": return notes.isEmpty ? .stopped : .failed(notes.joined(separator: " "))
        default: return .unknown("reported \"\(state.prefix(40))\"")
        }
    }
}
