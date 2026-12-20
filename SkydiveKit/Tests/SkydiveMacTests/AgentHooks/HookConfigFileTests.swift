import Foundation
import SkydiveMac
import Testing
#if canImport(CommonCrypto)
import CommonCrypto
#endif

/// A fresh folder under the system temporary directory, removed afterwards.
/// Tests never touch ~/.claude, ~/.codex or /Library.
func withTemporaryDirectory(_ body: (URL) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("HookConfigTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try body(directory)
}

private func mode(_ url: URL) -> mode_t? {
    var info = stat()
    guard stat(url.path, &info) == 0 else { return nil }
    return info.st_mode & 0o7777
}

private func isSymlink(_ url: URL) -> Bool {
    var info = stat()
    guard lstat(url.path, &info) == 0 else { return false }
    return info.st_mode & S_IFMT == S_IFLNK
}

private func entries(_ url: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
}

@Suite("HookConfigFile")
struct HookConfigFileTests {
    @Test func readingAMissingFile() throws {
        try withTemporaryDirectory { root in
            let file = HookConfigFile(url: root.appendingPathComponent("nope/settings.json"))
            let snapshot = try file.read()
            #expect(snapshot.data == nil)
            #expect(snapshot.fingerprint == .missing)
        }
    }

    @Test func newFileGetsPrivateDirectoryAndModeAndAbsentMarker() throws {
        try withTemporaryDirectory { root in
            let settings = root.appendingPathComponent("home/.claude/settings.json")
            let backups = root.appendingPathComponent("support/backups")
            let file = HookConfigFile(url: settings)
            let result = try file.write(Data("{}\n".utf8), expecting: .missing, backupDirectory: backups)
            #expect(try Data(contentsOf: settings) == Data("{}\n".utf8))
            #expect(mode(settings) == 0o600)
            #expect(mode(settings.deletingLastPathComponent()) == 0o700)
            #expect(mode(settings.deletingLastPathComponent().deletingLastPathComponent()) == 0o700)
            #expect(mode(backups) == 0o700)
            let marker = try #require(result.backupURL)
            #expect(marker.lastPathComponent.hasSuffix(".orig-absent"))
            #expect(try Data(contentsOf: marker).isEmpty)
            #expect(result.fingerprint == (try file.read().fingerprint))
            #expect(result.fingerprint.sha256 == HookConfigSHA256.hexDigest(Data("{}\n".utf8)))
            #expect(try entries(settings.deletingLastPathComponent()) == ["settings.json"])
        }
    }

    @Test func existingPermissionsAndOneTimeBackupAreKept() throws {
        try withTemporaryDirectory { root in
            let claude = root.appendingPathComponent(".claude")
            let settings = claude.appendingPathComponent("settings.json")
            let backups = root.appendingPathComponent("backups")
            let original = Data("{\n  \"theme\": \"dark\"\n}\n".utf8)
            try FileManager.default.createDirectory(at: claude, withIntermediateDirectories: true)
            try original.write(to: settings)
            chmod(settings.path, 0o644)
            let file = HookConfigFile(url: settings)

            let first = try file.write(Data("{\"a\":1}".utf8), expecting: try file.read().fingerprint, backupDirectory: backups)
            #expect(mode(settings) == 0o644)
            let backup = try #require(first.backupURL)
            #expect(backup == (try file.backupURL(in: backups)))
            #expect(try Data(contentsOf: backup) == original)
            #expect(mode(backup) == 0o600)

            let second = try file.write(Data("{\"a\":2}".utf8), expecting: try file.read().fingerprint, backupDirectory: backups)
            #expect(second.backupURL == nil)
            #expect(try Data(contentsOf: backup) == original)
            #expect(try Data(contentsOf: settings) == Data("{\"a\":2}".utf8))
            #expect(try entries(claude) == ["settings.json"])
            #expect(try entries(backups) == [backup.lastPathComponent])
        }
    }

    @Test func concurrentChangeIsDetected() throws {
        try withTemporaryDirectory { root in
            let claude = root.appendingPathComponent(".claude")
            let settings = claude.appendingPathComponent("settings.json")
            let backups = root.appendingPathComponent("backups")
            try FileManager.default.createDirectory(at: claude, withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: settings)
            let file = HookConfigFile(url: settings)
            let snapshot = try file.read()

            try Data("{\"theme\": \"light\"}".utf8).write(to: settings)
            #expect(throws: HookConfigFileError.changedConcurrently(path: settings.path)) {
                try file.write(Data("{\"mine\": true}".utf8), expecting: snapshot.fingerprint, backupDirectory: backups)
            }
            #expect(try Data(contentsOf: settings) == Data("{\"theme\": \"light\"}".utf8))
            #expect(try entries(claude) == ["settings.json"])
            #expect(!FileManager.default.fileExists(atPath: backups.path))

            // Same bytes but touched: still refused.
            let touched = try file.read()
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: settings.path)
            #expect(throws: HookConfigFileError.self) {
                try file.write(Data("{}".utf8), expecting: touched.fingerprint, backupDirectory: backups)
            }

            // A file that appeared after a "missing" read.
            let fresh = HookConfigFile(url: claude.appendingPathComponent("new.json"))
            let missing = try fresh.read()
            try Data("{}".utf8).write(to: fresh.url)
            #expect(throws: HookConfigFileError.self) {
                try fresh.write(Data("{\"x\":1}".utf8), expecting: missing.fingerprint, backupDirectory: backups)
            }
        }
    }

    @Test func symlinkedSettingsAreWrittenThrough() throws {
        try withTemporaryDirectory { root in
            let dotfiles = root.appendingPathComponent("dotfiles")
            let claude = root.appendingPathComponent("home/.claude")
            try FileManager.default.createDirectory(at: dotfiles, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: claude, withIntermediateDirectories: true)
            let target = dotfiles.appendingPathComponent("claude-settings.json")
            try Data("{}\n".utf8).write(to: target)
            chmod(target.path, 0o640)
            let link = claude.appendingPathComponent("settings.json")
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "../../dotfiles/claude-settings.json")

            let file = HookConfigFile(url: link)
            let snapshot = try file.read()
            #expect(snapshot.data == Data("{}\n".utf8))
            #expect(snapshot.resolvedURL.standardizedFileURL.path == target.path)
            let result = try file.write(Data("{\"a\": 1}\n".utf8), expecting: snapshot.fingerprint, backupDirectory: root.appendingPathComponent("backups"))
            #expect(isSymlink(link))
            #expect(try Data(contentsOf: target) == Data("{\"a\": 1}\n".utf8))
            #expect(mode(target) == 0o640)
            #expect(result.resolvedURL.standardizedFileURL.path == target.path)
            #expect(try entries(dotfiles) == ["claude-settings.json"])
            #expect(try entries(claude) == ["settings.json"])
        }
    }

    @Test func danglingSymlinkCreatesItsTarget() throws {
        try withTemporaryDirectory { root in
            let link = root.appendingPathComponent("codex/hooks.json")
            try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            let target = root.appendingPathComponent("real/hooks.json")
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: target.path)
            let file = HookConfigFile(url: link)
            #expect(try file.read().data == nil)
            try file.write(Data("{}\n".utf8), expecting: .missing, backupDirectory: root.appendingPathComponent("backups"))
            #expect(isSymlink(link))
            #expect(try Data(contentsOf: target) == Data("{}\n".utf8))
            #expect(mode(target.deletingLastPathComponent()) == 0o700)
        }
    }

    @Test func symlinkLoopIsReported() throws {
        try withTemporaryDirectory { root in
            let a = root.appendingPathComponent("a.json")
            let b = root.appendingPathComponent("b.json")
            try FileManager.default.createSymbolicLink(atPath: a.path, withDestinationPath: b.path)
            try FileManager.default.createSymbolicLink(atPath: b.path, withDestinationPath: a.path)
            #expect(throws: HookConfigFileError.symlinkLoop(path: a.path)) { try HookConfigFile(url: a).read() }
        }
    }

    @Test func backupsMayNotLiveInTheSettingsFolder() throws {
        try withTemporaryDirectory { root in
            let claude = root.appendingPathComponent(".claude")
            let settings = claude.appendingPathComponent("settings.json")
            try FileManager.default.createDirectory(at: claude, withIntermediateDirectories: true)
            let file = HookConfigFile(url: settings)
            for backups in [claude, claude.appendingPathComponent("backups"), claude.appendingPathComponent("a/../b")] {
                #expect(throws: HookConfigFileError.self) {
                    try file.write(Data("{}".utf8), expecting: .missing, backupDirectory: backups)
                }
            }
            #expect(try entries(claude).isEmpty)
            // A sibling folder whose name merely starts the same is fine.
            try file.write(Data("{}".utf8), expecting: .missing, backupDirectory: root.appendingPathComponent(".claude-backups"))
        }
    }

    @Test func refusesNonRegularAndOversizedFiles() throws {
        try withTemporaryDirectory { root in
            let folder = root.appendingPathComponent("settings.json")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            #expect(throws: HookConfigFileError.notARegularFile(path: folder.path)) { try HookConfigFile(url: folder).read() }

            let big = root.appendingPathComponent("big.json")
            try Data(repeating: 0x20, count: 100).write(to: big)
            #expect(throws: HookConfigFileError.tooLarge(path: big.path, limit: 10)) { try HookConfigFile(url: big, maxBytes: 10).read() }

            #expect(throws: HookConfigFileError.self) { try HookConfigFile(url: URL(string: "https://example.test/settings.json")!).read() }
        }
    }

    @Test func deleteKeepsABackup() throws {
        try withTemporaryDirectory { root in
            let hooks = root.appendingPathComponent("codex/hooks.json")
            let backups = root.appendingPathComponent("backups")
            let file = HookConfigFile(url: hooks)
            try file.write(Data("{}\n".utf8), expecting: .missing, backupDirectory: backups)
            let result = try file.delete(expecting: try file.read().fingerprint, backupDirectory: backups)
            #expect(result.fingerprint == .missing)
            #expect(!FileManager.default.fileExists(atPath: hooks.path))
            #expect(try entries(backups).count == 1) // the absent marker from the first write
            #expect(try file.delete(expecting: .missing, backupDirectory: backups).fingerprint == .missing)
        }
    }

    @Test func endToEndEnableAndRemove() throws {
        try withTemporaryDirectory { root in
            let settings = root.appendingPathComponent("home/.claude/settings.json")
            let backups = root.appendingPathComponent("Application Support/Moonlid/HookBackups")
            try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
            let original = Data(ClaudeEditorTests.userSettings.utf8)
            try original.write(to: settings)
            let file = HookConfigFile(url: settings)
            let spec = try Fixture.spec()

            let before = try file.read()
            #expect(HookConfigEditor.status(of: before.data, spec: spec, layout: .claude) == .notInstalled)
            let enable = try HookConfigEditor.planEnable(current: before.data, spec: spec, layout: .claude)
            try file.write(enable.data, expecting: before.fingerprint, backupDirectory: backups)
            let enabled = try file.read()
            #expect(HookConfigEditor.status(of: enabled.data, spec: spec, layout: .claude) == .installed)

            let remove = try HookConfigEditor.planRemove(current: enabled.data, marker: spec.marker, layout: .claude)
            try file.write(remove.data, expecting: enabled.fingerprint, backupDirectory: backups)
            #expect(try Data(contentsOf: settings) == original)
            #expect(try Data(contentsOf: try file.backupURL(in: backups)) == original)
        }
    }
}

@Suite("SHA-256")
struct SHA256Tests {
    @Test func knownVectors() {
        #expect(HookConfigSHA256.hexDigest(Data()) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        #expect(HookConfigSHA256.hexDigest(Data("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(HookConfigSHA256.hexDigest(Data("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8))
            == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
        #expect(HookConfigSHA256.hexDigest(Data(repeating: UInt8(ascii: "a"), count: 1_000_000))
            == "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0")
    }

    #if canImport(CommonCrypto)
    @Test func matchesCommonCryptoAtEveryPaddingBoundary() {
        var generator = SystemRandomNumberGenerator()
        for length in 0...200 {
            let bytes = (0..<length).map { _ in UInt8.random(in: 0...255, using: &generator) }
            var expected = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
            bytes.withUnsafeBufferPointer { _ = CC_SHA256($0.baseAddress, CC_LONG(length), &expected) }
            #expect(HookConfigSHA256.digest(Data(bytes)) == expected, "length \(length)")
        }
    }
    #endif
}
