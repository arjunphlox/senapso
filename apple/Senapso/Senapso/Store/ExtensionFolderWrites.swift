import Foundation
import SwiftData
import os

/// Saves made outside the app (the iPhone/iPad share sheet) write their own file into the
/// folder that takes new saves, so the save reaches the folder (and iCloud Drive, and every
/// other device reading that folder) without the app opening first.
///
/// - The app leaves the new-saves folder's bookmark in the App Group (`publish`). iPhone and
///   iPad bookmarks carry the folder permission with them, so the extension can open it.
/// - The extension writes the item's file with the same `FolderWriter` the app uses, and
///   notes what it wrote in the App Group (`write`).
/// - The app takes those notes into its own record (`FolderSources.adoptExtensionWrites`),
///   so it treats the file as its own and never makes a second copy.
enum ExtensionFolderWrites {
    static let groupID = AppIdentity.appGroup
    private static let targetKey = "senapso.extensionWrites.target"

    /// The folder that takes new saves, as the extension needs it.
    struct Target: Codable, Equatable, Sendable {
        var folderID: UUID
        var name: String
        var bookmark: Data
    }

    /// One file the extension wrote.
    struct Written: Codable, Equatable, Sendable {
        var itemID: String
        var folderID: UUID
        var path: String
        var modified: Double
        var size: Int
    }

    // MARK: - App side

    static func publish(_ target: Target?) {
        let defaults = UserDefaults(suiteName: groupID)
        if let target, let data = try? JSONEncoder().encode(target) {
            defaults?.set(data, forKey: targetKey)
        } else {
            defaults?.removeObject(forKey: targetKey)
        }
    }

    /// Files the extension wrote since the last call (the log is cleared).
    static func takeWritten() -> [Written] {
        guard let url = logURL, let data = try? Data(contentsOf: url) else { return [] }
        try? FileManager.default.removeItem(at: url)
        return (try? JSONDecoder().decode([Written].self, from: data)) ?? []
    }

    // MARK: - Extension side

    static var target: Target? {
        guard let data = UserDefaults(suiteName: groupID)?.data(forKey: targetKey) else { return nil }
        return try? JSONDecoder().decode(Target.self, from: data)
    }

    enum Outcome: Equatable { case written(String), noFolder, failed(String) }

    /// Writes (or rewrites) the item's file in the new-saves folder.
    @discardableResult
    static func write(_ item: Item) -> Outcome {
        guard let target else { return .noFolder }
        var stale = false
        guard let root = try? URL(resolvingBookmarkData: target.bookmark, options: [], relativeTo: nil,
                                  bookmarkDataIsStale: &stale) else { return .failed("Folder not reachable") }
        let scoped = root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }
        let itemID = item.id.uuidString.lowercased()
        var log = readLog()

        // A second write of the same item (note or tags added) keeps its file.
        var existing: (path: String, copy: FolderWriter.Copy)?
        if let earlier = log.last(where: { $0.itemID == itemID && $0.folderID == target.folderID }) {
            // Keep its path even when the file can't be read back yet (iCloud still has it).
            let copy = FolderFiles.read(root.appendingPathComponent(earlier.path)).flatMap { FolderWriter.readCopy($0.text) }
            existing = (earlier.path, copy ?? FolderWriter.Copy(header: FolderWriter.Obj(), body: "", modified: 0))
        }
        let (wire, localExts) = FolderItemWire.wire(item)
        var paths = Set<String>()
        var out = FolderWriter.itemFile(wire, entities: [], paths: &paths, existing: existing, localExts: localExts)
        // The app's index isn't here: step past names already taken on disk.
        var tries = 0
        while existing == nil, tries < 50, FolderFiles.presence(root.appendingPathComponent(out.path)) != .missing {
            paths.insert(out.path.lowercased())
            out = FolderWriter.itemFile(wire, entities: [], paths: &paths, existing: nil, localExts: localExts)
            tries += 1
        }
        do {
            for e in out.entities where FolderFiles.presence(root.appendingPathComponent(e.path)) == .missing {
                _ = try put(Data(e.text.utf8), at: root.appendingPathComponent(e.path))
            }
            let images = FolderItemWire.orderedImages(item)
            for m in out.media where m.index < images.count {
                let dest = root.appendingPathComponent(m.file)
                guard FolderFiles.presence(dest) == .missing, let data = images[m.index].data else { continue }
                _ = try? put(data, at: dest)
            }
            let stat = try put(Data(out.text.utf8), at: root.appendingPathComponent(out.path))
            note(&log, itemID, target.folderID, out.path, stat)
            return .written(out.path)
        } catch {
            folderLog.error("share sheet write failed \(out.path, privacy: .public): \(String(describing: error), privacy: .public)")
            // A refused write can still leave the file behind: keep its path, so the next
            // write (or the app) updates it instead of making a second copy.
            let url = root.appendingPathComponent(out.path)
            if let stat = FolderFiles.stat(url), FileManager.default.fileExists(atPath: url.path) {
                note(&log, itemID, target.folderID, out.path, stat)
            }
            return .failed(error.localizedDescription)
        }
    }

    private static func note(_ log: inout [Written], _ itemID: String, _ folderID: UUID, _ path: String, _ stat: FolderFiles.Stat) {
        log.removeAll { $0.itemID == itemID }
        log.append(Written(itemID: itemID, folderID: folderID, path: path, modified: stat.modified, size: stat.size))
        saveLog(log)
    }

    /// Every write from the extension goes through a file coordinator, so iCloud Drive is
    /// told about the new file and uploads it (a plain write from an extension can sit on
    /// the phone unseen).
    private static func put(_ data: Data, at url: URL) throws -> FolderFiles.Stat {
        // Never over a file iCloud hasn't downloaded: iCloud would keep both ("name 2.md").
        // The app writes the item once the file is here.
        if FolderFiles.presence(url) == .notDownloaded {
            try? FileManager.default.startDownloadingUbiquitousItem(at: url)
            throw FolderFiles.NotDownloaded(name: url.lastPathComponent)
        }
        let dir = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: dir.path) {
            var coordError: NSError?
            var mkError: Error?
            NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: dir, options: [], error: &coordError) { target in
                do { try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true) } catch { mkError = error }
            }
            if let e = coordError ?? mkError { throw e }
        }
        try FolderFiles.coordinatedWrite(data, to: url)
        return FolderFiles.stat(url) ?? FolderFiles.Stat(modified: Date().timeIntervalSince1970, size: data.count)
    }

    // MARK: - Log (App Group)

    private static var logURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID)?
            .appendingPathComponent("ExtensionWrites.json")
    }

    private static func readLog() -> [Written] {
        guard let url = logURL, let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([Written].self, from: data)) ?? []
    }

    private static func saveLog(_ log: [Written]) {
        guard let url = logURL, let data = try? JSONEncoder().encode(log) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
