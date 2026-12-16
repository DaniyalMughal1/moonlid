import Foundation
@testable import SkydiveCore

@MainActor
final class FakeClock {
    var now: Date
    init(_ now: Date = Date(timeIntervalSince1970: 1_800_000_000)) { self.now = now }
    func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
}

@MainActor
final class FakeHold: AvailabilityHold {
    var isHeld = false
    var refuse = false
    var stickOnRelease = false
    var acquires = 0
    var releases = 0
    func acquire() -> Bool {
        acquires += 1
        guard !refuse else { return false }
        isHeld = true
        return true
    }
    func release() {
        releases += 1
        if !stickOnRelease { isHeld = false }
    }
}

@MainActor
final class FakeTimerToken: AvailabilityTimerToken {
    var cancelled = false
    func cancel() { cancelled = true }
}

@MainActor
final class FakeScheduler: AvailabilityTimerScheduling {
    struct Armed {
        let deadline: Date
        let token: FakeTimerToken
        let fire: @MainActor () -> Void
    }
    var armed: [Armed] = []
    func schedule(at deadline: Date, _ fire: @escaping @MainActor () -> Void) -> any AvailabilityTimerToken {
        let token = FakeTimerToken()
        armed.append(Armed(deadline: deadline, token: token, fire: fire))
        return token
    }
    var live: [Armed] { armed.filter { !$0.token.cancelled } }
}

@MainActor
final class MemoryRecordStore: AvailabilityRecordStoring {
    var record: AvailabilityRecord?
    var corrupt = false
    var saves = 0
    func load() -> Result<AvailabilityRecord?, any Error> {
        corrupt ? .failure(CocoaError(.coderReadCorrupt)) : .success(record)
    }
    func save(_ record: AvailabilityRecord?) throws {
        saves += 1
        corrupt = false
        self.record = record
    }
}

@MainActor
final class FakeBacklight: BuiltInBacklight {
    let kind: OwnedChangeKind
    let identity: String
    var refusal: String?
    var isPresent = true
    var level: Float
    var readIsTrusted = true
    var readFails = false
    var writeFails = false
    var writes: [Float] = []
    /// Simulates macOS overwriting a restore during wake.
    var overwriteNextRestoreWith: Float?

    init(_ kind: OwnedChangeKind, level: Float) {
        self.kind = kind
        self.identity = "test-\(kind.rawValue)"
        self.level = level
    }

    func read() throws -> Float {
        if readFails { throw CocoaError(.featureUnsupported) }
        return level
    }

    func write(_ value: Float) throws {
        if writeFails { throw CocoaError(.featureUnsupported) }
        writes.append(value)
        if value > 0, let forced = overwriteNextRestoreWith {
            overwriteNextRestoreWith = nil
            level = forced
        } else {
            level = value
        }
    }
}

/// Collects delayed callbacks so tests run them explicitly.
@MainActor
final class DelayQueue {
    var pending: [(TimeInterval, @MainActor () -> Void)] = []
    lazy var delay: PanelBlackoutController.Delay = { [unowned self] seconds, body in self.pending.append((seconds, body)) }
    func runAll() {
        while !pending.isEmpty {
            let next = pending.removeFirst()
            next.1()
        }
    }
}

func tempJournalURL() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("skydive-tests-\(UUID().uuidString)", isDirectory: true)
        .appendingPathComponent("owned-changes.json")
}

let acPower = PowerSnapshot(onExternalPower: true, hasBattery: true, batteryPercent: 80, thermal: .nominal)
let batteryPower = PowerSnapshot(onExternalPower: false, hasBattery: true, batteryPercent: 80, thermal: .nominal)
