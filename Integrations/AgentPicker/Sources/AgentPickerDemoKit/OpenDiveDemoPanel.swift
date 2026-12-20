// Moonlid · Agent picker (GPL-3.0, see LICENSE at the repository root).
//
// OpenDive's offline demo, shared by the app's picker and agent-picker-demo:
// the real OpenDive adapter on the scripted fake engine, in its own registry
// and coordinator. No key (a placeholder), permission, network, microphone or
// screen capture is used, and nothing happens on the Mac.

import AgentPickerCore
import AgentPickerMac
import AgentPickerUI
import SkydiveCore
import SwiftUI

/// The OpenDive demo screen: its own fake world, OpenDive already set up with a placeholder key.
public struct OpenDiveDemoPanel: View {
    @StateObject private var sandbox = DemoWorld.openDiveSandbox()

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("OpenDive · offline demo").font(.title2.bold())
            Text("Simulated. No key, permission or network is used, and nothing happens on your Mac. Type a task on the phone, Send, then press Next Step to play the fake run.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            PhoneSimulator(world: sandbox)
        }
    }
}

extension DemoWorld {
    /// A separate world where OpenDive is already set up (all fake).
    package static func openDiveSandbox() -> DemoWorld {
        let world = DemoWorld()
        world.acceptSharing()
        world.addDemoKey()
        world.fakePermissionsGranted = true
        world.enableOpenDive()
        Task {
            await world.coordinator.refreshReadiness()
            await world.coordinator.start()
            _ = await world.select(.openDive)
        }
        return world
    }
}

package struct PhoneSimulator: View {
    @ObservedObject var world: DemoWorld

    package init(world: DemoWorld) { self.world = world }
    @State private var text = "Rename draft.txt to final.txt"

    package var body: some View {
        let phone = world.phone
        VStack(alignment: .leading, spacing: 12) {
            Text("Phone (simulated)").font(.headline)
            CompactAgentPicker(model: PhonePickerModel(phone),
                               onChoose: { id in Task { await world.handle(world.phone.select(id)) } },
                               onConfirmStopped: { Task { await world.handle(world.phone.confirmStopped()) } })
            if phone.sendsToAgent {
                TextField("Task", text: $text)
                HStack {
                    Button("Review") { world.draft.type(text, generation: phone.state?.generation ?? 0); world.changed() }
                    Button("Send to \(phone.selected?.descriptor.label ?? "Agent")") {
                        let command = world.draft.send(with: world.phone)
                        Task { await world.handle(command) }
                    }
                    .disabled(!world.draft.canSend)
                }
                if world.draft.stage == .reviewing {
                    Text("Review: \(world.draft.text)").font(.caption)
                }
            }
            if let state = phone.state {
                AgentTaskPanel(state: state, now: world.clock.now, showsStopNotice: false,
                               onApprove: { approve in Task { await world.handle(world.phone.respond(approve: approve)) } },
                               onStop: { Task { await world.handle(world.phone.stop()) } },
                               onConfirmStopped: { Task { await world.handle(world.phone.confirmStopped()) } })
            }
            if world.engine.isRunning {
                HStack {
                    Button("Next Step (simulated)") {
                        Task { await world.engine.step(); await world.settle() }
                        Task { await world.settle() }
                    }
                    Button("Let 16 s Pass") {
                        world.clock.advance(16)
                        world.openDive.expireApprovals()
                        Task { await world.settle() }
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding()
    }
}
