// Moonlid · Agent picker demo (GPL-3.0, see LICENSE at the repository root).
//
// `agent-picker-demo --window`: the first-run picker beside a simulated
// phone. Everything is fake and offline: the OpenDive engine plays a script
// one step at a time when you press Next Step.

import AgentPickerCore
import AgentPickerDemoKit
import AgentPickerMac
import AgentPickerUI
import AppKit
import SkydiveCore
import SwiftUI

struct DemoRootView: View {
    @ObservedObject var world: DemoWorld
    @StateObject private var holder = ControllerHolder()

    var body: some View {
        HStack(spacing: 0) {
            if let controller = holder.controller {
                AgentPickerView(controller: controller) {
                    OpenDiveDemoPanel()
                }
                .frame(minWidth: 320, idealWidth: 520)
            }
            Divider()
            PhoneSimulator(world: world)
                .frame(width: 340)
        }
        .onAppear { holder.make(world) }
        .onReceive(world.$revision) { _ in holder.controller?.update(world.inputs()) }
    }
}

@MainActor
final class ControllerHolder: ObservableObject {
    @Published var controller: AgentPickerController?

    func make(_ world: DemoWorld) {
        guard controller == nil else { return }
        let controller = AgentPickerController(
            mode: .onboarding, inputs: world.inputs(), store: world.store,
            actions: .init(select: { await world.select($0) },
                           perform: { [weak self] action in
                               world.perform(action)
                               if action == .tryOpenDiveDemo { self?.controller?.show(.openDiveDemo) }
                           },
                           finish: { world.perform(.refresh) }))
        self.controller = controller
    }
}

enum DemoWindow {
    @MainActor
    static func run() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let world = DemoWorld()
        Task {
            await world.coordinator.refreshReadiness()
            await world.coordinator.preselect(world.registry.initialChoice(remembered: nil, readiness: world.coordinator.readiness))
            world.changed()
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Moonlid Agent Picker · Offline Demo"
        window.contentView = NSHostingView(rootView: DemoRootView(world: world))
        window.center()
        window.makeKeyAndOrderFront(nil)
        app.activate()
        app.run()
    }
}
