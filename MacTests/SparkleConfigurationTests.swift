import XCTest

/// Pins the Sparkle configuration both Mac apps ship with: Moonlid has no
/// feed and trusts no update key (MeowDisplay's or anyone's), keeps signed-feed
/// enforcement, and forces no automatic checks or installs. Checks
/// project.yml (the source of truth) and the Info.plists XcodeGen generates
/// from it (what actually lands in the app bundles).
final class SparkleConfigurationTests: XCTestCase {
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .resolvingSymlinksInPath()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    /// MeowDisplay's update key: a Moonlid build must never accept an update signed with it.
    private static let meowDisplayPublicEDKey = "M9Je3RXE9GYGv7ZvVmJj2xK2FrpSR/rQvbuZFfYORcU="

    private struct MacApp {
        let target: String
        let infoPlist: String
        /// nil: no feed at all.
        let feedURL: String?
        /// Skydive Remote: the fork's app turns automatic checks off outright.
        let automaticChecksOff: Bool
    }

    /// Moonlid: neither Mac app has a feed or starts its updater, so no
    /// MeowDisplay (or other) release can replace it.
    private static let apps = [
        MacApp(target: "OpenSidecarMac", infoPlist: "Mac/Info.plist",
               feedURL: nil, automaticChecksOff: true),
        MacApp(target: "OpenSidecarMacReceiver", infoPlist: "MacReceiver/Info.plist",
               feedURL: nil, automaticChecksOff: true),
    ]

    /// Upstream OpenDisplay's feed hosts and public key: trusting either
    /// would let upstream's releases update MeowDisplay installs.
    private static let upstreamPublicEDKey = "rYxlIePmwzi2bRo/qIsuY2TqTnQ34li2gQhJpGBiumw="
    private static let upstreamFeedHosts = ["opendisplay.app", "peetzweg.github.io"]

    func testProjectConfiguresEachMacAppsOwnFeedAndKey() throws {
        for app in Self.apps {
            let info = try Self.infoProperties(ofTarget: app.target)
            XCTAssertEqual(info["SUFeedURL"], app.feedURL, app.target)
            XCTAssertNil(info["SUPublicEDKey"], app.target)
            XCTAssertEqual(info["SUVerifyUpdateBeforeExtraction"], "true", app.target)
            XCTAssertEqual(info["SURequireSignedFeed"], "true", app.target)
        }
    }

    /// With SUEnableAutomaticChecks unset Sparkle asks before it starts
    /// checking in the background; setting it either way skips that prompt.
    /// Automatic installation stays the user's opt-in too. Skydive Remote's
    /// app sets it to false: there is nothing to check.
    func testProjectLeavesAutomaticChecksAndInstallsToTheUser() throws {
        for app in Self.apps {
            let info = try Self.infoProperties(ofTarget: app.target)
            XCTAssertEqual(info["SUEnableAutomaticChecks"], app.automaticChecksOff ? "false" : nil, app.target)
            XCTAssertNil(info["SUAutomaticallyUpdate"], app.target)
        }
    }

    func testGeneratedInfoPlistsCarryTheSparkleConfiguration() throws {
        for app in Self.apps {
            let url = Self.repoRoot.appendingPathComponent(app.infoPlist)
            let data = try Data(contentsOf: url)
            let plist = try XCTUnwrap(
                PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            XCTAssertEqual(plist["SUFeedURL"] as? String, app.feedURL, app.infoPlist)
            XCTAssertNil(plist["SUPublicEDKey"], app.infoPlist)
            XCTAssertEqual(plist["SUVerifyUpdateBeforeExtraction"] as? Bool, true, app.infoPlist)
            XCTAssertEqual(plist["SURequireSignedFeed"] as? Bool, true, app.infoPlist)
            XCTAssertEqual(plist["SUEnableAutomaticChecks"] as? Bool, app.automaticChecksOff ? false : nil, app.infoPlist)
            XCTAssertNil(plist["SUAutomaticallyUpdate"], app.infoPlist)
        }
    }

    func testNothingPointsAtUpstreamOpenDisplayUpdates() throws {
        var sources = [try String(contentsOf: Self.repoRoot.appendingPathComponent("project.yml"),
                                  encoding: .utf8)]
        for app in Self.apps {
            sources.append(try String(contentsOf: Self.repoRoot.appendingPathComponent(app.infoPlist),
                                      encoding: .utf8))
        }
        for source in sources {
            XCTAssertFalse(source.contains(Self.upstreamPublicEDKey))
            XCTAssertFalse(source.contains(Self.meowDisplayPublicEDKey))
            XCTAssertFalse(source.contains("meowdisplay.app/appcast"))
            for host in Self.upstreamFeedHosts {
                XCTAssertFalse(source.contains("https://\(host)/"), host)
            }
        }
    }

    /// `key: value` pairs directly under a target's `info.properties`.
    private static func infoProperties(ofTarget name: String) throws -> [String: String] {
        let spec = try String(contentsOf: repoRoot.appendingPathComponent("project.yml"), encoding: .utf8)
        let lines = spec.components(separatedBy: "\n")
        let targets = try XCTUnwrap(lines.firstIndex(of: "targets:"))
        let start = try XCTUnwrap(lines[targets...].firstIndex(of: "  \(name):"), "\(name) not found")
        let properties = try XCTUnwrap(
            lines[start...].firstIndex(of: "      properties:"), "\(name) has no info properties")
        var result: [String: String] = [:]
        for line in lines[(properties + 1)...] {
            let content = line.trimmingCharacters(in: .whitespaces)
            if content.isEmpty || content.hasPrefix("#") { continue }
            // The block ends at the first key indented less than a property.
            guard line.prefix(while: { $0 == " " }).count >= 8 else { break }
            guard let colon = content.firstIndex(of: ":") else { continue }
            let key = String(content[..<colon])
            let value = content[content.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            result[key] = value
        }
        return result
    }
}
