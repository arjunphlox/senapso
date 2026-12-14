import Foundation
import SwiftData
import os

/// Folder ingest (folder engine plan 4b, part 3; web twin: `ingestFolder` in folders.js).
/// A folder added with "Also its other files" turns every link in its Markdown, text, CSV,
/// bookmark and link files into an item, kept up to date as the files change:
/// - A link the library already holds isn't added twice. The source files stay in the
///   folder but don't show in Senapso.
/// - A new link becomes a plain link (no AI, no page read on this path) with the same id
///   on every device, so the web and the Mac never make it twice. The background pass sorts it.
/// - A link that leaves a file keeps its item: nothing is lost.
/// - A link the file listed before whose item was deleted in Senapso stays deleted.
/// Senapso never writes or moves the person's own files; new items are written as Senapso
/// files by `FolderWriteObserver` into the folder they came from (`origin`), with their pictures.
extension FolderSources {
    /// One changed file, read and parsed off the main thread.
    nonisolated struct IngestRead: Sendable {
        var path: String
        var modified: Double
        var size: Int
        var links: [FolderIngest.Link]
        /// A Markdown note with writing of its own: it becomes an item itself.
        var note: FolderIngest.NoteItem?
    }

    /// Reads the folder's changed files and adds items for links the library doesn't hold.
    func ingest(_ id: UUID) {
        guard let folder = folders.first(where: { $0.id == id }), folder.ingest == true,
              let root = roots[id], modelContainer != nil else { return }
        if ingesting.contains(id) { ingestAgain.insert(id); return }
        let stale = (found[id] ?? [:]).filter { $0.value.stale == true }.map(\.key)
        guard !stale.isEmpty else { return }
        // Items made from these files get ids from their paths and links, the same on every
        // device: not while iCloud may still be bringing them (`ItemCreator`).
        guard let container = modelContainer, ItemCreator.mayCreate(in: container) else { heldNewItems = true; return }
        ingesting.insert(id)
        Task.detached(priority: .utility) {
            let reads = Self.readFiles(root: root, paths: stale)
            await MainActor.run { self.finishIngest(id, reads) }
        }
    }

    /// Every folder that reads its other files (at launch, once the library is open).
    func ingestAll() {
        for folder in folders where folder.ingest == true { ingest(folder.id) }
    }

    /// Turn reading the folder's other files on or off. Off keeps the items already made.
    func setIngest(_ id: UUID, _ on: Bool) {
        guard let i = folders.firstIndex(where: { $0.id == id }), (folders[i].ingest == true) != on else { return }
        folders[i].ingest = on ? true : nil
        if !on {
            found[id] = nil
            try? FileManager.default.removeItem(at: Self.foundURL(id))
            folders[i].count = Self.countItems(indexes[id] ?? [:])
        }
        persist()
        rebuildLookup()
        if on { rescan(id) }
    }

    nonisolated static func readFiles(root: URL, paths: [String]) -> [IngestRead] {
        let scoped = root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }
        var out: [IngestRead] = []
        for path in paths {
            // PDFs and videos are items themselves: never read (finishIngest places them).
            if FolderIngest.fileType(path) != nil { continue }
            let url = root.appendingPathComponent(path)
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                  let size = values.fileSize, size <= FolderIngest.maxFileBytes,
                  let data = try? Data(contentsOf: url) else { continue }
            let modified = values.contentModificationDate ?? .now
            let text = String(decoding: data, as: UTF8.self)
            let note = FolderIngest.isWrittenNote(path: path, text: text)
                ? FolderIngest.noteItem(path: path, text: text, id: FolderIngest.noteItemID(path), modified: modified, now: FolderIngest.iso(.now))
                : nil
            out.append(IngestRead(path: path, modified: modified.timeIntervalSince1970, size: size,
                                  links: FolderIngest.readLinks(path: path, text: text, modified: modified), note: note))
        }
        return out
    }

    private func finishIngest(_ id: UUID, _ reads: [IngestRead]) {
        defer {
            ingesting.remove(id)
            if ingestAgain.remove(id) != nil { ingest(id) }
        }
        guard let container = modelContainer, var seen = found[id] else { return }
        let context = ModelContext(container)
        var byKey: [String: String] = [:]
        var ids = Set<String>()
        var descriptor = FetchDescriptor<Item>()
        descriptor.propertiesToFetch = [\.id, \.sourceURL]
        for item in (try? context.fetch(descriptor)) ?? [] {
            let itemID = item.id.uuidString.lowercased()
            ids.insert(itemID)
            if let url = item.sourceURL, !url.isEmpty { byKey[FolderIngest.normaliseURL(url)] = itemID }
        }
        let now = FolderIngest.iso(.now)
        var fresh = Set<String>()
        var made = 0
        // PDFs and videos: each is an item, its Senapso file written into this folder.
        var moved = 0
        var adopted: [Item] = []
        let media = seen.filter { $0.value.stale == true && FolderIngest.fileType($0.key) != nil }
        if !media.isEmpty {
            var byFile: [String: Item] = [:]
            let kinds = ["pdf", "video"]
            let fileItems = (try? context.fetch(FetchDescriptor<Item>(predicate: #Predicate { kinds.contains($0.kind) }))) ?? []
            for item in fileItems { if let f = FolderIngest.metaFile(item.metadataJSON) { byFile[f] = item } }
            let byID = Dictionary(fileItems.map { ($0.id.uuidString.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
            for (path, rec) in media.sorted(by: { $0.key < $1.key }) {
                var itemID = byFile[path]?.id.uuidString.lowercased()
                if itemID == nil {
                    // Renamed or moved: the same size and date as one that left its place.
                    if rec.size > 0, let hit = seen.first(where: { $0.value.gone == true && $0.value.size == rec.size
                        && $0.value.modified == rec.modified && byID[$0.value.file ?? ""] != nil }),
                       let key = hit.value.file, let item = byID[key] {
                        item.metadataJSON = FolderIngest.movingFile(item.metadataJSON, to: path)
                        seen[hit.key] = nil
                        itemID = key
                        moved += 1
                    }
                }
                if itemID == nil {
                    let uuid = FolderIngest.fileItemID(path)
                    let key = uuid.uuidString.lowercased()
                    // One whose item was deleted in Senapso stays deleted.
                    if let was = rec.file, !ids.contains(was) {
                        itemID = was
                    } else {
                        itemID = key
                        if !ids.contains(key), !fresh.contains(key),
                           let n = FolderIngest.fileItem(path: path, id: uuid, modified: Date(timeIntervalSince1970: rec.modified), now: now) {
                            fresh.insert(key)
                            origin[key] = id
                            insert(n, into: context)
                            made += 1
                        }
                    }
                }
                // Its item is in the library but in no folder (its folder was removed, or
                // the file was copied here from one): this folder takes it in, and its
                // Senapso file is written here, so it shows again.
                if let key = itemID, let item = byID[key], copies(for: item.id).isEmpty {
                    origin[key] = id
                    adopted.append(item)
                }
                seen[path] = FoundEntry(modified: rec.modified, size: rec.size, links: [], stale: nil, note: nil, file: itemID)
            }
        }
        var notes: [(read: IngestRead, note: FolderIngest.NoteItem)] = []
        for read in reads {
            let wasNote = seen[read.path]?.note
            // A note with real writing of its own is an item itself (its links still are too).
            if wasNote == nil, let note = read.note {
                let key = note.id.uuidString.lowercased()
                notes.append((read, note))
                if !ids.contains(key), !fresh.contains(key) {
                    fresh.insert(key)
                    origin[key] = id
                    insert(note, into: context)
                    made += 1
                }
            }
            let before = Set((seen[read.path]?.links ?? []).map(\.key))
            var links: [FoundEntry.FoundLink] = []
            for link in read.links {
                var itemID = byKey[link.key]
                if itemID == nil {
                    let uuid = FolderIngest.linkItemID(link.key)
                    let key = uuid.uuidString.lowercased()
                    itemID = key
                    if !ids.contains(key), !before.contains(link.key), !fresh.contains(key) {
                        fresh.insert(key)
                        origin[key] = id
                        insert(FolderIngest.newItem(link, id: uuid, now: now), into: context)
                        made += 1
                    }
                }
                links.append(.init(key: link.key, id: itemID!))
            }
            seen[read.path] = FoundEntry(modified: read.modified, size: read.size, links: links, stale: nil, note: wasNote)
        }
        if made > 0 || moved > 0 {
            do { try context.save() } catch {
                folderLog.error("folder files: could not save \(made) new items: \(error.localizedDescription, privacy: .public)")
                return // the files stay stale and are read again next time
            }
            folderLog.info("folder files: \(made) new items")
        }
        for item in adopted { write(item) }
        if !adopted.isEmpty { folderLog.info("folder files: \(adopted.count) PDFs or videos taken in") }
        // Written notes get Senapso's details at their top, in the same file.
        for (read, note) in notes {
            let noteID = note.id
            var one = FetchDescriptor<Item>(predicate: #Predicate { $0.id == noteID })
            one.fetchLimit = 1
            guard let item = try? context.fetch(one).first else { continue }
            if writeNote(item, folderID: id, path: read.path, extra: note.extra, text: note.text, modified: read.modified, size: read.size) {
                seen[read.path]?.note = noteID.uuidString.lowercased()
            }
        }
        if made > 0 {
            // Plain links: let the background pass sort them now.
            NotificationCenter.default.post(name: WebLibraryImporter.savesQueued, object: nil)
        }
        found[id] = seen
        Self.saveFound(id, seen)
        if let i = folders.firstIndex(where: { $0.id == id }) { folders[i].count = Self.countItems(indexes[id] ?? [:], seen) }
        persist()
        rebuildLookup()
    }

    private func insert(_ n: FolderIngest.FileItem, into context: ModelContext) {
        let parse = ISO8601DateFormatter()
        parse.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let item = Item(id: n.id, slug: n.slug, title: n.title, sourceURL: nil, domain: nil,
                        summary: nil, bodyMarkdown: nil, status: "active", needsReview: false,
                        addedAt: parse.date(from: n.addedAt) ?? .now,
                        enrichmentStatus: "done", kind: n.kind, metadataJSON: n.metadataJSON)
        guard ItemCreator.insertIfNew(n.id, in: context, make: { item }) != nil else { return }
        item.tags = [ItemTag(name: n.kind, category: "format", weight: FolderIngest.noteTagWeight)]
    }

    private func insert(_ n: FolderIngest.NoteItem, into context: ModelContext) {
        let parse = ISO8601DateFormatter()
        parse.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let item = Item(id: n.id, slug: n.slug, title: n.title, sourceURL: nil, domain: nil,
                        summary: nil, bodyMarkdown: n.body, status: "active", needsReview: false,
                        addedAt: parse.date(from: n.addedAt) ?? .now,
                        enrichmentStatus: "text_done", kind: "")
        guard ItemCreator.insertIfNew(n.id, in: context, make: { item }) != nil else { return }
        item.tags = [ItemTag(name: "note", category: "format", weight: FolderIngest.noteTagWeight)]
            + n.subjects.map { ItemTag(name: $0, category: "subject", weight: FolderIngest.noteTagWeight) }
    }

    private func insert(_ n: FolderIngest.NewItem, into context: ModelContext) {
        let parse = ISO8601DateFormatter()
        parse.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let item = Item(id: n.id, slug: n.slug, title: n.title, sourceURL: n.sourceURL, domain: n.domain,
                        summary: n.summary, bodyMarkdown: n.body, status: "active", needsReview: false,
                        addedAt: parse.date(from: n.addedAt) ?? .now,
                        enrichmentStatus: PageSorter.unsortedStatus, kind: "link")
        guard ItemCreator.insertIfNew(n.id, in: context, make: { item }) != nil else { return }
        item.tags = n.tags.map { ItemTag(name: $0, category: "subject", weight: FolderIngest.tagWeight) }
    }
}
