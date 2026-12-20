import Foundation
import Testing
@testable import SkydiveCore

private let tested = TalkProfile(bundleID: TalkPresets.chatGPTBundleID, appName: "Skydive", shortcut: .commandD, behavior: .toggle,
                                 pairTested: true, testedWindowKind: .panel)
private let panel = FocusSnapshot(bundleID: TalkPresets.chatGPTBundleID, appName: "ChatGPT", pid: 7, windowNumber: 3, windowKind: .panel)

@Suite("Check and mute Skydive's microphone")
struct ListenerCheckTests {
    @Test func aCheckOnlyReadsAndRearmsOnlyOnWhatMacOSReports() {
        #expect(ListenerCheck.check(running: true, state: .off) == .off)
        #expect(ListenerCheck.check(running: true, state: .on) == .on)
        #expect(ListenerCheck.check(running: true, state: .unreadable) == .unreadable)
        #expect(ListenerCheck.check(running: false, state: .on) == .notRunning)
        #expect(ListenerCheck.rearms(.off) && ListenerCheck.rearms(.notRunning))
        #expect(!ListenerCheck.rearms(.on) && !ListenerCheck.rearms(.unreadable))
        #expect(ListenerCheck.message(.on, appName: "Skydive").contains("allowance"))
    }

    @Test func oneMutePressOnlyForAReadableListenerInTheTestedPanel() {
        #expect(ListenerCheck.muteRefusal(profile: tested, running: true, state: .on, focus: panel, accessibility: true) == nil)
    }

    @Test func everythingElsePressesNothing() {
        var mainWindow = panel
        mainWindow.windowKind = .standard
        var otherApp = panel
        otherApp.bundleID = TalkPresets.claudeBundleID
        var secure = panel
        secure.secureInput = true
        var untested = tested
        untested.pairTested = false
        var noWindowKind = tested
        noWindowKind.testedWindowKind = nil
        var audioOnly = tested
        audioOnly.behavior = .audioOnly
        let cases: [(TalkProfile?, Bool, AppMicState, FocusSnapshot?, Bool, ListenerCheck.MuteRefusal)] = [
            (tested, false, .on, panel, true, .notRunning),
            (tested, true, .off, panel, true, .notListening),
            // The user already muted it, or it can't be read: no blind toggle.
            (tested, true, .unreadable, panel, true, .unreadable),
            (untested, true, .on, panel, true, .untested),
            (nil, true, .on, panel, true, .untested),
            (audioOnly, true, .on, panel, true, .untested),
            (noWindowKind, true, .on, panel, true, .untested),
            (tested, true, .on, panel, false, .accessibility),
            (tested, true, .on, mainWindow, true, .wrongWindow),
            (tested, true, .on, otherApp, true, .wrongWindow),
            (tested, true, .on, nil, true, .wrongWindow),
            (tested, true, .on, secure, true, .secureInput),
        ]
        for (profile, running, state, focus, ax, refusal) in cases {
            #expect(ListenerCheck.muteRefusal(profile: profile, running: running, state: state, focus: focus, accessibility: ax) == refusal,
                    "\(refusal)")
        }
    }

    @Test func theReadBackNeverPressesAgain() {
        #expect(ListenerCheck.afterMute(.off) == .muted)
        #expect(ListenerCheck.afterMute(.on) == .stillListening)
        #expect(ListenerCheck.afterMute(.unreadable) == .unknown)
        #expect(ListenerCheck.message(.stillListening, appName: "Skydive").contains("won't press again"))
    }
}

@MainActor
struct AlreadyListeningTalkTests {
    @Test func aListenerSomeoneElseStartedIsLeftOnAndReportedAsOn() {
        let rig = TalkRig()
        rig.readable = true
        rig.appMic = .on
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.settle()
        #expect(rig.statuses.last?.detail == "Already listening · it stays on after you let go")
        rig.coordinator.end(rig.owner(), .released)
        rig.settle()
        #expect(rig.keys.events.isEmpty)
        let last = rig.statuses.last
        #expect(last?.phase == .ended)
        // Never "Done": it's still listening, but it wasn't Moonlid's to turn off, so the toggle stays armed.
        #expect(last?.mayStillListen == true)
        #expect(last?.detail.contains("was already listening before you pressed") == true)
        #expect(rig.coordinator.disarmed.isEmpty)
    }

    @Test func aListenerMoonlidStartedEndsAsDone() {
        let rig = TalkRig()
        rig.readable = true
        rig.appMic = .off
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.appMic = .on
        rig.settle()
        rig.coordinator.end(rig.owner(), .released)
        rig.settle()
        #expect(rig.keys.events == [.press("⌘D"), .press("⌘D")])
        #expect(rig.statuses.last?.mayStillListen == false)
        #expect(rig.statuses.last?.detail == "Done")
    }

    @Test func anUnsafeEndAfterAnAlreadyOnListenerSendsNoKey() {
        let rig = TalkRig()
        rig.readable = true
        rig.appMic = .on
        rig.coordinator.begin(rig.owner(), mode: .holdToTalk)
        rig.settle()
        rig.coordinator.end(rig.owner(), .unsafe("Connection lost"))
        rig.settle()
        #expect(rig.keys.events.isEmpty)
        #expect(rig.statuses.last?.mayStillListen == true)
        #expect(rig.backend.current == "BuiltInMicrophoneDevice")
    }
}

@Suite("Talk into the focused app beside agents")
struct FocusedRouteBesideAgentsTests {
    private func agent(_ kind: AgentKind, _ capabilities: AgentCapabilities) -> AgentDescriptor {
        AgentDescriptor(id: "x.agent", label: "X", kind: kind, location: .thisMac, capabilities: capabilities)
    }

    @Test func agentsWithoutSpeechLeaveFocusedTalkWorking() {
        for selected in [agent(.appProfile, [.openApp]), agent(.adapter, [.submitText, .status, .stop, .approvals])] {
            #expect(MicRoutePolicy.route(selected: selected, peerKnowsAgents: true, suspended: false, focusedTalk: true) == .focusedApp)
            // Only a phone that negotiated focused Talk; an older one is still refused, never routed to the agent.
            if case .refused = MicRoutePolicy.route(selected: selected, peerKnowsAgents: false, suspended: false) {} else {
                Issue.record("an older phone must not reach \(selected.kind)")
            }
            #expect(MicRoutePolicy.route(selected: selected, peerKnowsAgents: true, suspended: true, focusedTalk: true) != .focusedApp)
        }
    }

    @Test func agentsThatTakeSpeechKeepTheirOwnReviewedRoute() {
        let speaks = agent(.adapter, [.submitText, .voiceText])
        #expect(MicRoutePolicy.route(selected: speaks, peerKnowsAgents: true, suspended: false, focusedTalk: true) == .localTranscription)
        let freefall = AgentDescriptor(id: .freefall, label: "Freefall", kind: .freefall, location: .thisMac, capabilities: [.submitText])
        #expect(MicRoutePolicy.route(selected: freefall, peerKnowsAgents: true, suspended: false, focusedTalk: true) != .focusedApp)
    }
}
