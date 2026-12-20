import AgentPickerCore
import AgentPickerMac
import SkydiveAgents
import SkydiveCore
import Testing

@Suite("Freefall report: from today's capability and verdict")
struct FreefallReportTests {
    private func report(planner: FreefallSettings.Planner?, facts: [FreefallModelFact] = [], problems: [String]? = [],
                        server: String? = "0.40.22", managed: Bool = false, managedRunning: Bool = false,
                        readiness: AgentReadiness = .ready) -> FreefallSetupReport {
        var settings = FreefallSettings()
        settings.choose(planner)
        if managed { settings.server = .managed }
        return FreefallSetupReporter.report(origin: .builtIn, installationProblems: problems, serverVersion: server,
                                            managedRunning: managedRunning, settings: settings, models: facts, readiness: readiness)
    }

    @Test func everyShippedRecordGetsTodaysVerdict() {
        #expect(!FreefallReliability.records.isEmpty)
        for record in FreefallReliability.records {
            let fact = FreefallModelFact(name: record.model, digest: record.digest, hasLocalWeights: true,
                                         capabilities: ["completion", "vision"])
            let built = report(planner: .local(model: record.model), facts: [fact])
            let verdict = FreefallReliability.verdict(for: .local(model: record.model), digest: record.digest)
            #expect(built.liveRefusal == verdict.reason, "\(record.model)")
            #expect(built.previewOnly == true, "Dry run by default")
        }
    }

    @Test func unmeasuredWeightsAndNoWeightsAreRefused() {
        let other = FreefallModelFact(name: "qwen3-vl:4b-instruct", digest: "unmeasured", hasLocalWeights: true, capabilities: ["vision"])
        let unmeasured = report(planner: .local(model: other.name), facts: [other])
        #expect(unmeasured.liveRefusal == FreefallReliability.verdict(for: .local(model: other.name), digest: "unmeasured").reason)
        #expect(unmeasured.liveRefusal != nil)

        let missing = report(planner: .local(model: "qwen3-vl:4b-instruct"))
        #expect(missing.model == .chosen(name: "qwen3-vl:4b-instruct", installed: false, vision: true))
        #expect(missing.liveRefusal == FreefallReliability.verdict(for: .local(model: "qwen3-vl:4b-instruct"), digest: nil).reason)

        let remoteOnly = FreefallModelFact(name: "big", digest: "d", hasLocalWeights: false, capabilities: ["vision"])
        #expect(report(planner: .local(model: "big"), facts: [remoteOnly]).model == .chosen(name: "big", installed: false, vision: true))
    }

    @Test func modelChoiceMapsPlainly() {
        #expect(report(planner: nil).model == .none)
        #expect(report(planner: nil).liveRefusal == "Choose a model first")
        #expect(report(planner: .demo).model == .demo)
        #expect(report(planner: .demo).previewOnly)
        #expect(report(planner: .cloud(provider: "OpenRouter", model: "x")).model == .none, "no cloud planner is offered for Freefall")
        let textOnly = FreefallModelFact(name: "llama", digest: "d", hasLocalWeights: true, capabilities: ["completion"])
        #expect(report(planner: .local(model: "llama"), facts: [textOnly]).model == .chosen(name: "llama", installed: true, vision: false))
    }

    @Test func runtimeAndServerMapPlainly() {
        #expect(report(planner: nil, problems: nil).runtime == .missing("Freefall isn't included in this build"))
        #expect(report(planner: nil, problems: ["The Python runtime is missing"]).runtime == .missing("The Python runtime is missing"))
        #expect(report(planner: nil, problems: []).runtime == .builtIn)
        #expect(report(planner: nil, server: "0.40.22").server == .running(version: "0.40.22"))
        #expect(report(planner: nil, server: nil).server == .notFound)
        #expect(report(planner: nil, server: nil, managed: true).server == .managedStopped)
        #expect(report(planner: nil, server: "0.40.22", managed: true, managedRunning: true).server == .running(version: "0.40.22"))
    }

    @Test func theReportFeedsTheChecklistWithOnlyMissingSteps() {
        let fact = FreefallModelFact(name: "qwen3-vl:4b-instruct",
                                     digest: "84f7ed8042fa7cdbd902f7dcb7d0370e032095047cc3244179f263b77b5bc318",
                                     hasLocalWeights: true, capabilities: ["completion", "vision"])
        let built = report(planner: .local(model: fact.name), facts: [fact])
        let inputs = PickerInputs(
            selected: .manual,
            registered: [AgentDescriptor(id: .freefall, label: "Freefall", kind: .freefall, location: .thisMac,
                                         capabilities: [.submitText, .status, .stop, .voiceText, .approvals])],
            readiness: [.freefall: .ready], skydive: SkydiveSetupReport(chatGPTInstalled: true, ownerConfirmed: true),
            freefall: built, openDive: OpenDiveSetupReport(availability: .available))
        let list = AgentChoicePresenter.checklist(for: .freefall, inputs)
        #expect(list?.steps.isEmpty == true)
        #expect(list?.previewNotice?.contains("Nothing runs on your Mac") == true)
        if let why = built.liveRefusal { #expect(list?.previewNotice?.contains(why) == true) }
    }
}
