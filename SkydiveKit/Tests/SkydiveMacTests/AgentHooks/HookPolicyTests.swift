import Foundation
import SkydiveMac
import Testing

/// A fake managed-preferences store: domain → key → value.
private func preferences(_ values: [String: [String: OrderedJSON]]) -> HookPolicyPreferenceReader {
    { key, domain in values[domain]?[key] }
}

private func write(_ text: String, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
}

private func isBlocked(_ verdict: HookPolicyVerdict, mentioning words: [String] = []) -> Bool {
    guard case let .blocked(reason) = verdict else { return false }
    return words.allSatisfy { reason.contains($0) }
}

private func isUnknown(_ verdict: HookPolicyVerdict) -> Bool {
    if case .unknown = verdict { return true }
    return false
}

@Suite("ManagedHookPolicy (Claude Code)")
struct ManagedHookPolicyTests {
    private func policy(_ root: URL, mdm: [String: OrderedJSON] = [:]) -> ManagedHookPolicy {
        ManagedHookPolicy(
            managedSettingsFile: root.appendingPathComponent("ClaudeCode/managed-settings.json"),
            managedSettingsDropInDirectory: root.appendingPathComponent("ClaudeCode/managed-settings.d"),
            preferenceDomain: "com.anthropic.claudecode",
            userSettingsFile: root.appendingPathComponent("home/.claude/settings.json"),
            readPreference: preferences(["com.anthropic.claudecode": mdm])
        )
    }

    private func managed(_ root: URL) -> URL { root.appendingPathComponent("ClaudeCode/managed-settings.json") }
    private func dropIn(_ root: URL, _ name: String) -> URL { root.appendingPathComponent("ClaudeCode/managed-settings.d/\(name)") }
    private func user(_ root: URL) -> URL { root.appendingPathComponent("home/.claude/settings.json") }

    @Test func nothingConfiguredIsAllowed() throws {
        try withTemporaryDirectory { root in
            #expect(policy(root).evaluate() == .allowed)
            try write("{\"theme\": \"dark\", \"hooks\": {}}", to: user(root))
            try write("{\"permissions\": {\"deny\": [\"Bash(rm *)\"]}}", to: managed(root))
            try write("", to: dropIn(root, "10-empty.json"))
            #expect(policy(root).evaluate() == .allowed)
        }
    }

    @Test func managedFileBlocksViaEachKey() throws {
        try withTemporaryDirectory { root in
            try write("{\"allowManagedHooksOnly\": true}", to: managed(root))
            #expect(isBlocked(policy(root).evaluate(), mentioning: ["allowManagedHooksOnly", managed(root).path]))
        }
        try withTemporaryDirectory { root in
            try write("{\"disableAllHooks\": true}", to: managed(root))
            #expect(isBlocked(policy(root).evaluate(), mentioning: ["disableAllHooks", managed(root).path]))
        }
    }

    @Test func allowManagedHooksOnlyFailsClosedButDisableAllHooksDoesNot() throws {
        let cases: [(String, Bool)] = [
            (#"{"allowManagedHooksOnly": false}"#, false),
            (#"{"allowManagedHooksOnly": "false"}"#, false),
            (#"{"allowManagedHooksOnly": null}"#, false),
            (#"{"allowManagedHooksOnly": "true"}"#, true),
            (#"{"allowManagedHooksOnly": "yes"}"#, true),
            (#"{"allowManagedHooksOnly": 1}"#, true),
            (#"{"disableAllHooks": "true"}"#, false),
            (#"{"disableAllHooks": false}"#, false),
        ]
        for (text, blocked) in cases {
            try withTemporaryDirectory { root in
                try write(text, to: managed(root))
                let verdict = policy(root).evaluate()
                #expect(isBlocked(verdict) == blocked, "\(text) → \(verdict)")
            }
        }
    }

    @Test func dropInDirectoryMergesAlphabeticallyAfterTheFile() throws {
        try withTemporaryDirectory { root in
            try write("{\"allowManagedHooksOnly\": true}", to: dropIn(root, "20-security.json"))
            #expect(isBlocked(policy(root).evaluate(), mentioning: ["20-security.json"]))

            // A later file replaces the value; hidden and non-.json files are ignored.
            try write("{\"allowManagedHooksOnly\": false}", to: dropIn(root, "30-relax.json"))
            try write("{\"allowManagedHooksOnly\": true}", to: dropIn(root, ".99-hidden.json"))
            try write("{\"allowManagedHooksOnly\": true}", to: dropIn(root, "99-notes.txt"))
            #expect(policy(root).evaluate() == .allowed)

            // managed-settings.json comes first, so the drop-ins win over it.
            try write("{\"disableAllHooks\": true}", to: managed(root))
            try write("{\"disableAllHooks\": null}", to: dropIn(root, "40-unset.json"))
            #expect(policy(root).evaluate() == .allowed)
        }
    }

    @Test func dropInBlocksEvenWhenTheFileAllows() throws {
        try withTemporaryDirectory { root in
            try write("{\"allowManagedHooksOnly\": false}", to: managed(root))
            try write("{\"disableAllHooks\": true}", to: dropIn(root, "10-off.json"))
            #expect(isBlocked(policy(root).evaluate(), mentioning: ["disableAllHooks", "10-off.json"]))
        }
    }

    @Test func mdmProfileBlocks() throws {
        try withTemporaryDirectory { root in
            #expect(isBlocked(policy(root, mdm: ["allowManagedHooksOnly": .bool(true)]).evaluate(), mentioning: ["com.anthropic.claudecode"]))
            #expect(isBlocked(policy(root, mdm: ["disableAllHooks": .bool(true)]).evaluate(), mentioning: ["disableAllHooks"]))
            #expect(policy(root, mdm: ["allowManagedHooksOnly": .bool(false), "disableAllHooks": .string("true")]).evaluate() == .allowed)
        }
    }

    @Test func userDisableAllHooks() throws {
        try withTemporaryDirectory { root in
            try write("{\"disableAllHooks\": true}", to: user(root))
            #expect(isBlocked(policy(root).evaluate(), mentioning: ["your Claude Code settings", user(root).path]))
            try write("{\"disableAllHooks\": false}", to: user(root))
            #expect(policy(root).evaluate() == .allowed)
            // allowManagedHooksOnly only counts in managed settings.
            try write("{\"allowManagedHooksOnly\": true}", to: user(root))
            #expect(policy(root).evaluate() == .allowed)
        }
    }

    @Test func unreadableSourcesAreUnknown() throws {
        try withTemporaryDirectory { root in
            try write("{not json", to: managed(root))
            #expect(isUnknown(policy(root).evaluate()))
        }
        try withTemporaryDirectory { root in
            try write("[true]", to: dropIn(root, "10.json"))
            #expect(isUnknown(policy(root).evaluate()))
        }
        try withTemporaryDirectory { root in
            try write("{\"disableAllHooks\": tru", to: user(root))
            #expect(isUnknown(policy(root).evaluate()))
        }
        try withTemporaryDirectory { root in
            try write("x", to: root.appendingPathComponent("ClaudeCode/managed-settings.d"))
            #expect(isUnknown(policy(root).evaluate()))
        }
        try withTemporaryDirectory { root in
            // Blocked wins over unknown.
            try write("{not json", to: managed(root))
            try write("{\"disableAllHooks\": true}", to: user(root))
            #expect(isBlocked(policy(root).evaluate()))
        }
    }

    @Test func systemPreferenceReaderIsSafeForAnUnknownDomain() {
        #expect(HookPolicyPreferences.system("allowManagedHooksOnly", "test.hookconfig.\(UUID().uuidString)") == nil)
        #expect(HookPolicyPreferences.none("anything", "com.anthropic.claudecode") == nil)
    }
}

@Suite("CodexHookPolicy")
struct CodexHookPolicyTests {
    private func policy(_ root: URL, mdm: [String: OrderedJSON] = [:]) -> CodexHookPolicy {
        CodexHookPolicy(
            requirementsFile: root.appendingPathComponent("etc/codex/requirements.toml"),
            managedConfigFile: root.appendingPathComponent("etc/codex/managed_config.toml"),
            preferenceDomain: "com.openai.codex",
            userConfigFile: root.appendingPathComponent("home/.codex/config.toml"),
            readPreference: preferences(["com.openai.codex": mdm])
        )
    }

    private func requirements(_ root: URL) -> URL { root.appendingPathComponent("etc/codex/requirements.toml") }
    private func config(_ root: URL) -> URL { root.appendingPathComponent("home/.codex/config.toml") }

    @Test func nothingConfiguredIsAllowed() throws {
        try withTemporaryDirectory { root in
            #expect(policy(root).evaluate() == .allowed)
            try write("model = \"gpt-5\"\n[features]\nweb_search = true\n", to: config(root))
            #expect(policy(root).evaluate() == .allowed)
        }
    }

    @Test func requirementsAllowManagedHooksOnly() throws {
        try withTemporaryDirectory { root in
            try write("allow_managed_hooks_only = true # admins only\n\n[hooks]\n", to: requirements(root))
            #expect(isBlocked(policy(root).evaluate(), mentioning: ["allow_managed_hooks_only", requirements(root).path]))
        }
        try withTemporaryDirectory { root in
            // Inside another table it isn't the top-level key.
            try write("[hooks.notes]\nallow_managed_hooks_only = true\n", to: requirements(root))
            #expect(policy(root).evaluate() == .allowed)
        }
    }

    @Test func userConfigCanTurnHooksOffUnlessRequirementsPinThemOn() throws {
        try withTemporaryDirectory { root in
            try write("[features]\nhooks = false\n", to: config(root))
            #expect(isBlocked(policy(root).evaluate(), mentioning: [config(root).path]))
            try write("features.codex_hooks = false\n", to: config(root))
            #expect(isBlocked(policy(root).evaluate()))
            try write("[ features ]\n\"hooks\" = false\n", to: config(root))
            #expect(isBlocked(policy(root).evaluate()))
            try write("[features]\nhooks = true\n", to: requirements(root))
            #expect(policy(root).evaluate() == .allowed)
            try write("[features]\nhooks = false\n", to: requirements(root))
            #expect(isBlocked(policy(root).evaluate(), mentioning: ["requirements"]))
        }
    }

    @Test func mdmRequirementsAreBase64TOML() throws {
        try withTemporaryDirectory { root in
            let encoded = Data("allow_managed_hooks_only = true\n".utf8).base64EncodedString()
            #expect(isBlocked(policy(root, mdm: ["requirements_toml_base64": .string(encoded)]).evaluate(), mentioning: ["com.openai.codex"]))
            let config = Data("[features]\nhooks = false\n".utf8).base64EncodedString()
            #expect(isBlocked(policy(root, mdm: ["config_toml_base64": .string(config)]).evaluate()))
            #expect(isUnknown(policy(root, mdm: ["requirements_toml_base64": .string("%%%not base64")]).evaluate()))
            #expect(isUnknown(policy(root, mdm: ["requirements_toml_base64": .bool(true)]).evaluate()))
        }
    }

    @Test func scannerSkipsStringsArraysAndArrayTables() throws {
        try withTemporaryDirectory { root in
            try write("""
            notes = \"\"\"
            [features]
            hooks = false
            \"\"\"
            matrix = [
              [1, 2],
              [3, 4],
            ]
            hooks = false
            [[profiles]]
            hooks = false
            [features]
            web = "[x] # not a comment"
            other = 'hooks = false'
            """, to: config(root))
            #expect(policy(root).evaluate() == .allowed)
        }
    }

    @Test func unreadableConfigIsUnknown() throws {
        try withTemporaryDirectory { root in
            try FileManager.default.createDirectory(at: config(root).deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([0xFF, 0xFE, 0x00]).write(to: config(root))
            #expect(isUnknown(policy(root).evaluate()))
        }
    }
}
