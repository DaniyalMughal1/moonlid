import AppIntents
import Foundation

// Sleep Mac from Siri or Shortcuts (SiriSleepMacPolicy). The intent only names a
// paired Mac and opens Moonlid; the app does the rest in the open.

struct PairedMacEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Paired Mac"
    static let defaultQuery = PairedMacQuery()

    let id: String
    let name: String

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

/// Only Macs paired with this iPhone, by their pin; never anything seen nearby.
struct PairedMacQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [PairedMacEntity] {
        await Self.paired().filter { identifiers.contains($0.id) }
    }

    func suggestedEntities() async throws -> [PairedMacEntity] {
        await Self.paired()
    }

    @MainActor
    private static func paired() -> [PairedMacEntity] {
        PairedMacList.rows(pinned: TrustStore.shared.pinnedPeers()).map { PairedMacEntity(id: $0.peerID, name: $0.name) }
    }
}

struct SleepMacIntent: AppIntent {
    static let title: LocalizedStringResource = "Sleep Mac"
    static let description = IntentDescription(
        "Opens Moonlid to put a paired Mac to sleep. Moonlid asks for Face ID, Touch ID or your passcode, then for the usual confirmation. The Mac must allow it.")
    /// Never in the background: Moonlid opens and asks.
    static let openAppWhenRun = true

    @Parameter(title: "Mac", requestValueDialog: "Which Mac?")
    var mac: PairedMacEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        SiriSleepMacInbox.shared.receive(SiriSleepRequest(peerID: mac.id, name: mac.name, madeAt: Date()))
        return .result()
    }
}

struct MoonlidShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: SleepMacIntent(),
                    phrases: ["Sleep my Mac with \(.applicationName)", "Put my Mac to sleep with \(.applicationName)"])
    }
}

/// The one request from Siri or Shortcuts waiting for the app to look at it. A new
/// one replaces the last; the app takes it at once and it's never kept.
@MainActor
final class SiriSleepMacInbox: ObservableObject {
    static let shared = SiriSleepMacInbox()
    @Published private(set) var pending: SiriSleepRequest?

    func receive(_ request: SiriSleepRequest) { pending = request }

    func take() -> SiriSleepRequest? {
        defer { pending = nil }
        return pending
    }
}
