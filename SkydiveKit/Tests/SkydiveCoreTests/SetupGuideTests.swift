import Foundation
import Testing
@testable import SkydiveCore

struct SetupGuideTests {
    let voiceDone = SetupFacts.Voice(loopbackInstalled: true, proofPassed: true, phoneAllowed: true)

    func facts(_ change: (inout SetupFacts) -> Void = { _ in }) -> SetupFacts {
        var f = SetupFacts(screenRecording: true, accessibility: true, phoneSeen: true, pairedPhones: 1, phoneConnected: true,
                           controlAllowed: true, agentChosen: true, agent: .manual,
                           voice: .init(loopbackInstalled: false, proofPassed: false, phoneAllowed: false))
        change(&f)
        return f
    }
    func ids(_ f: SetupFacts) -> [String] { SetupGuide.steps(f).map(\.id) }

    @Test func aFreshMacShowsOnlyWhatComesFirst() {
        let fresh = facts {
            $0 = SetupFacts(screenRecording: false, accessibility: false, phoneSeen: false, pairedPhones: 0, phoneConnected: false,
                            controlAllowed: false, agentChosen: false, agent: .manual,
                            voice: .init(loopbackInstalled: false, proofPassed: false, phoneAllowed: false))
        }
        #expect(ids(fresh) == ["screen", "pair"])
        #expect(!SetupGuide.isReady(SetupGuide.steps(fresh)))
    }

    @Test func theAgentChoiceComesAfterScreenRecordingAndNeverBlocks() {
        let unchosen = facts { $0.agentChosen = false; $0.phoneConnected = false; $0.pairedPhones = 0 }
        #expect(ids(unchosen) == ["pair", "agent"])
        #expect(SetupGuide.steps(unchosen).first { $0.id == "agent" }?.optional == true)
        #expect(!ids(facts { $0.agentChosen = false; $0.screenRecording = false }).contains("agent"))
        // Once answered (Manual Desktop counts) it's never asked again.
        #expect(!ids(facts { $0.agentChosen = true }).contains("agent"))
    }

    @Test func manualDesktopNeedsNoVoiceSteps() {
        let steps = SetupGuide.steps(facts())
        #expect(steps.isEmpty)
        #expect(SetupGuide.isReady(steps))
    }

    @Test func pairingThenConnectingAreDistinct() {
        #expect(ids(facts { $0.phoneConnected = false; $0.pairedPhones = 0 }) == ["pair"])
        #expect(ids(facts { $0.phoneConnected = false }) == ["connect"])
        #expect(ids(facts { $0.phoneConnected = false; $0.phoneSeen = false }) == ["find"])
        // An unpaired iPhone can't be seen from the Mac at all: pairing starts here.
        let unseen = SetupGuide.steps(facts { $0.phoneConnected = false; $0.phoneSeen = false; $0.pairedPhones = 0 })
        #expect(unseen.map(\.id) == ["pair"])
        #expect(unseen.first?.action == .pairNewDevice)
    }

    @Test func observeFirstThenControlIsOptional() {
        let noAX = SetupGuide.steps(facts { $0.controlAllowed = false; $0.accessibility = false })
        #expect(noAX.map(\.id) == ["accessibility"])
        #expect(SetupGuide.isReady(noAX), "watching works without Control")
        #expect(ids(facts { $0.controlAllowed = false }) == ["control"])
    }

    @Test func voiceStepsAppearOnlyForSkydiveOneAtATime() {
        #expect(ids(facts { $0.agent = .skydive }) == ["blackhole"])
        #expect(ids(facts { $0.agent = .skydive; $0.voice.loopbackInstalled = true }) == ["proof"])
        #expect(ids(facts { $0.agent = .skydive; $0.voice.loopbackInstalled = true; $0.voice.proofPassed = true }) == ["speech"])
        #expect(ids(facts { $0.agent = .skydive; $0.voice = voiceDone }).isEmpty)
        #expect(ids(facts { $0.agent = .freefall }).isEmpty)
        // Per-phone speech can only be allowed while that phone is connected.
        #expect(!ids(facts { $0.agent = .skydive; $0.phoneConnected = false
                             $0.voice.loopbackInstalled = true; $0.voice.proofPassed = true }).contains("speech"))
    }
}
