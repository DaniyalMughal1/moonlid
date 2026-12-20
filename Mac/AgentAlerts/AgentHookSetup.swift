import Foundation
import SkydiveCore
import SkydiveMac

/// Installs and removes Moonlid's entries in an agent's own hook settings, only
/// when the owner presses Enable or Remove, after a preview. Other hooks and
/// settings stay as they are; a one-time backup is kept; a file that changed
/// while Moonlid was editing it is left alone. Managed policy is respected.
@MainActor
struct AgentHookSetup {
    nonisolated static let helperName = "MoonlidAgentHook"
    nonisolated static let markerArgument = "--moonlid-alerts"

    let folder: URL
    let home: URL
    let environment: [String: String]

    init(folder: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser,
         environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.folder = folder
        self.home = home
        self.environment = environment
    }

    var helperURL: URL { folder.appendingPathComponent(Self.helperName) }
    var backupFolder: URL { folder.appendingPathComponent("Backups", isDirectory: true) }

    func layout(_ source: AlertSource) -> HookConfigLayout { source == .codex ? .codex : .claude }

    func settingsFile(_ source: AlertSource) -> URL {
        source == .codex ? AgentHookLocations.codexHooks(homeDirectory: home, environment: environment)
                         : AgentHookLocations.claudeUserSettings(homeDirectory: home, environment: environment)
    }

    static func marker() throws -> AgentHookMarker { try AgentHookMarker([helperName, markerArgument]) }

    /// What Moonlid writes: the helper, async (it can't block or decide), a short timeout.
    func spec(_ source: AlertSource) throws -> AgentHookSpec {
        let command = try AgentHookShellCommand.make(executable: helperURL.path,
                                                    arguments: [source == .codex ? "codex" : "claude", Self.markerArgument])
        let waiting = source == .codex ? "request_user_input" : "AskUserQuestion|ExitPlanMode"
        let triggers: [AgentHookSpec.Trigger]
        if source == .codex {
            triggers = [
                .init(event: "UserPromptSubmit"), .init(event: "PermissionRequest"),
                .init(event: "PreToolUse", matcher: waiting), .init(event: "PostToolUse"),
                .init(event: "Stop"), .init(event: "SubagentStop"), .init(event: "Interrupt"),
                .init(event: "SessionEnd"),
            ]
        } else {
            triggers = [
                .init(event: "UserPromptSubmit"), .init(event: "PermissionRequest"),
                .init(event: "PreToolUse", matcher: waiting), .init(event: "PostToolUse", matcher: waiting),
                .init(event: "PostToolUseFailure", matcher: waiting),
                .init(event: "Notification",
                      matcher: "permission_prompt|elicitation_dialog|elicitation_url_dialog|elicitation_complete|elicitation_response|agent_needs_input"),
                .init(event: "Elicitation"), .init(event: "ElicitationResult"),
                // No Interrupt: Claude Code 2.1.318 rejects that event name (checked against the CLI).
                .init(event: "Stop"), .init(event: "StopFailure"), .init(event: "SubagentStop"),
                .init(event: "SessionEnd"),
            ]
        }
        return try AgentHookSpec(triggers: triggers, handler: .init(command: command, async: true, timeout: 5),
                                 marker: Self.marker())
    }

    // MARK: Status

    func isInstalled(_ source: AlertSource) -> Bool {
        let fm = FileManager.default
        switch source {
        case .claudeCode:
            return ClaudeAgentsReader.locate(home: home) != nil
                || fm.fileExists(atPath: home.appendingPathComponent(".claude").path)
        case .codex:
            let codexHome = settingsFile(.codex).deletingLastPathComponent()
            return fm.fileExists(atPath: codexHome.path)
                || ["/opt/homebrew/bin/codex", "/usr/local/bin/codex"].contains { fm.isExecutableFile(atPath: $0) }
        default:
            return false
        }
    }

    func policy(_ source: AlertSource) -> HookPolicyVerdict {
        switch source {
        case .codex:
            return CodexHookPolicy(userConfigFile: AgentHookLocations.codexConfig(homeDirectory: home, environment: environment))
                .evaluate()
        default:
            return ManagedHookPolicy(userSettingsFile: settingsFile(.claudeCode)).evaluate()
        }
    }

    func state(_ source: AlertSource) -> AgentAlertService.HookState {
        if case .blocked(let reason) = policy(source) { return .blocked(reason) }
        guard let spec = try? spec(source) else { return .unknown }
        let data = try? HookConfigFile(url: settingsFile(source)).read().data
        switch HookConfigEditor.status(of: data ?? nil, spec: spec, layout: layout(source)) {
        case .installed: return FileManager.default.isExecutableFile(atPath: helperURL.path) ? .enabled : .changed
        case .partial, .outdated: return .changed
        case .unreadable(let reason): return .blocked("settings file unreadable: \(reason)")
        case .notInstalled: return isInstalled(source) ? .notInstalled : .notFound
        }
    }

    // MARK: Preview, enable, remove

    struct Preview {
        var file: String
        var lines: [String]
        var changed: Bool
        var needsTrust: Bool
    }

    func previewEnable(_ source: AlertSource) throws -> Preview {
        let file = HookConfigFile(url: settingsFile(source))
        let plan = try HookConfigEditor.planEnable(current: try file.read().data, spec: spec(source), layout: layout(source))
        return Preview(file: displayPath(settingsFile(source)), lines: plan.previewLines, changed: plan.changed,
                       needsTrust: plan.needsUserTrust)
    }

    func previewRemove(_ source: AlertSource) throws -> Preview {
        let file = HookConfigFile(url: settingsFile(source))
        let plan = try HookConfigEditor.planRemove(current: try file.read().data, marker: Self.marker(), layout: layout(source))
        return Preview(file: displayPath(settingsFile(source)), lines: plan.previewLines, changed: plan.changed, needsTrust: false)
    }

    /// Copies the helper next to the socket, then writes the agent's settings.
    func enable(_ source: AlertSource) throws -> Preview {
        if case .blocked(let reason) = policy(source) { throw SetupError.blocked(reason) }
        try installHelper()
        let file = HookConfigFile(url: settingsFile(source))
        let snapshot = try file.read()
        let plan = try HookConfigEditor.planEnable(current: snapshot.data, spec: spec(source), layout: layout(source))
        if plan.changed {
            try FileManager.default.createDirectory(at: settingsFile(source).deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try file.write(plan.data, expecting: snapshot.fingerprint, backupDirectory: backupFolder)
        }
        return Preview(file: displayPath(settingsFile(source)), lines: plan.previewLines, changed: plan.changed,
                       needsTrust: plan.needsUserTrust)
    }

    func remove(_ source: AlertSource) throws -> Preview {
        let url = settingsFile(source)
        let file = HookConfigFile(url: url)
        let snapshot = try file.read()
        let plan = try HookConfigEditor.planRemove(current: snapshot.data, marker: Self.marker(), layout: layout(source))
        if plan.changed {
            // A file Moonlid created holding nothing else goes away again.
            let createdByMoonlid = FileManager.default.fileExists(atPath: (try file.backupURL(in: backupFolder)).path + "-absent")
            if plan.leavesEmptyDocument, createdByMoonlid {
                try file.delete(expecting: snapshot.fingerprint, backupDirectory: backupFolder)
            } else {
                try file.write(plan.data, expecting: snapshot.fingerprint, backupDirectory: backupFolder)
            }
        }
        // No agent uses the helper any more: remove the copy too.
        if !AlertSource.allCases.contains(where: { $0 != source && state($0) == .enabled }) {
            try? FileManager.default.removeItem(at: helperURL)
        }
        return Preview(file: displayPath(url), lines: plan.previewLines, changed: plan.changed, needsTrust: false)
    }

    /// Runs the installed helper the way an agent would, with a test event that never alerts.
    func test(_ source: AlertSource) async -> Bool {
        let helper = helperURL
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { return false }
        let input = "{\"hook_event_name\":\"SessionStart\",\"session_id\":\"\(AgentAlertService.testSessionID)\"}"
        return await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = helper
            process.arguments = [source == .codex ? "codex" : "claude", Self.markerArgument]
            let stdin = Pipe()
            process.standardInput = stdin
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return false }
            stdin.fileHandleForWriting.write(Data(input.utf8))
            try? stdin.fileHandleForWriting.close()
            process.waitUntilExit()
            return process.terminationStatus == 0
        }.value
    }

    enum SetupError: Error, CustomStringConvertible {
        case blocked(String), helperMissing
        var description: String {
            switch self {
            case .blocked(let reason): return "Hooks aren't allowed here (\(reason))"
            case .helperMissing: return "The hook helper is missing from Moonlid.app"
            }
        }
    }

    private func installHelper() throws {
        guard let bundled = Bundle.main.url(forAuxiliaryExecutable: Self.helperName) else { throw SetupError.helperMissing }
        try AgentHookListener.prepare(folder)
        let temp = folder.appendingPathComponent(Self.helperName + ".new")
        try? FileManager.default.removeItem(at: temp)
        try FileManager.default.copyItem(at: bundled, to: temp)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: temp.path)
        guard rename(temp.path, helperURL.path) == 0 else {
            try? FileManager.default.removeItem(at: temp)
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private func displayPath(_ url: URL) -> String {
        let path = url.path
        return path.hasPrefix(home.path) ? "~" + path.dropFirst(home.path.count) : path
    }
}
