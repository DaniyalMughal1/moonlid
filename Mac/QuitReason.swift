import Foundation

/// Why this app is being asked to quit.
enum QuitReason {
    /// Apple Event quit reasons for a logout, restart or shutdown ('logo', 'rlgo', 'rrst', 'shut').
    static let systemEndingQuitReasons: Set<UInt32> = [0x6C6F_676F, 0x726C_676F, 0x7272_7374, 0x7368_7574]

    /// macOS itself is logging out, restarting or shutting down: the quit carries one of those
    /// reasons AND comes from loginwindow. Such a quit never waits for a prompt; any other quit
    /// event (one another app sends, with or without a reason) is an ordinary quit.
    static func isSystemEnding(quitReason: UInt32?, senderBundleID: String?) -> Bool {
        guard let quitReason, systemEndingQuitReasons.contains(quitReason) else { return false }
        return senderBundleID == "com.apple.loginwindow"
    }
}
