import Foundation
import Testing
@testable import SkydiveCore

/// The microphone starts muted, and every way a press can end mutes it on the
/// phone and silences it on the Mac; nothing comes back without a new press.
@Suite("Microphone stops and never resumes by itself")
struct MicSafetyTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let airpods = AudioRouteInfo(inputUID: "AirPods-UID", inputName: "AirPods Pro", inputKind: .bluetoothHFP, outputName: "AirPods Pro")

    @Test func mutedByDefaultOnBothSides() {
        #expect(PhoneMicPolicy(selectedInputUID: "AirPods-UID", seed: 1).state == .muted(nil))
        #expect(!MacMicGate().state.isLive)
    }

    @Test func everyInterruptionMutesThePhoneAndOnlyANewPressRestarts() {
        let reasons: [PhoneMicStop] = [.interruption, .backgrounded, .macLocked, .disconnected, .timeout, .revoked, .routeChanged, .released]
        for reason in reasons {
            var p = PhoneMicPolicy(selectedInputUID: "AirPods-UID", seed: 40)
            let started = p.start(.handsFree, route: airpods, macReady: .success(()))
            #expect(started == .success(40))
            let ended = p.stop(reason)
            #expect(ended == 40, "\(reason) ends the live generation")
            #expect(p.state == .muted(reason))
            #expect(!p.state.isLive)
            // The next start is a new, explicit press with a new generation.
            let again = p.start(.holdToTalk, route: airpods, macReady: .success(()))
            #expect(again == .success(41))
        }
    }

    @Test func aDisconnectOrStopSilencesTheMacAndTheOldGenerationStaysSilent() {
        for end in ["stop", "disconnect", "lock"] {
            var g = MacMicGate()
            g.update(negotiated: true, consent: true, proven: true, devicePresent: true, macLocked: false)
            let started = g.start(generation: 5, now: t0)
            #expect(started)
            let packet = MicPacket(generation: 5, sequence: 0, timestamp: 0, payload: Data([1]))
            let played = g.accept(packet, now: t0)
            #expect(played)
            switch end {
            case "stop": g.stop("control lost")
            case "disconnect": g.connectionReset()
            default: g.update(negotiated: true, consent: true, proven: true, devicePresent: true, macLocked: true)
            }
            #expect(!g.state.isLive, "\(end)")
            let late = g.accept(packet, now: t0.addingTimeInterval(0.1))
            #expect(!late, "\(end): late audio is dropped")
            if end == "lock" { g.update(negotiated: true, consent: true, proven: true, devicePresent: true, macLocked: false) }
            #expect(!g.state.isLive, "\(end): nothing resumes on its own")
        }
    }
}

struct MicSilenceCheckTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func waitsThreeSecondsBeforeCallingItSilent() {
        var check = MicSilenceCheck()
        check.begin(at: t0)
        check.observe(peak: 0.001)
        #expect(check.verdict(now: t0.addingTimeInterval(1)) == .undecided)
        #expect(check.verdict(now: t0.addingTimeInterval(3)) == .silent)
    }

    @Test func noBuffersIsNoAudio() {
        var check = MicSilenceCheck()
        check.begin(at: t0)
        #expect(check.verdict(now: t0.addingTimeInterval(4)) == .noAudio)
        #expect(MicSilenceCheck.message(.noAudio, input: "AirPods Pro")?.contains("AirPods Pro") == true)
    }

    @Test func anyRealSoundIsHearingEvenEarly() {
        var check = MicSilenceCheck()
        check.begin(at: t0)
        check.observe(peak: 0.0005)
        check.observe(peak: 0.02)
        #expect(check.verdict(now: t0.addingTimeInterval(0.5)) == .hearing)
        #expect(check.verdict(now: t0.addingTimeInterval(10)) == .hearing)
        #expect(MicSilenceCheck.message(.hearing, input: nil) == nil)
    }

    @Test func notRunningDecidesNothingAndBeginResets() {
        var check = MicSilenceCheck()
        check.observe(peak: 0.5)
        #expect(check.verdict(now: t0) == .undecided)
        check.begin(at: t0)
        check.observe(peak: 0.5)
        check.end()
        #expect(check.verdict(now: t0.addingTimeInterval(5)) == .undecided)
        check.begin(at: t0)
        #expect(check.loudest == 0 && check.buffers == 0)
    }
}
