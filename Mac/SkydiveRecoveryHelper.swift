// Skydive Remote (personal fork of MeowDisplay v2.2.0, GPL-3.0): the
// optional recovery helper. A user-level login item (SMAppService agent)
// bundled in this app at Contents/MacOS/SkydiveRecoveryAgent, described by
// Contents/Library/LaunchAgents/<bundle id>.recovery.plist (written at build
// time, see project.yml). Off until the owner turns it on here; macOS then
// lists it in System Settings ▸ General ▸ Login Items, where it can also be
// switched off. It runs as the logged-in user, has no network listener and
// accepts no commands. What it does: SkydiveKit/Sources/SkydiveMac/RecoveryAgent.swift.

import Foundation
import ServiceManagement
import SkydiveMac
import SwiftUI

@MainActor
final class RecoveryHelperService: ObservableObject {
    static let executableName = "SkydiveRecoveryAgent"

    @Published private(set) var status: SMAppService.Status = .notRegistered
    @Published private(set) var agent: RecoveryAgentStatus?
    @Published private(set) var agentRunning = false
    @Published var problem: String?
    /// After the owner switches it here.
    var onSwitched: (() -> Void)?

    var plistName: String { "\(Bundle.main.bundleIdentifier ?? "SkydiveRemote").recovery.plist" }
    private var service: SMAppService { SMAppService.agent(plistName: plistName) }

    /// False in a build without the helper (e.g. a plain `swiftc` type-check).
    var isBundled: Bool {
        let contents = Bundle.main.bundleURL.appendingPathComponent("Contents")
        let fm = FileManager.default
        return fm.isExecutableFile(atPath: contents.appendingPathComponent("MacOS/\(Self.executableName)").path)
            && fm.fileExists(atPath: contents.appendingPathComponent("Library/LaunchAgents/\(plistName)").path)
    }

    private var executablePath: String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/\(Self.executableName)").path
    }

    /// Registered and allowed: macOS runs it. Reads the live state (it can be switched in
    /// System Settings ▸ Login Items too).
    var isOn: Bool { service.status == .enabled }

    func refresh() {
        status = service.status
        agent = RecoveryAgentStatus.read(RecoveryPaths.standard.agentStatus)
        agentRunning = agent.map {
            HostProcess.isHost(pid: $0.pid, expectedPath: executablePath) && Date().timeIntervalSince($0.checkedAt) < 90
        } ?? false
    }

    func turnOn() {
        problem = nil
        guard isBundled else {
            problem = "This build doesn't include the helper. Build the app with Xcode from project.yml."
            return
        }
        do {
            try service.register()
        } catch {
            problem = "macOS didn't register the helper: \(error.localizedDescription)"
        }
        refresh()
        if status == .requiresApproval {
            problem = "Allow “\(Self.executableName)” in System Settings ▸ General ▸ Login Items."
        }
        onSwitched?()
    }

    func turnOff() {
        problem = nil
        do {
            try service.unregister()
        } catch {
            problem = "macOS didn't remove the helper: \(error.localizedDescription)"
        }
        refresh()
        onSwitched?()
    }

    func openLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }

    var summary: String {
        switch status {
        case .enabled:
            agentRunning ? "On · checking every 5 seconds" : "On · starting (or not running: see Login Items)"
        case .requiresApproval: "Waiting for your approval in Login Items"
        case .notRegistered: "Off"
        case .notFound: isBundled ? "Off" : "Not included in this build"
        @unknown default: "Unknown"
        }
    }
}

struct SkydiveRecoverySection: View {
    @ObservedObject var helper: RecoveryHelperService

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Circle().fill(helper.status == .enabled && helper.agentRunning ? Color.green : Color.secondary)
                        .frame(width: 8, height: 8)
                    Text("Recovery helper: \(helper.summary)")
                    Spacer()
                    switch helper.status {
                    case .enabled:
                        Button("Turn Off") { helper.turnOff() }
                    case .requiresApproval:
                        Button("Open Login Items") { helper.openLoginItems() }
                        Button("Turn Off") { helper.turnOff() }
                    default:
                        Button("Turn On") { helper.turnOn() }
                    }
                }
                Text("Keeps working if this app crashes or hangs. After about a minute without the app it puts back the screen brightness and microphone this app changed (brightness once the lid is open). It also ends a timed hold the app failed to end, or one that a safety rule should have stopped. It can't turn sleep back on, because that needs your password; it tells you instead. It runs as you, has no network access and accepts no commands.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let agent = helper.agent, helper.status == .enabled {
                    Text("Last check \(agent.checkedAt.formatted(date: .omitted, time: .standard)) · app \(agent.hostState)"
                         + (agent.lastAction.map { " · last action: \($0)" } ?? ""))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let problem = helper.problem {
                    Text(problem).font(.caption).foregroundStyle(.orange)
                }
            }
        } header: {
            Text("Automatic Recovery")
        }
        .task {
            while !Task.isCancelled {
                helper.refresh()
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }
}
