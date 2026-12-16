import Foundation
import Testing
@testable import SkydiveCore

/// The recovery agent's rules, driven with a fake clock, fake power and fake
/// process liveness. Nothing here touches the Mac.
struct RecoveryAgentPolicyTests {
    let t0 = Date(timeIntervalSince1970: 1_765_800_000)
    let boot = "boot-A"
    let mains = PowerSnapshot(onExternalPower: true, hasBattery: true, batteryPercent: 80, thermal: .nominal)

    func beat(at: Date, pid: Int32 = 501, mode: AvailabilityRecord.Mode? = .untilStopped, deadline: Date? = nil,
              policy: PowerPolicy = PowerPolicy(), sleepByHost: Bool = false, clean: Bool = false, boot: String? = nil) -> HostHeartbeat {
        HostHeartbeat(pid: pid, bootSessionID: boot ?? self.boot, sessionID: UUID(), beatAt: at, cleanExit: clean,
                      hostPath: "/Applications/Skydive Remote.app/Contents/MacOS/Skydive Remote",
                      availability: HeartbeatAvailability(mode: mode, deadline: deadline, power: policy),
                      sleepDisabledByHost: sleepByHost)
    }

    func observe(_ beat: HostHeartbeat?, at now: Date, alive: Bool = true, outstanding: Int = 0,
                 power: PowerSnapshot? = nil, sleepDisabled: Bool? = false) -> RecoveryAgentObservation {
        RecoveryAgentObservation(beat: beat, now: now, currentBoot: boot, hostProcessAlive: alive,
                                 outstandingChanges: outstanding, power: power ?? mains, sleepDisabled: sleepDisabled)
    }

    @Test func healthyIndefiniteHostIsNeverTouchedForThirtyDays() {
        var policy = RecoveryAgentPolicy()
        var now = t0
        while now < t0.addingTimeInterval(30 * 86_400) {
            let actions = policy.check(observe(beat(at: now.addingTimeInterval(-2)), at: now, outstanding: 2))
            #expect(actions.isEmpty)
            now.addTimeInterval(3_600)
        }
        #expect(policy.health == .healthy)
    }

    @Test func crashGetsGraceThenRecoversOnce() {
        var policy = RecoveryAgentPolicy()
        let last = beat(at: t0)
        #expect(policy.check(observe(last, at: t0.addingTimeInterval(1), outstanding: 2)).isEmpty)
        // The process dies.
        #expect(policy.check(observe(last, at: t0.addingTimeInterval(6), alive: false, outstanding: 2)).isEmpty)
        #expect(policy.check(observe(last, at: t0.addingTimeInterval(40), alive: false, outstanding: 2)).isEmpty)
        // Past the 45 s grace measured from when it was first seen down.
        #expect(policy.check(observe(last, at: t0.addingTimeInterval(52), alive: false, outstanding: 2)) == [.recover])
        // Throttled while nothing changes, retried after the interval.
        #expect(policy.check(observe(last, at: t0.addingTimeInterval(57), alive: false, outstanding: 2)).isEmpty)
        #expect(policy.check(observe(last, at: t0.addingTimeInterval(68), alive: false, outstanding: 2)) == [.recover])
        // Done: nothing more to do.
        #expect(policy.check(observe(last, at: t0.addingTimeInterval(73), alive: false, outstanding: 0)).isEmpty)
    }

    @Test func relaunchWithinGraceCancelsRecovery() {
        var policy = RecoveryAgentPolicy()
        _ = policy.check(observe(beat(at: t0), at: t0.addingTimeInterval(10), alive: false, outstanding: 1))
        let relaunched = beat(at: t0.addingTimeInterval(30), pid: 777)
        #expect(policy.check(observe(relaunched, at: t0.addingTimeInterval(31), outstanding: 1)).isEmpty)
        #expect(policy.health == .healthy)
        #expect(policy.firstSeenDownAt == nil)
    }

    @Test func hungHostCountsAsDown() {
        var policy = RecoveryAgentPolicy()
        let last = beat(at: t0)
        // Alive but silent past the 30 s limit, then the grace period.
        _ = policy.check(observe(last, at: t0.addingTimeInterval(35), outstanding: 1))
        #expect(policy.check(observe(last, at: t0.addingTimeInterval(81), outstanding: 1)) == [.recover])
    }

    @Test func staleBootReconcilesWithoutResuming() {
        var policy = RecoveryAgentPolicy()
        let old = beat(at: t0, boot: "boot-OLD")
        #expect(policy.check(observe(old, at: t0.addingTimeInterval(600), alive: false, outstanding: 1)) == [.recover])
        #expect(policy.health == .staleBoot)
    }

    @Test func cleanQuitWithLeftoversIsRecoveredOnlyWhenNotRunning() {
        var policy = RecoveryAgentPolicy()
        let quit = beat(at: t0, mode: nil, clean: true)
        #expect(policy.check(observe(quit, at: t0.addingTimeInterval(5), alive: true, outstanding: 1)).isEmpty)
        #expect(policy.check(observe(quit, at: t0.addingTimeInterval(10), alive: false, outstanding: 1)) == [.recover])
    }

    @Test func overdueTimedHoldIsAskedThenEnded() {
        var policy = RecoveryAgentPolicy()
        let deadline = t0
        func at(_ s: TimeInterval) -> RecoveryAgentObservation {
            observe(beat(at: t0.addingTimeInterval(s - 1), mode: .timed, deadline: deadline), at: t0.addingTimeInterval(s))
        }
        #expect(policy.check(at(60)).isEmpty) // within the slack
        #expect(policy.check(at(121)) == [.requestRecheck(.deadlinePassed(deadline))])
        #expect(policy.check(at(150)).isEmpty)
        #expect(policy.check(at(182)) == [.terminateHost(pid: 501, .deadlinePassed(deadline))])
        // Never twice for the same process.
        #expect(policy.check(at(300)).isEmpty)
    }

    @Test func hostThatEndsAfterRequestIsLeftAlone() {
        var policy = RecoveryAgentPolicy()
        let deadline = t0
        _ = policy.check(observe(beat(at: t0.addingTimeInterval(129), mode: .timed, deadline: deadline), at: t0.addingTimeInterval(130)))
        let ended = beat(at: t0.addingTimeInterval(140), mode: nil)
        #expect(policy.check(observe(ended, at: t0.addingTimeInterval(141))).isEmpty)
        #expect(policy.check(observe(ended, at: t0.addingTimeInterval(400))).isEmpty)
    }

    @Test func safetyStopMustPersistBeforeTheAgentActs() {
        var policy = RecoveryAgentPolicy()
        let hot = PowerSnapshot(onExternalPower: true, hasBattery: true, batteryPercent: 80, thermal: .critical)
        func at(_ s: TimeInterval, _ power: PowerSnapshot) -> RecoveryAgentObservation {
            observe(beat(at: t0.addingTimeInterval(s - 1)), at: t0.addingTimeInterval(s), power: power)
        }
        #expect(policy.check(at(0, hot)).isEmpty)
        #expect(policy.check(at(30, mains)).isEmpty) // cooled: resets
        #expect(policy.check(at(40, hot)).isEmpty)
        #expect(policy.check(at(100, hot)) == [.requestRecheck(.safety(.criticalHeat))])
        #expect(policy.check(at(160, hot)) == [.terminateHost(pid: 501, .safety(.criticalHeat))])
    }

    @Test func batteryRulesFollowTheHostsPolicy() {
        var policy = RecoveryAgentPolicy()
        let battery = PowerSnapshot(onExternalPower: false, hasBattery: true, batteryPercent: 50, thermal: .nominal)
        let allowed = PowerPolicy(allowBattery: true, batteryReserve: 30)
        func at(_ s: TimeInterval, _ p: PowerPolicy, _ power: PowerSnapshot) -> RecoveryAgentObservation {
            observe(beat(at: t0.addingTimeInterval(s - 1), policy: p), at: t0.addingTimeInterval(s), power: power)
        }
        // Allowed on battery above the reserve: nothing, however long.
        #expect(policy.check(at(0, allowed, battery)).isEmpty)
        #expect(policy.check(at(600, allowed, battery)).isEmpty)
        // AC-only and unplugged: the host should have ended it.
        var acOnly = RecoveryAgentPolicy()
        #expect(acOnly.check(at(0, PowerPolicy(), battery)).isEmpty)
        #expect(acOnly.check(at(61, PowerPolicy(), battery)) == [.requestRecheck(.safety(.unpluggedInACOnlyMode))])
        // Below the reserve.
        var low = RecoveryAgentPolicy()
        let drained = PowerSnapshot(onExternalPower: false, hasBattery: true, batteryPercent: 29, thermal: .nominal)
        _ = low.check(at(0, allowed, drained))
        #expect(low.check(at(60, allowed, drained)) == [.requestRecheck(.safety(.batteryReserve(30)))])
    }

    @Test func noEnforcementWhenTheHostIsntHolding() {
        var policy = RecoveryAgentPolicy()
        let hot = PowerSnapshot(onExternalPower: false, hasBattery: true, batteryPercent: 5, thermal: .critical)
        let idle = beat(at: t0, mode: nil)
        _ = policy.check(observe(idle, at: t0.addingTimeInterval(1), power: hot))
        #expect(policy.check(observe(beat(at: t0.addingTimeInterval(299), mode: nil), at: t0.addingTimeInterval(300), power: hot)).isEmpty)
    }

    @Test func sleepLeftDisabledIsNoticedOncePerHost() {
        var policy = RecoveryAgentPolicy()
        let last = beat(at: t0, sleepByHost: true)
        _ = policy.check(observe(last, at: t0.addingTimeInterval(10), alive: false, sleepDisabled: true))
        #expect(policy.check(observe(last, at: t0.addingTimeInterval(60), alive: false, sleepDisabled: true)) == [.noticeSleepStillDisabled])
        #expect(policy.check(observe(last, at: t0.addingTimeInterval(120), alive: false, sleepDisabled: true)).isEmpty)
        // Someone else's SleepDisabled, or already off: no notice.
        var other = RecoveryAgentPolicy()
        _ = other.check(observe(beat(at: t0), at: t0.addingTimeInterval(10), alive: false, sleepDisabled: true))
        #expect(other.check(observe(beat(at: t0), at: t0.addingTimeInterval(60), alive: false, sleepDisabled: true)).isEmpty)
        var off = RecoveryAgentPolicy()
        _ = off.check(observe(last, at: t0.addingTimeInterval(10), alive: false, sleepDisabled: false))
        #expect(off.check(observe(last, at: t0.addingTimeInterval(60), alive: false, sleepDisabled: false)).isEmpty)
    }

    @Test func olderHeartbeatFilesStillDecode() throws {
        let json = #"{"pid":42,"bootSessionID":"b","beatAt":"2026-12-15T10:00:00Z","cleanExit":false}"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let beat = try decoder.decode(HostHeartbeat.self, from: Data(json.utf8))
        #expect(beat.pid == 42)
        #expect(beat.availability == nil)
        #expect(beat.hostPath == nil)
    }

    @Test func heartbeatAvailabilityFromState() {
        let policy = PowerPolicy(allowBattery: true, batteryReserve: 40)
        #expect(HeartbeatAvailability(.untilStopped(since: t0), power: policy).mode == .untilStopped)
        let timed = HeartbeatAvailability(.timed(since: t0, deadline: t0.addingTimeInterval(900)), power: policy)
        #expect(timed.mode == .timed && timed.deadline == t0.addingTimeInterval(900))
        #expect(HeartbeatAvailability(.off, power: policy).mode == nil)
        #expect(HeartbeatAvailability(.restorationPending([.sleepStillDisabled]), power: policy).mode == nil)
    }
}
