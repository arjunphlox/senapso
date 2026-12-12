import Foundation
import SwiftData
import os

let folderLog = Logger(subsystem: "com.arjunphlox.Senapso", category: "folders")

/// An item in the sync API's field names (the shape `FolderWriter` turns into a file), and
/// the file operations for folder writes. Shared by the app (`FolderSources`) and the share
/// extension (`ExtensionFolderWrites`), so both write exactly the same file for an item.
enum FolderItemWire {
    static func orderedImages(_ item: Item) -> [ItemImage] {
        // A stable order (SwiftData keeps none), so the same item always writes the same file.
        (item.images ?? []).filter { SyncWire.webPath(of: $0) != nil || $0.data != nil }.sorted { a, b in
            if a.isPrimary != b.isPrimary { return a.isPrimary }
            let ka = SyncWire.webPath(of: a) ?? a.sourceURL ?? "", kb = SyncWire.webPath(of: b) ?? b.sourceURL ?? ""
            if ka != kb { return ka < kb }
            return (a.data?.count ?? 0) < (b.data?.count ?? 0)
        }
    }

    /// A picture's type from its first bytes.
    nonisolated static func contentType(of data: Data) -> String {
        let b = [UInt8](data.prefix(12))
        if b.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if b.starts(with: [0x47, 0x49, 0x46]) { return "image/gif" }
        if b.count >= 12, b[0...3] == [0x52, 0x49, 0x46, 0x46], b[8...11] == [0x57, 0x45, 0x42, 0x50] { return "image/webp" }
        if b.count >= 12, b[4...7] == [0x66, 0x74, 0x79, 0x70] { return b[8...11] == [0x61, 0x76, 0x69, 0x66] ? "image/avif" : "image/heic" }
        return "image/jpeg"
    }

    /// The item in the sync API's field names, as ordered JSON, plus local-only image extensions.
    static func wire(_ item: Item) -> (FolderWriter.Obj, [Int: String]) {
        typealias J = FolderWriter.JSON
        let v = SyncWire.values(of: item)
        var o = FolderWriter.Obj()
        o["id"] = .string(item.id.uuidString.lowercased())
        for f in SyncWire.allFields where !["tags", "images", "snippets", "metadata"].contains(f) { o[f] = J(any: v[f]) }
        o["metadata"] = item.metadataJSON.flatMap(FolderWriter.parse) ?? .null
        o["tags"] = .array(item.tags.map {
            .object(.init([("tag", .string($0.name)), ("category", .string($0.category)), ("weight", .number($0.weight)), ("source", .string($0.source))]))
        })
        var exts: [Int: String] = [:]
        o["images"] = .array(orderedImages(item).enumerated().map { i, image in
            var row = FolderWriter.Obj()
            if let path = SyncWire.webPath(of: image) { row["path"] = .string(path) }
            else if let data = image.data {
                exts[i] = contentType(of: data).split(separator: "/").last.map { $0 == "jpeg" ? "jpg" : String($0) } ?? "img"
            }
            row["source"] = .string(image.source)
            row["is_primary"] = .bool(image.isPrimary)
            row["role"] = .string(image.role)
            if let w = image.width { row["width"] = .number(Double(w)) }
            if let h = image.height { row["height"] = .number(Double(h)) }
            if let l = image.label { row["label"] = .string(l) }
            return .object(row)
        })
        o["snippets"] = J(any: v["snippets"])
        if case .array(let a)? = o["snippets"] {
            // Keep the web's key order (text, source, added_at).
            o["snippets"] = .array(a.map { s in .object(.init(["text", "source", "added_at"].compactMap { k in s[k].map { (k, $0) } })) })
        }
        // What the Apple apps read from the cover (folder file only, not the web copy).
        let palette = item.palette
        o["palette"] = palette.isEmpty ? .null : .array(palette.map { .string($0) })
        o["image_text"] = item.imageText.map { .string($0) } ?? .null
        o["look"] = item.lookPrint.map { .string($0) } ?? .null
        return (o, exts)
    }
}

/// File operations for folder writes, safe off the main thread.
nonisolated enum FolderFiles {
    struct Stat: Sendable { var modified: Double; var size: Int }
    struct Read: Sendable { var text: String; var modified: Double; var size: Int }

    static func stat(_ url: URL) -> Stat? {
        guard let v = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]) else { return nil }
        return Stat(modified: v.contentModificationDate?.timeIntervalSince1970 ?? 0, size: v.fileSize ?? 0)
    }

    static func read(_ url: URL) -> Read? {
        guard let data = try? Data(contentsOf: url), let s = stat(url) else { return nil }
        return Read(text: String(decoding: data, as: UTF8.self), modified: s.modified, size: s.size)
    }

    /// A write that has to wait: iCloud hasn't brought the file to this device yet. Writing
    /// over it now makes iCloud keep both files ("name 2.md" beside "name.md", Dec 2026), so
    /// Senapso asks iCloud for it and writes once it's here.
    struct NotDownloaded: LocalizedError {
        let name: String
        var errorDescription: String? { "Waiting for iCloud to download \(name)" }
    }

    enum Presence: Equatable { case missing, here, notDownloaded }

    /// Whether a file is on this device: missing, here, or in iCloud but not downloaded (an
    /// iPhone/iPad ".name.icloud" stand-in, or a Mac file with only its name and no contents).
    static func presence(_ url: URL) -> Presence {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            // A fresh URL: resource values are cached on the URL object.
            let fresh = URL(fileURLWithPath: url.path)
            if let v = try? fresh.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]),
               v.isUbiquitousItem == true, let state = v.ubiquitousItemDownloadingStatus, state != .current {
                return .notDownloaded
            }
            return .here
        }
        let stand = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).icloud")
        return fm.fileExists(atPath: stand.path) ? .notDownloaded : .missing
    }

    /// Makes a folder (and the ones above it) through a file coordinator, so iCloud Drive
    /// knows about it and never keeps a second "12 2" folder beside it.
    static func makeFolder(_ dir: URL) throws {
        guard !FileManager.default.fileExists(atPath: dir.path) else { return }
        var coordError: NSError?
        var mkError: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: dir, options: [], error: &coordError) { target in
            do { try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true) } catch { mkError = error }
        }
        if let e = coordError ?? mkError { throw e }
    }

    /// Every folder write goes through a file coordinator (Dec 12 2026), so iCloud Drive
    /// knows Senapso is writing and never keeps a second copy ("name 2.md"). A file iCloud
    /// hasn't downloaded yet is never written over: `NotDownloaded` (the write stays owed).
    @discardableResult
    static func write(_ data: Data, to url: URL) throws -> Stat {
        let here = presence(url)
        if here == .notDownloaded {
            try? FileManager.default.startDownloadingUbiquitousItem(at: url)
            throw NotDownloaded(name: url.lastPathComponent)
        }
        try makeFolder(url.deletingLastPathComponent())
        do {
            try coordinatedWrite(data, to: url)
        } catch {
            // A write can be refused (Code 513) while iCloud Drive is changing the file.
            guard here == .here else { throw error }
            folderLog.notice("coordinated write refused: \(url.lastPathComponent, privacy: .public) [\(iCloudState(url), privacy: .public)]: \(error.localizedDescription, privacy: .public)")
            // Dec 1 2026 on the Mac: replacing an existing file (a safe write puts a new
            // file over the old one) was refused while creating files still worked.
            // Try writing into the existing file itself, then a swap: new copy first,
            // old file removed, new copy given its name. Each step is logged, so the
            // Mac log shows which way works.
            do {
                try inPlaceWrite(data, to: url)
                folderLog.notice("wrote in place: \(url.lastPathComponent, privacy: .public)")
            } catch {
                try swapWrite(data, to: url)
                folderLog.notice("wrote by swap: \(url.lastPathComponent, privacy: .public)")
            }
        }
        return stat(url) ?? Stat(modified: Date().timeIntervalSince1970, size: data.count)
    }

    /// What iCloud Drive says about a file, for the log when a write is refused.
    static func iCloudState(_ url: URL) -> String {
        let keys: Set<URLResourceKey> = [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsUploadingKey,
                                         .ubiquitousItemIsDownloadingKey, .ubiquitousItemHasUnresolvedConflictsKey, .isWritableKey]
        guard let v = try? url.resourceValues(forKeys: keys) else { return "no info" }
        return "icloud \(v.isUbiquitousItem ?? false), status \(v.ubiquitousItemDownloadingStatus?.rawValue ?? "-"), uploading \(v.ubiquitousItemIsUploading ?? false), downloading \(v.ubiquitousItemIsDownloading ?? false), conflicts \(v.ubiquitousItemHasUnresolvedConflicts ?? false), writable \(v.isWritable ?? false)"
    }

    /// Overwrites the file's own bytes (no new file put over it), coordinated with iCloud.
    static func inPlaceWrite(_ data: Data, to url: URL) throws {
        var coordError: NSError?
        var writeError: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: [], error: &coordError) { target in
            do {
                let handle = try FileHandle(forWritingTo: target)
                defer { try? handle.close() }
                try handle.truncate(atOffset: 0)
                try handle.write(contentsOf: data)
                try handle.synchronize()
            } catch { writeError = error }
        }
        if let e = coordError ?? writeError {
            folderLog.notice("in-place write refused too: \(url.lastPathComponent, privacy: .public): \(e.localizedDescription, privacy: .public)")
            throw e
        }
    }

    /// Writes a new copy beside the file, removes the old file, then names the copy. If the
    /// old file can't be removed, the copy is removed and the old file stays as it was.
    static func swapWrite(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).senapso-new")
        try? fm.removeItem(at: temp)
        try data.write(to: temp, options: .withoutOverwriting)
        do {
            try fm.removeItem(at: url)
        } catch {
            try? fm.removeItem(at: temp)
            folderLog.notice("swap refused (old file can't be removed): \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            throw error
        }
        try fm.moveItem(at: temp, to: url)
    }

    /// A write coordinated with iCloud Drive (and anything else presenting the file).
    static func coordinatedWrite(_ data: Data, to url: URL) throws {
        var coordError: NSError?
        var writeError: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: .forReplacing, error: &coordError) { target in
            do { try data.write(to: target, options: .atomic) } catch { writeError = error }
        }
        if let e = coordError ?? writeError {
            folderLog.notice("write still refused: \(url.lastPathComponent, privacy: .public) [\(iCloudState(url), privacy: .public)]")
            throw e
        }
    }

    /// Moves a file inside one folder; an existing file at the destination gets a -2, -3… name.
    /// Coordinated, so iCloud Drive sees a move (not a delete plus a new file).
    static func move(_ from: URL, to: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: from.path) else { return }
        try makeFolder(to.deletingLastPathComponent())
        var dest = to
        var n = 2
        while presence(dest) != .missing {
            dest = to.deletingLastPathComponent().appendingPathComponent("\(to.deletingPathExtension().lastPathComponent)-\(n).\(to.pathExtension)")
            n += 1
        }
        var coordError: NSError?
        var moveError: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: from, options: .forMoving, writingItemAt: dest, options: .forReplacing,
                                                         error: &coordError) { a, b in
            do { try fm.moveItem(at: a, to: b) } catch { moveError = error }
        }
        if let e = coordError ?? moveError { throw e }
    }

    /// Removes .trash/<day> folders older than 30 days.
    static func clearTrash(root: URL, now: Date = .now) {
        let trash = root.appendingPathComponent(FolderWriter.trashDir, isDirectory: true)
        guard let days = try? FileManager.default.contentsOfDirectory(atPath: trash.path) else { return }
        for day in days where FolderWriter.trashExpired(day, now: now) {
            try? FileManager.default.removeItem(at: trash.appendingPathComponent(day))
        }
    }
}
