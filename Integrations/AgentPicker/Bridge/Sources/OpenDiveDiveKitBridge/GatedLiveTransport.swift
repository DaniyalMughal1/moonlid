// Moonlid · OpenDive bridge (GPL-3.0, see LICENSE at the repository root).
//
// Wraps the provider transport DiveKit's Agent talks to. Nothing reaches the
// provider until `connect()`, and `connect()` opens the session only after the
// gate passes: DiveKit calls it after giving focus back to the starting app and
// pinning it, so this is where the app and display are checked again. Audio is
// never sent: this route takes reviewed text only.

import DiveKit
import Foundation

public final class GatedLiveTransport: LiveTransport, @unchecked Sendable {
    public let events: AsyncStream<GeminiLive.Event>
    private let continuation: AsyncStream<GeminiLive.Event>.Continuation
    private let inner: any LiveTransport
    /// Returns why the session may not open (nil: open it). Runs on the main actor.
    private let gate: @MainActor () -> String?
    /// The session is opening (after the gate passed).
    private let opened: @MainActor () -> Void
    private let lock = NSLock()
    private var state: State = .waiting
    private var pump: Task<Void, Never>?
    public private(set) var droppedAudio = 0

    enum State { case waiting, open, closed }

    public init(inner: any LiveTransport, gate: @escaping @MainActor () -> String?, opened: @escaping @MainActor () -> Void = {}) {
        self.inner = inner
        self.gate = gate
        self.opened = opened
        (events, continuation) = AsyncStream.makeStream(of: GeminiLive.Event.self)
    }

    public var isOpen: Bool { lock.withLock { state == .open } }

    public func connect() {
        // DiveKit's Agent connects from the main actor. Anything else is refused.
        guard Thread.isMainThread else { return refuse("Moonlid couldn't check the app and display. Nothing was sent.") }
        let refusal: String? = MainActor.assumeIsolated { gate() }
        if let refusal { return refuse(refusal) }
        let proceed: Bool = lock.withLock {
            guard state == .waiting else { return false }
            state = .open
            return true
        }
        guard proceed else { return }
        MainActor.assumeIsolated { opened() }
        let inner = self.inner, continuation = self.continuation
        pump = Task {
            for await event in inner.events {
                continuation.yield(event)
                if case .closed = event { break }
            }
            continuation.finish()
        }
        inner.connect()
    }

    private func refuse(_ reason: String) {
        let first: Bool = lock.withLock {
            guard state != .closed else { return false }
            state = .closed
            return true
        }
        guard first else { return }
        // The Agent reads this as a failed connection; the bridge reports `reason` itself.
        continuation.yield(.closed(reason))
        continuation.finish()
    }

    public func close(_ reason: String?) {
        let wasOpen: Bool = lock.withLock {
            defer { state = .closed }
            return state == .open
        }
        if wasOpen { inner.close(reason) }
        pump?.cancel()
        continuation.finish()
    }

    private func forward(_ body: (any LiveTransport) -> Void) {
        guard isOpen else { return }
        body(inner)
    }

    public func sendFrame(_ jpeg: Data, text: String?, turnComplete: Bool) {
        forward { $0.sendFrame(jpeg, text: text, turnComplete: turnComplete) }
    }

    /// Never sent: Moonlid's OpenDive route is reviewed text, not OpenDive's microphone.
    public func sendAudio(_ pcm: Data) {
        lock.withLock { droppedAudio += 1 }
    }

    public func sendText(_ text: String) { forward { $0.sendText(text) } }

    public func respond(id: String, output: String, frame: Data?) {
        forward { $0.respond(id: id, output: output, frame: frame) }
    }
}
