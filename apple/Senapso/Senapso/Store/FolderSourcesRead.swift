import Foundation
import SwiftData
import os

/// Changes made in a folder show up in Senapso (grid part 1, Nov 28 2026; web twin:
/// `readFiles` in folders.js). After a folder is read, its Senapso files that changed since
/// the last read are read in full:
/// - A file edited outside Senapso updates its item, only the fields the file changed
///   (`FolderReader.fileEdits`). The change then syncs like any edit.
/// - A Senapso file whose item this Mac doesn't have adds it (`FolderReader.itemFromFile`),
///   its pictures left in the folder's media/ (cards draw them from there).
/// - A file Senapso wrote itself changes nothing. Only an item's main copy is read: a copy
///   in a later folder merges into it first (`mergeCopies`).
/// - On a folder's first read only new items are taken, never edits.
extension FolderSources {
    nonisolated struct ChangedRead: Sendable {
        var path: String
        var text: String
        var modified: Double
        var size: Int
    }

    func readChanged(_ id: UUID) {
        guard modelContainer != nil, let root = roots[id], let list = unread[id], !list.isEmpty else { return }
        if reading.contains(id) { folderLog.notice("files still being opened; will read again after"); readAgain.insert(id); return }
        // Only files that can change something are opened: edits to take, or items this
        // device doesn't have yet. On a folder's first read that skips almost every file.
        let have = haveIDs()
        let hold = !ItemCreator.mayCreate(in: modelContainer!)
        var skip: [String] = []
        var held = 0
        let paths = list.compactMap { path, takeEdits -> String? in
            guard let entry = indexes[id]?[path] else { skip.append(path); return nil }
            let had = have.contains(entry.id.lowercased())
            if !takeEdits, had { skip.append(path); return nil }
            // An item this device doesn't have yet waits while iCloud is still bringing the
            // library: the file stays unread, so it is read once the import ends.
            if !had, hold { held += 1; return nil }
            return path
        }
        if held > 0 { heldNewItems = true; folderLog.notice("new items held while iCloud imports: \(held)") }
        if !skip.isEmpty {
            var left = list
            for p in skip { left[p] = nil }
            unread[id] = left
            Self.saveUnread(id, left)
        }
        folderLog.notice("files to open: \(paths.count), skipped: \(skip.count)")
        guard !paths.isEmpty else { return }
        // A big outside change (thousands of files re-dated or moved at once) is taken a
        // batch at a time, saved after each, with the main thread let go in between, so the
        // app never freezes and a quit keeps what was read (Dec 3 2026: 8,179 files froze it).
        let batch = Array(paths.prefix(Self.readBatchSize))
        let more = paths.count > batch.count
        reading.insert(id)
        Task.detached(priority: .utility) {
            let scoped = root.startAccessingSecurityScopedResource()
            defer { if scoped { root.stopAccessingSecurityScopedResource() } }
            var reads: [ChangedRead] = []
            for path in batch {
                guard let r = FolderFiles.read(root.appendingPathComponent(path)) else { continue }
                reads.append(ChangedRead(path: path, text: r.text, modified: r.modified, size: r.size))
            }
            let done = reads
            await MainActor.run { self.finishChanged(id, root: root, done, asked: batch, more: more) }
        }
    }

    /// Changed files read and taken per pass (`readChanged`). 25 keeps each pass near
    /// 100 ms on the main thread: 100 a pass took ~450 ms on an iPhone, a visible stutter
    /// while a big catch-up ran (Dec 6 2026).
    nonisolated static let readBatchSize = 25

    private func finishChanged(_ id: UUID, root: URL, _ reads: [ChangedRead], asked: [String], more: Bool = false) {
        var more = more
        let began = ContinuousClock.now
        var counts = (edited: 0, added: 0)
        defer {
            Self.noteBatch(files: reads.count, counts, took: ContinuousClock.now - began, left: unread[id]?.count ?? 0)
            reading.remove(id)
            let again = readAgain.remove(id) != nil
            if again || more {
                // Let the main thread draw and take input before the next batch.
                Task { @MainActor in
                    await Task.yield()
                    self.readChanged(id)
                }
            }
        }
        guard let container = modelContainer else { return }
        let db = ModelContext(container)
        let (entities, paths) = context(id)
        let files = indexes[id] ?? [:]
        var list = unread[id] ?? [:]
        var log = written
        var edited = 0, added = 0
        var repair: [UUID] = []
        var held = Set<String>()
        let hold = !ItemCreator.mayCreate(in: container)
        // One fetch for the batch instead of one per file.
        let batchIDs = reads.compactMap { files[$0.path].flatMap { UUID(uuidString: $0.id) } }
        var have: [UUID: Item] = [:]
        if !batchIDs.isEmpty, let found = try? db.fetch(FetchDescriptor<Item>(predicate: #Predicate { batchIDs.contains($0.id) })) {
            for item in found { have[item.id] = item }
        }
        for read in reads {
            let takeEdits = list[read.path] == true
            guard let entry = files[read.path], FolderWriter.isLibraryID(entry.id),
                  let itemID = UUID(uuidString: entry.id) else {
                folderLog.notice("not an item: \(read.path, privacy: .public)"); continue
            }
            let fromCopy = takeFromCopy.remove("\(id.uuidString)|\(read.path)") != nil
            guard fromCopy || (copies(for: itemID).first.map { $0.folderID == id && relativePath($0, root: root) == read.path } ?? false) else {
                let m = copies(for: itemID).first
                folderLog.notice("not the main copy: \(read.path, privacy: .public); main is \(m.map { self.relativePath($0, root: root) ?? $0.fileURL.path } ?? "none", privacy: .public)")
                continue
            }
            let key = itemID.uuidString.lowercased()
            if let item = have[itemID] {
                if fileMissesPictures(item, from: read), isWritable(id) { repair.append(itemID) }
                let last = log[key]
                if let last, last.folderID == id, last.path == read.path, last.modified == read.modified, last.size == read.size {
                    folderLog.notice("Senapso's own write: \(read.path, privacy: .public)"); continue
                }
                guard takeEdits else { folderLog.notice("first read, edits not taken: \(read.path, privacy: .public)"); continue }
                let (wire, _) = Self.wire(item)
                if let fields = FolderReader.fileEdits(wire, text: read.text, path: read.path, entities: entities, paths: paths) {
                    var values = (FolderReader.plain(.object(fields)) as? [String: Any]) ?? [:]
                    values["id"] = key
                    guard let row = SyncWire.Row(values) else { continue }
                    SyncWire.apply(row, to: item, skipping: [])
                    if fields["images"] != nil { _ = SyncWire.applyImages(row, to: item) }
                    edited += 1
                    FolderNews.shared.note(itemID, .changed)   // "New · N" in the search tag row
                    folderLog.notice("read edit \(read.path, privacy: .public): \(fields.keys.joined(separator: ","), privacy: .public)")
                } else {
                    folderLog.notice("no change found: \(read.path, privacy: .public)")
                }
                // What the file holds is what Senapso has now: don't write it back.
                log[key] = Written(folderID: id, path: read.path, modified: read.modified, size: read.size, extra: nil)
            } else if hold {
                held.insert(read.path)   // stays unread: read again once iCloud's import ends
            } else if ItemCreator.holds(itemID, in: db) {
                // iCloud brought it since the batch's fetch: nothing to make.
                continue
            } else if let made = FolderReader.itemFromFile(read.text, path: read.path, entities: entities, modified: read.modified) {
                var values = (FolderReader.plain(.object(made.fields)) as? [String: Any]) ?? [:]
                values["id"] = made.id
                guard let row = SyncWire.Row(values) else { continue }
                // Its pictures stay in the folder's media/: cards draw them from there.
                // (`SyncWire.makeItem` inserts it; the checks above are `ItemCreator`'s.)
                let (newItem, _) = SyncWire.makeItem(from: row, in: db, queueClassify: true)
                have[itemID] = newItem
                log[key] = Written(folderID: id, path: read.path, modified: read.modified, size: read.size, extra: nil)
                added += 1
                // A file new since the last read (not a folder's first read) is news.
                if takeEdits { FolderNews.shared.note(itemID, .new) }
                folderLog.notice("read new item \(read.path, privacy: .public)")
            }
        }
        for path in asked where !held.contains(path) { list[path] = nil }
        if !held.isEmpty { heldNewItems = true }
        written = log
        if !repair.isEmpty {
            // Files that lost their picture links: this device has the pictures, so write them again.
            folderLog.notice("files missing their pictures, written again: \(repair.count, privacy: .public)")
            owe(repair)
            FolderWriteObserver.shared.poke()
        }
        if edited + added > 0 {
            do { try db.save() } catch {
                folderLog.error("could not save folder changes: \(error.localizedDescription, privacy: .public)")
                more = false // no retry loop: the files stay to read on the next folder read
                return // the files stay to read next time
            }
            if added > 0 { NotificationCenter.default.post(name: WebLibraryImporter.savesQueued, object: nil) }
        }
        unread[id] = list
        Self.saveUnread(id, list)
        counts = (edited, added)
        if added > 0 { haveStale = true; refreshPlain() }   // files read in: their plain cards become items
    }

    /// Whether a folder read waits to make items from files (Dec 14 2026). A device whose
    /// library is still arriving from iCloud (a fresh install, a new device, a big
    /// catch-up) would otherwise make an item from its file just before iCloud brings the
    /// same item: the iPad made 1,642 items that way and 897 ids got two rows, so the count
    /// passed 7,900. It waits while an iCloud import runs, and after launch until the first
    /// import ends (at most `firstImportWait` when none starts, e.g. iCloud is off).
    func holdNewItems() -> Bool {
        if !cloudImports.isEmpty { return true }
        if cloudSettled { return false }
        let waited = Date.now.timeIntervalSince(launchedAt)
        if waited >= Self.firstImportWait { cloudSettled = true; return false }
        if heldWait == nil {
            heldWait = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.firstImportWait - waited + 1))
                guard let self, !Task.isCancelled else { return }
                self.heldWait = nil
                self.readHeld()
            }
        }
        return true
    }

    nonisolated static let firstImportWait: TimeInterval = 60

    /// An iCloud import started or ended (`SeedData.watchCloudKitImports`). When the last
    /// one ends, files held back meanwhile are read: most are items iCloud brought by now,
    /// and the read skips those.
    func noteCloudImport(_ event: UUID, ended: Bool) {
        if ended { cloudImports.remove(event) } else { cloudImports.insert(event) }
        guard ended, cloudImports.isEmpty else { return }
        cloudSettled = true
        heldWait?.cancel()
        heldWait = nil
        readHeld()
    }

    private func readHeld() {
        guard heldNewItems, holdNewItems() == false else { return }
        heldNewItems = false
        for folder in folders { readChanged(folder.id) }
        ingestAll()
    }

    /// A file that lists no pictures while this device has some lost its picture links
    /// (Dec 6 2026): it can be written again. A device without an item's pictures takes
    /// nothing from here: cards draw the folder's cover files (`FolderCovers`).
    func fileMissesPictures(_ item: Item, from read: ChangedRead) -> Bool {
        guard !(item.images ?? []).isEmpty, let copy = FolderWriter.readCopy(read.text) else { return false }
        return (copy.header["images"]?.array ?? []).isEmpty
    }

    /// The last batch, in Application Support/folder-read-last.txt, so a read's speed can be
    /// checked on a device (like dedupe-last.txt).
    static func noteBatch(files: Int, _ c: (edited: Int, added: Int), took: Duration, left: Int) {
        guard let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let ms = Int(took.components.seconds * 1_000 + took.components.attoseconds / 1_000_000_000_000_000)
        let line = "\(ISO8601DateFormatter().string(from: .now)) files=\(files) edited=\(c.edited) added=\(c.added) main_ms=\(ms) left=\(left)\n"
        let url = dir.appendingPathComponent("folder-read-last.txt")
        if let h = try? FileHandle(forWritingTo: url), (try? h.seekToEnd()) ?? 0 < 200_000 {
            h.write(Data(line.utf8)); try? h.close()
        } else {
            try? line.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    /// Ids (lowercased) of every item this device holds.
    func haveIDs() -> Set<String> {
        guard let container = modelContainer else { return [] }
        return Self.libraryIDs(container)
    }

    /// The ids (lowercased) of every item the library holds. Safe off the main thread.
    nonisolated static func libraryIDs(_ container: ModelContainer) -> Set<String> {
        var d = FetchDescriptor<Item>()
        d.propertiesToFetch = [\.id]
        return Set(((try? ModelContext(container).fetch(d)) ?? []).map { $0.id.uuidString.lowercased() })
    }

    /// Writes items this Mac holds that no folder has into the new-saves folder (the check
    /// in Settings › Folders). Returns how many were written.
    @discardableResult
    func putBack(_ items: [Item]) -> Int {
        var wrote = 0
        for item in items where !holds(item.id) { if write(item) != nil { wrote += 1 } }
        return wrote
    }
}

/// The one way a new item is made from a file or an import (Dec 14 2026). iCloud and the
/// Senapso Library folder can both hold an item, and nothing in the store stops two rows
/// with one id (iCloud sync allows no unique fields): iPhone and iPad each made items from
/// their files just before iCloud brought the same items. So every maker asks here:
/// - nothing is made while iCloud is bringing the library (`FolderSources.holdNewItems`);
///   the caller keeps its file to read again when the import ends;
/// - nothing is made for an id a row already holds, saved or not.
/// Captures and shares make new ids and don't come here.
@MainActor
enum ItemCreator {
    /// Whether new items can be made from files now. A store that doesn't sync with
    /// iCloud (dev builds, tests, the scale check) has nothing to wait for.
    static func mayCreate(in container: ModelContainer) -> Bool {
        !syncsWithICloud(container) || !FolderSources.shared.holdNewItems()
    }

    static func syncsWithICloud(_ container: ModelContainer) -> Bool {
        syncsWithICloudForTests ?? container.configurations.contains { $0.cloudKitContainerIdentifier != nil }
    }

    /// Lets a test replay an iCloud-synced store with an in-memory one.
    static var syncsWithICloudForTests: Bool?

    /// Whether a row holds `id` (pending inserts count).
    static func holds(_ id: UUID, in context: ModelContext) -> Bool {
        var one = FetchDescriptor<Item>(predicate: #Predicate { $0.id == id })
        one.fetchLimit = 1
        return ((try? context.fetchCount(one)) ?? 0) > 0
    }

    /// Inserts the item `make` builds when new items can be made and no row holds `id`.
    /// Returns nil, inserting nothing, otherwise.
    @discardableResult
    static func insertIfNew(_ id: UUID, in context: ModelContext, make: () -> Item) -> Item? {
        guard mayCreate(in: context.container), !holds(id, in: context) else { return nil }
        let item = make()
        context.insert(item)
        return item
    }
}
