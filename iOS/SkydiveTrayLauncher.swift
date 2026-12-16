// Skydive Remote (personal fork of MeowDisplay v2.2.0, GPL-3.0): the button
// that opens the Skydive tray over the stream. The tray is a half-height
// sheet, so the Mac's screen stays visible and usable above it.

import SkydiveTrayUI
import SwiftUI

struct SkydiveTrayLauncher: View {
    @ObservedObject var host: SkydivePhoneHost
    @ObservedObject var controlStore: ReceiverControlStore

    var body: some View {
        Group {
            if host.available {
                Button {
                    host.mic.refreshInputs()
                    host.trayShown = true
                } label: {
                    Label("Skydive", systemImage: "sparkles")
                        .labelStyle(.iconOnly)
                        .font(.title3)
                        .padding(10)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .accessibilityLabel("Open Skydive tray")
            }
        }
        .sheet(isPresented: $host.trayShown) {
            SkydiveTrayView(model: host.tray)
                .presentationDetents([.medium, .large])
                .presentationBackgroundInteraction(.enabled(upThrough: .medium))
                .presentationDragIndicator(.visible)
        }
        .onReceive(controlStore.$sessionInputState) { state in
            host.inputGrantChanged(state == .allowed)
        }
    }
}
