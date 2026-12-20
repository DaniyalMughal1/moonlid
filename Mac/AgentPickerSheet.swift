// Moonlid (GPL-3.0): the agent picker as a Mac sheet, from Getting Started or
// Settings. It only shows what the agent host reports and runs the action the
// owner clicks. Opening it starts no agent or listener.

import AgentPickerCore
import AgentPickerUI
import SkydiveCore
import SwiftUI

struct AgentPickerSheet: View {
    @StateObject private var picker: AgentPickerHost
    private let onClose: () -> Void
    private let onOpenSystem: () -> Void

    init(host: SkydiveHost, mode: PickerFlow.Mode, onClose: @escaping () -> Void, onOpenSystem: @escaping () -> Void) {
        _picker = StateObject(wrappedValue: AgentPickerHost(host: host, mode: mode))
        self.onClose = onClose
        self.onOpenSystem = onOpenSystem
    }

    var body: some View {
        VStack(spacing: 0) {
            AgentPickerView(controller: picker.controller)
            if let note = picker.note {
                Divider()
                Text(note)
                    .font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .accessibilityIdentifier("agentPicker.note")
            }
            Divider()
            HStack {
                if picker.busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Done") { onClose() }.keyboardShortcut(.cancelAction)
            }
            .padding(12)
        }
        .frame(minWidth: 560, idealWidth: 620, minHeight: 560, idealHeight: 680)
        .onAppear {
            picker.close = onClose
            picker.navigate = { _ in
                onClose()
                onOpenSystem()
            }
            picker.appeared()
        }
        .onDisappear { picker.disappeared() }
        .sheet(item: $picker.sheet) { sheet in
            switch sheet {
            case .pairedTest(let profile):
                PairedShortcutTest(profile: profile, onFinish: { passed, windowKind in
                    picker.host.setTalkPairTested(passed, id: profile.id, windowKind: windowKind)
                    picker.sheet = nil
                    picker.refresh()
                }, micState: { picker.host.testMicState(profile) }, leftOpenNote: { picker.host.testLeftOpenNote(profile) })
            }
        }
    }
}
