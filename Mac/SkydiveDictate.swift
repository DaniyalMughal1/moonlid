// Moonlid (GPL-3.0): Dictate on the Mac. A press the phone declared as
// Dictate is collected for text only (no virtual microphone, no input switch,
// no shortcut, no ⌘D), recognized on this Mac (on-device only) and returned to
// the phone for review. One reviewed draft is delivered once per request id:
// into Skydive's verified prompt field (read back exactly), or to a typed agent
// that returns a task. Words are never logged or kept.

import AppKit
import SkydiveCore
import SkydiveMac

/// The press being turned into text, bound to its phone session and agent.
struct DictatePressRecord: Equatable {
    var pressID: UUID
    var peerID: String
    var connectionGeneration: UInt64
    var generation: UInt32
    var agent: AgentID
    var agentGeneration: UInt64
}

/// The owner's Skydive delivery checks, as Settings shows them. The verified
/// builds themselves live in defaults (see `SkydiveHost.skydiveInsertVerifiedBuild`).
struct DictateCheckState: Equatable {
    enum Question: Equatable {
        /// The write read back but Skydive didn't visibly react: the owner looks.
        case insertVisible(build: String)
    }

    var survey: SkydivePanelWriter.Survey?
    var working = false
    var note: String?
    var question: Question?
}

extension SkydiveHost {
    static let insertVerifiedKey = "dictate.skydive.insertVerifiedBuild"
    static let insertCheckText = "Moonlid insert check (not sent)"
    /// A Dictate press longer than this is ended on the Mac (the phone stops at 60 s).
    static let dictatePressLimit: TimeInterval = 75
    /// This launch. A draft made before a relaunch, or with another Mac, never matches it.
    static let dictateMacToken = UUID()

    // MARK: Verification

    var skydiveInsertVerifiedBuild: String? { defaults.string(forKey: Self.insertVerifiedKey) }

    /// The owner's insert check passed on this Mac, for any Skydive build: an update doesn't
    /// switch Dictate off. Every delivery still checks again on its own: the text must read
    /// back exactly, or it's refused. Moonlid never presses Send (Skydive has no Send control
    /// it can press); the owner sends it in Skydive.
    var skydiveInsertChecked: Bool { skydiveInsertVerifiedBuild != nil }

    /// Why Dictate can't type into Skydive's field now; nil when it can.
    func skydivePanelVerification() -> String? {
        guard skydiveWriter.runningBuild() != nil else { return "Open Skydive on the Mac" }
        guard skydiveInsertChecked else {
            return "On the Mac, run the Skydive insert check first (Moonlid Settings ▸ System ▸ Dictate)"
        }
        return nil
    }

    // MARK: Status

    func dictateDestination() -> DictateDestination {
        let coordinator = agents.coordinator
        return DictatePolicy.destination(selected: coordinator.selectedDescriptor,
                                         readiness: coordinator.readiness[coordinator.selected],
                                         agentGeneration: coordinator.generation,
                                         skydivePanel: skydivePanelVerification(),
                                         macToken: Self.dictateMacToken)
    }

    private func dictateBusy(for peer: SkydivePeer) -> String? {
        if let press = dictatePress, press.peerID != peer.id { return "Another device is dictating" }
        if let owner = utteranceOwner, owner != peer.id { return "Another device is talking to the agent" }
        if let owner = micOwner, owner != peer.id, mic.isLive { return "Another device is using the Mac microphone" }
        return nil
    }

    func dictateStatus(for peer: SkydivePeer) -> DictateStatus {
        let transcriber = agents.transcriberStatus
        let refusal = DictatePolicy.startRefusal(
            negotiated: peer.features.dictates, macLocked: macLocked, consent: consent(for: peer),
            recognizer: transcriber == .ready ? nil : transcriber.message,
            suspended: agents.coordinator.suspendedReason, busy: dictateBusy(for: peer))
        let destination = dictateDestination()
        let detail = refusal ?? (destination.delivery == .reviewOnly
            ? "Dictate · the text stays on your iPhone to review"
            : "Dictate · to \(destination.label)")
        return DictateStatus(ready: refusal == nil, detail: detail, destination: destination)
    }

    func sendDictateStatus(to peer: SkydivePeer, force: Bool = false) {
        guard peer.features.dictates else {
            if force { Log.info("dictate: peer generation=\(peer.generation) has no Dictate (older app); Live Voice only") }
            return
        }
        let status = dictateStatus(for: peer)
        guard force || lastDictateStatus[peer.id] != status else { return }
        lastDictateStatus[peer.id] = status
        send(.dictateStatus(status), to: peer)
        // Content-free: readiness and where text would go, never a draft.
        Log.info("dictate: status peer generation=\(peer.generation) ready=\(status.ready) "
                 + "delivery=\(status.destination.map { "\($0.delivery)" } ?? "none") listener=\(status.listener != nil) detail=\(status.detail)")
    }

    func broadcastDictateStatus() {
        for peer in peers where peer.features.dictates { sendDictateStatus(to: peer) }
    }

    // MARK: Press

    func dictateStarted(_ start: DictateStart, from peer: SkydivePeer) {
        func refuse(_ why: String) {
            send(.dictateResult(DictateResult(pressID: start.pressID, generation: start.generation,
                                              outcome: .discarded(why), destination: nil)), to: peer)
            Log.info("dictate: press refused generation=\(start.generation)")
        }
        let status = dictateStatus(for: peer)
        guard status.ready else { return refuse(status.detail) }
        guard dictatePress == nil else { return refuse("Another press is still being turned into text") }
        guard start.mode == .holdToTalk else { return refuse("Dictate needs a held press") }
        _ = agents.beginUtterance(generation: start.generation, mode: start.mode)
        let coordinator = agents.coordinator
        let record = DictatePressRecord(pressID: start.pressID, peerID: peer.id, connectionGeneration: peer.generation,
                                        generation: start.generation, agent: coordinator.selected,
                                        agentGeneration: coordinator.generation)
        dictatePress = record
        Log.info("dictate: press started generation=\(start.generation)")
        broadcastDictateStatus()
        // The phone ends a press at 60 s; a press that never ends is ended here.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.dictatePressLimit) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.dictatePress == record else { return }
                self.abandonDictate(peerID: record.peerID, "That press went on too long")
            }
        }
    }

    func dictateStopped(_ press: DictatePressRecord, reason: PhoneMicStop) {
        dictatePress = nil
        // Taken now: a next press may start before the transcription ends.
        let heard = agents.takeUtterance(generation: press.generation, reason: reason)
        broadcastDictateStatus()
        let transcriber = agents.transcriber
        Task { @MainActor [weak self] in
            var outcome: DictateResult.Outcome
            switch heard {
            case .nothing:
                outcome = .discarded(reason == .released ? "Nothing was heard" : reason.message)
            case .discarded(let why):
                outcome = .discarded(why)
            case .utterance(_, let frames):
                do {
                    outcome = .draft(text: try await transcriber.transcribe(frames: frames), complete: !frames.contains(nil))
                } catch {
                    outcome = .discarded(error.localizedDescription)
                }
            }
            guard let self else { return }
            // That session is gone: drop it. Nothing is kept.
            guard let peer = self.peers.first(where: { $0.id == press.peerID && $0.generation == press.connectionGeneration }),
                  peer.features.dictates else { return }
            let coordinator = self.agents.coordinator
            var destination: DictateDestination?
            if coordinator.selected != press.agent || coordinator.generation != press.agentGeneration {
                outcome = .discarded("The agent changed; speak again")
            } else if case .draft = outcome {
                destination = self.dictateDestination()
            }
            self.send(.dictateResult(DictateResult(pressID: press.pressID, generation: press.generation,
                                                   outcome: outcome, destination: destination)), to: peer)
            // The reason is the Mac's own wording (or the speech service's error), never what was said.
            let kind: String = switch outcome {
            case .draft: "draft"
            case .discarded(let why): "discarded why=\"\(why)\""
            }
            Log.info("dictate: press ended generation=\(press.generation) reason=\(reason.rawValue) result=\(kind)")
        }
    }

    /// Lock, disconnect, agent change, too long: the press's audio is dropped at once.
    func abandonDictate(peerID: String?, _ why: String) {
        guard let press = dictatePress, peerID == nil || press.peerID == peerID else { return }
        dictatePress = nil
        agents.abandonUtterance(why)
        Log.info("dictate: press abandoned generation=\(press.generation)")
        if let peer = peers.first(where: { $0.id == press.peerID && $0.generation == press.connectionGeneration }),
           peer.features.dictates {
            send(.dictateResult(DictateResult(pressID: press.pressID, generation: press.generation,
                                              outcome: .discarded(why), destination: nil)), to: peer)
        }
    }

    // MARK: Delivery

    private func dictateFacts(peerID: String) -> DictatePolicy.Facts {
        let peer = peers.first { $0.id == peerID }
        let coordinator = agents.coordinator
        return DictatePolicy.Facts(connectionGeneration: peer?.generation, negotiated: peer?.features.dictates ?? false,
                                   control: inputAllowed(peerID), macLocked: macLocked,
                                   suspended: coordinator.suspendedReason, selected: coordinator.selected,
                                   agentGeneration: coordinator.generation)
    }

    func dictateDeliver(_ request: DictateDeliveryRequest, from peer: SkydivePeer) {
        switch dictateLedger.admit(request.requestID) {
        case .replay(let known):
            // A repeat (a resend after a dropped reply): answered from what already happened.
            send(.dictateDelivery(known), to: peer)
            return
        case .busy:
            send(.dictateDelivery(DictateDeliveryStatus(requestID: request.requestID, state: .failed(draftOnMac: false),
                                                        detail: "Another delivery is still running. Nothing was typed.")), to: peer)
            return
        case .run:
            break
        }
        let binding = DictatePolicy.Binding(peerID: peer.id, connectionGeneration: peer.generation,
                                            agent: request.agent, agentGeneration: request.agentGeneration)
        let requestID = request.requestID
        func finish(_ state: DictateDeliveryState, _ detail: String) {
            let status = DictateDeliveryStatus(requestID: requestID, state: state, detail: detail)
            dictateLedger.record(status)
            Log.info("dictate: delivery state=\(state.label)")
            // To the same session only; a phone that reconnected asks with Check Mac.
            if let current = peers.first(where: { $0.id == binding.peerID && $0.generation == binding.connectionGeneration }) {
                send(.dictateDelivery(status), to: current)
            }
        }
        func recheck() -> String? { DictatePolicy.recheck(binding, dictateFacts(peerID: binding.peerID)) }

        guard request.macToken == Self.dictateMacToken else {
            return finish(.failed(draftOnMac: false),
                          "That draft was made with another Mac, or before Moonlid restarted. Nothing was typed.")
        }
        if let why = recheck() { return finish(.failed(draftOnMac: false), "\(why). Nothing was typed.") }
        if case .failure(let problem) = PromptText.review(request.text, revision: 0) {
            return finish(.failed(draftOnMac: false), problem.description)
        }
        let destination = dictateDestination()
        guard destination.agent == request.agent, destination.agentGeneration == request.agentGeneration else {
            return finish(.failed(draftOnMac: false), "The selected agent changed. Nothing was typed.")
        }
        switch destination.delivery {
        case .reviewOnly:
            finish(.reviewOnly, destination.note ?? "This destination takes review only. The draft stays on your iPhone.")
        case .submit:
            Task { @MainActor [weak self] in
                guard let self else { return }
                let outcome = await self.agents.coordinator.submit(text: request.text, requestID: requestID,
                                                                   generation: request.agentGeneration, agent: request.agent)
                finish(outcome.isOK ? .accepted : .failed(draftOnMac: false), outcome.detail)
            }
        case .insert, .insertAndSend:
            // Typed only: this Mac never presses Skydive's Send (`.insertAndSend` is never offered).
            deliverToSkydive(request.text, recheck: recheck, finish: finish)
        }
    }

    private func deliverToSkydive(_ text: String, recheck: @escaping () -> String?,
                                  finish: @escaping (DictateDeliveryState, String) -> Void) {
        guard let target = skydiveWriter.target() else {
            return finish(.failed(draftOnMac: false), "Skydive isn't running. Nothing was typed.")
        }
        // Skydive's own microphone is never started for text; if it's already on, say so.
        let listening = skydiveMicState()
        let listenerNote = listening.running && listening.state == .on
            ? " Skydive's microphone is on, so it can also hear the room; mute it in its panel." : ""
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Again right before the write.
            if let why = recheck() { return finish(.failed(draftOnMac: false), "\(why). Nothing was typed.") }
            await self.typeIntoSkydive(text, target: target, listenerNote: listenerNote, finish: finish)
        }
    }

    private func typeIntoSkydive(_ text: String, target: SkydiveTarget, listenerNote: String,
                                 finish: @escaping (DictateDeliveryState, String) -> Void) async {
        switch await skydiveWriter.insert(text, into: target) {
        case .refused(let problem):
            finish(.failed(draftOnMac: false), "\(problem.message). Nothing was typed.")
        case .mismatch(let changed):
            finish(changed ? .unknown : .failed(draftOnMac: false),
                   changed ? "Skydive's field changed but didn't read back as your text. Check it on the Mac; nothing was sent."
                           : "Skydive's field didn't take the text. Nothing was typed.")
        case .inserted(let recognized):
            let seen = recognized == true ? "" : " Skydive gave no sign it noticed; check the field."
            finish(.inserted(recognized: recognized), "In Skydive's field, not sent. Send it on the Mac.\(seen)\(listenerNote)")
        }
    }

    func dictateCheckRequested(_ requestID: UUID, from peer: SkydivePeer) {
        let known = dictateLedger.status(for: requestID)
            ?? DictateDeliveryStatus(requestID: requestID, state: .unknown,
                                     detail: "This Mac has no record of it (it may have restarted). Check Skydive's field on the Mac.")
        send(.dictateDelivery(known), to: peer)
    }

    // MARK: The owner's checks (Settings)

    /// Reads only: where Skydive's field is and what its controls are called. Content is never read.
    func checkSkydivePanel() {
        let survey = skydiveWriter.survey()
        Log.info(survey.logLine)
        dictateCheck.survey = survey
        dictateCheck.note = survey.fieldProblem.map { "Not ready: \($0.message)." } ?? "Skydive's prompt field is ready for a check."
    }

    /// Types a harmless test line into Skydive's empty field, reads it back, then removes it.
    func runSkydiveInsertCheck() async {
        guard !dictateCheck.working else { return }
        dictateCheck.working = true
        defer { dictateCheck.working = false; broadcastDictateStatus() }
        dictateCheck.question = nil
        guard let target = skydiveWriter.target(), let build = skydiveWriter.runningBuild() else {
            dictateCheck.note = "Open Skydive first."
            return
        }
        let outcome = await skydiveWriter.insert(Self.insertCheckText, into: target)
        Log.info("dictate: insert check outcome=\(outcome) \(skydiveWriter.lastInsertNote ?? "")")
        switch outcome {
        case .refused(let problem):
            dictateCheck.note = "Nothing was typed: \(problem.message)."
        case .mismatch(let changed):
            dictateCheck.note = changed
                ? "Skydive's field changed but didn't read back as the test text. Check the field and clear it yourself."
                : "Skydive's field didn't take the text."
        case .inserted(let recognized):
            // The test text never stays: removed after a moment to see it, whatever happens next.
            try? await Task.sleep(for: .seconds(recognized == true ? 1.5 : 3))
            let cleared = skydiveWriter.clearTestText(Self.insertCheckText, in: target)
            let removal = cleared ? " The test text was removed." : " Remove the test text from Skydive's field."
            if recognized == true {
                defaults.set(build, forKey: Self.insertVerifiedKey)
                dictateCheck.note = "Passed: typed, read back exactly, and Skydive took it as a draft." + removal
            } else {
                dictateCheck.question = .insertVisible(build: build)
                dictateCheck.note = "Typed and read back exactly, but Skydive gave no sign it noticed. "
                    + "Did the test text show in Skydive's prompt for a few seconds?" + removal
            }
        }
    }

    /// Exploring submission without submitting: does a key sent to Skydive alone reach its field?
    func runSkydiveKeyCheck() async {
        guard !dictateCheck.working else { return }
        dictateCheck.working = true
        defer { dictateCheck.working = false }
        dictateCheck.question = nil
        guard let target = skydiveWriter.target() else {
            dictateCheck.note = "Open Skydive first."
            return
        }
        let (outcome, cleared) = await skydiveWriter.keyDeliveryProbe(Self.insertCheckText, into: target)
        Log.info("dictate: key check outcome=\(outcome) cleared=\(cleared)")
        let removal = cleared ? " The test line was removed." : " Remove the test line from Skydive's field."
        dictateCheck.note = switch outcome {
        case .reached: "A key sent to Skydive alone reached its field (Return was never sent)." + removal
        case .didNotReach: "A key sent to Skydive alone didn't reach its field while it was in the background." + removal
        case .unclear: "Skydive's field changed unexpectedly. Check it on the Mac." + removal
        case .refused(let problem): "Nothing was typed: \(problem.message)."
        }
        dictateCheck.survey = skydiveWriter.survey()
    }

    func answerDictateQuestion(_ yes: Bool) {
        guard let question = dictateCheck.question else { return }
        dictateCheck.question = nil
        switch question {
        case .insertVisible(let build):
            if let target = skydiveWriter.target() { _ = skydiveWriter.clearTestText(Self.insertCheckText, in: target) }
            if yes { defaults.set(build, forKey: Self.insertVerifiedKey) }
            dictateCheck.note = yes ? "Passed, as you saw it in Skydive." : "Not verified. Dictate stays review only for Skydive."
        }
        broadcastDictateStatus()
    }

    func forgetSkydiveDeliveryChecks() {
        defaults.removeObject(forKey: Self.insertVerifiedKey)
        // An older build's send check, if any: Moonlid never presses Send now.
        defaults.removeObject(forKey: "dictate.skydive.sendVerifiedBuild")
        dictateCheck = DictateCheckState()
        broadcastDictateStatus()
    }
}
