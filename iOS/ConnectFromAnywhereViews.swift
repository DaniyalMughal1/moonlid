import SwiftUI

/// Connect from Anywhere's offer, once per Mac, on a trusted connection to a
/// Mac that has a relay: during the first connection after pairing, or the
/// next connection to a Mac paired before. Turning it on asks the Mac, where
/// someone must allow it.
struct ConnectFromAnywhereOffer: View {
    let macName: String
    let onTurnOn: () -> Void
    let onNotNow: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "globe")
                    .font(.title2)
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Connect from anywhere?")
                        .font(.subheadline.weight(.semibold))
                    Text("Away from \(macName)'s network, Moonlid can reach it through your relay, which passes encrypted data it can't read. \(macName) asks you to allow it.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 10) {
                Spacer()
                Button("Not Now", action: onNotNow)
                    .buttonStyle(.bordered)
                Button("Turn On", action: onTurnOn)
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("relayOfferTurnOn")
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground).opacity(0.97),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .strokeBorder(Color.accentColor.opacity(0.3), lineWidth: 1))
        .shadow(color: .black.opacity(0.28), radius: 14, y: 4)
        .frame(maxWidth: 440)
        .accessibilityElement(children: .contain)
    }
}

/// Settings ▸ Connections: the connected Mac's Connect from Anywhere switch.
struct ConnectFromAnywhereSection: View {
    let peerID: String
    let macName: String
    @ObservedObject private var model = RelayReceiverEnrollment.shared

    var body: some View {
        let status = model.status(peerID: peerID)
        if status != .unavailable {
            Section {
                Toggle("Connect from Anywhere", isOn: Binding(
                    get: { status == .on || status == .waitingForMac },
                    set: { on in on ? model.turnOn(peerID: peerID) : model.turnOff(peerID: peerID) }))
                    .disabled(status == .waitingForMac)
                    .accessibilityIdentifier("connectFromAnywhere")
                SettingNote(note(status))
            } header: {
                Text("Away From This Mac's Network")
            }
        }
    }

    private func note(_ status: RelayReceiverEnrollment.Status) -> LocalizedStringKey {
        switch status {
        case .waitingForMac:
            return "Allow it on \(macName)."
        case .declined:
            return "\(macName) didn't allow it. Try again, then choose Allow on the Mac."
        case .on:
            return "When you're on another network, Moonlid connects through your relay. \(macName) must be awake, online and running Moonlid. Approval, control and App Lock work as they do nearby."
        case .off, .unavailable:
            return "Reach \(macName) from any network through your relay, with no VPN or address to set up. The relay can't read your screen or input."
        }
    }
}
