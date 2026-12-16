import SwiftUI

/// "Pair New Device": the one way this Mac becomes visible to a device it
/// isn't paired with. A short window with a countdown and Cancel; the label
/// shown here is the only name the device sees.
struct PairNewDeviceRows: View {
    @ObservedObject var controller: SenderController

    var body: some View {
        switch controller.localPairingPhase {
        case .off:
            Text("Until you click Pair New Device, nobody on this network can see this Mac in Moonlid.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button("Pair New Device") { controller.openLocalPairing() }
        case .available:
            VStack(alignment: .leading, spacing: 6) {
                Text("On your iPhone, open Moonlid, tap Add Mac and choose:")
                    .font(.callout)
                if let label = controller.localPairingLabel {
                    Text(verbatim: label)
                        .font(.title2.weight(.semibold).monospaced())
                        .textSelection(.enabled)
                        .accessibilityIdentifier("pairNewDevice.label")
                }
                if let expiry = controller.localPairingWindow.expiry {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text("Closes in \(Self.countdown(until: expiry, now: context.date))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Button("Cancel") { controller.closeLocalPairing() }
        case .inProgress, .awaitingConfirmation:
            Text("Pairing… Check that both screens show the same code, then confirm on both.")
                .font(.callout)
            Button("Cancel") { controller.closeLocalPairing() }
        }
    }

    static func countdown(until expiry: Date, now: Date) -> String {
        let remaining = max(0, Int(expiry.timeIntervalSince(now).rounded(.up)))
        return String(format: "%d:%02d", remaining / 60, remaining % 60)
    }
}
