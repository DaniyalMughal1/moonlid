import Network
import SwiftUI

/// Add Mac: the only place this device lists Macs it isn't paired with, and
/// only Macs whose owner has Pair New Device open. Nothing is chosen for you,
/// not even when one Mac is listed: you tap the name your Mac shows, then
/// both screens show a code and both of you confirm it.
struct AddMacView: View {
    @ObservedObject var receiver: StreamReceiver
    @ObservedObject var prompt: PairingPromptModel
    let onPairOverRemote: () -> Void
    @Environment(\.dismiss) private var dismiss

    init(receiver: StreamReceiver, onPairOverRemote: @escaping () -> Void) {
        self.receiver = receiver
        self.prompt = receiver.pairingPrompt
        self.onPairOverRemote = onPairOverRemote
    }

    var body: some View {
        let macs = receiver.macsOpenForPairing
        Form {
            Section {
                Label("On your Mac, open Moonlid ▸ Devices and click Pair New Device.", systemImage: "1.circle")
                Label("Choose the name your Mac shows, below.", systemImage: "2.circle")
                Label("Check that both screens show the same code, then confirm on both.", systemImage: "3.circle")
            }
            .font(.callout)
            Section("Macs Open for Pairing") {
                if macs.isEmpty {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Waiting for a Mac on this Wi-Fi to open Pair New Device…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
                ForEach(macs, id: \.endpoint) { result in
                    let name = receiver.pairingMacName(result)
                    HStack {
                        Text(verbatim: name)
                        Spacer()
                        Button("Pair") { receiver.pairWithMac(result) }
                            .buttonStyle(.borderedProminent)
                            .accessibilityLabel(Text("Pair with \(name)"))
                    }
                }
                if let status = prompt.status {
                    Text(status).font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section {
                Text("Or connect this device to the Mac with its cable: the Mac starts pairing, and you check the code here.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("Pair over Remote…", action: onPairOverRemote)
            }
        }
        .navigationTitle("Add Mac")
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
    }
}
