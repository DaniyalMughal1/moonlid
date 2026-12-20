import XCTest

/// Moonlid has no updater, no update feed and trusts no update key (MeowDisplay's,
/// OpenDisplay's or anyone's), so no upstream release can ever replace this fork.
/// Checks project.yml (the source of truth) and the Info.plists XcodeGen generates.
final class NoUpdateFeedTests: XCTestCase {
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .resolvingSymlinksInPath()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    /// MeowDisplay's and upstream OpenDisplay's update keys and feed hosts.
    private static let upstreamKeys = ["M9Je3RXE9GYGv7ZvVmJj2xK2FrpSR/rQvbuZFfYORcU=",
                                       "rYxlIePmwzi2bRo/qIsuY2TqTnQ34li2gQhJpGBiumw="]
    private static let upstreamFeeds = ["meowdisplay.app/appcast", "https://opendisplay.app/", "https://peetzweg.github.io/"]

    private func source(_ path: String) throws -> String {
        try String(contentsOf: Self.repoRoot.appendingPathComponent(path), encoding: .utf8)
    }

    func testNeitherMacAppLinksAnUpdater() throws {
        let spec = try source("project.yml")
        XCTAssertFalse(spec.contains("sparkle-project"), "no updater package")
        XCTAssertFalse(spec.contains("package: Sparkle"), "no target links an updater")
    }

    func testNoFeedKeyOrUpdaterSettingReachesEitherApp() throws {
        for path in ["project.yml", "Mac/Info.plist", "MacReceiver/Info.plist"] {
            let text = try source(path)
            for key in ["SUFeedURL", "SUPublicEDKey", "SUEnableAutomaticChecks", "SUAutomaticallyUpdate"] {
                XCTAssertFalse(text.contains(key), "\(path): \(key)")
            }
            for key in Self.upstreamKeys { XCTAssertFalse(text.contains(key), path) }
            for feed in Self.upstreamFeeds { XCTAssertFalse(text.contains(feed), "\(path): \(feed)") }
        }
    }
}
