import Foundation
import SwiftData
import os


/// Folder writes (folder engine plan 4b, part 2; web twin: the writing half of `folders.js`).
/// Saves and edits write the item's v2 file, deletes move copies to `.trash/<day>/`, and
/// copies of one item in two folders merge into the main copy. `FolderWriteObserver`
/// calls in here when SwiftData history shows a change.
extension FolderSources {
    /// What Senapso last wrote for an item, so it can tell its own file from one changed
    /// outside Senapso (that one is merged, never overwritten).
    struct Written: Codable, Equatable {
        var folderID: UUID
        var path: String
        var modified: Double
        var size: Int
        /// Notes a merge brought in from outside Senapso (SwiftData doesn't hold them), kept
        /// on later writes.
        var extra: String?
    }

    private static var writtenURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FolderIndex", isDirectory: true)
            .appendingPathComponent("written.json")
    }
    private static var writtenCache: [String: Written]?
    var written: [String: Written] {
        get {
            if let c = Self.writtenCache { return c }
            let loaded = (try? Data(contentsOf: Self.writtenURL)).flatMap { try? JSONDecoder().decode([String: Written].self, from: $0) } ?? [:]
            Self.writtenCache = loaded
            return loaded
        }
        set {
            Self.writtenCache = newValue
            Self.saveWrittenSoon()
        }
    }

    /// The log is saved a moment after the last change, off the main thread. It used to be
    /// encoded and written in full (~8,000 entries) after every single file write, so a run
    /// of thousands of writes cost thousands of full saves on the main thread (Dec 2 2026:
    /// the iPhone stalled while rewriting the files the Mac's image pass changed).
    private static var writtenSave: Task<Void, Never>?
    private static func saveWrittenSoon() {
        writtenSave?.cancel()
        writtenSave = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let snapshot = writtenCache else { return }
            let url = writtenURL
            await Task.detached(priority: .utility) {
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                if let data = try? JSONEncoder().encode(snapshot) { try? data.write(to: url, options: .atomic) }
            }.value
        }
    }

    var canWrite: Bool { folders.contains { isWritable($0.id) } }

    /// Entities (people/places files) and used paths of one folder, from its index.
    func context(_ folderID: UUID) -> (entities: [FolderWriter.Entity], paths: Set<String>) {
        var entities: [FolderWriter.Entity] = []
        var paths = Set<String>()
        for (path, e) in indexes[folderID] ?? [:] {
            paths.insert(path.lowercased())
            if let ent = e.ent {
                entities.append(.init(id: e.id, name: ent.name.isEmpty ? e.id : ent.name, kind: ent.kind,
                                      aliases: ent.aliases, isPlace: path.hasPrefix("places/"), path: path))
            }
        }
        return (entities, paths)
    }

    private func noteIndexed(_ folderID: UUID, _ path: String, id: String, _ stat: FolderFiles.Stat, ent: FolderIndexEntry.EntityInfo? = nil) {
        var files = indexes[folderID] ?? [:]
        var entry = FolderIndexEntry(id: id, modified: stat.modified, size: stat.size)
        entry.ent = ent ?? files[path]?.ent
        files[path] = entry
        indexes[folderID] = files
        if changedDuringScan[folderID] != nil { changedDuringScan[folderID]?[path] = .some(entry) }
    }

    private func noteRemoved(_ folderID: UUID, _ path: String) {
        indexes[folderID]?[path] = nil
        if changedDuringScan[folderID] != nil { changedDuringScan[folderID]?[path] = .some(nil) }
    }

    /// The item's main copy: the oldest-added writable folder holding it, else the file
    /// Senapso last wrote for it (the index may not list a file written seconds ago).
    private func mainCopy(_ itemID: UUID) -> Location? {
        if let loc = copies(for: itemID).first(where: { isWritable($0.folderID) }) { return loc }
        guard let w = written[itemID.uuidString.lowercased()], isWritable(w.folderID), let root = roots[w.folderID],
              let folder = folders.first(where: { $0.id == w.folderID }) else { return nil }
        let url = root.appendingPathComponent(w.path)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return Location(folderID: w.folderID, name: folder.name, fileURL: url)
    }

    private func finishWrites(_ folderIDs: Set<UUID>) {
        if batchedFinish != nil { batchedFinish?.formUnion(folderIDs); return }
        for id in folderIDs {
            guard let i = folders.firstIndex(where: { $0.id == id }), let files = indexes[id] else { continue }
            folders[i].count = Self.countItems(files, found[id])
            Self.saveIndex(id, files)
        }
        persist()
        rebuildLookup()
    }

    /// Many writes in a row (catch-up, a burst of edits): save the index and rebuild the
    /// lookup once per batch, not once per file (per file it was O(n²) on 8k items).
    func beginWriteBatch() { if batchedFinish == nil { batchedFinish = [] } }

    func endWriteBatch() {
        guard let ids = batchedFinish else { return }
        batchedFinish = nil
        if !ids.isEmpty { finishWrites(ids) }
    }

    /// Writes one item to its main copy, or to the new-saves folder when no folder holds it.
    /// Returns the folder-relative path written (or already up to date), nil when nothing could be.
    // MARK: - Writes still owed (a folder refused them, or none could take them)

    private static let pendingKey = "senapso.folderWrites.pending"

    /// Items whose file still has to be written. A write that fails, or a change made while
    /// no folder can take writes, lands here and is tried again until it is a file, so a save
    /// never stays only in the library.
    var pendingWrites: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: Self.pendingKey) ?? []) }
        set {
            UserDefaults.standard.set(Array(newValue).sorted(), forKey: Self.pendingKey)
            refreshUnsaved(newValue)
            if newValue.isEmpty, lastWriteError != nil { lastWriteError = nil }
        }
    }

    private static let awaitingKey = "senapso.folderWrites.awaitingDownload"

    /// Owed writes whose file iCloud is still downloading (item id → the file). They aren't
    /// failures, so the "not saved" pill leaves them out; each round tries them once the file
    /// is here (`writePending`).
    var awaitingDownload: [String: String] {
        get { (UserDefaults.standard.dictionary(forKey: Self.awaitingKey) as? [String: String]) ?? [:] }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.awaitingKey)
            refreshUnsaved(pendingWrites)
        }
    }

    /// The pill's count: owed writes that really failed, not ones waiting for iCloud.
    func refreshUnsaved(_ owed: Set<String>) {
        let waiting = awaitingDownload
        let n = waiting.isEmpty ? owed.count : owed.filter { waiting[$0] == nil }.count
        if unsavedCount != n { unsavedCount = n }
    }

    /// The item's file isn't on this device yet: ask iCloud for it and keep the write owed,
    /// quietly. Writing now would make iCloud keep two files.
    func waitForDownload(_ itemID: UUID, _ url: URL) {
        try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        let key = itemID.uuidString.lowercased()
        var waiting = awaitingDownload
        if waiting[key] != url.path { waiting[key] = url.path; awaitingDownload = waiting }
        owe(itemID)
        folderLog.notice("write waits for iCloud to download \(url.lastPathComponent, privacy: .public)")
    }

    func owe(_ itemID: UUID) { owe([itemID]) }

    /// One read and one write of the list, however many items.
    func owe(_ itemIDs: [UUID]) {
        guard !itemIDs.isEmpty else { return }
        let p = pendingWrites
        let more = p.union(itemIDs.map { $0.uuidString.lowercased() })
        if more.count != p.count { pendingWrites = more }
    }

    /// Tries every owed write again, a few at a time so the app stays responsive. Stops at
    /// the first refusal (the folder needs picking again; the rest wait). Returns how many
    /// became files.
    @discardableResult
    func writePending(context: ModelContext) async -> Int {
        let owed = pendingWrites
        guard !owed.isEmpty, canWrite else { return 0 }
        var left = owed
        var done = 0
        var tried = 0
        var failedInARow = 0
        beginWriteBatch()
        defer { endWriteBatch() }
        let waiting = awaitingDownload
        for raw in owed.sorted() {
            // The folder is refusing everything right now: stop and try again next round.
            guard canWrite, failedInARow < 10 else { break }
            guard let id = UUID(uuidString: raw) else { left.remove(raw); continue }
            // Still downloading: not a failure, try again next round.
            if let path = waiting[raw] {
                if FolderFiles.presence(URL(fileURLWithPath: path)) == .notDownloaded { continue }
                var w = awaitingDownload; w[raw] = nil; awaitingDownload = w   // here now; a new wait notes itself again
            }
            var d = FetchDescriptor<Item>(predicate: #Predicate { $0.id == id })
            d.fetchLimit = 1
            guard let item = try? context.fetch(d).first else { left.remove(raw); continue }  // deleted since
            if write(item) != nil { left.remove(raw); done += 1; failedInARow = 0 } else { failedInARow += 1 }
            tried += 1
            if tried % 25 == 0 {
                endWriteBatch()
                beginWriteBatch()
                pendingWrites = left
                await Task.yield()
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        // A written item no longer waits.
        let still = awaitingDownload.filter { left.contains($0.key) }
        if still.count != awaitingDownload.count { awaitingDownload = still }
        pendingWrites = left
        folderLog.info("owed writes: \(done, privacy: .public) written, \(left.count, privacy: .public) still owed")
        return done
    }

    /// One-time catch-up (Dec 2 2026). From Dec 1 21:17 (Bangkok) the Mac's folder refused
    /// to replace existing files, and those failures were not kept, so about 5,500 files
    /// missed changes: the image pass (colours, palette, picture text) and ordinary edits.
    /// Every item the image pass has read, or changed since then, is owed one write. Writing
    /// an unchanged file is skipped, so only files that really missed something change.
    func oweCatchUpOnce(context: ModelContext) {
        #if os(macOS)  // only the Mac's folder refused; iPhone and iPad wrote fine
        // Second round (Dec 2 2026): the first one ran while only a test folder took writes,
        // and those writes landed there instead of in the library folder.
        let key = "senapso.folderWrites.catchUp.2026-12-02"
        guard !UserDefaults.standard.bool(forKey: key), canWrite else { return }
        let from = Date(timeIntervalSince1970: 1_796_133_600)  // 2026-12-01 14:00 UTC
        let descriptor = FetchDescriptor<Item>(predicate: #Predicate { $0.updatedAt > from || $0.imageInsightsVersion > 0 })
        let ids = ((try? context.fetch(descriptor)) ?? []).map { $0.id.uuidString.lowercased() }
        pendingWrites = pendingWrites.union(ids)
        UserDefaults.standard.set(true, forKey: key)
        folderLog.info("catch-up: \(ids.count, privacy: .public) items owed a write")
        #endif
    }

    @discardableResult
    func write(_ item: Item) -> String? {
        let main = mainCopy(item.id)
        // The item already lives in a folder that can't be written right now (refused, or
        // not reachable): keep the write owed for that folder. Writing it into another
        // folder would leave its real file behind and drop it from the owed list.
        if main == nil {
            let home = copies(for: item.id).map(\.folderID) + [origin[item.id.uuidString.lowercased()]].compactMap { $0 }
            if !home.isEmpty, !home.contains(where: isWritable) { owe(item.id); return nil }
        }
        let from = origin[item.id.uuidString.lowercased()].flatMap { isWritable($0) ? $0 : nil }
        guard let folderID = main?.folderID ?? from ?? savesFolderID.flatMap({ isWritable($0) ? $0 : nil }) ?? folders.first(where: { isWritable($0.id) })?.id,
              let root = roots[folderID] else { owe(item.id); return nil }
        let itemID = item.id.uuidString.lowercased()
        // Never write over a file iCloud hasn't downloaded yet (that is how "name 2.md"
        // copies were made): wait for it, quietly.
        if let main, FolderFiles.presence(main.fileURL) == .notDownloaded {
            waitForDownload(item.id, main.fileURL)
            return nil
        }
        var (entities, paths) = context(folderID)
        var existing: (path: String, copy: FolderWriter.Copy)?
        var current: FolderFiles.Read?
        if let main, let rel = relativePath(main, root: root) {
            current = FolderFiles.read(root.appendingPathComponent(rel))
            if let current, let copy = FolderWriter.readCopy(current.text) { existing = (rel, copy) }
        }
        let (wire, localExts) = Self.wire(item)
        let out = FolderWriter.itemFile(wire, entities: entities, paths: &paths, existing: existing, localExts: localExts)
        var text = out.text
        var extra: String?
        if let existing, let current {
            let last = written[itemID]
            let ours = last?.folderID == folderID && last?.path == existing.path && last?.modified == current.modified && last?.size == current.size
            if !ours {
                let mine = FolderWriter.Copy(header: out.header, body: out.body, modified: item.updatedAt.timeIntervalSince1970)
                var other = existing.copy
                other.modified = current.modified
                let merged = FolderWriter.merge(mine, other)
                text = FolderWriter.copyText(merged)
                let body = FolderWriter.trim(out.body)
                if merged.body != body {
                    extra = !body.isEmpty && merged.body.hasPrefix(body + "\n\n") ? String(merged.body.dropFirst(body.count + 2)) : merged.body
                }
            } else if let kept = last?.extra {
                extra = kept
                text = FolderWriter.copyText(.init(header: out.header, body: FolderWriter.mergeNotes(FolderWriter.trim(out.body), kept)))
            }
            if text == current.text {
                written[itemID] = Written(folderID: folderID, path: existing.path, modified: current.modified, size: current.size, extra: extra)
                return existing.path
            }
        }
        do {
            for e in out.entities where FolderFiles.presence(root.appendingPathComponent(e.path)) == .missing {
                let stat = try FolderFiles.write(Data(e.text.utf8), to: root.appendingPathComponent(e.path))
                noteIndexed(folderID, e.path, id: e.entity.id, stat, ent: .init(name: e.entity.name, kind: e.entity.kind, aliases: e.entity.aliases))
            }
            copyMedia(item, out.media, root: root)
            let stat = try FolderFiles.write(Data(text.utf8), to: root.appendingPathComponent(out.path))
            noteIndexed(folderID, out.path, id: itemID, stat)
            written[itemID] = Written(folderID: folderID, path: out.path, modified: stat.modified, size: stat.size, extra: extra)
            if writeRefused.contains(folderID) { writeRefused.remove(folderID) }
            finishWrites([folderID])
            folderLog.info("wrote \(out.path, privacy: .public) (\(existing == nil ? "new" : "update", privacy: .public))")
            return out.path
        } catch is FolderFiles.NotDownloaded {
            waitForDownload(item.id, root.appendingPathComponent(out.path))
            return nil
        } catch {
            folderLog.error("write failed \(itemID, privacy: .public): \(String(describing: error), privacy: .public)")
            owe(item.id)
            lastWriteError = Self.plainWords(error)
            let ns = error as NSError
            if ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteNoPermissionError, !writeRefused.contains(folderID),
               !Self.canCreateFiles(in: root) {
                writeRefused.insert(folderID)
                folderLog.error("folder refuses all writes: pick it again in Folders")
            }
            return nil
        }
    }

    // MARK: - Saves written by the share extension (`ExtensionFolderWrites`)

    /// Leaves the new-saves folder's bookmark where the iPhone/iPad share sheet can open it.
    func publishSavesTarget() {
        #if os(iOS)
        guard let id = savesFolderID.flatMap({ isWritable($0) ? $0 : nil }) ?? folders.first(where: { isWritable($0.id) })?.id,
              let root = roots[id], let folder = folders.first(where: { $0.id == id }) else {
            ExtensionFolderWrites.publish(nil)
            return
        }
        let scoped = root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }
        // A plain bookmark: on iPhone/iPad it carries the folder permission to the extension.
        guard let data = try? root.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) else {
            ExtensionFolderWrites.publish(nil)
            return
        }
        ExtensionFolderWrites.publish(.init(folderID: id, name: folder.name, bookmark: data))
        #endif
    }

    /// Takes the files the share extension wrote as Senapso's own, so a later write of the
    /// same item updates that file instead of making a second one.
    func adoptExtensionWrites() {
        let done = ExtensionFolderWrites.takeWritten()
        guard !done.isEmpty else { return }
        var w = written
        var touched = Set<UUID>()
        for entry in done where folders.contains(where: { $0.id == entry.folderID }) {
            w[entry.itemID] = Written(folderID: entry.folderID, path: entry.path, modified: entry.modified, size: entry.size, extra: nil)
            noteIndexed(entry.folderID, entry.path, id: entry.itemID, .init(modified: entry.modified, size: entry.size))
            touched.insert(entry.folderID)
        }
        written = w
        if !touched.isEmpty { finishWrites(touched) }
        folderLog.info("took \(done.count) share-sheet write(s)")
    }

    /// Adds Senapso's details at the top of a written note, keeping its text and its own
    /// details (web twin: writeNote in folders.js). Skipped when the file changed since it
    /// was read: the next read tries again.
    func writeNote(_ item: Item, folderID: UUID, path: String, extra: FolderWriter.Obj, text: String,
                   modified: Double, size: Int) -> Bool {
        guard isWritable(folderID), let root = roots[folderID] else { return false }
        let scoped = root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }
        let url = root.appendingPathComponent(path)
        guard let now = FolderFiles.stat(url), now.modified == modified, now.size == size else { return false }
        let itemID = item.id.uuidString.lowercased()
        var (entities, paths) = context(folderID)
        let (wire, localExts) = Self.wire(item)
        let out = FolderWriter.itemFile(wire, entities: entities, paths: &paths,
                                        existing: (path, FolderWriter.Copy(header: extra, body: text, modified: modified)), localExts: localExts)
        do {
            let stat = try FolderFiles.write(Data(out.text.utf8), to: url)
            noteIndexed(folderID, path, id: itemID, stat)
            written[itemID] = Written(folderID: folderID, path: path, modified: stat.modified, size: stat.size, extra: nil)
            if var seen = found[folderID], seen[path] != nil {
                seen[path]?.modified = stat.modified
                seen[path]?.size = stat.size
                found[folderID] = seen
            }
            finishWrites([folderID])
            folderLog.info("added details to note \(path, privacy: .public)")
            return true
        } catch {
            folderLog.error("could not add details to note \(path, privacy: .public): \(String(describing: error), privacy: .public)")
            return false
        }
    }

    /// Copies an item's images into media/: bytes this device holds, else the picture's
    /// own web address.
    private func copyMedia(_ item: Item, _ media: [FolderWriter.MediaCopy], root: URL) {
        guard !media.isEmpty else { return }
        let images = Self.orderedImages(item)
        for m in media {
            let dest = root.appendingPathComponent(m.file)
            // Already there, or in iCloud and not downloaded yet: never write a second copy ("1 2.jpg").
            if FolderFiles.presence(dest) != .missing { continue }
            if m.index < images.count, let data = images[m.index].data {
                _ = try? FolderFiles.write(data, to: dest)
            } else if !m.remote.isEmpty {
                guard m.remote.hasPrefix("http"), let url = URL(string: m.remote) else { continue }
                Task.detached(priority: .utility) {
                    guard let (data, response) = try? await URLSession.shared.data(from: url),
                          (response as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty,
                          FolderFiles.presence(dest) == .missing else { return }
                    _ = try? FolderFiles.write(data, to: dest)
                }
            }
        }
    }

    /// Deleted in Senapso: every copy goes to its own folder's .trash/<day>/, with its images.
    func trash(itemID: UUID) {
        let id = itemID.uuidString.lowercased()
        var touched = Set<UUID>()
        var locs = copies(for: itemID).filter { isWritable($0.folderID) }
        if locs.isEmpty, let main = mainCopy(itemID) { locs = [main] }
        if locs.isEmpty { folderLog.info("delete \(id, privacy: .public): no copy in a writable folder") }
        for loc in locs {
            guard let root = roots[loc.folderID], let rel = relativePath(loc, root: root) else { continue }
            let file = root.appendingPathComponent(rel)
            let copy = FolderFiles.read(file).flatMap { FolderWriter.readCopy($0.text) }
            var media = copy.map { Self.mediaFiles(of: $0, at: rel) } ?? []
            // A PDF or video item: deleting it in Senapso deletes its file too (to .trash, like its pictures).
            if let own = copy?.header["meta"]?["file"]?.string, Self.isOwnFile(own) { media.append(own) }
            do {
                try FolderFiles.move(file, to: root.appendingPathComponent(FolderWriter.trashPath(rel)))
                for m in media { try? FolderFiles.move(root.appendingPathComponent(m), to: root.appendingPathComponent(FolderWriter.trashPath(m))) }
                noteRemoved(loc.folderID, rel)
                for m in media { noteRemoved(loc.folderID, m) }
                touched.insert(loc.folderID)
                folderLog.info("moved \(rel, privacy: .public) to .trash")
            } catch {
                folderLog.error("move to .trash failed \(rel, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
        var w = written; w[id] = nil; written = w
        if !touched.isEmpty { finishWrites(touched) }
    }

    /// Copies that changed in `changedIn` merge into the main copy (oldest-added folder). A
    /// change to the main copy itself pulls nothing in, so a Senapso edit is never undone
    /// by an older copy elsewhere. Reads and writes run off the main thread.
    func mergeCopies(_ ids: Set<String>, changedIn: UUID) {
        var jobs: [(id: String, mainFolder: UUID, files: [URL], mainRel: String, changedRel: String?)] = []
        for id in ids {
            let locs = (lookup[id] ?? []).filter { !$0.found && isWritable($0.folderID) }
            guard locs.count > 1, locs[0].folderID != changedIn, let changedLoc = locs.first(where: { $0.folderID == changedIn }),
                  let mainRoot = roots[locs[0].folderID], let rel = relativePath(locs[0], root: mainRoot) else { continue }
            let changedRel = roots[changedIn].flatMap { relativePath(changedLoc, root: $0) }
            jobs.append((id, locs[0].folderID, locs.map(\.fileURL), rel, changedRel))
        }
        folderLog.notice("copies changed: \(ids.count), to merge into a main file: \(jobs.count)")
        guard !jobs.isEmpty else { return }
        let work = jobs
        Task.detached(priority: .utility) {
            var results: [(UUID, String, String, FolderFiles.Stat)] = []
            var failed: [String] = []
            for job in work {
                guard let first = FolderFiles.read(job.files[0]), var acc = FolderWriter.readCopy(first.text) else {
                    folderLog.notice("could not open main file \(job.mainRel, privacy: .public)"); continue
                }
                acc.modified = first.modified
                for url in job.files.dropFirst() {
                    guard let r = FolderFiles.read(url), var copy = FolderWriter.readCopy(r.text) else { continue }
                    copy.modified = r.modified
                    acc = FolderWriter.merge(acc, copy)
                }
                let text = FolderWriter.copyText(acc)
                if text == first.text { continue }
                do {
                    let stat = try FolderFiles.write(Data(text.utf8), to: job.files[0])
                    results.append((job.mainFolder, job.mainRel, job.id, stat))
                    folderLog.notice("merged copies into \(job.mainRel, privacy: .public)")
                } catch {
                    folderLog.error("could not merge copies into \(job.mainRel, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    if let rel = job.changedRel { failed.append(rel) }
                }
            }
            if !failed.isEmpty {
                // The edit stays: Senapso takes it straight from the copy that changed.
                let paths = failed
                await MainActor.run {
                    for rel in paths {
                        self.takeFromCopy.insert("\(changedIn.uuidString)|\(rel)")
                        self.unread[changedIn, default: [:]][rel] = true
                    }
                    Self.saveUnread(changedIn, self.unread[changedIn] ?? [:])
                    self.readChanged(changedIn)
                }
            }
            guard !results.isEmpty else { return }
            let done = results
            await MainActor.run {
                for (folder, rel, id, stat) in done {
                    self.noteIndexed(folder, rel, id: id, stat)
                    // The main copy now holds the other copy's edits: Senapso takes them in too.
                    self.unread[folder, default: [:]][rel] = true
                }
                self.finishWrites(Set(done.map(\.0)))
                for folder in Set(done.map(\.0)) { Self.saveUnread(folder, self.unread[folder] ?? [:]); self.readChanged(folder) }
            }
        }
    }

    /// iCloud clash copies in one folder: "name 2.md" beside "name.md", both holding the same
    /// item (iCloud keeps both when a file is written before it has downloaded, or on two
    /// devices at once). The copy's edits merge into the plain file (tags and links combine,
    /// the newer value wins, both notes kept), then the copy moves to .trash/<day>/, where it
    /// stays 30 days. Editing never deletes anything. Both files must be on this device;
    /// otherwise iCloud is asked for them and the next read tries again.
    func mergeClashCopies(_ folderID: UUID) {
        guard isWritable(folderID), !clashMerging.contains(folderID), let root = roots[folderID],
              let files = indexes[folderID] else { return }
        var jobs: [(id: String, main: String, copy: String)] = []
        for (path, entry) in files where FolderWriter.isLibraryID(entry.id) {
            guard let plain = FolderShow.plainName(path), files[plain]?.id == entry.id else { continue }
            jobs.append((entry.id, plain, path))
        }
        guard !jobs.isEmpty else { return }
        clashMerging.insert(folderID)
        folderLog.notice("iCloud copies to merge: \(jobs.count, privacy: .public)")
        let work = jobs
        Task.detached(priority: .utility) {
            var done: [(id: String, main: String, copy: String, stat: FolderFiles.Stat?)] = []
            for job in work {
                let mainURL = root.appendingPathComponent(job.main), copyURL = root.appendingPathComponent(job.copy)
                let waiting = [mainURL, copyURL].filter { FolderFiles.presence($0) != .here }
                guard waiting.isEmpty else {
                    for url in waiting { try? FileManager.default.startDownloadingUbiquitousItem(at: url) }
                    continue
                }
                guard let m = FolderFiles.read(mainURL), var main = FolderWriter.readCopy(m.text),
                      let c = FolderFiles.read(copyURL), var copy = FolderWriter.readCopy(c.text) else {
                    folderLog.notice("could not open iCloud copy pair \(job.copy, privacy: .public)"); continue
                }
                main.modified = m.modified
                copy.modified = c.modified
                let text = FolderWriter.copyText(FolderWriter.merge(main, copy))
                do {
                    var stat: FolderFiles.Stat?
                    if text != m.text { stat = try FolderFiles.write(Data(text.utf8), to: mainURL) }
                    try FolderFiles.move(copyURL, to: root.appendingPathComponent(FolderWriter.trashPath(job.copy)))
                    done.append((job.id, job.main, job.copy, stat))
                    folderLog.notice("merged iCloud copy \(job.copy, privacy: .public) into \(job.main, privacy: .public), copy to .trash")
                } catch {
                    folderLog.error("could not merge iCloud copy \(job.copy, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
            }
            let merged = done
            await MainActor.run {
                self.clashMerging.remove(folderID)
                guard !merged.isEmpty else { return }
                var log = self.written
                for d in merged {
                    self.noteRemoved(folderID, d.copy)
                    if let stat = d.stat {
                        self.noteIndexed(folderID, d.main, id: d.id, stat)
                        // The plain file now holds the copy's edits: Senapso takes them in too.
                        self.unread[folderID, default: [:]][d.main] = true
                    }
                    // Senapso's last write went to the copy: the plain file is the item's file now.
                    if log[d.id]?.folderID == folderID, log[d.id]?.path == d.copy { log[d.id] = nil }
                }
                self.written = log
                self.finishWrites([folderID])
                Self.saveUnread(folderID, self.unread[folderID] ?? [:])
                self.readChanged(folderID)
            }
        }
    }

    func relativePath(_ loc: Location, root: URL) -> String? {
        let base = root.standardizedFileURL.path
        let full = loc.fileURL.standardizedFileURL.path
        return full.hasPrefix(base + "/") ? String(full.dropFirst(base.count + 1)) : nil
    }

    /// Folder-relative media files a copy's images point at (media/… only).
    /// A `meta.file` path that stays inside the folder and names a PDF or video.
    nonisolated static func isOwnFile(_ path: String) -> Bool {
        !path.hasPrefix("/") && !path.split(separator: "/").contains("..") && FolderIngest.fileType(path) != nil
    }

    nonisolated static func mediaFiles(of copy: FolderWriter.Copy, at rel: String) -> [String] {
        var out: [String] = []
        for img in copy.header["images"]?.array ?? [] {
            guard let file = img["file"]?.string else { continue }
            var parts = rel.split(separator: "/").dropLast().map(String.init)
            for seg in file.split(separator: "/") {
                if seg == ".." { if !parts.isEmpty { parts.removeLast() } } else if seg != "." { parts.append(String(seg)) }
            }
            if parts.first == "media" { out.append(parts.joined(separator: "/")) }
        }
        return out
    }

    // MARK: - Item → wire (shared with the share extension: `FolderItemWire`)

    private static func orderedImages(_ item: Item) -> [ItemImage] { FolderItemWire.orderedImages(item) }

    static func wire(_ item: Item) -> (FolderWriter.Obj, [Int: String]) { FolderItemWire.wire(item) }
}

// MARK: - PDF and video items' own files (detail view, `FileItemViewer`)

extension FolderSources {
    /// A PDF or video item's own file, opened for reading while the detail view shows it.
    nonisolated final class FileAccess: @unchecked Sendable {
        let url: URL
        private let root: URL
        private var scoped: Bool
        init(root: URL, url: URL) {
            self.root = root
            self.url = url
            scoped = root.startAccessingSecurityScopedResource()
        }
        func stop() {
            if scoped { root.stopAccessingSecurityScopedResource() }
            scoped = false
        }
        deinit { stop() }
    }

    /// Where an item's `meta.file` is: in the folders holding its Senapso file first, then any
    /// added folder. nil when no folder holds it (moved away, or no access).
    func fileAccess(for item: Item) -> FileAccess? {
        guard let rel = FolderIngest.metaFile(item.metadataJSON), Self.isOwnFile(rel) else { return nil }
        let near = copies(for: item.id).map(\.folderID)
        let order = near + folders.sorted { $0.addedAt < $1.addedAt }.map(\.id).filter { !near.contains($0) }
        let fm = FileManager.default
        for id in order {
            guard let root = roots[id] else { continue }
            let access = FileAccess(root: root, url: root.appending(path: rel, directoryHint: .notDirectory))
            let stand = access.url.deletingLastPathComponent().appending(path: ".\(access.url.lastPathComponent).icloud", directoryHint: .notDirectory)
            if fm.fileExists(atPath: access.url.path) || fm.fileExists(atPath: stand.path) { return access }
            access.stop()
        }
        return nil
    }

    /// Waits (off the main thread) until iCloud has the file on this device. false when it can't be read.
    nonisolated static func waitForDownload(_ url: URL) -> Bool {
        try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        var ok = false
        var error: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { real in
            ok = FileManager.default.isReadableFile(atPath: real.path)
        }
        return ok && error == nil
    }
}
