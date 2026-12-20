import AgentPickerCore
import SkydiveCore
import Testing

private func voice(loopback: Bool = true, proof: Bool = true, phone: Bool = true, hears: Bool = true, ax: Bool = true,
                   profile: SkydiveVoiceReport.Profile = .tested, listener: SkydiveVoiceReport.Listener = .off,
                   running: Bool = true) -> SkydiveVoiceReport {
    SkydiveVoiceReport(loopbackInstalled: loopback, proofPassed: proof, phoneAllowed: phone, hearsPhone: hears,
                       accessibility: ax, profile: profile, listener: listener, appRunning: running)
}

private func inputs(_ voice: SkydiveVoiceReport?, confirmed: Bool = true, installed: Bool = true) -> PickerInputs {
    PickerInputs(selected: .manual,
                 registered: [AgentDescriptor(id: .skydive, label: "Skydive", kind: .skydive, location: .thisMac,
                                              capabilities: [.onScreenPanel, .shortcut, .voiceVirtualMic])],
                 readiness: [.skydive: .ready],
                 skydive: SkydiveSetupReport(chatGPTInstalled: installed, ownerConfirmed: confirmed, voice: voice),
                 freefall: FreefallSetupReport(runtime: .builtIn, server: .notFound, model: .none, readiness: .needsSetup("Needs model"),
                                               liveRefusal: nil),
                 openDive: OpenDiveSetupReport(availability: .demoOnly("Not in this build")))
}

private func skydive(_ voice: SkydiveVoiceReport?, confirmed: Bool = true) throws -> SetupChecklist {
    try #require(AgentChoicePresenter.checklist(for: .skydive, inputs(voice, confirmed: confirmed)))
}

@Suite("Skydive · listen only while held")
struct SkydiveVoiceTests {
    @Test func everythingDoneListensOnlyWhileHeld() throws {
        let list = try skydive(voice())
        #expect(list.remaining.isEmpty)
        #expect(list.status == ChoiceStatus("Listens only while you hold", .ready))
        #expect(voice().listensOnlyWhileHeld)
        #expect(list.primary == .select(.skydive))
        #expect(list.notes.contains { $0.hasPrefix("Listen only while held (recommended)") })
        #expect(list.notes.contains { $0.contains("can't promise it uses nothing") })
        #expect(list.notes.contains { $0.contains("Hands-free is a separate choice") })
        #expect(list.actions.contains(.checkSkydiveMic))
    }

    @Test func eachMissingRequirementHasOneStepWithOneAction() throws {
        let cases: [(SkydiveVoiceReport, String, ChoiceAction)] = [
            (voice(loopback: false), "skydive.blackhole", .getBlackHole),
            (voice(proof: false), "skydive.proof", .openVoiceSettings),
            (voice(hears: false), "skydive.input", .openVoiceSettings),
            (voice(phone: false), "skydive.phone", .openVoiceSettings),
            (voice(profile: .missing), "skydive.talk", .addSkydiveTalk),
            (voice(profile: .notToggle("Audio only")), "skydive.talk", .addSkydiveTalk),
            (voice(ax: false), "skydive.accessibility", .openPrivacySettings(.accessibility)),
            (voice(profile: .untested), "skydive.test", .testTalk),
            (voice(listener: .uncertain), "skydive.uncertain", .checkSkydiveMic),
        ]
        for (report, id, action) in cases {
            let list = try skydive(report)
            #expect(list.remaining.map(\.id) == [id], "\(id)")
            #expect(list.remaining.first?.action == action, "\(id)")
            #expect(!report.listensOnlyWhileHeld, "\(id)")
            #expect(list.status.tone == .attention, "\(id)")
            // Selecting stays separate from voice setup: Skydive can still be chosen.
            #expect(list.primary == .select(.skydive), "\(id)")
        }
    }

    @Test func aSkydiveAlreadyListeningIsOfferedOneMuteOnlyWhenItCanBeDoneSafely() throws {
        let canMute = try skydive(voice(listener: .on))
        #expect(canMute.remaining.map(\.id) == ["skydive.listening"])
        #expect(canMute.remaining.first?.action == .muteSkydiveOnce)
        #expect(canMute.status == ChoiceStatus("Skydive is listening now", .attention))
        // Untested pair, no Accessibility or ChatGPT not running: never a key, only a check.
        for report in [voice(profile: .untested, listener: .on), voice(ax: false, listener: .on),
                       voice(listener: .on, running: false)] {
            let list = try skydive(report)
            #expect(list.remaining.last?.id == "skydive.listening")
            #expect(list.remaining.last?.action == .checkSkydiveMic)
        }
    }

    @Test func anUnreadableMacSaysItReliesOnTheTestedPair() throws {
        let list = try skydive(voice(listener: .unreadable))
        #expect(list.remaining.isEmpty)
        #expect(voice(listener: .unreadable).listensOnlyWhileHeld)
        #expect(list.notes.contains { $0.contains("can't report whether Skydive is listening") })
        #expect(try skydive(voice()).notes.allSatisfy { !$0.contains("can't report") })
    }

    @Test func hostsThatDontReportVoiceKeepTheShortList() throws {
        let list = try skydive(nil)
        #expect(list.steps.isEmpty)
        #expect(list.actions == [.openSkydive, .testTalk])
        #expect(list.notes.contains("Listening uses your ChatGPT allowance."))
    }

    @Test func noVoiceStepsUntilChatGPTIsInstalled() throws {
        let list = try #require(AgentChoicePresenter.checklist(for: .skydive, inputs(voice(loopback: false), installed: false)))
        #expect(list.steps.map(\.id) == ["skydive.app"])
        #expect(list.primary == nil)
    }

    @Test func theFirstStepIsStartingSkydiveWithItsVoiceOff() throws {
        let list = try skydive(voice(), confirmed: false)
        #expect(list.remaining.first?.id == "skydive.confirm")
        #expect(list.remaining.first?.title == "Open Skydive with its voice off")
        #expect(list.status == ChoiceStatus("Open Skydive once to check it", .attention))
    }

    @Test func noStepOrNoteAsksForACredential() throws {
        for report in [voice(), voice(loopback: false, profile: .missing, listener: .on)] {
            let list = try skydive(report)
            let words = (list.steps.flatMap { [$0.title, $0.detail ?? ""] } + list.notes).joined(separator: " ").lowercased()
            for forbidden in ["password for chatgpt", "token", "api key", "sign in to"] {
                #expect(!words.contains(forbidden), "\(forbidden)")
            }
        }
    }
}

@Suite("OpenDive · built in but not verified")
struct OpenDiveVerificationTests {
    private func openDive(_ report: OpenDiveSetupReport) throws -> SetupChecklist {
        var value = inputs(nil)
        value.openDive = report
        return try #require(AgentChoicePresenter.checklist(for: .openDive, value))
    }

    @Test func setupCanBeDoneButTurningOnCant() throws {
        let why = "Real actions stay off until focus, capture scope and input release are proven on this Mac."
        let list = try openDive(OpenDiveSetupReport(availability: .awaitingVerification(why), sharingAccepted: true, hasKey: true,
                                                     missingPermissions: []))
        let enable = try #require(list.steps.first { $0.id == "opendive.enable" })
        #expect(enable.state == .blocked)
        #expect(enable.action == nil)
        #expect(enable.detail == why)
        #expect(list.primary == nil)
        #expect(list.status == ChoiceStatus("Not verified yet · real actions off", .blocked))
        #expect(!list.steps.contains { $0.action == .enableOpenDive })
    }

    @Test func aStoredKeyCanAlwaysBeRemoved() throws {
        let built = try openDive(OpenDiveSetupReport(availability: .awaitingVerification("x"), hasKey: true))
        #expect(built.steps.first { $0.id == "opendive.key" }?.action == .removeOpenDiveKey)
        let notBuilt = try openDive(OpenDiveSetupReport(availability: .demoOnly("Not in this build"), hasKey: true))
        #expect(notBuilt.steps.first { $0.id == "opendive.key" }?.action == .removeOpenDiveKey)
        let none = try openDive(OpenDiveSetupReport(availability: .demoOnly("Not in this build")))
        #expect(!none.steps.contains { $0.id == "opendive.key" })
        let missing = try openDive(OpenDiveSetupReport(availability: .available))
        #expect(missing.steps.first { $0.id == "opendive.key" }?.action == .addOpenDiveKey)
    }

    @Test func noKeyIsAskedForBeforeAnythingCanUseIt() throws {
        let list = try openDive(OpenDiveSetupReport(availability: .awaitingVerification("x")))
        let key = try #require(list.steps.first { $0.id == "opendive.key" })
        #expect(key.action == nil)
        #expect(key.state == .blocked)
        #expect(!list.steps.contains { $0.action == .addOpenDiveKey })
        #expect(!list.actions.contains(.addOpenDiveKey))
    }
}
