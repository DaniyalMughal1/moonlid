// HookConfigFile: careful reads and writes of an agent's settings file.
//
// A write re-reads the file first and fails with `.changedConcurrently` if it
// no longer matches the fingerprint the plan was made from, keeps a one-time
// backup of the original bytes outside the settings directory, writes a temp
// file in the same directory and renames it over the target (atomic), keeps
// the original POSIX permissions (0600 for a new file), creates a missing
// parent directory with 0700, and follows a symlinked settings file to its
// target instead of replacing the link.
//
// Limits: ownership, ACLs and extended attributes of the original file are not
// carried over (the new file belongs to the current user); a hard-linked file
// is replaced, not written through; a change landing between the final check
// and the rename can't be detected (no advisory lock is shared with the agents).

import Foundation

/// What a file looked like when it was read: enough to tell whether it changed.
public struct HookConfigFingerprint: Sendable, Hashable, CustomStringConvertible {
    public let exists: Bool
    public let size: Int
    public let modificationDate: Date?
    /// Lowercase hex SHA-256 of the contents; empty when the file is missing.
    public let sha256: String

    public static let missing = HookConfigFingerprint(exists: false, size: 0, modificationDate: nil, sha256: "")

    public init(exists: Bool, size: Int, modificationDate: Date?, sha256: String) {
        self.exists = exists
        self.size = size
        self.modificationDate = modificationDate
        self.sha256 = sha256
    }

    public var description: String {
        exists ? "\(size) bytes, sha256 \(sha256.prefix(12))…" : "missing"
    }
}

public struct HookConfigSnapshot: Sendable, Equatable {
    /// The path as given.
    public let url: URL
    /// The file actually read: `url` with symlinks to the settings file followed.
    public let resolvedURL: URL
    /// Nil when the file does not exist.
    public let data: Data?
    public let fingerprint: HookConfigFingerprint
}

public struct HookConfigWriteResult: Sendable, Equatable {
    public let resolvedURL: URL
    /// The file as written (`.missing` after `delete`).
    public let fingerprint: HookConfigFingerprint
    /// The backup this call created, or nil when one already existed.
    public let backupURL: URL?
}

public enum HookConfigFileError: Error, Sendable, Equatable, CustomStringConvertible {
    case changedConcurrently(path: String)
    case notARegularFile(path: String)
    case tooLarge(path: String, limit: Int)
    case symlinkLoop(path: String)
    case notAbsolute(path: String)
    case backupInsideSettingsDirectory(path: String)
    case io(path: String, operation: String, code: Int32)

    public var description: String {
        switch self {
        case let .changedConcurrently(path): return "\(path) changed while it was being edited. Nothing was written; try again."
        case let .notARegularFile(path): return "\(path) isn't a regular file."
        case let .tooLarge(path, limit): return "\(path) is larger than \(limit) bytes."
        case let .symlinkLoop(path): return "\(path) is a chain of symbolic links that doesn't end."
        case let .notAbsolute(path): return "\(path) isn't an absolute file path."
        case let .backupInsideSettingsDirectory(path): return "The backup folder \(path) is inside the settings folder."
        case let .io(path, operation, code): return "\(operation) failed for \(path): \(String(cString: strerror(code)))."
        }
    }
}

public struct HookConfigFile: Sendable {
    public let url: URL
    public let maxBytes: Int

    public init(url: URL, maxBytes: Int = OrderedJSONParseOptions.defaultMaxInputBytes) {
        self.url = url
        self.maxBytes = maxBytes
    }

    /// `url` with any symlinks at the file itself followed (a dangling link
    /// resolves to the path it points at, which a write then creates).
    public func resolvedURL() throws -> URL {
        URL(fileURLWithPath: try resolvedPath())
    }

    public func read() throws -> HookConfigSnapshot {
        let target = try resolvedPath()
        let contents = try FileIO.read(target, limit: maxBytes)
        return HookConfigSnapshot(url: url, resolvedURL: URL(fileURLWithPath: target), data: contents.data, fingerprint: contents.fingerprint)
    }

    /// Replaces the file's contents with `data` if it still matches
    /// `fingerprint` (use `.missing` for a file that didn't exist). Before the
    /// first change it stores the original bytes in `backupDirectory`, which
    /// must not be inside the settings directory.
    @discardableResult
    public func write(_ data: Data, expecting fingerprint: HookConfigFingerprint, backupDirectory: URL) throws -> HookConfigWriteResult {
        let target = try resolvedPath()
        try checkBackupLocation(backupDirectory, target: target)
        let current = try FileIO.read(target, limit: maxBytes)
        guard current.fingerprint == fingerprint else { throw HookConfigFileError.changedConcurrently(path: url.path) }

        let directory = FileIO.parent(of: target)
        try FileIO.ensureDirectory(directory)
        let backup = try makeBackupIfNeeded(original: current.data, target: target, backupDirectory: backupDirectory)

        let temp = directory + "/." + FileIO.name(of: target) + ".tmp-" + UUID().uuidString
        try FileIO.createFile(temp, data: data, mode: current.mode ?? 0o600)
        var renamed = false
        defer { if !renamed { unlink(temp) } }
        // Last look right before the rename: someone may have saved meanwhile.
        guard try FileIO.read(target, limit: maxBytes).fingerprint == fingerprint else {
            throw HookConfigFileError.changedConcurrently(path: url.path)
        }
        guard rename(temp, target) == 0 else { throw FileIO.failure(target, "rename") }
        renamed = true
        FileIO.syncDirectory(directory)
        let written = try FileIO.read(target, limit: max(maxBytes, data.count))
        return HookConfigWriteResult(resolvedURL: URL(fileURLWithPath: target), fingerprint: written.fingerprint, backupURL: backup)
    }

    /// Deletes the file (e.g. one the app created that became `{}`) if it
    /// still matches `fingerprint`, after the same one-time backup.
    @discardableResult
    public func delete(expecting fingerprint: HookConfigFingerprint, backupDirectory: URL) throws -> HookConfigWriteResult {
        let target = try resolvedPath()
        try checkBackupLocation(backupDirectory, target: target)
        let current = try FileIO.read(target, limit: maxBytes)
        guard current.fingerprint == fingerprint else { throw HookConfigFileError.changedConcurrently(path: url.path) }
        guard current.data != nil else {
            return HookConfigWriteResult(resolvedURL: URL(fileURLWithPath: target), fingerprint: .missing, backupURL: nil)
        }
        let backup = try makeBackupIfNeeded(original: current.data, target: target, backupDirectory: backupDirectory)
        guard try FileIO.read(target, limit: maxBytes).fingerprint == fingerprint else {
            throw HookConfigFileError.changedConcurrently(path: url.path)
        }
        guard unlink(target) == 0 else { throw FileIO.failure(target, "unlink") }
        FileIO.syncDirectory(FileIO.parent(of: target))
        return HookConfigWriteResult(resolvedURL: URL(fileURLWithPath: target), fingerprint: .missing, backupURL: backup)
    }

    /// Where the one-time backup of this file goes: `<name>-<16 hex>.orig`
    /// (the hex identifies the resolved path), or `….orig-absent`, an empty
    /// marker, when the file didn't exist before the first change.
    public func backupURL(in backupDirectory: URL) throws -> URL {
        let target = try resolvedPath()
        return backupDirectory.appendingPathComponent(backupName(for: target), isDirectory: false)
    }

    // MARK: Private

    private func resolvedPath() throws -> String {
        guard url.isFileURL, url.path.hasPrefix("/") else { throw HookConfigFileError.notAbsolute(path: url.path) }
        var current = url.path
        for _ in 0..<32 {
            var info = stat()
            if lstat(current, &info) != 0 {
                if errno == ENOENT { return current }
                throw FileIO.failure(current, "lstat")
            }
            guard info.st_mode & S_IFMT == S_IFLNK else { return current }
            let destination = try FileIO.readLink(current)
            current = destination.hasPrefix("/") ? destination : FileIO.parent(of: current) + "/" + destination
        }
        throw HookConfigFileError.symlinkLoop(path: url.path)
    }

    private func backupName(for target: String) -> String {
        let tag = HookConfigSHA256.hexDigest(Data(target.utf8)).prefix(16)
        return "\(FileIO.name(of: target))-\(tag).orig"
    }

    private func checkBackupLocation(_ backupDirectory: URL, target: String) throws {
        let backup = FileIO.canonical(backupDirectory.path)
        for settingsDirectory in [FileIO.parent(of: url.path), FileIO.parent(of: target)] {
            let directory = FileIO.canonical(settingsDirectory)
            if backup == directory || backup.hasPrefix(directory == "/" ? "/" : directory + "/") {
                throw HookConfigFileError.backupInsideSettingsDirectory(path: backupDirectory.path)
            }
        }
    }

    private func makeBackupIfNeeded(original: Data?, target: String, backupDirectory: URL) throws -> URL? {
        let directory = backupDirectory.path
        try FileIO.ensureDirectory(directory)
        let base = directory + "/" + backupName(for: target)
        let absentMarker = base + "-absent"
        if FileIO.exists(base) || FileIO.exists(absentMarker) { return nil }
        let destination = original == nil ? absentMarker : base
        let temp = directory + "/.backup.tmp-" + UUID().uuidString
        try FileIO.createFile(temp, data: original ?? Data(), mode: 0o600)
        defer { unlink(temp) }
        // link() never replaces an existing file, so a backup is written once.
        if link(temp, destination) != 0 {
            if errno == EEXIST { return nil }
            throw FileIO.failure(destination, "link")
        }
        return URL(fileURLWithPath: destination)
    }
}

// MARK: - POSIX helpers

private enum FileIO {
    struct Contents {
        var data: Data?
        var fingerprint: HookConfigFingerprint
        var mode: mode_t?
    }

    static func failure(_ path: String, _ operation: String) -> HookConfigFileError {
        .io(path: path, operation: operation, code: errno)
    }

    static func parent(of path: String) -> String {
        let parent = (path as NSString).deletingLastPathComponent
        return parent.isEmpty ? "/" : parent
    }

    static func name(of path: String) -> String {
        (path as NSString).lastPathComponent
    }

    static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    /// Symlinks resolved and `.`/`..` removed, for comparing directories.
    static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    static func readLink(_ path: String) throws -> String {
        var buffer = [Int8](repeating: 0, count: Int(PATH_MAX) + 1)
        let count = readlink(path, &buffer, buffer.count - 1)
        guard count >= 0 else { throw failure(path, "readlink") }
        return String(decoding: buffer[0..<count].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    static func read(_ path: String, limit: Int) throws -> Contents {
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 {
            if errno == ENOENT { return Contents(data: nil, fingerprint: .missing, mode: nil) }
            throw failure(path, "open")
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw failure(path, "fstat") }
        guard info.st_mode & S_IFMT == S_IFREG else { throw HookConfigFileError.notARegularFile(path: path) }
        guard info.st_size <= limit else { throw HookConfigFileError.tooLarge(path: path, limit: limit) }
        var data = Data(capacity: Int(info.st_size))
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = chunk.withUnsafeMutableBytes { Foundation.read(fd, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                throw failure(path, "read")
            }
            if count == 0 { break }
            data.append(contentsOf: chunk[0..<count])
            guard data.count <= limit else { throw HookConfigFileError.tooLarge(path: path, limit: limit) }
        }
        let seconds = TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000
        let fingerprint = HookConfigFingerprint(
            exists: true,
            size: data.count,
            modificationDate: Date(timeIntervalSince1970: seconds),
            sha256: HookConfigSHA256.hexDigest(data)
        )
        return Contents(data: data, fingerprint: fingerprint, mode: info.st_mode & 0o7777)
    }

    /// Creates `path` (which must not exist), writes `data`, sets `mode`, syncs.
    static func createFile(_ path: String, data: Data, mode: mode_t) throws {
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw failure(path, "open") }
        var finished = false
        defer {
            close(fd)
            if !finished { unlink(path) }
        }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let count = Foundation.write(fd, base + offset, raw.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw failure(path, "write")
                }
                offset += count
            }
        }
        guard fchmod(fd, mode) == 0 else { throw failure(path, "fchmod") }
        guard fsync(fd) == 0 else { throw failure(path, "fsync") }
        finished = true
    }

    /// Creates the directory and any missing parents with mode 0700.
    static func ensureDirectory(_ path: String) throws {
        var info = stat()
        if stat(path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFDIR else { throw HookConfigFileError.io(path: path, operation: "mkdir", code: ENOTDIR) }
            return
        }
        guard errno == ENOENT else { throw failure(path, "stat") }
        let parentPath = parent(of: path)
        if parentPath != path { try ensureDirectory(parentPath) }
        if mkdir(path, 0o700) != 0 {
            if errno == EEXIST { return }
            throw failure(path, "mkdir")
        }
        guard chmod(path, 0o700) == 0 else { throw failure(path, "chmod") }
    }

    /// Best effort: makes the rename durable.
    static func syncDirectory(_ path: String) {
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return }
        _ = fsync(fd)
        close(fd)
    }
}

// MARK: - SHA-256

/// SHA-256 (FIPS 180-4) in plain Swift, so no crypto framework is needed.
public enum HookConfigSHA256 {
    public static func hexDigest(_ data: Data) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var out: [UInt8] = []
        out.reserveCapacity(64)
        for byte in digest(data) {
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    public static func digest(_ data: Data) -> [UInt8] {
        var hash: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
        var message = [UInt8](data)
        let bitLength = UInt64(message.count) &* 8
        message.append(0x80)
        while message.count % 64 != 56 { message.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) {
            message.append(UInt8(truncatingIfNeeded: bitLength >> UInt64(shift)))
        }
        var w = [UInt32](repeating: 0, count: 64)
        for chunk in stride(from: 0, to: message.count, by: 64) {
            for i in 0..<16 {
                let b0 = UInt32(message[chunk + 4 * i]) << 24
                let b1 = UInt32(message[chunk + 4 * i + 1]) << 16
                let b2 = UInt32(message[chunk + 4 * i + 2]) << 8
                let b3 = UInt32(message[chunk + 4 * i + 3])
                w[i] = b0 | b1 | b2 | b3
            }
            for i in 16..<64 {
                let s0 = rotateRight(w[i - 15], 7) ^ rotateRight(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotateRight(w[i - 2], 17) ^ rotateRight(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var a = hash[0], b = hash[1], c = hash[2], d = hash[3]
            var e = hash[4], f = hash[5], g = hash[6], h = hash[7]
            for i in 0..<64 {
                let bigS1 = rotateRight(e, 6) ^ rotateRight(e, 11) ^ rotateRight(e, 25)
                let choose = (e & f) ^ (~e & g)
                let t1 = h &+ bigS1 &+ choose &+ roundConstants[i] &+ w[i]
                let bigS0 = rotateRight(a, 2) ^ rotateRight(a, 13) ^ rotateRight(a, 22)
                let majority = (a & b) ^ (a & c) ^ (b & c)
                let t2 = bigS0 &+ majority
                h = g; g = f; f = e; e = d &+ t1
                d = c; c = b; b = a; a = t1 &+ t2
            }
            hash[0] = hash[0] &+ a; hash[1] = hash[1] &+ b; hash[2] = hash[2] &+ c; hash[3] = hash[3] &+ d
            hash[4] = hash[4] &+ e; hash[5] = hash[5] &+ f; hash[6] = hash[6] &+ g; hash[7] = hash[7] &+ h
        }
        var out: [UInt8] = []
        out.reserveCapacity(32)
        for word in hash {
            out.append(UInt8(truncatingIfNeeded: word >> 24))
            out.append(UInt8(truncatingIfNeeded: word >> 16))
            out.append(UInt8(truncatingIfNeeded: word >> 8))
            out.append(UInt8(truncatingIfNeeded: word))
        }
        return out
    }

    private static func rotateRight(_ value: UInt32, _ count: UInt32) -> UInt32 {
        (value >> count) | (value << (32 - count))
    }

    private static let roundConstants: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]
}
