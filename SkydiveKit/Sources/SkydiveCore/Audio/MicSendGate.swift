import Foundation

/// One press's microphone frames on their way to the Mac, sent from the capture queue
/// rather than through the phone's main thread.
///
/// Frames wait (a bounded number) until the press's start message is out, then go in the
/// order they were offered. Closing sends the end-of-stream last: nothing of this press is
/// sent after it. Every step holds one lock, so a frame is either sent before the close or
/// not at all.
public final class MicSendGate: @unchecked Sendable {
    /// Frames kept while the start message is on its way: half a second.
    public static let heldLimit = 25

    private enum Phase {
        case waiting([Data])
        case open
        case closed
    }

    private let lock = NSLock()
    private var phase = Phase.waiting([])
    private var sent = 0
    private var refused = 0
    private let send: @Sendable (Data) -> Bool

    /// `send` hands one encoded packet to the connection; false when it couldn't (no
    /// connection, or too many frames still on their way). It is called with the lock held.
    public init(send: @escaping @Sendable (Data) -> Bool) {
        self.send = send
    }

    /// From the capture queue.
    public func offer(_ frame: Data) {
        lock.lock()
        defer { lock.unlock() }
        switch phase {
        case .waiting(var held):
            if held.count < Self.heldLimit {
                held.append(frame)
                phase = .waiting(held)
            } else {
                refused += 1
            }
        case .open:
            count(send(frame))
        case .closed:
            break
        }
    }

    /// The press's start is on the wire: the frames that waited go first, in order.
    public func open() {
        lock.lock()
        defer { lock.unlock() }
        guard case .waiting(let held) = phase else { return }
        phase = .open
        for frame in held { count(send(frame)) }
    }

    /// Ends the press's audio: `last` (the end of stream) goes after every frame already
    /// sent, and nothing goes after it.
    public func close(last: Data?) {
        lock.lock()
        defer { lock.unlock() }
        if case .closed = phase { return }
        phase = .closed
        if let last { _ = send(last) }
    }

    /// Frames sent and refused (the connection's queue was full), for the press's log line.
    public var counts: (sent: Int, refused: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (sent, refused)
    }

    private func count(_ ok: Bool) {
        if ok { sent += 1 } else { refused += 1 }
    }
}
