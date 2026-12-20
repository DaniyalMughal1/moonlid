// Moonlid's agent hook helper. Embedded as Contents/MacOS/MoonlidAgentHook and
// copied to the app's private support folder when the owner enables hooks for
// an agent; the agent's hook command runs that copy with "claude" or "codex".
//
// It reads the hook's JSON from stdin, keeps routing metadata only
// (`AgentHookPayload`: event, session and turn IDs, a tool class), hands that
// to the Moonlid app over the private socket next to it, and exits 0 with no
// output. It never prints, decides, blocks, retries or logs, so the agent
// behaves exactly as if no hook were installed, with Moonlid running or not.
// The source file AgentHookPayload.swift is shared with SkydiveCore.
import Darwin
import Foundation

private let stdinLimit = 16 << 20   // tool input can be large; anything bigger is dropped
private let deadline: UInt32 = 3     // seconds, whatever happens

// A stuck pipe or socket never holds the agent: exit 0 quietly.
signal(SIGALRM) { _ in _exit(0) }
signal(SIGPIPE, SIG_IGN)
alarm(deadline)

private func finish() -> Never { exit(0) }

private func readStdin() -> Data? {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 64 << 10)
    while true {
        let count = read(STDIN_FILENO, &buffer, buffer.count)
        if count > 0 {
            data.append(buffer, count: count)
            if data.count > stdinLimit { return nil }
        } else if count == 0 {
            return data
        } else if errno != EINTR {
            return nil
        }
    }
}

/// The folder this helper copy lives in (the app's private alerts folder).
private func ownFolder() -> URL? {
    var size = UInt32(PATH_MAX)
    var path = [CChar](repeating: 0, count: Int(size) + 1)
    guard _NSGetExecutablePath(&path, &size) == 0 else { return nil }
    let bytes = path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
    return URL(fileURLWithPath: String(decoding: bytes, as: UTF8.self)).resolvingSymlinksInPath().deletingLastPathComponent()
}

/// The app's per-launch secret: a short file only this user can read.
private func readToken(in folder: URL) -> String? {
    let path = folder.appendingPathComponent("token").path
    let fd = open(path, O_RDONLY | O_NOFOLLOW)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { return nil }
    var buffer = [UInt8](repeating: 0, count: 129)
    let count = read(fd, &buffer, 128)
    guard count > 0 else { return nil }
    let token = String(decoding: buffer[0..<count], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    return token.isEmpty ? nil : token
}

private func deliver(_ line: Data, to socketPath: String) {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return }
    defer { close(fd) }
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    var timeout = timeval(tv_sec: 0, tv_usec: 500_000)
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(socketPath.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return }
    withUnsafeMutableBytes(of: &address.sun_path) { raw in
        raw.copyBytes(from: bytes)
        raw[bytes.count] = 0
    }
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard connected == 0 else { return } // Moonlid isn't running: nothing to do
    line.withUnsafeBytes { raw in
        var offset = 0
        while offset < raw.count {
            let sent = write(fd, raw.baseAddress! + offset, raw.count - offset)
            if sent <= 0 { return }
            offset += sent
        }
    }
}

let arguments = CommandLine.arguments.dropFirst()
guard let source = arguments.first, AgentHookPayload.sources.contains(source),
      let stdin = readStdin(),
      let payload = AgentHookPayload.extract(source: source, stdin: stdin,
                                             environment: ProcessInfo.processInfo.environment, now: Date()),
      let folder = ownFolder(), let token = readToken(in: folder),
      let line = try? AgentHookEnvelope(token: token, payload: payload).line(),
      line.count <= AgentHookPayload.maxLineBytes else { finish() }
deliver(line, to: folder.appendingPathComponent("s").path)
finish()
