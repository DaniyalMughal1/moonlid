// Skydive Remote (personal fork of MeowDisplay v2.2.0, GPL-3.0).
//
// The Mac side of agent selection: which agent gets work (Skydive, built-in
// Freefall, an owner-registered adapter or app, or none), Freefall's model
// setup, and the local voice path for agents that take text. The phone only
// ever sends agent ids and reviewed text; programs, paths, models and
// endpoints are chosen here, on the Mac.

import AgentPickerCore
import AgentPickerMac
import AppKit
import Combine
import Foundation
import SkydiveAgents
import SkydiveCore
import SkydiveMac

@MainActor
final class SkydiveAgentHost: ObservableObject {
    static let selectedKey = "skydive.agents.selected"
    static let freefallKey = "skydive.agents.freefall"
    static let skydiveConfirmedKey = "skydive.agents.skydiveConfirmed"
    static let checkoutKey = "skydive.agents.freefallCheckout"
    /// ChatGPT's Mac app, which hosts Skydive (identity only; nothing else is read).
    static let chatGPTBundleIDs = ["com.openai.chat", "com.openai.codex"]

    // MARK: Published state

    @Published private(set) var snapshot: AgentStateMessage
    @Published var freefall: FreefallSettings { didSet { saveFreefall() } }
    @Published var skydiveConfirmed: Bool {
        didSet { defaults.set(skydiveConfirmed, forKey: Self.skydiveConfirmedKey); Task { await refresh() } }
    }
    @Published private(set) var checkoutPath: String?
    @Published private(set) var registrations: AgentRegistrations
    @Published private(set) var installedModels: [LocalModel] = []
    @Published private(set) var modelCapabilities: [String: [String]] = [:]
    @Published private(set) var modelStatus: LocalModelStatus = .checking
    @Published private(set) var serverVersion: String?
    @Published private(set) var managedRunning = false
    @Published private(set) var download: (model: String, fraction: Double?, status: String)?
    @Published private(set) var transcriberStatus: OnDeviceTranscriber.Availability
    @Published var problem: String?
    /// OpenDive's settings on this Mac (never the key), and whether a key is stored.
    @Published private(set) var openDive: OpenDiveSettings
    @Published private(set) var openDiveHasKey = false
    @Published private(set) var openDiveDemoTried: Bool

    // MARK: Collaborators

    let registry: AgentRegistry
    let coordinator: AgentCoordinator
    let managedServer: ManagedModelServer
    let transcriber = OnDeviceTranscriber()
    private(set) var assembler = UtteranceAssembler()
    private let defaults: UserDefaults
    private let supportDirectory: URL
    private var statusTimer: Timer?
    private var downloadTask: Task<Void, Never>?
    /// Loads readiness and the remembered choice; the first start waits for it.
    private var setup: Task<Void, Never>?
    /// Set by SkydiveHost: broadcast the new state to agent-aware phones.
    var onStateChange: (() -> Void)?
    /// OpenDive: the Gemini key in this app's own Keychain item, read only by the engine after Send.
    let openDiveKeys: any OpenDiveKeyStore
    private(set) lazy var openDiveCredentials = KeychainCredentialSource(store: openDiveKeys)
    private let openDiveStore: OpenDiveSettingsStore
    /// Registered only in a build with the bridge, once turned on at this Mac.
    private(set) var openDiveAgent: OpenDiveAgent?
    /// This Mac's displays streamed to a phone (Extend), set by SkydiveHost.
    var phoneDisplays: () -> Set<CGDirectDisplayID> = { [] }

    init(defaults: UserDefaults = .standard, hooks: AgentCoordinator.Hooks,
         openDiveKeys: any OpenDiveKeyStore = SystemKeychainKeyStore()) {
        self.defaults = defaults
        self.openDiveKeys = openDiveKeys
        openDiveStore = OpenDiveSettingsStore(defaults: defaults)
        openDive = openDiveStore.load()
        openDiveDemoTried = openDiveStore.demoTried
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "SkydiveRemote")
        supportDirectory = support
        managedServer = ManagedModelServer(modelsDirectory: support.appendingPathComponent("Models"))
        freefall = defaults.data(forKey: Self.freefallKey).flatMap { try? JSONDecoder().decode(FreefallSettings.self, from: $0) } ?? FreefallSettings()
        skydiveConfirmed = defaults.bool(forKey: Self.skydiveConfirmedKey)
        checkoutPath = defaults.string(forKey: Self.checkoutKey)
        registrations = AgentRegistrations.load(from: support.appendingPathComponent("Agents/registrations.json"))
        transcriberStatus = transcriber.availability()

        registry = AgentRegistry([ManualDesktopAgent()])
        var hooks = hooks
        let remember = hooks.remember
        hooks.remember = { id in
            defaults.set(id.rawValue, forKey: Self.selectedKey)
            remember(id)
        }
        let remembered = defaults.string(forKey: Self.selectedKey).map(AgentID.init(rawValue:))
        coordinator = AgentCoordinator(registry: registry, initial: .manual, hooks: hooks)
        snapshot = coordinator.stateMessage(micRoute: .refused("—"))

        try? registry.register(SkydiveAgent(
            appInstalled: { Self.chatGPTBundleIDs.contains { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil } },
            ownerConfirmed: { [weak self] in self?.skydiveConfirmed ?? false }))
        let freefallAgent = FreefallAgent(freefallEnvironment())
        try? registry.register(freefallAgent)
        registerOwnerAgents()
        openDiveHasKey = openDiveKeys.exists()
        registerOpenDiveIfAllowed()
        coordinator.onChange = { [weak self] in self?.changed() }
        // A Freefall confirmation shows at once, not on the next status poll.
        freefallAgent.onApprovalChange = { [weak self] in
            guard let self else { return }
            Task { await self.coordinator.refreshStatus() }
        }
        // A text-only reply finished: show it at once.
        freefallAgent.onTaskChange = freefallAgent.onApprovalChange

        // Choose the starting agent without launching anything.
        setup = Task { [weak self] in
            guard let self else { return }
            await self.refreshModels()
            await self.coordinator.refreshReadiness()
            let initial = self.registry.initialChoice(remembered: remembered, readiness: self.coordinator.readiness)
            await self.coordinator.preselect(initial)
            self.changed()
        }
    }

    // MARK: Selection and commands

    var selectedDescriptor: AgentDescriptor { coordinator.selectedDescriptor }

    /// Launch on selection: called once nothing pauses agents (a phone is
    /// here and the Mac is unlocked). Pausing and resuming stay with the caller.
    func startIfNeeded() async {
        await setup?.value
        await coordinator.start()
    }

    func select(_ id: AgentID) async {
        let outcome = await coordinator.select(id)
        if !outcome.isOK { problem = outcome.detail }
    }

    func stopTask() async {
        let outcome = await coordinator.stop()
        if !outcome.isOK { problem = outcome.detail }
    }

    func confirmStopped() async {
        let outcome = await coordinator.confirmStopped()
        if !outcome.isOK { problem = outcome.detail }
    }

    /// The owner's answer from the Mac, to the request shown now.
    func respond(toApproval id: String, approve: Bool) async {
        let outcome = await coordinator.respond(toApproval: id, approve: approve, generation: coordinator.generation, requestID: UUID())
        if !outcome.isOK { problem = outcome.detail }
    }

    /// One phone command. Stopping never needs control; everything that acts does.
    func handle(_ command: AgentCommand, mayControl: Bool) async -> AgentCoordinator.Outcome? {
        let needsControl = "Allow control of this Mac for this phone first"
        switch command {
        case .select(let agent, let seen, let request):
            guard mayControl else { return .rejected(needsControl) }
            return await coordinator.select(agent, seenGeneration: seen, requestID: request)
        case .submit(let agent, let text, let generation, let request):
            guard mayControl else { return .rejected(needsControl) }
            return await coordinator.submit(text: text, requestID: request, generation: generation, agent: agent)
        case .stop(_, let taskID, let generation, let request):
            return await coordinator.stop(generation: generation, taskID: taskID, requestID: request)
        case .confirmStopped(let generation, let request):
            guard mayControl else { return .rejected(needsControl) }
            return await coordinator.confirmStopped(seenGeneration: generation, requestID: request)
        case .approval(let id, let approve, let generation, let request):
            guard mayControl || !approve else { return .rejected(needsControl) }
            return await coordinator.respond(toApproval: id, approve: approve, generation: generation, requestID: request)
        case .openApp(let agent, let generation, _):
            guard mayControl else { return .rejected(needsControl) }
            guard agent == coordinator.selected, generation == coordinator.generation,
                  let app = registry.adapter(agent) as? AppProfileAgent else { return .rejected("That app is no longer selected") }
            do {
                try await app.bringForward()
                return .ok("Opened \(app.profile.label)")
            } catch {
                return .rejected(error.localizedDescription)
            }
        case .refresh:
            await refresh()
            return nil
        }
    }

    func refresh() async {
        transcriberStatus = transcriber.availability()
        await refreshModels()
        await coordinator.refreshReadiness()
        changed()
    }

    /// Lock, lost control or disconnect: cancel the task, stop new actions, mute.
    func suspend(_ reason: String) {
        _ = assembler.abandon(reason)
        coordinator.suspendNow(reason)
        // Close OpenDive's provider session and answer its open approval with no; nothing resumes later.
        if let openDiveAgent { Task { await openDiveAgent.invalidate(reason) } }
    }

    func resume() { coordinator.resume() }

    func hostWillQuit() {
        if let openDiveAgent { Task { await openDiveAgent.invalidate("Moonlid quit") } }
        downloadTask?.cancel()
        statusTimer?.invalidate()
        managedServer.stop()
        // The app is about to exit: stop Freefall's programs now rather than
        // in a task that may never run. (Its service also exits when its stdin
        // closes with this process.)
        (registry.adapter(.freefall) as? FreefallAgent)?.supervisor?.stop()
        let coordinator = coordinator
        Task { await coordinator.shutDown() }
    }

    func stateMessage(peerKnowsAgents: Bool, focusedTalk: Bool = false) -> AgentStateMessage {
        coordinator.stateMessage(micRoute: micRoute(peerKnowsAgents: peerKnowsAgents, focusedTalk: focusedTalk))
    }

    func micRoute(peerKnowsAgents: Bool, focusedTalk: Bool = false) -> MicRoute {
        MicRoutePolicy.route(selected: coordinator.selectedDescriptor, peerKnowsAgents: peerKnowsAgents,
                             suspended: coordinator.isSuspended, focusedTalk: focusedTalk)
    }

    private func changed() {
        snapshot = coordinator.stateMessage(micRoute: micRoute(peerKnowsAgents: true))
        // Poll the task while it runs.
        let running = coordinator.task.map { !$0.state.isTerminal } ?? false
        if running, statusTimer == nil {
            statusTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    Task { await self.coordinator.refreshStatus() }
                }
            }
        } else if !running {
            statusTimer?.invalidate()
            statusTimer = nil
        }
        onStateChange?()
    }

    // MARK: Voice for agents that take text

    func beginUtterance(generation: UInt32, mode: TalkMode) -> UtteranceAssembler.Outcome {
        assembler.begin(generation: generation, mode: mode)
    }

    func addUtterance(_ packet: MicPacket) -> Bool { assembler.add(packet) }

    var collectingGeneration: UInt32? { assembler.generation }

    func abandonUtterance(_ why: String) { _ = assembler.abandon(why) }

    /// Finishes a press; a released press is transcribed on this Mac.
    func finishUtterance(generation: UInt32, reason: PhoneMicStop) async -> Result<String, AgentError>? {
        switch assembler.finish(generation: generation, reason: reason) {
        case .nothing: return nil
        case .discarded(let why): return .failure(.rejected(why))
        case .utterance(_, let frames):
            do {
                return .success(try await transcriber.transcribe(frames: frames))
            } catch let error as AgentError {
                return .failure(error)
            } catch {
                return .failure(.rejected(error.localizedDescription))
            }
        }
    }

    /// Dictate: ends the press now (synchronously, so a quick next press can't
    /// take its audio) and hands back what was heard, for transcription.
    func takeUtterance(generation: UInt32, reason: PhoneMicStop) -> UtteranceAssembler.Outcome {
        assembler.finish(generation: generation, reason: reason)
    }

    func allowSpeechRecognition() async {
        _ = await transcriber.requestPermission()
        transcriberStatus = transcriber.availability()
        changed()
    }

    // MARK: Freefall

    var freefallInstallation: FreefallInstallation? {
        if let resources = Bundle.main.resourceURL {
            let bundled = FreefallInstallation.bundled(resources: resources)
            if bundled.problems().isEmpty { return bundled }
        }
        return checkoutPath.map { FreefallInstallation.checkout(URL(fileURLWithPath: $0)) }
    }

    /// Development only: a reviewed checkout with `.venv` and `app/build/freefall-client`.
    func chooseCheckout() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = "Choose a Freefall checkout at \(FreefallPin.commit.prefix(7)) with .venv and app/build/freefall-client"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let candidate = FreefallInstallation.checkout(url)
        if let problem = candidate.problems().first {
            self.problem = problem
            return
        }
        checkoutPath = url.path
        defaults.set(url.path, forKey: Self.checkoutKey)
        Task { await refresh() }
    }

    func clearCheckout() {
        checkoutPath = nil
        defaults.removeObject(forKey: Self.checkoutKey)
        Task { await refresh() }
    }

    var modelEndpoint: LoopbackEndpoint { freefall.server == .managed ? .ollamaManaged : .ollamaDefault }

    func refreshModels() async {
        let client = OllamaClient(endpoint: modelEndpoint, session: OllamaClient.loopbackSession(timeout: 3))
        managedRunning = managedServer.isRunning
        guard let version = try? await client.version() else {
            serverVersion = nil
            installedModels = []
            modelStatus = .noServer
            return
        }
        serverVersion = version
        let models = (try? await client.models()) ?? []
        var capabilities: [String: [String]] = [:]
        for model in models where model.hasLocalWeights {
            capabilities[model.name] = (try? await client.capabilities(of: model.name)) ?? []
        }
        installedModels = models
        modelCapabilities = capabilities
        if let download { modelStatus = .downloading(model: download.model, fraction: download.fraction, status: download.status); return }
        let chosen: String? = if case .local(let model) = freefall.planner { model } else { nil }
        modelStatus = LocalModelPolicy.evaluate(chosen: chosen, installed: models, capabilities: capabilities) ?? .needsModel(serverVersion: version)
        // A stored Live setting only stands while these exact weights are proven reliable.
        if let why = freefall.enforceReliability(modelDigest: freefallModelDigest) {
            problem = "Freefall is back in Dry run. \(why)."
        }
    }

    /// The digest of the installed model Freefall uses, which Live is tied to.
    var freefallModelDigest: String? {
        guard case .local(let model) = freefall.planner else { return nil }
        return installedModels.first { $0.name == model && $0.hasLocalWeights }?.digest
    }

    /// Why Live is off for the chosen model, if it is.
    var liveRefusal: String? {
        FreefallReliability.verdict(for: freefall.planner, digest: freefallModelDigest).reason
    }

    /// Image-capable models with local weights, for the picker.
    var usableModels: [LocalModel] {
        installedModels.filter { $0.hasLocalWeights && modelCapabilities[$0.name]?.contains("vision") == true }
    }

    func chooseModel(_ name: String?) {
        freefall.choose(name.map { .local(model: $0) })
        Task { await refresh() }
    }

    func chooseDemo() {
        freefall.choose(.demo)
        Task { await refresh() }
    }

    func startManagedServer() async {
        problem = nil
        guard let executable = ManagedModelServer.findExecutable() else {
            problem = "Ollama isn't installed. Install it from ollama.com, then try again."
            return
        }
        do {
            try await managedServer.start(executable: executable)
        } catch {
            problem = error.localizedDescription
        }
        await refresh()
    }

    func stopManagedServer() {
        managedServer.stop()
        Task { await refresh() }
    }

    /// Free space where the chosen server keeps models.
    var freeSpace: Int64? {
        availableCapacity(for: freefall.server == .managed ? managedServer.modelsDirectory.deletingLastPathComponent() : FileManager.default.homeDirectoryForCurrentUser)
    }

    /// Starts a download the owner approved in the confirmation dialog.
    func download(_ model: String, expectedBytes: Int64) {
        problem = nil
        do {
            try LocalModelPolicy.checkSpace(download: expectedBytes, free: freeSpace ?? 0)
        } catch {
            problem = error.localizedDescription
            return
        }
        let client = OllamaClient(endpoint: modelEndpoint)
        download = (model, nil, "Starting")
        downloadTask = Task { [weak self] in
            do {
                try await client.pull(model) { progress in
                    Task { @MainActor in self?.download = (model, progress.fraction, progress.status) }
                }
                await MainActor.run {
                    self?.download = nil
                    self?.chooseModel(model)
                }
            } catch {
                await MainActor.run {
                    self?.download = nil
                    self?.problem = Task.isCancelled ? "Download cancelled. Partial files can be removed with Remove." : error.localizedDescription
                    Task { await self?.refresh() }
                }
            }
        }
    }

    func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
    }

    func remove(_ model: String) async {
        do {
            try await OllamaClient(endpoint: modelEndpoint).delete(model)
            if case .local(let chosen) = freefall.planner, chosen == model { freefall.choose(nil) }
        } catch {
            problem = error.localizedDescription
        }
        await refresh()
    }

    func setFreefallMode(_ mode: FreefallSettings.Mode) {
        do {
            try freefall.setMode(mode, modelDigest: freefallModelDigest)
            problem = selectedDescriptor.id == .freefall ? "Select Freefall again for the new mode to apply." : nil
        } catch {
            problem = error.localizedDescription
        }
    }

    private func freefallEnvironment() -> FreefallAgent.Environment {
        FreefallAgent.Environment(
            settings: { [weak self] in self?.freefall ?? FreefallSettings() },
            installation: { [weak self] in self?.freefallInstallation },
            modelReadiness: { [weak self] settings in
                guard let self else { return .unavailable("Closing") }
                switch settings.planner {
                case nil: return .needsSetup("Needs model")
                case .demo: return .ready
                case .cloud: return .unavailable("Cloud models aren't offered in this build")
                case .local:
                    await self.refreshModels()
                    if self.freefall.server == .managed, !self.managedServer.isRunning {
                        return .needsSetup("Start the private model server on the Mac")
                    }
                    return self.modelStatus.readiness
                }
            },
            makePlan: { [weak self] settings, installation in
                guard let self, let port = FreefallSupervisor.freePort() else { throw AgentError.transport("No free local port") }
                let home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("srff")
                try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                return try FreefallLaunchPlan.make(installation: installation, settings: settings, port: port, home: home,
                                                   modelEndpoint: self.modelEndpoint, modelDigest: self.freefallModelDigest)
            },
            // Text-only replies use the owner's chosen server on this Mac, never an address from the phone.
            replyEndpoint: { [weak self] in self?.modelEndpoint ?? .ollamaDefault },
            liveRefusal: { [weak self] in self?.liveRefusal })
    }

    private func saveFreefall() {
        if let data = try? JSONEncoder().encode(freefall) { defaults.set(data, forKey: Self.freefallKey) }
    }

    // MARK: OpenDive (optional Mac build)

    var openDiveAvailability: OpenDiveSetupReport.Availability { OpenDiveBuild.availability }

    /// The owner agreed, at this Mac, to what OpenDive shares for this model and scope.
    func acceptOpenDiveSharing(scope: OpenDiveSettings.ShareScope) {
        openDive.shareScope = scope
        openDive.consent = OpenDiveConsent(model: OpenDiveBuild.model, scope: scope, acceptedAt: Date())
        saveOpenDive()
    }

    /// Stores the key in this app's Keychain item. The key isn't kept, logged or shown.
    @discardableResult
    func saveOpenDiveKey(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, openDiveKeys.save(trimmed) else {
            problem = "The key couldn't be saved in this Mac's Keychain."
            return false
        }
        openDiveHasKey = openDiveKeys.exists()
        return true
    }

    /// Deletes the key. Without it OpenDive can't run, so it's turned off first.
    func removeOpenDiveKey() async {
        await disableOpenDive("The Gemini key was removed")
        openDiveKeys.delete()
        openDiveHasKey = openDiveKeys.exists()
        if openDiveHasKey { problem = "The key couldn't be removed from this Mac's Keychain." }
    }

    func noteOpenDiveDemoTried() {
        openDiveDemoTried = true
        openDiveStore.demoTried = true
    }

    /// The owner's explicit "Turn On" at this Mac. Refused unless this build may run real actions.
    func enableOpenDive() async {
        guard openDiveAvailability == .available else {
            problem = switch openDiveAvailability {
            case .demoOnly(let why), .awaitingVerification(let why): why
            case .available: nil
            }
            return
        }
        guard openDive.consent?.covers(model: OpenDiveBuild.model, scope: openDive.shareScope) == true else {
            problem = "Review what OpenDive shares with Google first."
            return
        }
        guard openDiveKeys.exists() else {
            problem = "Add your Gemini API key on this Mac first."
            return
        }
        openDive.enabled = true
        saveOpenDive()
        registerOpenDiveIfAllowed()
        await refresh()
    }

    /// Off, consent withdrawn or key removed: stop and close the session, move off it, unregister.
    func disableOpenDive(_ reason: String) async {
        openDive.enabled = false
        saveOpenDive()
        if let agent = openDiveAgent {
            await agent.revoke(reason)
            if coordinator.selected == .openDive { await coordinator.select(.manual) }
            if coordinator.selected != .openDive {
                registry.unregister(.openDive)
                openDiveAgent = nil
            }
        }
        await refresh()
    }

    /// Registers the real adapter only when this build may run it and the owner turned it on here.
    private func registerOpenDiveIfAllowed() {
        guard openDiveAgent == nil, openDive.enabled, openDiveAvailability == .available,
              openDive.consent?.covers(model: OpenDiveBuild.model, scope: openDive.shareScope) == true else { return }
        let credentials = openDiveCredentials
        guard let engine = OpenDiveBuild.makeEngine(credentials: credentials, scope: { [weak self] in
            self?.openDive.shareScope ?? .startingAppAndDisplay
        }) else { return }
        let agent = OpenDiveAgent(engine: engine, environment: .init(
            settings: { [weak self] in self?.openDive ?? OpenDiveSettings() },
            credentials: credentials,
            target: { [weak self] in OpenDiveTargetReader.current(phoneDisplays: self?.phoneDisplays() ?? []) }))
        agent.onChange = { [weak self] in
            guard let self else { return }
            Task { await self.coordinator.refreshStatus() }
        }
        switch OpenDiveRegistration.registerIfEnabled(agent, in: registry, settings: openDive) {
        case .registered, .alreadyRegistered: openDiveAgent = agent
        case .off: break
        case .conflict(let why): problem = why
        }
    }

    private func saveOpenDive() { openDiveStore.save(openDive) }

    // MARK: Owner-registered agents

    private var registrationsURL: URL { supportDirectory.appendingPathComponent("Agents/registrations.json") }

    private func registerOwnerAgents() {
        for entry in registrations.adapters {
            let service = entry.service
            let home = supportDirectory.appendingPathComponent("Agents/\(entry.profile.id.rawValue)")
            try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try? registry.register(ProfileAgent(profile: entry.profile, preflight: { service.check() }) {
                ProcessStdioTransport(service.launch(home: home))
            })
        }
        for app in registrations.apps {
            try? registry.register(AppProfileAgent(
                profile: app,
                isInstalled: { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil },
                open: { bundleID in
                    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return }
                    _ = try await NSWorkspace.shared.openApplication(at: url, configuration: .init())
                }))
        }
    }

    /// Mac only: choose a profile, then the local program that serves it.
    func addAdapter(arguments: String) {
        problem = nil
        let profilePanel = NSOpenPanel()
        profilePanel.allowedContentTypes = [.json]
        profilePanel.message = "Choose the agent profile (.json) that maps its tools"
        guard profilePanel.runModal() == .OK, let profileURL = profilePanel.url else { return }
        let programPanel = NSOpenPanel()
        programPanel.message = "Choose the program that runs this agent's MCP server on this Mac"
        guard programPanel.runModal() == .OK, let programURL = programPanel.url else { return }
        do {
            let profile = try AgentProfile.load(Data(contentsOf: profileURL))
            guard registry.adapter(profile.id) == nil else { throw AgentError.rejected("\(profile.id) is already added") }
            let args = arguments.split(separator: " ").map(String.init)
            let service = try RegisteredService.approve(executablePath: programURL.path, arguments: args)
            registrations.adapters.append(AgentRegistrations.Adapter(profile: profile, service: service))
            try registrations.save(to: registrationsURL)
            registerOwnerAgents()
            Task { await refresh() }
        } catch {
            problem = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// Mac only: an app the phone may bring forward (manual interaction).
    func addApp() {
        problem = nil
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK, let url = panel.url, let bundle = Bundle(url: url), let bundleID = bundle.bundleIdentifier else { return }
        let name = (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String) ?? url.deletingPathExtension().lastPathComponent
        let slug = "app." + name.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined().prefix(40)
        let id = AgentID(rawValue: String(slug))
        guard id.isWellFormed, registry.adapter(id) == nil else {
            problem = "\(name) is already added"
            return
        }
        registrations.apps.append(AppProfileAgent.Profile(id: id, label: name, bundleIdentifier: bundleID, shortcut: nil))
        do {
            try registrations.save(to: registrationsURL)
        } catch {
            problem = error.localizedDescription
        }
        registerOwnerAgents()
        Task { await refresh() }
    }

    func removeAgent(_ id: AgentID) async {
        if coordinator.selected == id { await coordinator.select(.manual) }
        guard coordinator.selected != id else {
            problem = "Stop and switch away from it first"
            return
        }
        registry.unregister(id)
        registrations.adapters.removeAll { $0.profile.id == id }
        registrations.apps.removeAll { $0.id == id }
        try? registrations.save(to: registrationsURL)
        await refresh()
    }
}
