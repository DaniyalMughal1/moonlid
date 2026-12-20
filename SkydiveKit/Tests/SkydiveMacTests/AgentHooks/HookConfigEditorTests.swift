import Foundation
import SkydiveMac
import Testing

enum Fixture {
    static let helper = "/Users/me/Library/Application Support/Moonlid/moonlid-agent-hook"
    static let quotedHelper = "'/Users/me/Library/Application Support/Moonlid/moonlid-agent-hook'"

    static func marker() throws -> AgentHookMarker {
        try AgentHookMarker(["moonlid-agent-hook", "--moonlid-hook"])
    }

    static func command(_ agent: String = "claude", helper: String = helper) throws -> String {
        try AgentHookShellCommand.make(executable: helper, arguments: ["--moonlid-hook", agent])
    }

    static let triggers: [AgentHookSpec.Trigger] = [
        .init(event: "PermissionRequest"),
        .init(event: "Notification", matcher: "permission_prompt|idle_prompt"),
        .init(event: "Stop"),
    ]

    static func spec(
        triggers: [AgentHookSpec.Trigger] = triggers,
        command: String? = nil,
        async: Bool = true,
        timeout: Int? = 5
    ) throws -> AgentHookSpec {
        try AgentHookSpec(
            triggers: triggers,
            handler: .init(command: command ?? Fixture.command(), async: async, timeout: timeout),
            marker: marker()
        )
    }

    /// The handler block the editor writes, at the given indentation level.
    static func handlerBlock(_ level: Int, command: String = "\(quotedHelper) --moonlid-hook claude", async: Bool = true, timeout: Int? = 5) -> String {
        let pad = String(repeating: "  ", count: level)
        var lines = ["\(pad){", "\(pad)  \"type\": \"command\"", "\(pad)  \"command\": \"\(command)\""]
        if async { lines.append("\(pad)  \"async\": true") }
        if let timeout { lines.append("\(pad)  \"timeout\": \(timeout)") }
        return lines[0] + "\n" + lines[1...].joined(separator: ",\n") + "\n\(pad)}"
    }

    static func data(_ text: String) -> Data { Data(text.utf8) }
    static func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }
}

@Suite("Shell command")
struct ShellCommandTests {
    @Test func quotesOnlyWhatNeedsQuoting() throws {
        #expect(try Fixture.command() == "\(Fixture.quotedHelper) --moonlid-hook claude")
        #expect(try AgentHookShellCommand.make(executable: "/usr/local/bin/hook") == "/usr/local/bin/hook")
        #expect(AgentHookShellCommand.quote("it's") == #"'it'\''s'"#)
        #expect(AgentHookShellCommand.quote("") == "''")
        #expect(AgentHookShellCommand.quote("$HOME") == "'$HOME'")
        #expect(AgentHookShellCommand.quote("a,b:c+d./-_9") == "a,b:c+d./-_9")
        #expect(AgentHookShellCommand.quote("=cmd") == "'=cmd'") // zsh would expand =cmd
        #expect(AgentHookShellCommand.quote("%1") == "'%1'")
    }

    @Test func refusesRelativePathsAndNUL() {
        #expect(throws: HookConfigError.self) { try AgentHookShellCommand.make(executable: "moonlid-agent-hook") }
        #expect(throws: HookConfigError.self) { try AgentHookShellCommand.make(executable: "~/bin/hook") }
        #expect(throws: HookConfigError.self) { try AgentHookShellCommand.make(executable: "/bin/hook", arguments: ["a\u{0}b"]) }
    }

    @Test func theRealShellSeesTheExactWords() throws {
        let words = ["Application Support", "it's", "=x", "a=b", "%1", "@{u}", "{a,b}", "!!", "#hash", "^x", "(paren)", "$HOME", "`date`", "a\"b", "back\\slash", "new\nline", "", "*", "~", "semi;colon", "émoji 🌍", "'''"]
        let command = try AgentHookShellCommand.make(executable: "/usr/bin/printf", arguments: ["[%s]"] + words)
        // sh, then zsh and bash without their startup files.
        for (shell, flags) in [("/bin/sh", []), ("/bin/zsh", ["-f"]), ("/bin/bash", ["--noprofile", "--norc"])]
        where FileManager.default.isExecutableFile(atPath: shell) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: shell)
            process.arguments = flags + ["-c", command]
            process.environment = ["PATH": "/usr/bin:/bin", "HOME": "/nonexistent-home"]
            let pipe = Pipe()
            process.standardOutput = pipe
            try process.run()
            let output = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0, "\(shell)")
            #expect(String(decoding: output, as: UTF8.self) == words.map { "[\($0)]" }.joined(), "\(shell)")
        }
    }

    @Test func summaryShowsNameAndArgumentsWithoutMarkerWords() throws {
        let marker = try Fixture.marker()
        #expect(AgentHookShellCommand.summary(of: try Fixture.command(), hiding: marker) == "moonlid-agent-hook claude")
        #expect(AgentHookShellCommand.summary(of: try Fixture.command()) == "moonlid-agent-hook --moonlid-hook claude")
        #expect(AgentHookShellCommand.summary(of: #""$HOME/bin/x y" 'a b'"#) == "x y a b")
        #expect(AgentHookShellCommand.summary(of: "echo 'unterminated") == "echo 'unterminated")
        #expect(AgentHookShellCommand.summary(of: String(repeating: "x", count: 200)).count == 80)
    }
}

@Suite("Spec validation")
struct SpecValidationTests {
    @Test func rejectsUnusableSpecs() throws {
        let marker = try Fixture.marker()
        let command = try Fixture.command()
        #expect(throws: HookConfigError.self) { try AgentHookMarker([]) }
        #expect(throws: HookConfigError.self) { try AgentHookMarker(["x", ""]) }
        #expect(throws: HookConfigError.self) {
            try AgentHookSpec(triggers: [], handler: .init(command: command, async: true, timeout: 5), marker: marker)
        }
        #expect(throws: HookConfigError.self) {
            try AgentHookSpec(triggers: [.init(event: "")], handler: .init(command: command, async: true, timeout: 5), marker: marker)
        }
        #expect(throws: HookConfigError.self) {
            try AgentHookSpec(triggers: [.init(event: "Stop"), .init(event: "Stop")], handler: .init(command: command, async: true, timeout: 5), marker: marker)
        }
        #expect(throws: HookConfigError.self) {
            try AgentHookSpec(triggers: [.init(event: "Stop")], handler: .init(command: "/usr/bin/true --moonlid-hook", async: true, timeout: 5), marker: marker)
        }
        #expect(throws: HookConfigError.self) {
            try AgentHookSpec(triggers: [.init(event: "Stop")], handler: .init(command: command, async: true, timeout: 0), marker: marker)
        }
        _ = try AgentHookSpec(triggers: [.init(event: "PreToolUse", matcher: "Bash"), .init(event: "PreToolUse", matcher: "Edit")],
                              handler: .init(command: command, async: false, timeout: nil), marker: marker)
    }

    @Test func markerNeedsEverySubstring() throws {
        let marker = try Fixture.marker()
        #expect(marker.matches(command: try Fixture.command()))
        #expect(!marker.matches(command: "/opt/moonlid-agent-hook claude"))
        #expect(!marker.matches(command: "/opt/other --moonlid-hook"))
    }
}

@Suite("HookConfigEditor (Claude Code)")
struct ClaudeEditorTests {
    static let enabledFromScratch = """
    {
      "hooks": {
        "PermissionRequest": [
          {
            "hooks": [
    \(Fixture.handlerBlock(5))
            ]
          }
        ],
        "Notification": [
          {
            "matcher": "permission_prompt|idle_prompt",
            "hooks": [
    \(Fixture.handlerBlock(5))
            ]
          }
        ],
        "Stop": [
          {
            "hooks": [
    \(Fixture.handlerBlock(5))
            ]
          }
        ]
      }
    }

    """

    static let userSettings = """
    {
      "permissions": {
        "allow": [
          "Bash(git status)",
          "Read(~/notes/**)"
        ]
      },
      "cleanupPeriodDays": 30.0,
      "feedbackSurveyRate": 1e-1,
      "x-big": 123456789012345678901234567890123456789,
      "hooks": {
        "Stop": [
          {
            "hooks": [
              {
                "type": "command",
                "command": "say \\"done\\" && echo /tmp/é"
              }
            ]
          }
        ],
        "Notification": [
          {
            "matcher": "idle_prompt",
            "hooks": [
              {
                "type": "command",
                "command": "afplay /System/Library/Sounds/Glass.aiff",
                "timeout": 10
              }
            ]
          }
        ],
        "PreCompact": []
      },
      "theme": "dark"
    }

    """

    static let userSettingsEnabled = """
    {
      "permissions": {
        "allow": [
          "Bash(git status)",
          "Read(~/notes/**)"
        ]
      },
      "cleanupPeriodDays": 30.0,
      "feedbackSurveyRate": 1e-1,
      "x-big": 123456789012345678901234567890123456789,
      "hooks": {
        "Stop": [
          {
            "hooks": [
              {
                "type": "command",
                "command": "say \\"done\\" && echo /tmp/é"
              }
            ]
          },
          {
            "hooks": [
    \(Fixture.handlerBlock(5))
            ]
          }
        ],
        "Notification": [
          {
            "matcher": "idle_prompt",
            "hooks": [
              {
                "type": "command",
                "command": "afplay /System/Library/Sounds/Glass.aiff",
                "timeout": 10
              }
            ]
          },
          {
            "matcher": "permission_prompt|idle_prompt",
            "hooks": [
    \(Fixture.handlerBlock(5))
            ]
          }
        ],
        "PreCompact": [],
        "PermissionRequest": [
          {
            "hooks": [
    \(Fixture.handlerBlock(5))
            ]
          }
        ]
      },
      "theme": "dark"
    }

    """

    @Test func enableOnMissingFile() throws {
        let plan = try HookConfigEditor.planEnable(current: nil, spec: Fixture.spec(), layout: .claude)
        #expect(plan.changed)
        #expect(Fixture.text(plan.data) == Self.enabledFromScratch)
        #expect(plan.previewLines == [
            "+ PermissionRequest → moonlid-agent-hook claude",
            "+ Notification [permission_prompt|idle_prompt] → moonlid-agent-hook claude",
            "+ Stop → moonlid-agent-hook claude",
        ])
        #expect(!plan.needsUserTrust)
        #expect(!plan.leavesEmptyDocument)
        #expect(HookConfigEditor.status(of: nil, spec: try Fixture.spec(), layout: .claude) == .notInstalled)
        #expect(HookConfigEditor.status(of: plan.data, spec: try Fixture.spec(), layout: .claude) == .installed)
    }

    @Test func blankFilesCountAsEmptyObject() throws {
        for blank in ["", "  \n", "\r\n\t"] {
            let plan = try HookConfigEditor.planEnable(current: Fixture.data(blank), spec: Fixture.spec(), layout: .claude)
            #expect(Fixture.text(plan.data) == Self.enabledFromScratch)
        }
        let empty = try HookConfigEditor.planEnable(current: Fixture.data("{}"), spec: Fixture.spec(), layout: .claude)
        #expect(Fixture.text(empty.data) == String(Self.enabledFromScratch.dropLast()))
    }

    @Test func enableKeepsUserSettingsAndGroupsByteForByte() throws {
        let plan = try HookConfigEditor.planEnable(current: Fixture.data(Self.userSettings), spec: Fixture.spec(), layout: .claude)
        #expect(Fixture.text(plan.data) == Self.userSettingsEnabled)
        #expect(plan.changes.map(\.kind) == [.add, .add, .add])
        #expect(plan.previewLines == [
            "+ Stop → moonlid-agent-hook claude",
            "+ Notification [permission_prompt|idle_prompt] → moonlid-agent-hook claude",
            "+ PermissionRequest → moonlid-agent-hook claude",
        ])
    }

    @Test func reEnableIsIdempotent() throws {
        let first = try HookConfigEditor.planEnable(current: Fixture.data(Self.userSettings), spec: Fixture.spec(), layout: .claude)
        let second = try HookConfigEditor.planEnable(current: first.data, spec: Fixture.spec(), layout: .claude)
        #expect(!second.changed)
        #expect(second.changes.isEmpty)
        #expect(second.data == first.data)
        #expect(second.preview == "No changes.")
        #expect(HookConfigEditor.status(of: first.data, spec: try Fixture.spec(), layout: .claude) == .installed)
    }

    @Test func removeRestoresTheOriginalBytes() throws {
        let enabled = try HookConfigEditor.planEnable(current: Fixture.data(Self.userSettings), spec: Fixture.spec(), layout: .claude)
        let removed = try HookConfigEditor.planRemove(current: enabled.data, marker: Fixture.marker(), layout: .claude)
        #expect(removed.changed)
        #expect(Fixture.text(removed.data) == Self.userSettings)
        #expect(removed.previewLines == [
            "- Stop → moonlid-agent-hook claude",
            "- Notification [permission_prompt|idle_prompt] → moonlid-agent-hook claude",
            "- PermissionRequest → moonlid-agent-hook claude",
        ])
        #expect(HookConfigEditor.status(of: removed.data, spec: try Fixture.spec(), layout: .claude) == .notInstalled)
    }

    @Test func removeOnAFileWeCreatedLeavesAnEmptyObject() throws {
        let enabled = try HookConfigEditor.planEnable(current: nil, spec: Fixture.spec(), layout: .claude)
        let removed = try HookConfigEditor.planRemove(current: enabled.data, marker: Fixture.marker(), layout: .claude)
        #expect(Fixture.text(removed.data) == "{}\n")
        #expect(removed.leavesEmptyDocument)
    }

    @Test func removeWithNothingToRemoveChangesNothing() throws {
        let marker = try Fixture.marker()
        let missing = try HookConfigEditor.planRemove(current: nil, marker: marker, layout: .claude)
        #expect(!missing.changed)
        #expect(missing.data.isEmpty)
        let compact = Fixture.data(#"{"hooks":{"Stop":[]},"a":1}"#)
        let untouched = try HookConfigEditor.planRemove(current: compact, marker: marker, layout: .claude)
        #expect(!untouched.changed)
        #expect(untouched.data == compact)
        let user = try HookConfigEditor.planRemove(current: Fixture.data(Self.userSettings), marker: marker, layout: .claude)
        #expect(!user.changed)
        #expect(Fixture.text(user.data) == Self.userSettings)
    }

    @Test func outdatedCommandIsReplacedInPlace() throws {
        let oldCommand = try Fixture.command(helper: "/Applications/Old Moonlid.app/Contents/Helpers/moonlid-agent-hook")
        let oldSpec = try Fixture.spec(command: oldCommand)
        let old = try HookConfigEditor.planEnable(current: Fixture.data(Self.userSettings), spec: oldSpec, layout: .claude)
        #expect(HookConfigEditor.status(of: old.data, spec: try Fixture.spec(), layout: .claude)
            == .outdated(events: ["Stop", "Notification", "PermissionRequest"]))

        let plan = try HookConfigEditor.planEnable(current: old.data, spec: Fixture.spec(), layout: .claude)
        #expect(plan.changes.map(\.kind) == [.update, .update, .update])
        #expect(plan.previewLines.first == "~ Stop → moonlid-agent-hook claude")
        // Same bytes as enabling the current spec from the start: the app groups
        // stayed where they were and only their handlers changed.
        #expect(Fixture.text(plan.data) == Self.userSettingsEnabled)
    }

    @Test func outdatedAsyncTimeoutOrExtraKeysAreRewritten() throws {
        let current = try Fixture.spec()
        for variant in [try Fixture.spec(async: false), try Fixture.spec(timeout: nil), try Fixture.spec(timeout: 30)] {
            let old = try HookConfigEditor.planEnable(current: nil, spec: variant, layout: .claude)
            #expect(HookConfigEditor.status(of: old.data, spec: current, layout: .claude) == .outdated(events: ["PermissionRequest", "Notification", "Stop"]))
            let plan = try HookConfigEditor.planEnable(current: old.data, spec: current, layout: .claude)
            #expect(Fixture.text(plan.data) == Self.enabledFromScratch)
        }
        let withExtra = Self.enabledFromScratch.replacingOccurrences(of: "\"timeout\": 5", with: "\"timeout\": 5,\n            \"statusMessage\": \"x\"")
        #expect(HookConfigEditor.status(of: Fixture.data(withExtra), spec: current, layout: .claude) == .outdated(events: ["PermissionRequest", "Notification", "Stop"]))
        let fixed = try HookConfigEditor.planEnable(current: Fixture.data(withExtra), spec: current, layout: .claude)
        #expect(Fixture.text(fixed.data) == Self.enabledFromScratch)
    }

    @Test func equivalentHandlerSpellingsCountAsCurrent() throws {
        // Key order, "async": false and "timeout": 5.0 mean the same thing.
        let spec = try Fixture.spec(async: false, timeout: 5)
        let text = """
        {"hooks": {"Stop": [{"hooks": [{"timeout": 5.0, "async": false, "command": "\(Fixture.quotedHelper) --moonlid-hook claude", "type": "command"}]}]}}
        """
        let stopOnly = try Fixture.spec(triggers: [.init(event: "Stop")], async: false, timeout: 5)
        #expect(HookConfigEditor.status(of: Fixture.data(text), spec: stopOnly, layout: .claude) == .installed)
        #expect(try !HookConfigEditor.planEnable(current: Fixture.data(text), spec: stopOnly, layout: .claude).changed)
        #expect(HookConfigEditor.status(of: Fixture.data(text), spec: spec, layout: .claude) == .partial(missing: ["PermissionRequest", "Notification"]))
    }

    @Test func partialInstallIsCompleted() throws {
        let stopOnly = try HookConfigEditor.planEnable(current: nil, spec: Fixture.spec(triggers: [.init(event: "Stop")]), layout: .claude)
        #expect(HookConfigEditor.status(of: stopOnly.data, spec: try Fixture.spec(), layout: .claude) == .partial(missing: ["PermissionRequest", "Notification"]))
        let plan = try HookConfigEditor.planEnable(current: stopOnly.data, spec: Fixture.spec(), layout: .claude)
        #expect(plan.changes.map(\.kind) == [.add, .add])
        #expect(HookConfigEditor.status(of: plan.data, spec: try Fixture.spec(), layout: .claude) == .installed)
    }

    @Test func appGroupsForDroppedEventsAreRemovedOnEnable() throws {
        let wider = try Fixture.spec(triggers: Fixture.triggers + [.init(event: "SessionStart", matcher: "startup")])
        let old = try HookConfigEditor.planEnable(current: Fixture.data(Self.userSettings), spec: wider, layout: .claude)
        #expect(HookConfigEditor.status(of: old.data, spec: try Fixture.spec(), layout: .claude) == .outdated(events: ["SessionStart"]))
        let plan = try HookConfigEditor.planEnable(current: old.data, spec: Fixture.spec(), layout: .claude)
        #expect(plan.previewLines == ["- SessionStart [startup] → moonlid-agent-hook claude"])
        #expect(Fixture.text(plan.data) == Self.userSettingsEnabled)
    }

    @Test func duplicateAppGroupsCollapse() throws {
        let block = """
        {"hooks": [{"type": "command", "command": "\(Fixture.quotedHelper) --moonlid-hook claude", "async": true, "timeout": 5}]}
        """
        let text = #"{"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "echo hi"}]}, "# + block + ", " + block + "]}}"
        let spec = try Fixture.spec(triggers: [.init(event: "Stop")])
        #expect(HookConfigEditor.status(of: Fixture.data(text), spec: spec, layout: .claude) == .outdated(events: ["Stop"]))
        let plan = try HookConfigEditor.planEnable(current: Fixture.data(text), spec: spec, layout: .claude)
        #expect(plan.previewLines == ["- Stop → moonlid-agent-hook claude"])
        let stop = try OrderedJSON.parse(plan.data)["hooks"]?["Stop"]?.arrayValue
        #expect(stop?.count == 2)
        #expect(stop?.first?["hooks"]?.arrayValue?.first?["command"] == .string("echo hi"))
    }

    @Test func appHandlerInsideAUserGroupIsOnlyTakenOut() throws {
        let text = """
        {
          "hooks": {
            "Stop": [
              {
                "hooks": [
                  {
                    "type": "command",
                    "command": "say done"
                  },
                  {
                    "type": "command",
                    "command": "\(Fixture.quotedHelper) --moonlid-hook claude"
                  }
                ]
              }
            ]
          }
        }

        """
        let stopSpec = try Fixture.spec(triggers: [.init(event: "Stop")])
        #expect(HookConfigEditor.status(of: Fixture.data(text), spec: stopSpec, layout: .claude) == .outdated(events: ["Stop"]))

        let enabled = try HookConfigEditor.planEnable(current: Fixture.data(text), spec: stopSpec, layout: .claude)
        #expect(enabled.previewLines == ["- Stop → moonlid-agent-hook claude", "+ Stop → moonlid-agent-hook claude"])
        let groups = try #require(try OrderedJSON.parse(enabled.data)["hooks"]?["Stop"]?.arrayValue)
        #expect(groups.count == 2)
        #expect(groups[0]["hooks"]?.arrayValue?.count == 1)
        #expect(groups[0]["hooks"]?.arrayValue?.first?["command"] == .string("say done"))

        let removed = try HookConfigEditor.planRemove(current: Fixture.data(text), marker: Fixture.marker(), layout: .claude)
        #expect(Fixture.text(removed.data) == """
        {
          "hooks": {
            "Stop": [
              {
                "hooks": [
                  {
                    "type": "command",
                    "command": "say done"
                  }
                ]
              }
            ]
          }
        }

        """)
    }

    @Test func removeKeepsUserHooksAndPreExistingEmptyContainers() throws {
        let text = """
        {
          "hooks": {
            "Stop": [
              {
                "hooks": []
              },
              {
                "hooks": [
                  {
                    "type": "command",
                    "command": "\(Fixture.quotedHelper) --moonlid-hook claude"
                  }
                ]
              }
            ],
            "PreCompact": [],
            "Notification": [
              {
                "hooks": [
                  {
                    "type": "command",
                    "command": "\(Fixture.quotedHelper) --moonlid-hook claude"
                  }
                ]
              }
            ]
          }
        }

        """
        let removed = try HookConfigEditor.planRemove(current: Fixture.data(text), marker: Fixture.marker(), layout: .claude)
        #expect(Fixture.text(removed.data) == """
        {
          "hooks": {
            "Stop": [
              {
                "hooks": []
              }
            ],
            "PreCompact": []
          }
        }

        """)
    }

    @Test func matcherIsDroppedForEventsThatIgnoreIt() throws {
        let spec = try Fixture.spec(triggers: [.init(event: "Stop", matcher: "anything"), .init(event: "PreToolUse", matcher: "Bash")])
        let plan = try HookConfigEditor.planEnable(current: nil, spec: spec, layout: .claude)
        let hooks = try OrderedJSON.parse(plan.data)["hooks"]
        #expect(hooks?["Stop"]?.arrayValue?.first?["matcher"] == nil)
        #expect(hooks?["PreToolUse"]?.arrayValue?.first?["matcher"] == .string("Bash"))
        #expect(HookConfigEditor.status(of: plan.data, spec: spec, layout: .claude) == .installed)
    }

    @Test func changedMatcherIsRewrittenInPlace() throws {
        let old = try HookConfigEditor.planEnable(current: nil, spec: Fixture.spec(triggers: [.init(event: "PreToolUse", matcher: "Bash")]), layout: .claude)
        let new = try Fixture.spec(triggers: [.init(event: "PreToolUse", matcher: "Bash|Edit")])
        #expect(HookConfigEditor.status(of: old.data, spec: new, layout: .claude) == .outdated(events: ["PreToolUse"]))
        let plan = try HookConfigEditor.planEnable(current: old.data, spec: new, layout: .claude)
        #expect(plan.previewLines == ["~ PreToolUse [Bash|Edit] → moonlid-agent-hook claude"])
        #expect(try OrderedJSON.parse(plan.data)["hooks"]?["PreToolUse"]?.arrayValue?.count == 1)
    }

    @Test func keepsIndentationAndMissingTrailingNewline() throws {
        let fourSpaces = "{\n    \"theme\": \"dark\"\n}"
        let plan = try HookConfigEditor.planEnable(current: Fixture.data(fourSpaces), spec: Fixture.spec(triggers: [.init(event: "Stop")]), layout: .claude)
        let text = Fixture.text(plan.data)
        #expect(text.hasPrefix("{\n    \"theme\": \"dark\",\n    \"hooks\": {\n        \"Stop\": [\n"))
        #expect(!text.hasSuffix("\n"))
        let back = try HookConfigEditor.planRemove(current: plan.data, marker: Fixture.marker(), layout: .claude)
        #expect(Fixture.text(back.data) == fourSpaces)
    }

    @Test func refusesFilesItCannotEditSafely() throws {
        let spec = try Fixture.spec()
        let marker = try Fixture.marker()
        let cases: [(String, HookConfigError?)] = [
            ("{\"theme\": \"dark\",}", nil),
            ("[1, 2]", .notAnObject),
            ("\"text\"", .notAnObject),
            (#"{"hooks": []}"#, .unexpectedStructure(path: "/hooks", reason: "is not an object")),
            (#"{"hooks": {"Stop": {}}}"#, .unexpectedStructure(path: "/hooks/Stop", reason: "is not a list")),
            (#"{"hooks": {"Stop": [1]}}"#, .unexpectedStructure(path: "/hooks/Stop/0", reason: "is not an object")),
            (#"{"hooks": {"Stop": [{"matcher": 3, "hooks": []}]}}"#, .unexpectedStructure(path: "/hooks/Stop/0/matcher", reason: "is not a string")),
            (#"{"hooks": {"Stop": [{"command": "x"}]}}"#, .unexpectedStructure(path: "/hooks/Stop/0", reason: "has no \"hooks\" list")),
            (#"{"hooks": {"Stop": [{"hooks": ["x"]}]}}"#, .unexpectedStructure(path: "/hooks/Stop/0/hooks/0", reason: "is not an object")),
            (#"{"hooks": {}, "hooks": {}}"#, .ambiguousDuplicateKey(path: "/hooks")),
            (#"{"hooks": {"Stop": [], "Stop": []}}"#, .ambiguousDuplicateKey(path: "/hooks/Stop")),
        ]
        for (text, expected) in cases {
            let data = Fixture.data(text)
            do {
                _ = try HookConfigEditor.planEnable(current: data, spec: spec, layout: .claude)
                Issue.record("enable accepted \(text)")
            } catch let error as HookConfigError {
                if let expected { #expect(error == expected) } else if case .invalidJSON = error {} else { Issue.record("\(error)") }
            }
            #expect(throws: HookConfigError.self) { try HookConfigEditor.planRemove(current: data, marker: marker, layout: .claude) }
            guard case .unreadable = HookConfigEditor.status(of: data, spec: spec, layout: .claude) else {
                Issue.record("status readable for \(text)")
                continue
            }
        }
    }

    @Test func duplicateKeysOutsideHooksArePreserved() throws {
        let text = "{\n  \"env\": {\n    \"A\": \"1\",\n    \"A\": \"2\"\n  }\n}\n"
        let plan = try HookConfigEditor.planEnable(current: Fixture.data(text), spec: Fixture.spec(triggers: [.init(event: "Stop")]), layout: .claude)
        #expect(Fixture.text(plan.data).hasPrefix("{\n  \"env\": {\n    \"A\": \"1\",\n    \"A\": \"2\"\n  },\n  \"hooks\": {"))
        let back = try HookConfigEditor.planRemove(current: plan.data, marker: Fixture.marker(), layout: .claude)
        #expect(Fixture.text(back.data) == text)
    }

    @Test func otherHandlerTypesAreLeftAlone() throws {
        let text = #"{"hooks": {"Stop": [{"hooks": [{"type": "http", "url": "https://example.test/moonlid-agent-hook --moonlid-hook"}]}]}}"#
        let plan = try HookConfigEditor.planRemove(current: Fixture.data(text), marker: Fixture.marker(), layout: .claude)
        #expect(!plan.changed)
    }
}

@Suite("HookConfigEditor (Codex)")
struct CodexEditorTests {
    @Test func layoutFacts() {
        #expect(HookConfigLayout.codex.requiresUserTrust)
        #expect(!HookConfigLayout.claude.requiresUserTrust)
        #expect(HookConfigLayout.codex.ignoresMatcher(forEvent: "Stop"))
        #expect(HookConfigLayout.codex.ignoresMatcher(forEvent: "Interrupt"))
        #expect(!HookConfigLayout.codex.ignoresMatcher(forEvent: "PermissionRequest"))
        #expect(!HookConfigLayout.claude.ignoresMatcher(forEvent: "Interrupt"))
        #expect(HookConfigLayout.claude.ignoresMatcher(forEvent: "UserPromptSubmit"))
    }

    @Test func enableOnMissingCodexFile() throws {
        let spec = try Fixture.spec(
            triggers: [.init(event: "PermissionRequest", matcher: "*"), .init(event: "Stop", matcher: "x")],
            command: Fixture.command("codex")
        )
        let plan = try HookConfigEditor.planEnable(current: nil, spec: spec, layout: .codex)
        #expect(plan.needsUserTrust)
        let command = "\(Fixture.quotedHelper) --moonlid-hook codex"
        #expect(Fixture.text(plan.data) == """
        {
          "hooks": {
            "PermissionRequest": [
              {
                "matcher": "*",
                "hooks": [
        \(Fixture.handlerBlock(5, command: command))
                ]
              }
            ],
            "Stop": [
              {
                "hooks": [
        \(Fixture.handlerBlock(5, command: command))
                ]
              }
            ]
          }
        }

        """)
        #expect(plan.previewLines == ["+ PermissionRequest [*] → moonlid-agent-hook codex", "+ Stop → moonlid-agent-hook codex"])
        #expect(HookConfigEditor.status(of: plan.data, spec: spec, layout: .codex) == .installed)
        let again = try HookConfigEditor.planEnable(current: plan.data, spec: spec, layout: .codex)
        #expect(!again.changed)
        #expect(!again.needsUserTrust)
    }

    @Test func codexFileWithDescriptionAndUserHooks() throws {
        let original = """
        {
          "description": "Team hooks",
          "hooks": {
            "PreToolUse": [
              {
                "matcher": "^apply_patch$",
                "hooks": [
                  {
                    "type": "command",
                    "command": "python3 ~/.codex/hooks/check.py",
                    "statusMessage": "Checking patch",
                    "timeout": 30
                  }
                ]
              }
            ]
          }
        }

        """
        let spec = try Fixture.spec(triggers: [.init(event: "PreToolUse", matcher: "Bash"), .init(event: "Stop")], command: Fixture.command("codex"))
        let plan = try HookConfigEditor.planEnable(current: Fixture.data(original), spec: spec, layout: .codex)
        let value = try OrderedJSON.parse(plan.data)
        #expect(value.objectMembers?.map(\.key) == ["description", "hooks"])
        #expect(value["hooks"]?.objectMembers?.map(\.key) == ["PreToolUse", "Stop"])
        #expect(value["hooks"]?["PreToolUse"]?.arrayValue?.count == 2)
        let originalValue = try OrderedJSON.parse(original)
        #expect(value["description"] == originalValue["description"])
        #expect(value["hooks"]?["PreToolUse"]?.arrayValue?.first == originalValue["hooks"]?["PreToolUse"]?.arrayValue?.first)

        let outdated = try Fixture.spec(triggers: [.init(event: "PreToolUse", matcher: "Bash"), .init(event: "Stop")], command: Fixture.command("codex"), timeout: 9)
        let update = try HookConfigEditor.planEnable(current: plan.data, spec: outdated, layout: .codex)
        #expect(update.needsUserTrust)
        #expect(update.changes.map(\.kind) == [.update, .update])

        let removed = try HookConfigEditor.planRemove(current: plan.data, marker: Fixture.marker(), layout: .codex)
        #expect(!removed.needsUserTrust)
        #expect(Fixture.text(removed.data) == original)
    }
}

@Suite("Default locations")
struct LocationTests {
    @Test func paths() {
        let home = URL(fileURLWithPath: "/Users/me", isDirectory: true)
        #expect(AgentHookLocations.claudeUserSettings(homeDirectory: home).path == "/Users/me/.claude/settings.json")
        #expect(AgentHookLocations.claudeUserSettings(homeDirectory: home, environment: ["CLAUDE_CONFIG_DIR": "/tmp/cc"]).path == "/tmp/cc/settings.json")
        #expect(AgentHookLocations.codexHooks(homeDirectory: home).path == "/Users/me/.codex/hooks.json")
        #expect(AgentHookLocations.codexHooks(homeDirectory: home, environment: ["CODEX_HOME": "~/alt codex"]).path == "/Users/me/alt codex/hooks.json")
        #expect(AgentHookLocations.codexHooks(homeDirectory: home, environment: ["CODEX_HOME": ""]).path == "/Users/me/.codex/hooks.json")
        #expect(AgentHookLocations.codexConfig(homeDirectory: home).path == "/Users/me/.codex/config.toml")
        #expect(AgentHookLocations.claudeManagedSettingsFile.path == "/Library/Application Support/ClaudeCode/managed-settings.json")
        #expect(AgentHookLocations.claudeManagedSettingsDropInDirectory.path == "/Library/Application Support/ClaudeCode/managed-settings.d")
    }
}
