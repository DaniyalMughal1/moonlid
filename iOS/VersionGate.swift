import SwiftUI

// `AppStore` (the App Store identity + update link) lives in
// Shared/AppStore.swift so the Mac can reference the same link when it asks
// the phone to update. Every URL this gate opens goes through it, so no
// update screen can ever point at another app's listing.

// `PeerUpdateSignal` (what the connected Mac tells us about compatibility)
// lives with the receiver core in Shared/StreamReceiver.swift — the Mac app's
// receiver mode consumes the same signals.

// MARK: - Update gate (issue #132)

/// What the connected Mac says about compatibility, as one status. Moonlid has no
/// hosted update policy, so the Mac is the only source: `updateReceiver` (the Mac
/// refuses this build) blocks; `updateMac` (the Mac is too old) is a soft nag.
@MainActor
final class VersionGate: ObservableObject {
    struct Update: Identifiable, Equatable {
        let message: String
        let url: URL
        // Content-derived so re-applying the same signal (e.g. the phone
        // re-sends hello on rotation → Mac re-sends its reply) keeps a stable
        // identity and doesn't make `fullScreenCover(item:)` re-present.
        var id: String { url.absoluteString + "\n" + message }
    }

    enum Status: Equatable {
        case ok
        case recommended(Update)   // soft, dismissible nag
        case required(Update)      // hard floor — blocking, non-dismissible
    }

    @Published private(set) var status: Status = .ok

    /// Fold in what the connected Mac told us. `updateReceiver` is a hard gate
    /// (the Mac refuses this pairing); `updateMac` is a soft nag pointing at the
    /// Mac app download, since the fix is on the other device. Passing `nil`
    /// clears the peer signal (e.g. on disconnect).
    func applyPeer(_ signal: PeerUpdateSignal?) {
        switch signal {
        case let .updateReceiver(message, storeURL):
            // Re-resolved here too: whatever the Mac (or an older build of
            // it) sent, this screen only ever opens an allowed link.
            let url = AppStore.resolveReceiverUpdateURL(storeURL.absoluteString)
            status = .required(Update(message: message, url: url))
        case let .updateMac(message):
            status = .recommended(Update(message: message, url: macAppURL))
        case nil:
            status = .ok
        }
    }
}

// MARK: - Blocking update screen

/// Full-screen, non-dismissible gate shown when the install is below the force
/// floor. Modeled on `OnboardingView`; the only action is opening the App Store.
struct UpdateRequiredView: View {
    let update: VersionGate.Update

    var body: some View {
        VStack(spacing: 28) {
            Spacer()
            Image(systemName: "arrow.up.circle.fill")
                .font(.system(size: 64, weight: .light))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)

            VStack(spacing: 10) {
                Text("Update required")
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                Text(update.message)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                UIApplication.shared.open(update.url)
            } label: {
                // Until MeowDisplay has its own listing the link is the
                // project page, so only promise the App Store when it is one.
                Group {
                    if AppStore.isAppStoreLink(update.url) {
                        Label("Update on the App Store", systemImage: "arrow.down.circle")
                    } else {
                        Label("Get the Latest Version", systemImage: "arrow.down.circle")
                    }
                }
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)

            Spacer()
        }
        .padding(32)
        .interactiveDismissDisabled()   // belt-and-suspenders; no dismiss affordance anyway
    }
}
