import SwiftUI
import WatchConnectivity

// Moonlid for Apple Watch (optional): Lock, Wake and Look through the paired
// iPhone while it is reachable (WatchPolicy). The watch stores nothing: the Mac
// list and any still live in memory only, and no complication shows desktop content.

@main
struct MoonlidWatchApp: App {
    var body: some Scene {
        WindowGroup { WatchHome() }
    }
}

struct WatchMac: Identifiable, Equatable {
    let id: String
    let name: String
}

@MainActor
final class WatchLink: NSObject, ObservableObject {
    @Published private(set) var macs: [WatchMac] = []
    @Published var status: String?
    @Published private(set) var look = WatchLookState()
    @Published private(set) var busy = false

    func activate() {
        guard WCSession.isSupported() else { status = Self.unreachable; return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    static let unreachable = String(localized: "Can't reach your iPhone. Keep it nearby with Moonlid open, and turn on Allow Apple Watch in its Settings.")

    private func send(_ message: [String: Any], _ handle: @escaping @MainActor ([String: Any]) -> Void) {
        let session = WCSession.default
        // Only now, never queued: an unreachable iPhone is a failure the person sees.
        guard session.activationState == .activated, session.isReachable else { status = Self.unreachable; return }
        busy = true
        let done = Unchecked(value: handle)
        session.sendMessage(message, replyHandler: { reply in
            let box = Unchecked(value: reply)
            Task { @MainActor in
                self.busy = false
                done.value(box.value)
            }
        }, errorHandler: { _ in
            Task { @MainActor in
                self.busy = false
                self.status = Self.unreachable
            }
        })
    }

    func refreshMacs() {
        send(["list": true]) { reply in
            if let error = reply["error"] as? String { self.status = error; return }
            let rows = reply["macs"] as? [[String: String]] ?? []
            self.macs = rows.compactMap { row in
                guard let id = row["id"], let name = row["name"] else { return nil }
                return WatchMac(id: id, name: name)
            }
        }
    }

    func request(_ command: WatchCommand, peerID: String?) {
        send(WatchRequest(command: command, peerID: peerID).message) { reply in
            if let error = reply["error"] as? String {
                self.status = error
            } else if let jpeg = reply["still"] as? Data, let at = reply["capturedAt"] as? Double {
                self.look.received(WatchStill(jpeg: jpeg, capturedAt: Date(timeIntervalSince1970: at)), now: Date())
                self.status = nil
            } else {
                self.status = reply["ok"] as? String
            }
        }
    }

    func tick() { look.tick(now: Date()) }
    func inactive() { look.inactive() }
    fileprivate func clearedByPhone() { look.cleared() }
}

private struct Unchecked<Value>: @unchecked Sendable { let value: Value }

extension WatchLink: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
                             error: Error?) {
        Task { @MainActor in self.refreshMacs() }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard message["clear"] as? Bool == true else { return }
        Task { @MainActor in self.clearedByPhone() }
    }
}

struct WatchHome: View {
    @StateObject private var link = WatchLink()
    @Environment(\.scenePhase) private var scenePhase
    @State private var selected: String?
    @State private var confirmLock = false

    var body: some View {
        List {
            if link.macs.isEmpty {
                Button("Find My Macs") { link.refreshMacs() }
            } else {
                Picker("Mac", selection: $selected) {
                    Text("Choose").tag(String?.none)
                    ForEach(link.macs) { Text($0.name).tag(Optional($0.id)) }
                }
            }
            Button { confirmLock = true } label: { Label("Lock", systemImage: "lock.fill") }
                .disabled(link.busy)
            Button { link.request(.wake, peerID: selected) } label: { Label("Wake", systemImage: "sun.max.fill") }
                .disabled(link.busy || selected == nil)
            Button { link.request(.look, peerID: selected) } label: { Label("Look", systemImage: "eye") }
                .disabled(link.busy)
            if let still = link.look.still, let image = UIImage(data: still.jpeg) {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    VStack(alignment: .leading, spacing: 2) {
                        Image(uiImage: image).resizable().scaledToFit()
                        Text(still.capturedAt, style: .relative).font(.footnote).foregroundStyle(.secondary)
                    }
                    .onChange(of: context.date) { _ in link.tick() }
                }
            }
            if let status = link.status {
                Text(status).font(.footnote)
            }
        }
        .confirmationDialog("Lock the Mac?", isPresented: $confirmLock) {
            Button("Lock", role: .destructive) { link.request(.lock, peerID: selected) }
        }
        .onAppear { link.activate() }
        .onChange(of: scenePhase) { phase in if phase != .active { link.inactive() } }
    }
}
