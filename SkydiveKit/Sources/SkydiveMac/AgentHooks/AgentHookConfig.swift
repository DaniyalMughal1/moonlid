// AgentHookConfig: plans adding and removing one app's own hooks in a Claude
// Code settings file or a Codex hooks file, leaving everything else alone.
//
// File shapes, as confirmed on 2026-12-19:
//
// Claude Code (https://code.claude.com/docs/en/hooks,
// https://code.claude.com/docs/en/settings): user settings live in
// `~/.claude/settings.json`, or `$CLAUDE_CONFIG_DIR/settings.json` when that
// variable is set, next to every other setting:
//   {"hooks": {"<Event>": [{"matcher": "<optional>", "hooks": [
//       {"type": "command", "command": "<shell>", "async": true, "timeout": 5}]}]}}
// Matchers made only of letters, digits, `_`, `-`, spaces, `,` and `|` are exact
// names (a `|` or `,` list); anything else is an unanchored regex; "", "*" or no
// matcher match everything. These events have no matcher support (a matcher
// there is silently ignored): UserPromptSubmit, PostToolBatch, Stop,
// TeammateIdle, TaskCreated, TaskCompleted, WorktreeCreate, WorktreeRemove,
// MessageDisplay, CwdChanged. `timeout` is in seconds.
//
// Codex (fetched https://developers.openai.com/codex/hooks, which answers 308
// and redirects to https://learn.chatgpt.com/docs/hooks):
// - The user file is `$CODEX_HOME/hooks.json`, or `~/.codex/hooks.json` when
//   CODEX_HOME is unset. (Codex also reads project `.codex/hooks.json`,
//   `/etc/codex/hooks.json` and inline `[hooks]` tables in config.toml; a layer
//   with both formats loads both and warns.)
// - Events sit under a top-level `"hooks"` object, exactly like Claude Code,
//   not at the top level. The only other documented top-level key is an
//   optional `"description"` string, which is metadata.
// - Each event holds matcher groups `{"matcher": "<regex>", "hooks": [...]}`.
//   Command handlers: `"type": "command"`, `"command"` (shell string, run in the
//   session's cwd), optional `"timeout"` (seconds, default 600), `"async"` (runs
//   in the background; SessionEnd always runs synchronously), `"statusMessage"`,
//   `"commandWindows"`.
// - `matcher` is a regex; "", "*" or omitted match everything. It is ignored
//   for UserPromptSubmit, Stop, Interrupt, PreModelRequest and PostModelRequest.
// - Non-managed hooks must be reviewed and trusted before they run (`/hooks` in
//   the CLI, Settings > Hooks in the app). Trust is recorded against the hook's
//   hash, so a new or changed hook is skipped until the user trusts it again:
//   `HookConfigLayout.requiresUserTrust` / `HookConfigPlan.needsUserTrust`.
//
// Because both files share one shape, `HookConfigLayout` only changes which
// events drop the matcher and whether the user has to trust new hooks.

import Foundation

// MARK: - Layout

/// Which agent's hook file is being edited.
public enum HookConfigLayout: String, Sendable, CaseIterable {
    /// `~/.claude/settings.json` (Claude Code).
    case claude
    /// `$CODEX_HOME/hooks.json` (Codex).
    case codex

    public var displayName: String {
        switch self {
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        }
    }

    /// True when a hook added or changed in this file does not run until the
    /// user trusts it in the agent (Codex: `/hooks` in the CLI).
    public var requiresUserTrust: Bool { self == .codex }

    /// Events for which the agent ignores `matcher`; the editor never writes a
    /// matcher for them.
    public var eventsIgnoringMatcher: Set<String> {
        switch self {
        case .claude:
            return ["UserPromptSubmit", "PostToolBatch", "Stop", "TeammateIdle", "TaskCreated", "TaskCompleted",
                    "WorktreeCreate", "WorktreeRemove", "MessageDisplay", "CwdChanged"]
        case .codex:
            return ["UserPromptSubmit", "Stop", "Interrupt", "PreModelRequest", "PostModelRequest"]
        }
    }

    public func ignoresMatcher(forEvent event: String) -> Bool {
        eventsIgnoringMatcher.contains(event)
    }
}

// MARK: - Default locations

/// Where the agents keep the files this module reads and writes.
public enum AgentHookLocations {
    public static let claudeManagedSettingsFile = URL(fileURLWithPath: "/Library/Application Support/ClaudeCode/managed-settings.json")
    public static let claudeManagedSettingsDropInDirectory = URL(fileURLWithPath: "/Library/Application Support/ClaudeCode/managed-settings.d", isDirectory: true)
    public static let claudeManagedPreferenceDomain = "com.anthropic.claudecode"
    public static let codexRequirementsFile = URL(fileURLWithPath: "/etc/codex/requirements.toml")
    public static let codexManagedConfigFile = URL(fileURLWithPath: "/etc/codex/managed_config.toml")
    public static let codexManagedPreferenceDomain = "com.openai.codex"

    /// `$CLAUDE_CONFIG_DIR/settings.json`, else `~/.claude/settings.json`.
    public static func claudeUserSettings(homeDirectory: URL, environment: [String: String] = [:]) -> URL {
        configDirectory(environment["CLAUDE_CONFIG_DIR"], home: homeDirectory, fallback: ".claude")
            .appendingPathComponent("settings.json", isDirectory: false)
    }

    /// `$CODEX_HOME/hooks.json`, else `~/.codex/hooks.json`.
    public static func codexHooks(homeDirectory: URL, environment: [String: String] = [:]) -> URL {
        configDirectory(environment["CODEX_HOME"], home: homeDirectory, fallback: ".codex")
            .appendingPathComponent("hooks.json", isDirectory: false)
    }

    /// `$CODEX_HOME/config.toml`, else `~/.codex/config.toml`.
    public static func codexConfig(homeDirectory: URL, environment: [String: String] = [:]) -> URL {
        configDirectory(environment["CODEX_HOME"], home: homeDirectory, fallback: ".codex")
            .appendingPathComponent("config.toml", isDirectory: false)
    }

    private static func configDirectory(_ override: String?, home: URL, fallback: String) -> URL {
        if let override, !override.isEmpty {
            if override == "~" { return home }
            if override.hasPrefix("~/") { return home.appendingPathComponent(String(override.dropFirst(2)), isDirectory: true) }
            if override.hasPrefix("/") { return URL(fileURLWithPath: override, isDirectory: true) }
            return home.appendingPathComponent(override, isDirectory: true)
        }
        return home.appendingPathComponent(fallback, isDirectory: true)
    }
}

// MARK: - Errors

public enum HookConfigError: Error, Sendable, Equatable, CustomStringConvertible {
    /// The file is not valid JSON; it is never overwritten.
    case invalidJSON(String)
    /// The file is valid JSON but its top level is not an object.
    case notAnObject
    /// Something under `hooks` has a shape the agent wouldn't accept either.
    case unexpectedStructure(path: String, reason: String)
    /// A key on the path the editor would change appears twice, so it is
    /// unclear which copy the agent uses.
    case ambiguousDuplicateKey(path: String)
    /// The app's own spec or command is unusable.
    case invalidSpec(String)

    public var description: String {
        switch self {
        case let .invalidJSON(detail): return detail
        case .notAnObject: return "The file doesn't contain a JSON object."
        case let .unexpectedStructure(path, reason): return "Unexpected hook settings: \(path) \(reason)."
        case let .ambiguousDuplicateKey(path): return "The key at \(path) appears more than once."
        case let .invalidSpec(detail): return detail
        }
    }
}

// MARK: - The app's hooks

/// Identifies the app's own handlers: a handler is the app's when its
/// `command` contains every one of `substrings` (literal, byte-for-byte), e.g.
/// the helper's file name `moonlid-agent-hook` and the argument `--moonlid-hook`.
public struct AgentHookMarker: Sendable, Hashable {
    public let substrings: [String]

    public init(_ substrings: [String]) throws {
        guard !substrings.isEmpty, substrings.allSatisfy({ !$0.isEmpty }) else {
            throw HookConfigError.invalidSpec("A hook marker needs at least one non-empty substring.")
        }
        self.substrings = substrings
    }

    public func matches(command: String) -> Bool {
        let haystack = Array(command.utf8)
        return substrings.allSatisfy { HookConfigText.contains(haystack, Array($0.utf8)) }
    }
}

/// The hooks one app owns in one agent's file: a list of triggers and the one
/// command handler they all run.
public struct AgentHookSpec: Sendable, Hashable {
    public struct Trigger: Sendable, Hashable {
        public let event: String
        /// Nil writes no `matcher` key. Ignored (never written) for events the
        /// layout says have no matcher support.
        public let matcher: String?

        public init(event: String, matcher: String? = nil) {
            self.event = event
            self.matcher = matcher
        }
    }

    public struct Handler: Sendable, Hashable {
        public let command: String
        public let isAsync: Bool
        /// Seconds; nil leaves the agent's default.
        public let timeout: Int?

        public init(command: String, async isAsync: Bool, timeout: Int?) {
            self.command = command
            self.isAsync = isAsync
            self.timeout = timeout
        }
    }

    public let triggers: [Trigger]
    public let handler: Handler
    public let marker: AgentHookMarker

    /// Throws `.invalidSpec` for no triggers, an empty event name, a repeated
    /// trigger, a non-positive timeout, or a command the marker doesn't match
    /// (the editor could then never recognise its own entries).
    public init(triggers: [Trigger], handler: Handler, marker: AgentHookMarker) throws {
        guard !triggers.isEmpty else { throw HookConfigError.invalidSpec("A hook spec needs at least one trigger.") }
        for (i, trigger) in triggers.enumerated() {
            guard !trigger.event.isEmpty, !trigger.event.unicodeScalars.contains(where: { $0.value < 0x20 }) else {
                throw HookConfigError.invalidSpec("Hook event names must be non-empty text.")
            }
            let repeated = triggers[..<i].contains {
                HookConfigText.same($0.event, trigger.event) && HookConfigText.same($0.matcher, trigger.matcher)
            }
            guard !repeated else { throw HookConfigError.invalidSpec("The trigger \(trigger.event) is listed twice.") }
        }
        guard !handler.command.isEmpty, marker.matches(command: handler.command) else {
            throw HookConfigError.invalidSpec("The hook command must contain the marker \(marker.substrings).")
        }
        if let timeout = handler.timeout, timeout <= 0 {
            throw HookConfigError.invalidSpec("A hook timeout must be at least 1 second.")
        }
        self.triggers = triggers
        self.handler = handler
        self.marker = marker
    }
}

/// Builds the `command` string for a handler.
public enum AgentHookShellCommand {
    /// Joins an absolute executable path and fixed arguments into one POSIX
    /// shell command, single-quoting every word that needs it (paths like
    /// ".../Application Support/..." contain spaces).
    public static func make(executable: String, arguments: [String] = []) throws -> String {
        guard executable.hasPrefix("/") else {
            throw HookConfigError.invalidSpec("The hook helper path must be absolute: \(executable)")
        }
        let words = [executable] + arguments
        guard !words.contains(where: { $0.unicodeScalars.contains("\u{0}") }) else {
            throw HookConfigError.invalidSpec("Hook command words can't contain NUL characters.")
        }
        return words.map(quote).joined(separator: " ")
    }

    /// One shell word: unchanged when it only uses `A-Z a-z 0-9 _ + : , . / -`
    /// (plain in sh, bash, zsh and fish alike), otherwise wrapped in single
    /// quotes with each `'` written as `'\''`.
    public static func quote(_ word: String) -> String {
        let safe = !word.isEmpty && word.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"):
                return true
            default:
                return "_+:,./-".utf8.contains(byte)
            }
        }
        if safe { return word }
        return "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// A short, readable form of a command for previews: the executable's file
    /// name plus its arguments, leaving out words equal to a marker substring.
    /// `'/…/Application Support/Moonlid/moonlid-agent-hook' --moonlid-hook claude`
    /// becomes `moonlid-agent-hook claude`.
    public static func summary(of command: String, hiding marker: AgentHookMarker? = nil) -> String {
        let limit = 80
        guard let words = splitWords(command), let first = words.first else {
            return command.count > limit ? String(command.prefix(limit - 1)) + "…" : command
        }
        let name = first.split(separator: "/").last.map(String.init) ?? first
        let hidden = marker?.substrings ?? []
        let rest = words.dropFirst().filter { word in !hidden.contains(where: { HookConfigText.same($0, word) }) }
        let text = ([name] + rest).joined(separator: " ")
        return text.count > limit ? String(text.prefix(limit - 1)) + "…" : text
    }

    /// Splits a command into words the way a POSIX shell would for simple
    /// commands (quotes and backslashes); nil when a quote is left open.
    static func splitWords(_ command: String) -> [String]? {
        let scalars = Array(command.unicodeScalars)
        var words: [String] = []
        var current = String.UnicodeScalarView()
        var inWord = false
        var i = 0
        while i < scalars.count {
            let c = scalars[i]
            switch c {
            case " ", "\t", "\n":
                if inWord { words.append(String(current)); current = String.UnicodeScalarView(); inWord = false }
                i += 1
            case "'":
                inWord = true
                i += 1
                while i < scalars.count, scalars[i] != "'" { current.append(scalars[i]); i += 1 }
                guard i < scalars.count else { return nil }
                i += 1
            case "\"":
                inWord = true
                i += 1
                while i < scalars.count, scalars[i] != "\"" {
                    if scalars[i] == "\\", i + 1 < scalars.count, "\"\\$`\n".unicodeScalars.contains(scalars[i + 1]) { i += 1 }
                    current.append(scalars[i])
                    i += 1
                }
                guard i < scalars.count else { return nil }
                i += 1
            case "\\":
                inWord = true
                i += 1
                if i < scalars.count { current.append(scalars[i]); i += 1 }
            default:
                inWord = true
                current.append(c)
                i += 1
            }
        }
        if inWord { words.append(String(current)) }
        return words
    }
}

// MARK: - Status and plans

public enum HookInstallStatus: Sendable, Equatable {
    /// None of the app's handlers are in the file.
    case notInstalled
    /// Exactly the spec's hooks are present and current.
    case installed
    /// Some of the spec's events have no app handler yet; the rest are current.
    case partial(missing: [String])
    /// App handlers exist but differ from the spec (command, async, timeout,
    /// matcher, extra copies, or events the spec no longer uses).
    case outdated(events: [String])
    /// The file can't be read safely; the reason is shown to the user.
    case unreadable(reason: String)
}

/// One line of a plan's preview.
public struct HookConfigChange: Sendable, Equatable {
    public enum Kind: String, Sendable {
        case add = "+"
        case update = "~"
        case remove = "-"
    }

    public let kind: Kind
    public let event: String
    public let matcher: String?
    /// The full command written (add/update) or removed.
    public let command: String
    /// `AgentHookShellCommand.summary` of `command`.
    public let summary: String

    public init(kind: Kind, event: String, matcher: String?, command: String, summary: String) {
        self.kind = kind
        self.event = event
        self.matcher = matcher
        self.command = command
        self.summary = summary
    }

    /// e.g. `+ PermissionRequest → moonlid-agent-hook claude` or
    /// `- PreToolUse [Bash] → moonlid-agent-hook claude`.
    public var previewLine: String {
        let matcherText = matcher.map { " [\($0)]" } ?? ""
        return "\(kind.rawValue) \(event)\(matcherText) → \(summary)"
    }
}

/// The result of planning an edit. Write `data` only when `changed` is true.
public struct HookConfigPlan: Sendable, Equatable {
    /// The complete new file. When `changed` is false this is the original
    /// bytes unchanged (empty for a missing file).
    public let data: Data
    public let changed: Bool
    public let changes: [HookConfigChange]
    /// The new document is `{}`: the caller may delete a file it created
    /// instead of writing an empty object.
    public let leavesEmptyDocument: Bool
    /// A hook is added or changed in a file whose agent makes the user trust
    /// new hooks before they run (Codex: `/hooks`).
    public let needsUserTrust: Bool

    public var previewLines: [String] { changes.map(\.previewLine) }
    public var preview: String { changes.isEmpty ? "No changes." : previewLines.joined(separator: "\n") }
}

// MARK: - Editor

/// Pure planning: bytes in, bytes out. Nothing here touches the file system.
///
/// Rules: the app's handlers live in their own matcher groups; a user's group
/// never gains a handler and is never rewritten (if an app handler sits inside
/// a user's group, only that handler is taken out). Enabling makes the app's
/// footprint exactly the spec: current groups are kept byte-for-byte, outdated
/// ones are rewritten in place, missing ones are appended, and app groups for
/// triggers the spec no longer has are removed. Removing takes out only app
/// handlers; a group, event list or `hooks` object is deleted only when that
/// removal emptied it. Every other key, value, order and number text is kept.
/// A missing or blank file counts as `{}`. Invalid JSON, a non-object top
/// level, a malformed `hooks` tree or a duplicated key on the edited path is
/// refused with `HookConfigError`, so it is never overwritten.
///
/// Output uses the original file's indentation unit (2 spaces when it can't be
/// told) and keeps whether it ended with a newline. Line endings become LF.
/// So enabling and then removing gives back the original bytes when the
/// original was written in that style, except that an event list or `hooks`
/// object which was empty before enabling is gone afterwards (the editor keeps
/// no history; it only knows the removal emptied it).
public enum HookConfigEditor {
    public static func status(of current: Data?, spec: AgentHookSpec, layout: HookConfigLayout) -> HookInstallStatus {
        do {
            let document = try HooksDocument(current)
            let result = reconcile(document.hooks, wanted: wantedTriggers(spec, layout), handler: spec.handler, marker: spec.marker)
            guard result.foundAppHandler else { return .notInstalled }
            let stale = uniqueEvents(result.changes.filter { $0.kind != .add })
            if !stale.isEmpty { return .outdated(events: stale) }
            let missing = uniqueEvents(result.changes.filter { $0.kind == .add })
            if !missing.isEmpty { return .partial(missing: missing) }
            return .installed
        } catch let error as HookConfigError {
            return .unreadable(reason: error.description)
        } catch {
            return .unreadable(reason: String(describing: error))
        }
    }

    public static func planEnable(current: Data?, spec: AgentHookSpec, layout: HookConfigLayout) throws -> HookConfigPlan {
        let document = try HooksDocument(current)
        let result = reconcile(document.hooks, wanted: wantedTriggers(spec, layout), handler: spec.handler, marker: spec.marker)
        return document.plan(current: current, newHooks: result.hooks, changes: result.changes, layout: layout)
    }

    public static func planRemove(current: Data?, marker: AgentHookMarker, layout: HookConfigLayout) throws -> HookConfigPlan {
        let document = try HooksDocument(current)
        let result = reconcile(document.hooks, wanted: [], handler: nil, marker: marker)
        return document.plan(current: current, newHooks: result.hooks, changes: result.changes, layout: layout)
    }

    // MARK: Reconciliation

    private struct Wanted {
        let event: String
        var matchers: [String?]
    }

    private struct Reconciliation {
        var hooks: [OrderedJSONMember]
        var changes: [HookConfigChange]
        var foundAppHandler: Bool
    }

    private enum GroupKind { case user, app, mixed }

    private static func wantedTriggers(_ spec: AgentHookSpec, _ layout: HookConfigLayout) -> [Wanted] {
        var result: [Wanted] = []
        for trigger in spec.triggers {
            let matcher = layout.ignoresMatcher(forEvent: trigger.event) ? nil : trigger.matcher
            if let i = result.firstIndex(where: { HookConfigText.same($0.event, trigger.event) }) {
                if !result[i].matchers.contains(where: { HookConfigText.same($0, matcher) }) {
                    result[i].matchers.append(matcher)
                }
            } else {
                result.append(Wanted(event: trigger.event, matchers: [matcher]))
            }
        }
        return result
    }

    private static func reconcile(_ hooks: [OrderedJSONMember], wanted: [Wanted], handler: AgentHookSpec.Handler?,
                                  marker: AgentHookMarker) -> Reconciliation {
        var out: [OrderedJSONMember] = []
        var changes: [HookConfigChange] = []
        var found = false
        var seenWanted = Set<Int>()

        func change(_ kind: HookConfigChange.Kind, _ event: String, _ matcher: String?, _ command: String) {
            changes.append(HookConfigChange(kind: kind, event: event, matcher: matcher, command: command,
                                            summary: AgentHookShellCommand.summary(of: command, hiding: marker)))
        }

        for member in hooks {
            let event = member.key
            let groups = member.value.arrayValue ?? []
            // Event names are unique here (a duplicated one is refused on load).
            let wantedIndex = wanted.firstIndex { HookConfigText.same($0.event, event) }
            if let wantedIndex { seenWanted.insert(wantedIndex) }
            let matchers = wantedIndex.map { wanted[$0].matchers } ?? []
            let kinds = groups.map { classify($0, marker) }
            if kinds.contains(where: { $0 != .user }) { found = true }

            // Pair each wanted matcher with an existing app group: same matcher
            // first, then any spare app group (rewritten in place).
            let appGroups = kinds.indices.filter { kinds[$0] == .app }
            var groupForTrigger = [Int?](repeating: nil, count: matchers.count)
            var taken = Set<Int>()
            for (t, matcher) in matchers.enumerated() {
                if let g = appGroups.first(where: { !taken.contains($0) && HookConfigText.same(groupMatcher(groups[$0]), matcher) }) {
                    groupForTrigger[t] = g
                    taken.insert(g)
                }
            }
            for t in matchers.indices where groupForTrigger[t] == nil {
                if let g = appGroups.first(where: { !taken.contains($0) }) {
                    groupForTrigger[t] = g
                    taken.insert(g)
                }
            }
            var triggerForGroup: [Int: Int] = [:]
            for (t, g) in groupForTrigger.enumerated() { if let g { triggerForGroup[g] = t } }

            var newGroups: [OrderedJSON] = []
            for (g, group) in groups.enumerated() {
                switch kinds[g] {
                case .user:
                    newGroups.append(group)
                case .mixed:
                    let (trimmed, removed) = removingAppHandlers(from: group, marker)
                    for command in removed { change(.remove, event, groupMatcher(group), command) }
                    newGroups.append(trimmed)
                case .app:
                    if let t = triggerForGroup[g], let handler {
                        if isCurrent(group, matcher: matchers[t], handler: handler) {
                            newGroups.append(group)
                        } else {
                            newGroups.append(rewritten(group, matcher: matchers[t], handler: handler))
                            change(.update, event, matchers[t], handler.command)
                        }
                    } else {
                        for command in commands(in: group) { change(.remove, event, groupMatcher(group), command) }
                    }
                }
            }
            if let handler {
                for (t, matcher) in matchers.enumerated() where groupForTrigger[t] == nil {
                    newGroups.append(newGroup(matcher: matcher, handler: handler))
                    change(.add, event, matcher, handler.command)
                }
            }
            // Drop the event only when this removal emptied it.
            if newGroups.isEmpty && !groups.isEmpty { continue }
            out.append(OrderedJSONMember(event, .array(newGroups)))
        }

        if let handler {
            for (i, item) in wanted.enumerated() where !seenWanted.contains(i) {
                let groups = item.matchers.map { newGroup(matcher: $0, handler: handler) }
                out.append(OrderedJSONMember(item.event, .array(groups)))
                for matcher in item.matchers { change(.add, item.event, matcher, handler.command) }
            }
        }
        return Reconciliation(hooks: out, changes: changes, foundAppHandler: found)
    }

    private static func uniqueEvents(_ changes: [HookConfigChange]) -> [String] {
        var events: [String] = []
        for change in changes where !events.contains(where: { HookConfigText.same($0, change.event) }) {
            events.append(change.event)
        }
        return events
    }

    private static func isAppHandler(_ handler: OrderedJSON, _ marker: AgentHookMarker) -> Bool {
        guard let command = handler["command"]?.stringValue else { return false }
        return marker.matches(command: command)
    }

    private static func handlers(of group: OrderedJSON) -> [OrderedJSON] {
        group["hooks"]?.arrayValue ?? []
    }

    private static func classify(_ group: OrderedJSON, _ marker: AgentHookMarker) -> GroupKind {
        let all = handlers(of: group)
        let apps = all.filter { isAppHandler($0, marker) }.count
        if apps == 0 { return .user }
        return apps == all.count ? .app : .mixed
    }

    private static func groupMatcher(_ group: OrderedJSON) -> String? {
        group["matcher"]?.stringValue
    }

    private static func commands(in group: OrderedJSON) -> [String] {
        handlers(of: group).compactMap { $0["command"]?.stringValue }
    }

    private static func removingAppHandlers(from group: OrderedJSON, _ marker: AgentHookMarker) -> (OrderedJSON, [String]) {
        guard var members = group.objectMembers,
              let i = members.lastIndex(where: { HookConfigText.same($0.key, "hooks") }),
              let list = members[i].value.arrayValue else { return (group, []) }
        let removed = list.filter { isAppHandler($0, marker) }.compactMap { $0["command"]?.stringValue }
        members[i].value = .array(list.filter { !isAppHandler($0, marker) })
        return (.object(members), removed)
    }

    private static func handlerJSON(_ handler: AgentHookSpec.Handler) -> OrderedJSON {
        var members = [OrderedJSONMember("type", .string("command")), OrderedJSONMember("command", .string(handler.command))]
        if handler.isAsync { members.append(OrderedJSONMember("async", .bool(true))) }
        if let timeout = handler.timeout { members.append(OrderedJSONMember("timeout", .integer(timeout))) }
        return .object(members)
    }

    private static func newGroup(matcher: String?, handler: AgentHookSpec.Handler) -> OrderedJSON {
        var members: [OrderedJSONMember] = []
        if let matcher { members.append(OrderedJSONMember("matcher", .string(matcher))) }
        members.append(OrderedJSONMember("hooks", .array([handlerJSON(handler)])))
        return .object(members)
    }

    private static func isCurrent(_ group: OrderedJSON, matcher: String?, handler: AgentHookSpec.Handler) -> Bool {
        guard HookConfigText.same(groupMatcher(group), matcher) else { return false }
        let list = handlers(of: group)
        guard list.count == 1, let members = list[0].objectMembers else { return false }
        var sawType = false, sawCommand = false, sawAsync = false, sawTimeout = false
        for member in members {
            switch member.key {
            case "type":
                guard HookConfigText.same(member.value.stringValue, "command") else { return false }
                sawType = true
            case "command":
                guard HookConfigText.same(member.value.stringValue, handler.command) else { return false }
                sawCommand = true
            case "async":
                guard member.value.boolValue == handler.isAsync else { return false }
                sawAsync = true
            case "timeout":
                guard let timeout = handler.timeout, let number = member.value.numberValue,
                      number.intValue == timeout || number.doubleValue == Double(timeout) else { return false }
                sawTimeout = true
            default:
                return false
            }
        }
        return sawType && sawCommand && (sawAsync || !handler.isAsync) && (sawTimeout || handler.timeout == nil)
    }

    private static func rewritten(_ group: OrderedJSON, matcher: String?, handler: AgentHookSpec.Handler) -> OrderedJSON {
        guard var members = group.objectMembers else { return newGroup(matcher: matcher, handler: handler) }
        if let i = members.firstIndex(where: { HookConfigText.same($0.key, "matcher") }) {
            if let matcher { members[i].value = .string(matcher) } else { members.remove(at: i) }
        } else if let matcher {
            members.insert(OrderedJSONMember("matcher", .string(matcher)), at: 0)
        }
        if let i = members.firstIndex(where: { HookConfigText.same($0.key, "hooks") }) {
            members[i].value = .array([handlerJSON(handler)])
        } else {
            members.append(OrderedJSONMember("hooks", .array([handlerJSON(handler)])))
        }
        return .object(members)
    }
}

// MARK: - Document loading

private struct HooksDocument {
    let root: [OrderedJSONMember]
    let original: OrderedJSON
    let hooksIndex: Int?
    let hooks: [OrderedJSONMember]
    let indent: String
    let trailingNewline: Bool

    init(_ current: Data?) throws {
        let data = current ?? Data()
        let blank = data.allSatisfy { $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }
        guard !blank else {
            root = []
            original = .object([])
            hooksIndex = nil
            hooks = []
            indent = "  "
            trailingNewline = true
            return
        }
        let parsed: OrderedJSONParseResult
        do {
            parsed = try OrderedJSON.parseReporting(data)
        } catch let error as OrderedJSONError {
            throw HookConfigError.invalidJSON(error.description)
        }
        guard case let .object(members) = parsed.value else { throw HookConfigError.notAnObject }
        if let duplicate = parsed.duplicateKeys.first(where: { $0 == "/hooks" || $0.hasPrefix("/hooks/") }) {
            throw HookConfigError.ambiguousDuplicateKey(path: duplicate)
        }
        root = members
        original = parsed.value
        hooksIndex = members.firstIndex { HookConfigText.same($0.key, "hooks") }
        if let hooksIndex {
            guard let hookMembers = members[hooksIndex].value.objectMembers else {
                throw HookConfigError.unexpectedStructure(path: "/hooks", reason: "is not an object")
            }
            try HooksDocument.validate(hookMembers)
            hooks = hookMembers
        } else {
            hooks = []
        }
        indent = OrderedJSON.detectIndentation(in: data) ?? "  "
        trailingNewline = data.last == 0x0A
    }

    /// The agents reject these shapes too, so the editor refuses rather than guess.
    static func validate(_ hooks: [OrderedJSONMember]) throws {
        for event in hooks {
            let eventPath = OrderedJSON.pointer(["hooks", event.key])
            guard let groups = event.value.arrayValue else {
                throw HookConfigError.unexpectedStructure(path: eventPath, reason: "is not a list")
            }
            for (g, group) in groups.enumerated() {
                let groupPath = eventPath + "/\(g)"
                guard group.objectMembers != nil else {
                    throw HookConfigError.unexpectedStructure(path: groupPath, reason: "is not an object")
                }
                if let matcher = group["matcher"], matcher.stringValue == nil {
                    throw HookConfigError.unexpectedStructure(path: groupPath + "/matcher", reason: "is not a string")
                }
                guard let list = group["hooks"] else {
                    throw HookConfigError.unexpectedStructure(path: groupPath, reason: "has no \"hooks\" list")
                }
                guard let handlers = list.arrayValue else {
                    throw HookConfigError.unexpectedStructure(path: groupPath + "/hooks", reason: "is not a list")
                }
                for (h, handler) in handlers.enumerated() where handler.objectMembers == nil {
                    throw HookConfigError.unexpectedStructure(path: groupPath + "/hooks/\(h)", reason: "is not an object")
                }
            }
        }
    }

    func plan(current: Data?, newHooks: [OrderedJSONMember], changes: [HookConfigChange], layout: HookConfigLayout) -> HookConfigPlan {
        var members = root
        if let hooksIndex {
            if newHooks.isEmpty && !hooks.isEmpty {
                members.remove(at: hooksIndex)
            } else {
                members[hooksIndex].value = .object(newHooks)
            }
        } else if !newHooks.isEmpty {
            members.append(OrderedJSONMember("hooks", .object(newHooks)))
        }
        let value = OrderedJSON.object(members)
        let changed = value != original
        let data = changed ? value.prettyPrinted(indent: indent, trailingNewline: trailingNewline) : (current ?? Data())
        return HookConfigPlan(
            data: data,
            changed: changed,
            changes: changes,
            leavesEmptyDocument: members.isEmpty,
            needsUserTrust: layout.requiresUserTrust && changes.contains { $0.kind != .remove }
        )
    }
}

// MARK: - Exact text helpers

enum HookConfigText {
    /// Unicode-scalar equality (JSON key semantics), not canonical equivalence.
    static func same(_ a: String, _ b: String) -> Bool {
        a.unicodeScalars.elementsEqual(b.unicodeScalars)
    }

    static func same(_ a: String?, _ b: String?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case let (x?, y?): return same(x, y)
        default: return false
        }
    }

    static func contains(_ haystack: [UInt8], _ needle: [UInt8]) -> Bool {
        guard !needle.isEmpty else { return true }
        guard haystack.count >= needle.count else { return false }
        for start in 0...(haystack.count - needle.count) where haystack[start] == needle[0] {
            if haystack[start..<(start + needle.count)].elementsEqual(needle) { return true }
        }
        return false
    }
}
