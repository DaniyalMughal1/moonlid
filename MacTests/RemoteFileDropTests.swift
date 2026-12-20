import XCTest

/// Dropping files on the Remote Finder: an upload into the open, authorized
/// Mac folder. The dropped files are copied while iOS allows reading them,
/// only plain files, bounded, and the copies go when the batch is settled.
final class RemoteFileDropTests: XCTestCase {
    func testOnlyAnOpenFolderTheGrantLetsYouUploadInto() {
        let folder = RemoteFilesLocation.folder(root: "home", path: ["Documents"])
        XCTAssertNil(RemoteFileDropPolicy.refusal(location: folder, canUpload: true))
        XCTAssertEqual(RemoteFileDropPolicy.refusal(location: folder, canUpload: false), .cannotUpload)
        XCTAssertEqual(RemoteFileDropPolicy.refusal(location: .locations, canUpload: true), .notAFolder)
    }

    func testDropsAreBounded() {
        XCTAssertEqual(RemoteFileDropPolicy.refusal(count: 0, totalBytes: 0), .nothing)
        XCTAssertNil(RemoteFileDropPolicy.refusal(count: 1, totalBytes: 10))
        XCTAssertEqual(RemoteFileDropPolicy.refusal(count: RemoteFileDropPolicy.maxItems + 1, totalBytes: 10),
                       .tooMany(RemoteFileDropPolicy.maxItems + 1))
        XCTAssertEqual(RemoteFileDropPolicy.refusal(count: 2, totalBytes: RemoteFileDropPolicy.maxTotalBytes + 1), .tooLarge)
    }

    func testStagingLivesInTheTransferCache() {
        let batch = UUID()
        let dir = RemoteFileDropPolicy.stagingDirectory(batch: batch)
        XCTAssertEqual(dir.deletingLastPathComponent().standardizedFileURL, RemoteTransferQueue.cacheDirectory.standardizedFileURL,
                       "stale copies go with the cache at the next launch")
        XCTAssertTrue(dir.lastPathComponent.hasPrefix("drop-"))
    }

    func testCopiesGoOnlyWhenNothingCanBeRetried() {
        XCTAssertTrue(RemoteFileDropPolicy.mayRemoveStaging([.done, .cancelled, .skipped]))
        XCTAssertFalse(RemoteFileDropPolicy.mayRemoveStaging([.done, .failed("io")]), "Retry reads the copy again")
        XCTAssertFalse(RemoteFileDropPolicy.mayRemoveStaging([.done, .running]))
        XCTAssertFalse(RemoteFileDropPolicy.mayRemoveStaging([.waiting]))
        XCTAssertTrue(RemoteFileDropPolicy.mayRemoveStaging([]))
    }

    func testStagingCopiesPlainFilesWithSafeUniqueNames() throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("drop-src-\(UUID().uuidString)", isDirectory: true)
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("drop-dst-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: source); try? FileManager.default.removeItem(at: staging) }
        let file = source.appendingPathComponent("notes.txt")
        try Data("hello".utf8).write(to: file)

        let first = try RemoteFileDropPolicy.stage(file, suggestedName: "notes.txt", into: staging)
        let second = try RemoteFileDropPolicy.stage(file, suggestedName: "notes.txt", into: staging)
        XCTAssertEqual(first.lastPathComponent, "notes.txt")
        XCTAssertEqual(second.lastPathComponent, "notes 2.txt", "two drops of one name both arrive")
        XCTAssertEqual(try Data(contentsOf: second), Data("hello".utf8))

        let sneaky = try RemoteFileDropPolicy.stage(file, suggestedName: "../../etc/passwd", into: staging)
        XCTAssertEqual(sneaky.deletingLastPathComponent().standardizedFileURL, staging.standardizedFileURL, "never outside staging")
        XCTAssertFalse(sneaky.lastPathComponent.contains("/"))
        let hidden = try RemoteFileDropPolicy.stage(file, suggestedName: ".profile", into: staging)
        XCTAssertFalse(hidden.lastPathComponent.hasPrefix("."))

        XCTAssertThrowsError(try RemoteFileDropPolicy.stage(source, suggestedName: "folder", into: staging), "folders use Upload Folder")
        let link = source.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try RemoteFileDropPolicy.stage(link, suggestedName: "link.txt", into: staging), "links aren't followed")
    }
}
