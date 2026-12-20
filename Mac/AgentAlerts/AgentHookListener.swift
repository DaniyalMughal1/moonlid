import Darwin
import Foundation
import Security
import SkydiveCore

/// The private endpoint the hook helper writes to: a Unix socket in a folder
/// only this user can open, a per-launch secret next to it, and a check that
/// every connection comes from this user. One short line per connection;
/// anything malformed, oversized, slow or unauthenticated is dropped.
final class AgentHookListener: @unchecked Sendable {
    enum StartError: Error, CustomStringConvertible {
        case folder(String), pathTooLong, socket(String)
        var description: String {
            switch self {
            case .folder(let why): return "Couldn't prepare the alerts folder (\(why))"
            case .pathTooLong: return "The alerts folder's path is too long for a local socket"
            case .socket(let why): return "Couldn't open the local socket (\(why))"
            }
        }
    }

    static let socketName = "s"
    static let tokenName = "token"

    let folder: URL
    private let queue = DispatchQueue(label: "moonlid.agent-hook-listener", qos: .utility)
    private var listenFD: Int32 = -1
    private var source: DispatchSourceRead?
    private var token = ""
    private var windowStart = Date.distantPast
    private var windowCount = 0
    private let onPayload: @Sendable (AgentHookPayload) -> Void

    init(folder: URL, onPayload: @escaping @Sendable (AgentHookPayload) -> Void) {
        self.folder = folder
        self.onPayload = onPayload
    }

    var socketPath: String { folder.appendingPathComponent(Self.socketName).path }

    /// The folder: created 0700 if missing; refused if it isn't this user's own directory.
    static func prepare(_ folder: URL) throws {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        if !fm.fileExists(atPath: folder.path, isDirectory: &isDirectory) {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        var info = stat()
        guard lstat(folder.path, &info) == 0 else { throw StartError.folder("unreadable") }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw StartError.folder("not a folder") }
        guard info.st_uid == getuid() else { throw StartError.folder("owned by another user") }
        if info.st_mode & 0o077 != 0 { chmod(folder.path, 0o700) }
    }

    func start() throws {
        try Self.prepare(folder)
        let path = socketPath
        guard path.utf8.count < 104 else { throw StartError.pathTooLong }
        // A fresh secret each launch: an old helper line can't be replayed.
        var random = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, random.count, &random) == errSecSuccess else {
            throw StartError.socket("no randomness")
        }
        token = random.map { String(format: "%02x", $0) }.joined()
        try writeToken(token)

        // Remove a stale socket from an earlier launch (only a socket we own).
        var info = stat()
        if lstat(path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == getuid() else { throw StartError.socket("something else is at its path") }
            unlink(path)
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw StartError.socket(String(cString: strerror(errno))) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let previousMask = umask(0o177)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        umask(previousMask)
        guard bound == 0, chmod(path, 0o600) == 0, listen(fd, 16) == 0 else {
            let why = String(cString: strerror(errno))
            close(fd)
            throw StartError.socket(why)
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        listenFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptAll() }
        source.setCancelHandler { close(fd) }
        self.source = source
        source.resume()
    }

    func stop() {
        source?.cancel()
        source = nil
        if listenFD >= 0 { unlink(socketPath) }
        listenFD = -1
        unlink(folder.appendingPathComponent(Self.tokenName).path)
    }

    private func writeToken(_ token: String) throws {
        let path = folder.appendingPathComponent(Self.tokenName).path
        let temp = path + ".new"
        unlink(temp)
        let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw StartError.folder("token: \(String(cString: strerror(errno)))") }
        let data = Array(token.utf8)
        let written = write(fd, data, data.count)
        close(fd)
        guard written == data.count, rename(temp, path) == 0 else {
            unlink(temp)
            throw StartError.folder("token not written")
        }
    }

    private func acceptAll() {
        while true {
            let client = accept(listenFD, nil, nil)
            guard client >= 0 else { return }
            handle(client)
        }
    }

    private func handle(_ client: Int32) {
        defer { close(client) }
        var on: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        // Only this user's processes.
        var uid: uid_t = 0, gid: gid_t = 0
        guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else { return }
        // A burst cap: hooks fire a few times per turn, never hundreds per second.
        let now = Date()
        if now.timeIntervalSince(windowStart) > 1 { windowStart = now; windowCount = 0 }
        windowCount += 1
        guard windowCount <= 50 else { return }
        _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
        var timeout = timeval(tv_sec: 0, tv_usec: 300_000)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var line = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while line.count <= AgentHookPayload.maxLineBytes {
            let count = read(client, &buffer, buffer.count)
            if count <= 0 { break }
            line.append(buffer, count: count)
            if line.last == 0x0A { break }
        }
        guard line.count <= AgentHookPayload.maxLineBytes, line.last == 0x0A,
              let envelope = AgentHookEnvelope.parse(line.dropLast()),
              Self.constantTimeEqual(envelope.token, token) else { return }
        onPayload(envelope.payload)
    }

    static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count, !y.isEmpty else { return false }
        var difference: UInt8 = 0
        for index in x.indices { difference |= x[index] ^ y[index] }
        return difference == 0
    }
}
