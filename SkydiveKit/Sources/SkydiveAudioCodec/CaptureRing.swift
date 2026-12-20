import Foundation
import os

/// Microphone samples from the realtime capture callback to the encode queue.
///
/// The storage is allocated once. The realtime side only copies into it while holding an
/// unfair lock (no allocation, no other work under the lock); the reader copies out into an
/// array that already has room, so it doesn't allocate under the lock either. When the
/// reader falls a whole `capacity` behind, the newest samples are dropped and counted.
public final class CaptureRing: @unchecked Sendable {
    public let capacity: Int
    private let storage: UnsafeMutablePointer<Float>
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private var start = 0
    private var count = 0
    private var dropped = 0

    public init(capacity: Int) {
        precondition(capacity > 0)
        self.capacity = capacity
        storage = .allocate(capacity: capacity)
        storage.initialize(repeating: 0, count: capacity)
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
    }

    deinit {
        storage.deinitialize(count: capacity)
        storage.deallocate()
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    /// The realtime side: copies `frames` samples, taking every `stride`th value (the first
    /// channel of interleaved audio; 1 for one channel). False if some had to be dropped.
    @discardableResult
    public func write(_ source: UnsafePointer<Float>, frames: Int, stride: Int = 1) -> Bool {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        let taken = min(max(frames, 0), capacity - count)
        var end = (start + count) % capacity
        let step = max(stride, 1)
        for i in 0..<taken {
            storage[end] = source[i * step]
            end += 1
            if end == capacity { end = 0 }
        }
        count += taken
        dropped += max(frames, 0) - taken
        return taken == frames
    }

    /// Moves everything written so far into `out` (replacing its contents), oldest first.
    /// Give it an array with room for `capacity` samples. Returns how many were moved.
    @discardableResult
    public func read(into out: inout [Float]) -> Int {
        out.removeAll(keepingCapacity: true)
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        let first = min(count, capacity - start)
        out.append(contentsOf: UnsafeBufferPointer(start: storage + start, count: first))
        out.append(contentsOf: UnsafeBufferPointer(start: storage, count: count - first))
        let moved = count
        start = (start + count) % capacity
        count = 0
        return moved
    }

    /// Samples dropped because the reader fell behind.
    public var droppedSamples: Int {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return dropped
    }

    public func reset() {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        start = 0
        count = 0
    }
}
