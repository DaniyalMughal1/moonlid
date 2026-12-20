// ManagedHookPolicy / CodexHookPolicy: whether an organization's policy, or the
// user's own settings, stop the agent from running the app's (user-level) hooks.
// Read-only; every path and the preference reader can be injected for tests.
//
// Claude Code (https://code.claude.com/docs/en/managed-settings,
// https://code.claude.com/docs/en/hooks, confirmed 2026-12-19):
// - Managed sources on macOS: the `com.anthropic.claudecode` managed
//   preferences domain (MDM profile), and the file tier:
//   `/Library/Application Support/ClaudeCode/managed-settings.json` merged
//   first, then every non-hidden `*.json` in `managed-settings.d/` in
//   alphabetical order (a later single value replaces an earlier one; `null`
//   removes the key; an empty file counts as `{}`).
// - `allowManagedHooksOnly: true` blocks user, project and local hooks. It is
//   a lock that fails closed: a value Claude Code can't read counts as true,
//   the string "false" as false.
// - `disableAllHooks: true` in managed settings blocks every hook; an invalid
//   value (even the string "true") is dropped. In the user's own settings it
//   turns off the user's hooks (a project file could turn them back on).
// - Claude Code uses only the highest-ranked managed source that holds a policy
//   key (remote > MDM > files) unless `managedSourcesBehavior` is "merge". This
//   check is deliberately conservative: a blocking key in ANY managed source
//   reports `.blocked`, and the reason names the source so the user can check.
//   Server-managed (remote) settings can't be seen from here.
//
// Codex (https://learn.chatgpt.com/docs/hooks and
// https://learn.chatgpt.com/docs/enterprise/managed-configuration, reached from
// developers.openai.com/codex/... by redirect):
// - Requirements: `/etc/codex/requirements.toml` and the MDM key
//   `requirements_toml_base64` in `com.openai.codex` (base64 TOML).
//   `allow_managed_hooks_only = true` ignores user hooks; `[features] hooks`
//   pins hooks on or off.
// - Config: `$CODEX_HOME/config.toml`, `/etc/codex/managed_config.toml` and
//   MDM `config_toml_base64`; `[features] hooks = false` (or the deprecated
//   `codex_hooks = false`) turns hooks off unless requirements pin them on.
// The TOML is read with a small line scanner that only understands simple
// `key = true|false` lines, table headers and dotted keys.

import Foundation

public enum HookPolicyVerdict: Sendable, Equatable {
    /// Nothing found that stops the app's hooks.
    case allowed
    /// The hooks won't run; the reason says why and where.
    case blocked(reason: String)
    /// A policy source exists but couldn't be read.
    case unknown(reason: String)
}

/// Returns a managed preference as JSON (bool, string, number; containers come
/// back empty), or nil when the key isn't set.
public typealias HookPolicyPreferenceReader = @Sendable (_ key: String, _ domain: String) -> OrderedJSON?

public enum HookPolicyPreferences {
    /// Reads `CFPreferencesCopyAppValue`, which includes MDM-managed values.
    public static let system: HookPolicyPreferenceReader = { key, domain in
        #if canImport(CoreFoundation)
        guard let value = CFPreferencesCopyAppValue(key as CFString, domain as CFString) else { return nil }
        if CFGetTypeID(value) == CFBooleanGetTypeID() { return .bool((value as? Bool) ?? false) }
        if let text = value as? String { return .string(text) }
        if let number = value as? NSNumber {
            return OrderedJSONNumber(number.stringValue).map(OrderedJSON.number) ?? .string(number.stringValue)
        }
        if value is NSDictionary { return .object([]) }
        if value is NSArray { return .array([]) }
        return .string(String(describing: value))
        #else
        return nil
        #endif
    }

    /// Never finds a value.
    public static let none: HookPolicyPreferenceReader = { _, _ in nil }
}

// MARK: - Claude Code

public struct ManagedHookPolicy: Sendable {
    public var managedSettingsFile: URL?
    public var managedSettingsDropInDirectory: URL?
    public var preferenceDomain: String?
    /// The user's own settings file, checked for `disableAllHooks`.
    public var userSettingsFile: URL?
    public var readPreference: HookPolicyPreferenceReader

    public init(
        managedSettingsFile: URL? = AgentHookLocations.claudeManagedSettingsFile,
        managedSettingsDropInDirectory: URL? = AgentHookLocations.claudeManagedSettingsDropInDirectory,
        preferenceDomain: String? = AgentHookLocations.claudeManagedPreferenceDomain,
        userSettingsFile: URL?,
        readPreference: @escaping HookPolicyPreferenceReader = HookPolicyPreferences.system
    ) {
        self.managedSettingsFile = managedSettingsFile
        self.managedSettingsDropInDirectory = managedSettingsDropInDirectory
        self.preferenceDomain = preferenceDomain
        self.userSettingsFile = userSettingsFile
        self.readPreference = readPreference
    }

    public func evaluate() -> HookPolicyVerdict {
        var blocked: [String] = []
        var unknown: [String] = []

        if let domain = preferenceDomain {
            let source = "the \(domain) configuration profile"
            if let value = readPreference("allowManagedHooksOnly", domain), Self.locksToManagedHooks(value) {
                blocked.append(Self.managedOnlyReason(source))
            }
            if readPreference("disableAllHooks", domain)?.boolValue == true {
                blocked.append(Self.allOffReason(source))
            }
        }

        // File tier: managed-settings.json, then managed-settings.d/*.json A→Z.
        var files: [URL] = []
        if let managedSettingsFile { files.append(managedSettingsFile) }
        if let directory = managedSettingsDropInDirectory {
            switch PolicyFiles.dropIns(in: directory) {
            case let .success(urls): files += urls
            case let .failure(failure): unknown.append(failure.message)
            }
        }
        var managedOnly: (value: OrderedJSON, source: String)?
        var allOff: (value: OrderedJSON, source: String)?
        for file in files {
            switch PolicyFiles.loadJSONObject(file) {
            case .missing:
                continue
            case let .failed(reason):
                unknown.append(reason + " Claude Code won't start until it's fixed.")
            case let .object(object):
                if let value = object["allowManagedHooksOnly"] { managedOnly = value.isNull ? nil : (value, file.path) }
                if let value = object["disableAllHooks"] { allOff = value.isNull ? nil : (value, file.path) }
            }
        }
        if let managedOnly, Self.locksToManagedHooks(managedOnly.value) {
            blocked.append(Self.managedOnlyReason(managedOnly.source))
        }
        if let allOff, allOff.value.boolValue == true {
            blocked.append(Self.allOffReason(allOff.source))
        }

        if let userSettingsFile {
            switch PolicyFiles.loadJSONObject(userSettingsFile) {
            case .missing:
                break
            case let .failed(reason):
                unknown.append(reason)
            case let .object(object):
                if object["disableAllHooks"]?.boolValue == true {
                    blocked.append("Hooks are turned off in your Claude Code settings (disableAllHooks in \(userSettingsFile.path)).")
                }
            }
        }

        if !blocked.isEmpty { return .blocked(reason: blocked.joined(separator: " ")) }
        if !unknown.isEmpty { return .unknown(reason: unknown.joined(separator: " ")) }
        return .allowed
    }

    /// `allowManagedHooksOnly` fails closed: only `false`, `"false"` or a
    /// missing / null value leave user hooks running.
    static func locksToManagedHooks(_ value: OrderedJSON) -> Bool {
        switch value {
        case let .bool(flag): return flag
        case .null: return false
        case let .string(text): return text != "false"
        default: return true
        }
    }

    private static func managedOnlyReason(_ source: String) -> String {
        "Your organization's Claude Code policy only runs hooks it manages (allowManagedHooksOnly in \(source))."
    }

    private static func allOffReason(_ source: String) -> String {
        "Your organization's Claude Code policy turns off all hooks (disableAllHooks in \(source))."
    }
}

// MARK: - Codex

public struct CodexHookPolicy: Sendable {
    public var requirementsFile: URL?
    public var managedConfigFile: URL?
    /// `$CODEX_HOME/config.toml`.
    public var userConfigFile: URL?
    public var preferenceDomain: String?
    public var readPreference: HookPolicyPreferenceReader

    public init(
        requirementsFile: URL? = AgentHookLocations.codexRequirementsFile,
        managedConfigFile: URL? = AgentHookLocations.codexManagedConfigFile,
        preferenceDomain: String? = AgentHookLocations.codexManagedPreferenceDomain,
        userConfigFile: URL?,
        readPreference: @escaping HookPolicyPreferenceReader = HookPolicyPreferences.system
    ) {
        self.requirementsFile = requirementsFile
        self.managedConfigFile = managedConfigFile
        self.preferenceDomain = preferenceDomain
        self.userConfigFile = userConfigFile
        self.readPreference = readPreference
    }

    public func evaluate() -> HookPolicyVerdict {
        var blocked: [String] = []
        var unknown: [String] = []

        func load(_ file: URL?) -> (text: String, source: String)? {
            guard let file else { return nil }
            switch PolicyFiles.loadText(file) {
            case .missing: return nil
            case let .failed(reason): unknown.append(reason); return nil
            case let .text(text): return (text, file.path)
            }
        }
        func preference(_ key: String) -> (text: String, source: String)? {
            guard let domain = preferenceDomain, let value = readPreference(key, domain) else { return nil }
            let source = "\(key) in the \(domain) configuration profile"
            guard let encoded = value.stringValue,
                  let data = Data(base64Encoded: encoded.filter { !$0.isWhitespace }),
                  let text = String(data: data, encoding: .utf8) else {
                unknown.append("Couldn't decode \(source).")
                return nil
            }
            return (text, source)
        }

        var pinnedOn = false
        for item in [load(requirementsFile), preference("requirements_toml_base64")].compactMap({ $0 }) {
            let keys = HookConfigTOML.booleans(in: item.text)
            if keys["allow_managed_hooks_only"] == true {
                blocked.append("Your organization's Codex requirements only run hooks they manage (allow_managed_hooks_only in \(item.source)).")
            }
            if keys["features.hooks"] == false || keys["features.codex_hooks"] == false {
                blocked.append("Your organization's Codex requirements turn hooks off ([features] hooks = false in \(item.source)).")
            }
            if keys["features.hooks"] == true || keys["features.codex_hooks"] == true { pinnedOn = true }
        }
        let configs = [load(managedConfigFile), preference("config_toml_base64"), load(userConfigFile)].compactMap { $0 }
        if !pinnedOn {
            for item in configs {
                let keys = HookConfigTOML.booleans(in: item.text)
                if keys["features.hooks"] == false || keys["features.codex_hooks"] == false {
                    blocked.append("Hooks are turned off in Codex ([features] hooks = false in \(item.source)).")
                }
            }
        }

        if !blocked.isEmpty { return .blocked(reason: blocked.joined(separator: " ")) }
        if !unknown.isEmpty { return .unknown(reason: unknown.joined(separator: " ")) }
        return .allowed
    }
}

// MARK: - Reading policy files

private enum PolicyFiles {
    enum JSONResult {
        case missing
        case failed(String)
        case object(OrderedJSON)
    }

    enum TextResult {
        case missing
        case failed(String)
        case text(String)
    }

    static func readData(_ url: URL) -> Result<Data?, PolicyFileFailure> {
        guard FileManager.default.fileExists(atPath: url.path) else { return .success(nil) }
        do {
            let data = try Data(contentsOf: url)
            guard data.count <= OrderedJSONParseOptions.defaultMaxInputBytes else {
                return .failure(PolicyFileFailure(message: "\(url.path) is too large to read."))
            }
            return .success(data)
        } catch {
            return .failure(PolicyFileFailure(message: "Couldn't read \(url.path)."))
        }
    }

    static func loadJSONObject(_ url: URL) -> JSONResult {
        switch readData(url) {
        case let .failure(failure): return .failed(failure.message)
        case .success(nil): return .missing
        case let .success(data?):
            if data.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }) { return .object(.object([])) }
            guard let value = try? OrderedJSON.parse(data), value.objectMembers != nil else {
                return .failed("\(url.path) isn't a valid JSON object.")
            }
            return .object(value)
        }
    }

    static func loadText(_ url: URL) -> TextResult {
        switch readData(url) {
        case let .failure(failure): return .failed(failure.message)
        case .success(nil): return .missing
        case let .success(data?):
            guard let text = String(data: data, encoding: .utf8) else { return .failed("\(url.path) isn't UTF-8 text.") }
            return .text(text)
        }
    }

    /// Non-hidden `*.json` files, alphabetical. A missing directory is fine.
    static func dropIns(in directory: URL) -> Result<[URL], PolicyFileFailure> {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory) else { return .success([]) }
        guard isDirectory.boolValue else {
            return .failure(PolicyFileFailure(message: "\(directory.path) isn't a folder."))
        }
        do {
            let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            return .success(names.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }
                .sorted()
                .map { directory.appendingPathComponent($0, isDirectory: false) })
        } catch {
            return .failure(PolicyFileFailure(message: "Couldn't list \(directory.path)."))
        }
    }
}

private struct PolicyFileFailure: Error {
    let message: String
}

// MARK: - Minimal TOML scanning

/// Finds simple boolean assignments in TOML: returns dotted key → value, e.g.
/// `[features]` + `hooks = false` gives `"features.hooks": false`. Skips array
/// tables, multi-line strings and multi-line arrays; anything else unusual is
/// ignored rather than guessed at.
enum HookConfigTOML {
    static func booleans(in text: String) -> [String: Bool] {
        var result: [String: Bool] = [:]
        var table: String? = ""
        var openString: String?
        var arrayDepth = 0
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            if let delimiter = openString {
                if line.components(separatedBy: delimiter).count % 2 == 0 { openString = nil }
                continue
            }
            let content = stripComment(line)
            if arrayDepth > 0 {
                arrayDepth += bracketBalance(content)
                continue
            }
            if content.isEmpty { continue }
            if content.hasPrefix("[[") { table = nil; continue }
            if content.hasPrefix("[") {
                guard let close = content.lastIndex(of: "]") else { table = nil; continue }
                table = normalizeKey(String(content[content.index(after: content.startIndex)..<close]))
                continue
            }
            guard let equals = indexOutsideQuotes(of: "=", in: content) else { continue }
            let key = normalizeKey(String(content[..<equals]))
            let value = content[content.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\"\"\"") || value.hasPrefix("'''") {
                let delimiter = String(value.prefix(3))
                if !value.dropFirst(3).contains(delimiter) { openString = delimiter }
                continue
            }
            if value.hasPrefix("[") {
                let balance = bracketBalance(value)
                if balance > 0 { arrayDepth = balance }
                continue
            }
            guard let table, !key.isEmpty else { continue }
            let fullKey = table.isEmpty ? key : table + "." + key
            if value == "true" { result[fullKey] = true }
            if value == "false" { result[fullKey] = false }
        }
        return result
    }

    private static func stripComment(_ line: String) -> String {
        guard let hash = indexOutsideQuotes(of: "#", in: line) else { return line }
        return String(line[..<hash]).trimmingCharacters(in: .whitespaces)
    }

    private static func indexOutsideQuotes(of target: Character, in text: String) -> String.Index? {
        var quote: Character?
        var escaped = false
        var index = text.startIndex
        while index < text.endIndex {
            let c = text[index]
            if let open = quote {
                if escaped { escaped = false } else if c == "\\" && open == "\"" { escaped = true } else if c == open { quote = nil }
            } else if c == "\"" || c == "'" {
                quote = c
            } else if c == target {
                return index
            }
            index = text.index(after: index)
        }
        return nil
    }

    private static func bracketBalance(_ text: String) -> Int {
        var balance = 0
        var quote: Character?
        var escaped = false
        for c in text {
            if let open = quote {
                if escaped { escaped = false } else if c == "\\" && open == "\"" { escaped = true } else if c == open { quote = nil }
            } else if c == "\"" || c == "'" {
                quote = c
            } else if c == "[" {
                balance += 1
            } else if c == "]" {
                balance -= 1
            }
        }
        return balance
    }

    private static func normalizeKey(_ raw: String) -> String {
        var parts: [String] = []
        var current = ""
        var quote: Character?
        for c in raw {
            if let open = quote {
                if c == open { quote = nil } else { current.append(c) }
            } else if c == "\"" || c == "'" {
                quote = c
            } else if c == "." {
                parts.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(c)
            }
        }
        parts.append(current.trimmingCharacters(in: .whitespaces))
        return parts.joined(separator: ".")
    }
}
