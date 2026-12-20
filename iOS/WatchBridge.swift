import AVFoundation
import CoreImage
import SwiftUI
import UIKit
import WatchConnectivity

// The iPhone side of the Apple Watch companion (WatchPolicy). Off by default:
// WatchConnectivity isn't even activated until Allow Apple Watch is turned on.
// Requests are answered only while the watch reaches this iPhone (sendMessage,
// never queued transfers), each one checked like the app's own buttons. Look
// sends one small JPEG of the frame on screen, nothing else, and nothing is logged.

@MainActor
final class WatchBridge: NSObject, ObservableObject {
    static let shared = WatchBridge()

    /// What the app supplies: its current state and the same actions as its buttons.
    struct Hooks {
        var inputs: @MainActor () -> WatchPolicy.Inputs
        var lockMac: @MainActor () -> Void
        var wake: @MainActor (String) -> Void
        var still: @MainActor () -> WatchStill?
        var pairedMacs: @MainActor () -> [(id: String, name: String)]
    }

    var hooks: Hooks?
    private var seenNonces: [String: Date] = [:]
    private var activated = false

    var enabled: Bool { UserDefaults.standard.bool(forKey: WatchPolicy.enabledKey) }

    func updateActivation() {
        guard enabled, !activated, WCSession.isSupported() else { return }
        activated = true
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    /// Lock, a Mac switch, the session ending or Look turned off: the watch forgets its still now.
    func clearWatchStill() {
        guard activated, WCSession.default.activationState == .activated, WCSession.default.isReachable else { return }
        WCSession.default.sendMessage(["clear": true], replyHandler: nil, errorHandler: nil)
    }

    func handle(_ message: [String: Any]) -> [String: Any] {
        guard enabled, let hooks else { return ["error": WatchPolicy.Refusal.notEnabled.text] }
        if message["list"] as? Bool == true {
            return ["macs": hooks.pairedMacs().map { ["id": $0.id, "name": $0.name] }]
        }
        guard let request = WatchRequest(message: message) else {
            return ["error": WatchPolicy.Refusal.unavailable.text]
        }
        let now = Date()
        seenNonces = seenNonces.filter { now.timeIntervalSince($0.value) < WatchPolicy.freshness * 3 }
        var inputs = hooks.inputs()
        inputs.seenNonces = Set(seenNonces.keys)
        let decision = WatchPolicy.decide(request, now: now, inputs: inputs)
        seenNonces[request.nonce] = now
        switch decision {
        case .lockMac:
            hooks.lockMac()
            return ["ok": String(localized: "Lock sent. Your iPhone shows the Mac's answer.")]
        case .wake(let peerID):
            hooks.wake(peerID)
            return ["ok": String(localized: "Waking and connecting from your iPhone…")]
        case .look:
            guard let still = hooks.still() else { return ["error": WatchPolicy.Refusal.unavailable.text] }
            return ["still": still.jpeg, "capturedAt": still.capturedAt.timeIntervalSince1970]
        case .refuse(let refusal):
            return ["error": refusal.text]
        }
    }

    /// One small JPEG of the frame on screen (iOS 17.4+), or nil.
    static func still(from layer: AVSampleBufferDisplayLayer) -> WatchStill? {
        guard #available(iOS 17.4, *), let buffer = layer.sampleBufferRenderer.displayedPixelBuffer() else { return nil }
        let image = CIImage(cvPixelBuffer: buffer)
        let target = WatchPolicy.stillSize(source: image.extent.size)
        guard target.width > 0 else { return nil }
        let scaled = image.transformed(by: CGAffineTransform(scaleX: target.width / image.extent.width,
                                                             y: target.height / image.extent.height))
        guard let cg = CIContext(options: [.cacheIntermediates: false]).createCGImage(scaled, from: scaled.extent) else { return nil }
        let picture = UIImage(cgImage: cg)
        for quality in [0.6, 0.45, 0.3, 0.2] {
            if let data = picture.jpegData(compressionQuality: quality), data.count <= WatchPolicy.stillMaxBytes {
                return WatchStill(jpeg: data, capturedAt: Date())
            }
        }
        return nil
    }
}

/// WatchConnectivity's values aren't Sendable; they only cross to the main actor and back.
private struct Unchecked<Value>: @unchecked Sendable { let value: Value }

extension WatchBridge: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
                             error: Error?) {}
    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}
    nonisolated func sessionDidDeactivate(_ session: WCSession) { session.activate() }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any],
                             replyHandler: @escaping ([String: Any]) -> Void) {
        let box = Unchecked(value: (message, replyHandler))
        Task { @MainActor in
            let reply = WatchBridge.shared.handle(box.value.0)
            box.value.1(reply)
        }
    }
}

/// Settings: off by default, each part separately.
struct WatchSettingsSection: View {
    @AppStorage(WatchPolicy.enabledKey) private var enabled = false
    @AppStorage(WatchPolicy.previewKey) private var preview = false

    var body: some View {
        if WCSession.isSupported() {
            Section {
                Toggle("Allow Apple Watch", isOn: $enabled)
                    .onChange(of: enabled) { on in
                        if on { WatchBridge.shared.updateActivation() } else { preview = false; WatchBridge.shared.clearWatchStill() }
                    }
                    .accessibilityIdentifier("watchEnabledToggle")
                    .settingsAnchor("appleWatch")
                Toggle("Allow Look Previews", isOn: $preview)
                    .disabled(!enabled)
                    .onChange(of: preview) { if !$0 { WatchBridge.shared.clearWatchStill() } }
                    .accessibilityIdentifier("watchPreviewToggle")
            } header: {
                Text("Apple Watch")
            } footer: {
                Text("Moonlid on Apple Watch can lock or wake a paired Mac through this iPhone while it's nearby, with the same checks as the buttons here. Look shows one small picture of the Mac's screen, only while it's open on this iPhone; the watch keeps it in memory for 30 seconds at most. Nothing waits to run later.")
            }
        }
    }
}
