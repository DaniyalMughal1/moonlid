import Foundation
import Testing
@testable import SkydiveCore
@testable import SkydiveMac

/// The heartbeat is written only while the recovery helper is on. Off, one beat that reads
/// like a clean quit, so a helper switched on later leaves the running app alone.
@MainActor
struct HostHeartbeatWriterTests {
    private func writer() -> (HostHeartbeatWriter, URL) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("heartbeat-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("host-heartbeat.json")
        return (HostHeartbeatWriter(fileURL: url, sessionID: { nil }), url)
    }

    @Test func pausedItWritesOneCleanBeatThenNothingUntilStartedAgain() throws {
        let (writer, url) = writer()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        writer.pause()
        #expect(HeartbeatFile.read(url)?.cleanExit == true)
        try FileManager.default.removeItem(at: url)
        writer.pause()
        writer.beatNow()
        #expect(!FileManager.default.fileExists(atPath: url.path), "nothing more while paused")

        writer.start()
        #expect(HeartbeatFile.read(url)?.cleanExit == false)
        writer.pause()
        #expect(HeartbeatFile.read(url)?.cleanExit == true)
        writer.start()
        #expect(HeartbeatFile.read(url)?.cleanExit == false)
        writer.stopClean()
        #expect(HeartbeatFile.read(url)?.cleanExit == true)
    }
}
