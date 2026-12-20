import Foundation
import UniformTypeIdentifiers

// Dropping files on the Remote Finder: an upload into the open, authorized
// Mac folder (the same grant, path checks and size limits as Upload Files).
// iOS lets the app read a dropped file only inside the load callback, so it is
// copied first into the transfer cache, then uploaded from the copy; the copies
// go when nothing in the batch can be retried, when Files is reset, or with
// the cache at the next launch. Plain files only (folders use Upload Folder);
// nothing is opened or run. Unit-tested on macOS (RemoteFileDropTests).

enum RemoteFileDropPolicy {
    static let maxItems = 50
    /// What may be copied onto this device for one drop.
    static let maxTotalBytes: Int64 = 4 << 30

    enum Refusal: Equatable, Sendable {
        case notAFolder, cannotUpload, nothing, tooMany(Int), tooLarge, unreadable

        var text: String {
            switch self {
            case .notAFolder: String(localized: "Open a folder on the Mac to drop files into it.")
            case .cannotUpload: String(localized: "This Mac lets you see files but not add them.")
            case .nothing: String(localized: "There was nothing to upload.")
            case .tooMany(let n): String(localized: "That's \(n) items. Drop at most \(RemoteFileDropPolicy.maxItems) at a time.")
            case .tooLarge: String(localized: "That's more than 4 GB. Use Upload Files for big files.")
            case .unreadable: String(localized: "Those files couldn't be read. Folders go through Upload Folder.")
            }
        }
    }

    static func refusal(location: RemoteFilesLocation, canUpload: Bool) -> Refusal? {
        guard case .folder = location else { return .notAFolder }
        return canUpload ? nil : .cannotUpload
    }

    static func refusal(count: Int, totalBytes: Int64) -> Refusal? {
        if count == 0 { return .nothing }
        if count > maxItems { return .tooMany(count) }
        if totalBytes > maxTotalBytes { return .tooLarge }
        return nil
    }

    static func stagingDirectory(batch: UUID) -> URL {
        RemoteTransferQueue.cacheDirectory.appendingPathComponent("drop-" + batch.uuidString, isDirectory: true)
    }

    /// Done, skipped or cancelled everywhere: no Retry will read the copies again.
    static func mayRemoveStaging(_ states: [RemoteTransferItem.State]) -> Bool {
        states.allSatisfy { $0 == .done || $0 == .skipped || $0 == .cancelled }
    }

    struct NotAFile: Error {}

    /// Copies one plain file into `dir` under a safe name no other drop has taken.
    static func stage(_ url: URL, suggestedName: String?, into dir: URL) throws -> URL {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw NotAFile() }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let raw = (suggestedName.map { ($0 as NSString).lastPathComponent }).flatMap { $0.isEmpty ? nil : $0 } ?? url.lastPathComponent
        var name = RemoteFilesModel.cleanName(raw.replacingOccurrences(of: "\\", with: "-"))
            ?? RemoteFilesModel.cleanName(String(raw.drop(while: { $0 == "." }))) ?? "Dropped File"
        if name.hasPrefix(".") { name = "Dropped File" }
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var target = dir.appendingPathComponent(name)
        var n = 2
        while FileManager.default.fileExists(atPath: target.path) {
            target = dir.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        guard target.deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL else { throw NotAFile() }
        try FileManager.default.copyItem(at: url, to: target)
        return target
    }
}

extension RemoteFilesModel {
    /// Files dropped on the Remote Finder: copied, then uploaded into the open folder.
    /// Returns false (and says why) when nothing will be uploaded.
    @discardableResult
    func dropFiles(_ providers: [NSItemProvider]) -> Bool {
        let canUpload = grant?.capabilities.contains("upload") ?? false
        if let refusal = RemoteFileDropPolicy.refusal(location: location, canUpload: canUpload) {
            show(.text(refusal.text))
            return false
        }
        guard case .folder(let root, let path) = location else { return false }
        if let refusal = RemoteFileDropPolicy.refusal(count: providers.count, totalBytes: 0) {
            show(.text(refusal.text))
            return false
        }
        let batch = UUID()
        let dir = RemoteFileDropPolicy.stagingDirectory(batch: batch)
        let group = DispatchGroup()
        let lock = NSLock()
        var staged: [URL] = []
        var bytes: Int64 = 0
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.data.identifier) {
            group.enter()
            let suggested = provider.suggestedName
            _ = provider.loadFileRepresentation(forTypeIdentifier: UTType.data.identifier) { url, _ in
                defer { group.leave() }
                guard let url else { return }
                let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
                lock.lock(); defer { lock.unlock() }
                // Readable only inside this callback: copy now, within the drop's limit.
                guard bytes + size <= RemoteFileDropPolicy.maxTotalBytes,
                      let copy = try? RemoteFileDropPolicy.stage(url, suggestedName: suggested, into: dir) else { return }
                bytes += size
                staged.append(copy)
            }
        }
        group.notify(queue: .main) { [weak self] in
            guard let self else { return }
            // The Mac or the grant may have gone while copying.
            guard !staged.isEmpty, case .folder(let r, let p) = self.location, r == root, p == path,
                  self.grant?.capabilities.contains("upload") == true else {
                try? FileManager.default.removeItem(at: dir)
                self.show(.text(staged.isEmpty ? RemoteFileDropPolicy.Refusal.unreadable.text
                                               : String(localized: "Nothing was uploaded: the folder or access changed.")))
                return
            }
            self.dropBatches.insert(batch)
            for url in staged { self.transfers.upload(url, root: root, path: path, batch: batch) }
            self.show(.text(String(localized: "Uploading \(staged.count) to the Mac…")))
        }
        return true
    }

    /// A transfer settled: a drop's copies go once nothing in its batch can be retried.
    func dropTransferSettled(_ item: RemoteTransferItem) {
        guard dropBatches.contains(item.batch) else { return }
        let states = transfers.items.filter { $0.batch == item.batch }.map(\.state)
        guard RemoteFileDropPolicy.mayRemoveStaging(states) else { return }
        dropBatches.remove(item.batch)
        try? FileManager.default.removeItem(at: RemoteFileDropPolicy.stagingDirectory(batch: item.batch))
    }

    /// Files was reset (disconnect, revocation): every drop copy goes.
    func removeDropStaging() {
        for batch in dropBatches { try? FileManager.default.removeItem(at: RemoteFileDropPolicy.stagingDirectory(batch: batch)) }
        dropBatches = []
    }
}
