import CryptoKit
import Foundation
import Observation
import os
import SwiftData
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Folder sources (folder engine plan, section 4b; web twin: `folders.js`).
///
/// The person adds one or more Senapso folders; each is indexed (item id → file) so
/// Settings can list the folders and every item panel can show which folder holds it.
/// The library still comes from SwiftData; the folders are kept beside it (part 2):
/// - One folder takes new saves ("New saves go here"; the first added by default).
/// - A save or edit writes the item's v2 file (`FolderWriter`, the twin of the web's
///   src/lib/folder-write.js) to its main copy (oldest-added folder holding it), else to
///   the new-saves folder. `FolderWriteObserver` finds the changes in SwiftData history.
/// - A file changed outside Senapso since Senapso last wrote it is merged, never
///   overwritten; copies of one item in two folders merge the same way into the main copy.
/// - Delete moves every copy to its own folder's .trash/<day>/ (cleared after 30 days).
///
/// An item's folder comes from where its file sits; it is never written into the file.
/// The same item in two folders shows once and lists both (Arjun, Nov 28 2026).
/// Removing a folder only forgets it: the folder and its files are never touched.
///
/// Each device keeps its own folder list (each needs its own access), and the iCloud
/// Drive folders in it are shared between Mac, iPad and iPhone (`shared`, Arjun's pick):
/// a folder added on one device shows on the others as "Allow access".
@Observable
@MainActor
final class FolderSources {
    static let shared = FolderSources()

    struct Folder: Codable, Identifiable, Equatable {
        var id: UUID
        var name: String
        var bookmark: Data
        var addedAt: Date
        var count: Int = 0
        var scannedAt: Date?
        /// Last resolved location, for display (e.g. "iCloud Drive/Senapso").
        var displayPath: String = ""
        /// Marked "New saves go here" (nil/false: not marked; the oldest-added then takes them).
        var takesSaves: Bool?
        /// The bookmark allows writing. Folders added in part 1 have read-only bookmarks
        /// and need picking once more ("Allow writing").
        var writable: Bool?
        /// Part 3, asked on Add: also turn the folder's other files (Markdown, text, CSV,
        /// bookmarks, link files) into items. nil/false: Senapso items only.
        var ingest: Bool?
    }

    enum Status: Equatable { case ready, reading, unreachable(String) }

    /// One place an item's file sits. `found`: a file of the person's own that lists the
    /// item's link (part 3); Senapso never writes or moves those.
    struct Location: Equatable {
        let folderID: UUID
        let name: String
        let fileURL: URL
        var found = false
    }

    var folders: [Folder] = []
    private(set) var status: [UUID: Status] = [:]
    /// Folders where macOS refused Senapso's last write (its folder access only allows
    /// reading). Folders shows "pick it again"; cleared when a write or the check works.
    var writeRefused: Set<UUID> = []
    /// How many items' changes are not in a folder file yet (`pendingWrites`): the "not
    /// saved" pill in the bottom bar shows while this is above 0 (plan step 2, Dec 2 2026).
    var unsavedCount = 0
    /// The last write error, in plain words, for that pill. Cleared when nothing is owed.
    var lastWriteError: String?
    /// Item id (lowercased UUID string) → locations, oldest-added folder first.
    private(set) var lookup: [String: [Location]] = [:]
    /// Item ids (lowercased) with a Senapso file in an added folder: only these show (grid part 1).
    private(set) var held: Set<String> = []
    /// Per folder: Senapso files that changed since the last read, still to read in full
    /// (`readChanged`). true: take edits; false (a folder's first read): only new items.
    var unread: [UUID: [String: Bool]] = [:]
    /// Per folder: Senapso files iCloud hasn't downloaded to this device yet. Senapso asks for
    /// them and reads the folder again; until then they keep their last known entry.
    private(set) var downloading: [UUID: Int] = [:]

    /// Per folder: Senapso files that can't be read (relative path → why). They show as plain
    /// cards (the one rule, `FolderShow`). Persisted beside the index.
    private(set) var broken: [UUID: [String: FolderShow.BrokenFile]] = [:]
    /// Per folder: relative path → (id, modified, size). Persisted in Application Support.
    var indexes: [UUID: [String: FolderIndexEntry]] = [:]
    /// While a folder is being read: paths Senapso wrote (entry) or moved away (nil) meanwhile.
    var changedDuringScan: [UUID: [String: FolderIndexEntry?]] = [:]
    /// Part 3, per folder that reads its other files: relative path → the links it lists.
    var found: [UUID: [String: FoundEntry]] = [:]
    /// Folders whose files are being turned into items right now, and ones to read again after.
    var ingesting = Set<UUID>()
    var ingestAgain = Set<UUID>()
    /// Folders whose changed Senapso files are being read now, and ones to read again after.
    var reading = Set<UUID>()
    var readAgain = Set<UUID>()
    /// iCloud imports running now, whether one has ended since launch, and whether a read
    /// held back a new item's file meanwhile (`holdNewItems`).
    @ObservationIgnored var cloudImports = Set<UUID>()
    @ObservationIgnored var cloudSettled = false
    @ObservationIgnored var heldNewItems = false
    @ObservationIgnored var heldWait: Task<Void, Never>?
    @ObservationIgnored let launchedAt = Date.now
    /// Copies whose edits couldn't be merged into the item's main file (the main file
    /// refused the write): their edits are taken straight from the copy ("folderID|path").
    var takeFromCopy = Set<String>()
    /// Folders whose iCloud clash copies ("name 2.md") are being merged now (`mergeClashCopies`).
    @ObservationIgnored var clashMerging = Set<UUID>()
    /// Item id (lowercased) → the folder whose spreadsheet or export it came from: its
    /// Markdown file is written there.
    var origin: [String: UUID] = [:]
    /// While a batch of writes runs (`beginWriteBatch`), the folders it touched; their index
    /// save and the lookup rebuild wait for `endWriteBatch` instead of running per file.
    @ObservationIgnored var batchedFinish: Set<UUID>?
    /// Set at launch (FolderWriteObserver.start): where items made from files are saved.
    @ObservationIgnored var modelContainer: ModelContainer?
    private(set) var roots: [UUID: URL] = [:]
    /// Bumped when the shared folder list changes, so Folders and the empty grid redraw.
    var sharedRevision = 0
    private static let defaultsKey = "senapso.folderSources"

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
           let saved = try? JSONDecoder().decode([Folder].self, from: data) {
            folders = saved.sorted { $0.addedAt < $1.addedAt }
        }
        // Senapso Dev forgets any folder it must not use (only Dev's own list; the folder and
        // its files are never touched).
        // Inline, not `forget`: that publishes to the Safari extension, which reads
        // `shared` (still being made here). Launch publishes the list again anyway.
        let refused = folders.filter { Self.devRefuses(place: $0.displayPath, name: $0.name) }
        if !refused.isEmpty {
            for folder in refused {
                folderLog.error("Senapso Dev: forgot \(folder.displayPath, privacy: .public), test copies can't use it")
                for url in [Self.indexURL(folder.id), Self.foundURL(folder.id), Self.unreadURL(folder.id), Self.brokenURL(folder.id)] {
                    try? FileManager.default.removeItem(at: url)
                }
            }
            let gone = Set(refused.map(\.id))
            folders.removeAll { gone.contains($0.id) }
            if !folders.isEmpty, !folders.contains(where: { $0.takesSaves == true }) { folders[0].takesSaves = true }
            persist()
        }
        for folder in folders {
            indexes[folder.id] = Self.loadIndex(folder.id)
            if folder.ingest == true { found[folder.id] = Self.loadFound(folder.id) }
            unread[folder.id] = Self.loadUnread(folder.id)
            let bad = Self.loadBroken(folder.id)
            if !bad.isEmpty { broken[folder.id] = bad }
            if let url = resolve(folder) { roots[folder.id] = url; status[folder.id] = .ready }
            else { status[folder.id] = .unreachable("Senapso can’t find this folder. It may have moved or been renamed: use ⋯ › Pick again.") }
        }
        rebuildLookup()
        refreshUnsaved(pendingWrites)
        startSharing()
    }

    // MARK: - Reads

    func locations(for itemID: UUID) -> [Location] {
        lookup[itemID.uuidString.lowercased()] ?? []
    }

    /// Only the item's Senapso files: the person's own files are never written or moved.
    func copies(for itemID: UUID) -> [Location] {
        locations(for: itemID).filter { !$0.found }
    }

    /// The folder that takes new saves: the one marked, else the oldest-added.
    var savesFolderID: UUID? {
        let ordered = folders.sorted { $0.addedAt < $1.addedAt }
        return (ordered.first { $0.takesSaves == true } ?? ordered.first)?.id
    }

    func isWritable(_ id: UUID) -> Bool {
        guard let f = folders.first(where: { $0.id == id }) else { return false }
        guard f.writable == true, roots[id] != nil, !writeRefused.contains(id) else { return false }
        if case .unreachable = status[id] { return false }
        return true
    }

    func setSavesFolder(_ id: UUID) {
        for i in folders.indices { folders[i].takesSaves = folders[i].id == id }
        persist()
        publishSavesTarget()
    }

    /// Re-reads every reachable folder (changed files only). Call on launch.
    func refreshAll() {
        folderLog.notice("reading \(self.folders.count) folders again")
        for folder in folders { rescan(folder.id) }
        UserProfileStore.shared.syncWithFolder()   // the profile lives in the folder too
    }

    // MARK: - Actions

    enum AddResult { case added, duplicate(String), covered(String), covers(String), devRefused, failed }

    /// Whether a picked folder can be added (checked before asking what to read from it).
    func check(url: URL) -> AddResult? {
        if Self.devRefuses(url) { return .devRefused }
        return clash(with: url, except: nil)
    }

    /// Adds a folder the person picked (from `.fileImporter`), then reads it. `ingest`: the
    /// answer to "Senapso items only, or also its other files?".
    @discardableResult
    func add(url: URL, ingest: Bool = false) -> AddResult {
        if Self.devRefuses(url) { return .devRefused }
        if let clash = clash(with: url, except: nil) { return clash }
        guard let bookmark = Self.makeBookmark(url) else { return .failed }
        let folder = Folder(id: UUID(), name: url.lastPathComponent, bookmark: bookmark,
                            addedAt: Date(), displayPath: Self.displayPath(url),
                            takesSaves: folders.isEmpty ? true : nil, writable: true, ingest: ingest ? true : nil)
        folders.append(folder)
        roots[folder.id] = picked(url, for: folder.id)
        persist()
        share(folder)
        SafariBridge.publishBookmarks()  // the Safari extension reads the same folders
        rescan(folder.id)
        UserProfileStore.shared.syncWithFolder()
        return .added
    }

    /// Points an entry at another folder (a moved or renamed copy), keeping its place.
    @discardableResult
    func replace(_ id: UUID, with url: URL) -> AddResult {
        guard let i = folders.firstIndex(where: { $0.id == id }) else { return .failed }
        if Self.devRefuses(url) { return .devRefused }
        if let clash = clash(with: url, except: id) { return clash }
        guard let bookmark = Self.makeBookmark(url) else { return .failed }
        folders[i].bookmark = bookmark
        folders[i].name = url.lastPathComponent
        folders[i].displayPath = Self.displayPath(url)
        folders[i].writable = true
        roots[id] = picked(url, for: id)
        persist()
        share(folders[i])
        SafariBridge.publishBookmarks()  // the Safari extension reads the same folders
        rescan(id)
        return .added
    }

    /// Forgets a folder. Its files stay exactly as they are.
    func remove(_ id: UUID) {
        if let folder = folders.first(where: { $0.id == id }) { unshare(folder) }
        forget(id)
    }

    /// Forgets a folder on this device only (also when another device removed it).
    func forget(_ id: UUID) {
        let wasSaves = savesFolderID == id
        folders.removeAll { $0.id == id }
        // The next folder in the list takes new saves.
        if wasSaves, let next = folders.sorted(by: { $0.addedAt < $1.addedAt }).first?.id {
            for i in folders.indices { folders[i].takesSaves = folders[i].id == next }
        }
        indexes[id] = nil
        found[id] = nil
        roots[id] = nil
        status[id] = nil
        try? FileManager.default.removeItem(at: Self.indexURL(id))
        try? FileManager.default.removeItem(at: Self.foundURL(id))
        unread[id] = nil
        try? FileManager.default.removeItem(at: Self.unreadURL(id))
        broken[id] = nil
        try? FileManager.default.removeItem(at: Self.brokenURL(id))
        persist()
        SafariBridge.publishBookmarks()  // the Safari extension reads the same folders
        rebuildLookup()
    }

    /// Shows a whole folder: Finder on the Mac, the Files app on iPad and iPhone.
    func revealFolder(_ id: UUID) {
        guard let root = roots[id] else { return }
        let scoped = root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }
        #if os(macOS)
        NSWorkspace.shared.activateFileViewerSelecting([root])
        #else
        var parts = URLComponents(url: root, resolvingAgainstBaseURL: false)
        parts?.scheme = "shareddocuments"
        if let url = parts?.url { UIApplication.shared.open(url) }
        #endif
    }

    /// Folders that need the person: Senapso can't reach them or can't write to them. Shown
    /// as a dot on the Settings picture (Dec 3 2026; the Folders pill carried it before).
    var needsAttention: Bool {
        folders.contains { f in
            if case .unreachable? = status[f.id] { return true }
            return writeRefused.contains(f.id)
        }
    }

    /// Shows the item's file: Finder on the Mac, the Files app on iPad and iPhone.
    func reveal(_ location: Location) {
        let root = roots[location.folderID]
        let scoped = root?.startAccessingSecurityScopedResource() ?? false
        defer { if scoped { root?.stopAccessingSecurityScopedResource() } }
        #if os(macOS)
        NSWorkspace.shared.activateFileViewerSelecting([location.fileURL])
        #else
        let folder = location.fileURL.deletingLastPathComponent()
        var parts = URLComponents(url: folder, resolvingAgainstBaseURL: false)
        parts?.scheme = "shareddocuments"
        if let url = parts?.url { UIApplication.shared.open(url) }
        #endif
    }

    // MARK: - Scanning

    func rescan(_ id: UUID) {
        guard let folder = folders.first(where: { $0.id == id }) else { return }
        if status[id] == .reading { folderLog.notice("read skipped, still reading \(folder.name, privacy: .public)"); return }
        guard let root = roots[id] ?? resolve(folder) else {
            status[id] = .unreachable("Senapso can’t find this folder. It may have moved or been renamed: use ⋯ › Pick again.")
            return
        }
        roots[id] = root
        status[id] = .reading
        changedDuringScan[id] = [:]
        let previous = indexes[id] ?? [:]
        let ingest = folder.ingest == true
        let previousFound = found[id] ?? [:]
        Task.detached(priority: .utility) {
            let (result, seen, waiting, bad) = FolderScanner.scanCounting(root: root, previous: previous, previousFound: previousFound, ingest: ingest)
            await MainActor.run {
                self.downloading[id] = waiting > 0 ? waiting : nil
                self.finishScan(id, result, found: seen, broken: bad)
                // Files iCloud is still downloading: read the folder again once some have arrived.
                if waiting > 0 {
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(20))
                        self.rescan(id)
                    }
                }
            }
        }
    }

    private func finishScan(_ id: UUID, _ result: FolderScanner.Result, found seen: [String: FoundEntry] = [:],
                            broken bad: [String: FolderShow.BrokenFile] = [:]) {
        guard let i = folders.firstIndex(where: { $0.id == id }) else { return }
        switch result {
        case .failure(let message):
            folderLog.notice("read failed \(self.folders[i].name, privacy: .public): \(message, privacy: .public)")
            status[id] = .unreachable(message)
        case .success(var files, let changed):
            // Senapso files that changed since the last read (not by Senapso's own writes):
            // read in full by readChanged. A folder's first read takes only new items.
            let previous = indexes[id] ?? [:]
            let ownWrites = changedDuringScan[id] ?? [:]
            var toRead = unread[id] ?? [:]
            for (path, entry) in files where FolderWriter.isLibraryID(entry.id) && ownWrites[path] == nil {
                if let old = previous[path], old.modified == entry.modified, old.size == entry.size { continue }
                toRead[path] = (toRead[path] ?? false) || !previous.isEmpty
            }
            // Writes and .trash moves Senapso made while the read ran win over what it saw.
            var bad = bad
            for (path, entry) in changedDuringScan[id] ?? [:] { files[path] = entry; bad[path] = nil }
            broken[id] = bad.isEmpty ? nil : bad
            Self.saveBroken(id, bad)
            for path in toRead.keys where files[path] == nil { toRead[path] = nil }
            unread[id] = toRead
            Self.saveUnread(id, toRead)
            changedDuringScan[id] = nil
            indexes[id] = files
            if folders[i].ingest == true { found[id] = seen; Self.saveFound(id, seen) }
            folders[i].count = Self.countItems(files, found[id])
            folders[i].scannedAt = Date()
            status[id] = .ready
            folderLog.notice("read \(self.folders[i].name, privacy: .public): \(files.count) files, \(toRead.count) to read, \(changed.count) moved or new")
            // The header count's parts (cards = items + plain cards), so a count that looks
            // wrong can be checked from the log (Dec 14 2026: Mac 7,979 vs 7,900 saves).
            let parts = shownNow()
            let reasons = Dictionary(grouping: parts.broken, by: \.reason).map { "\($0.key) \($0.value.count)" }.sorted().joined(separator: ", ")
            folderLog.notice("shown: \(parts.items.count) items, \(parts.broken.count) plain of \(bad.count) broken (\(reasons, privacy: .public)); e.g. \(parts.broken.prefix(3).map(\.path).joined(separator: " | "), privacy: .public)")
            Self.saveIndex(id, files)
            persist()
            haveStale = true
            rebuildLookup()
            if isWritable(id) {
                if !changed.isEmpty { mergeCopies(changed, changedIn: id) }
                mergeClashCopies(id)
                if let root = roots[id] { Task.detached(priority: .utility) { FolderFiles.clearTrash(root: root) } }
            }
            if folders[i].ingest == true { ingest(id) }
            readChanged(id)
            return
        }
        rebuildLookup()
    }

    /// Library items a folder holds: people and places that are only files don't count.
    /// Spreadsheets and exports don't show, so an item made from one counts once its own
    /// Markdown file is written. (`found` is accepted and ignored, for the callers.)
    nonisolated static func countItems(_ files: [String: FolderIndexEntry], _ found: [String: FoundEntry]? = nil) -> Int {
        Set(files.values.map(\.id).filter(FolderWriter.isLibraryID)).count
    }

    /// The cover's path in the folder, from its item file's path and the header's `cover`
    /// (relative to the file). Worked out on the strings only: `standardizedFileURL` asks
    /// the disk about every folder on the way, and for ~4,500 covers in iCloud Drive that
    /// held an iPad's launch past its 20 s limit (Dec 6 2026).
    nonisolated static func coverPath(file: String, cover: String) -> String? {
        var parts = file.split(separator: "/").dropLast().map(String.init)
        for part in cover.split(separator: "/") {
            if part == ".." { guard !parts.isEmpty else { return nil }; parts.removeLast() }
            else if part != "." { parts.append(String(part)) }
        }
        return parts.isEmpty ? nil : parts.joined(separator: "/")
    }

    func rebuildLookup() {
        var out: [String: [Location]] = [:]
        // Cover files, for cards to draw straight from the folder (`FolderCovers`). A file
        // Senapso just wrote has no cover read yet (nil): it keeps the one it had.
        let coversBefore = FolderCovers.shared.all()
        var covers: [UUID: URL] = [:]
        for folder in folders.sorted(by: { $0.addedAt < $1.addedAt }) {
            guard let root = roots[folder.id], let files = indexes[folder.id] else { continue }
            // Plain names first: an iCloud copy ("name 2.md") never becomes the main file.
            // (Two passes, not a sort: this runs after every batch of writes on ~8,000 files.)
            let clashCopies = files.filter { FolderShow.plainName($0.key) != nil }
            for (path, entry) in Array(files.filter { clashCopies[$0.key] == nil }) + Array(clashCopies) {
                if entry.ent == nil, let uuid = UUID(uuidString: entry.id), covers[uuid] == nil {
                    if let cover = entry.cover {
                        if !cover.isEmpty, let rel = Self.coverPath(file: path, cover: cover) {
                            covers[uuid] = root.appending(path: rel, directoryHint: .notDirectory)
                        } else if cover.isEmpty, let file = entry.file, Self.isOwnFile(file) {
                            // A PDF or video with no cover: its card draws the file itself (Quick Look).
                            covers[uuid] = root.appending(path: file, directoryHint: .notDirectory)
                        }
                    } else if let had = coversBefore[uuid] {
                        covers[uuid] = had
                    }
                }
                var list = out[entry.id, default: []]
                if !list.contains(where: { $0.folderID == folder.id }) {
                    list.append(Location(folderID: folder.id, name: folder.name,
                                         fileURL: root.appending(path: path, directoryHint: .notDirectory)))
                }
                out[entry.id] = list
            }
        }
        for folder in folders.sorted(by: { $0.addedAt < $1.addedAt }) {
            guard let root = roots[folder.id], let seen = found[folder.id] else { continue }
            for (path, entry) in seen {
                // A PDF or video: its own file holds the item here too.
                if let f = entry.file, !(out[f]?.contains(where: { $0.folderID == folder.id && $0.found }) ?? false) {
                    out[f, default: []].append(Location(folderID: folder.id, name: folder.name, fileURL: root.appending(path: path, directoryHint: .notDirectory), found: true))
                }
                for l in entry.links {
                    var list = out[l.id, default: []]
                    if !list.contains(where: { $0.folderID == folder.id && $0.found }) {
                        list.append(Location(folderID: folder.id, name: folder.name, fileURL: root.appending(path: path, directoryHint: .notDirectory), found: true))
                    }
                    out[l.id] = list
                }
            }
        }
        lookup = out
        FolderCovers.shared.replace(covers)
        let shown = shownNow()
        held = Set(shown.items.map(\.id))
        plainCount = shown.broken.count
        refreshPlain()
    }

    /// Plain cards as items the grid can lay out (kept, so a card keeps its identity), and
    /// their files by item id. They're never saved: no context, no edits, no sync.
    private(set) var plainItems: [Item] = []
    @ObservationIgnored private var plainByID: [UUID: PlainFile] = [:]
    @ObservationIgnored private var plainCache: [UUID: Item] = [:]
    @ObservationIgnored private var haveCache: Set<String>?
    @ObservationIgnored var haveStale = true
    @ObservationIgnored private var fetchingHave = false

    /// The plain card for an item id, when the item is one (ItemCardView, ContentView).
    func plain(for itemID: UUID) -> PlainFile? { plainByID[itemID] }

    /// Re-works the plain cards after a read (the one rule, `FolderShow`).
    func refreshPlain() {
        guard Self.showsOnlyFolders else { if !plainItems.isEmpty { plainItems = [] }; return }
        // The library's ids are fetched again only after a folder read (not after each write:
        // a new save is in the grid's own items, which ContentView checks).
        // Fetched off the main thread (iPhone, Dec 3 2026): until it's back, the last list is
        // used (none yet: only files that can't be read show as plain cards).
        if haveStale || haveCache == nil, let container = modelContainer, !fetchingHave {
            fetchingHave = true
            haveStale = false
            Task.detached(priority: .utility) {
                let ids = Self.libraryIDs(container)
                await MainActor.run {
                    self.haveCache = ids
                    self.fetchingHave = false
                    self.refreshPlain()
                }
            }
        }
        let have = haveCache
        var byID: [UUID: PlainFile] = [:]
        var items: [Item] = []
        for p in plainFiles(have: have) {
            let id = Self.plainID(p)
            byID[id] = p
            let item = plainCache[id] ?? Item(id: id, slug: "file-\(id.uuidString.prefix(8).lowercased())", title: p.title,
                                              summary: p.note, needsReview: false, addedAt: p.modified,
                                              enrichmentStatus: "done", kind: "link")
            item.title = p.title; item.summary = p.note; item.addedAt = p.modified
            items.append(item)
        }
        plainByID = byID
        plainCache = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        if items.map(\.id) != plainItems.map(\.id) { plainItems = items }
    }

    /// The same id for the same file every time: from the folder and the path.
    nonisolated static func plainID(_ p: PlainFile) -> UUID {
        let d = Array(SHA256.hash(data: Data("\(p.folderID.uuidString)|\(p.path)".utf8)))
        return UUID(uuid: (d[0], d[1], d[2], d[3], d[4], d[5], d[6], d[7], d[8], d[9], d[10], d[11], d[12], d[13], d[14], d[15]))
    }

    /// The header count: the cards shown (the one rule). Items with a file, read in or not,
    /// plus files Senapso can't read.
    var shownCount: Int { held.count + plainCount }
    /// Plain cards the one rule shows: not every broken file (a known file iCloud is
    /// downloading again is its item's card). Summing the raw broken lists put the Mac's
    /// count 79 over on Dec 14 2026.
    private(set) var plainCount = 0

    /// The one rule (`FolderShow`, twin of the web's folder-show.js) over every added folder's
    /// last read, reachable right now or not (as the web does). `have`: item ids this device's
    /// library holds, for telling which files it hasn't read in yet.
    func shownNow(have: Set<String> = []) -> FolderShow.Shown {
        let list = folders.map { FolderShow.Folder(id: $0.id.uuidString, addedAt: $0.addedAt.timeIntervalSince1970) }
        var files: [String: [String: String]] = [:]
        for (id, index) in indexes { files[id.uuidString] = index.mapValues(\.id) }
        var bad: [String: [String: FolderShow.BrokenFile]] = [:]
        for (id, b) in broken { bad[id.uuidString] = b }
        return FolderShow.shown(list, files: files, broken: bad, have: have)
    }

    /// A plain card: a Senapso file that can't be read, or whose item this device hasn't read in yet.
    struct PlainFile: Identifiable, Equatable {
        var id: String { "\(folderID.uuidString)|\(path)" }
        let folderID: UUID
        let path: String
        let title: String
        let note: String
        let modified: Date
        /// The item the file is for, when it is a readable file not read in yet.
        var itemID: String? = nil
    }

    /// The plain cards, newest file first. `have`: ids of the items this device holds (nil: only
    /// files that can't be read, while the library is still loading).
    func plainFiles(have: Set<String>?) -> [PlainFile] {
        let out = shownNow(have: have ?? [])
        var list = out.broken.compactMap { b -> PlainFile? in
            guard let fid = UUID(uuidString: b.folderID) else { return nil }
            return PlainFile(folderID: fid, path: b.path, title: FolderShow.plainTitle(b.path), note: b.note,
                             modified: Date(timeIntervalSince1970: b.modified))
        }
        if have != nil {
            for it in out.items where !it.have {
                guard let fid = UUID(uuidString: it.folderID) else { continue }
                let modified = indexes[fid]?[it.path]?.modified ?? 0
                list.append(PlainFile(folderID: fid, path: it.path, title: FolderShow.plainTitle(it.path), note: "Not read yet",
                                      modified: Date(timeIntervalSince1970: modified), itemID: it.id))
            }
        }
        return list.sorted { $0.modified > $1.modified }
    }

    /// Shows a plain card's file: Finder on the Mac, the Files app on iPad and iPhone.
    func reveal(_ plain: PlainFile) {
        guard let root = roots[plain.folderID] else { return }
        reveal(Location(folderID: plain.folderID, name: "", fileURL: root.appendingPathComponent(plain.path)))
    }

    /// True when an added folder holds a Senapso file for the item: only those show (grid part 1).
    func holds(_ itemID: UUID) -> Bool { held.contains(itemID.uuidString.lowercased()) }

    /// Senapso shows only what's in the added folders, on Mac, iPad and iPhone (folder-only
    /// plan step 4, Dec 3 2026). The library copy stays as the safety copy until step 6.
    static var showsOnlyFolders: Bool {
        #if DEBUG
        // Screenshot runs use a throwaway store with sample items and no folders.
        if ProcessInfo.processInfo.arguments.contains("-screenshotCleanStore") { return false }
        #endif
        return true
    }

    // MARK: - Senapso Dev stays out of real folders

    /// Senapso Dev (every Debug build) never reads or writes the person's real library. On
    /// Dec 6 2026 a test copy listed iCloud Drive/Senapso Library and, 12 s after launch,
    /// rewrote 48 item files there. So Dev can't use a folder in iCloud Drive or another
    /// cloud drive, or any folder named "Senapso Library": test folders live on the device
    /// itself (on the Mac, ~/Documents or /tmp). The real app (Release) is never limited.
    nonisolated static func devRefuses(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        let cloud = path.contains("/Library/Mobile Documents/") || path.contains("/Library/CloudStorage/")
        return devRefuses(place: cloud ? "iCloud Drive" : displayPath(url), name: url.lastPathComponent)
    }

    nonisolated static let devRefusedMessage = "Senapso Dev is a test copy: it can’t use iCloud Drive, cloud drives or a Senapso Library. Pick a folder on this device."

    nonisolated static func devRefuses(place: String, name: String) -> Bool {
        AppIdentity.isDev && refusedForTestCopies(place: place, name: name)
    }

    /// The rule itself, apart from which build runs (tests run as Dev and check it directly).
    nonisolated static func refusedForTestCopies(place: String, name: String) -> Bool {
        if name.caseInsensitiveCompare("Senapso Library") == .orderedSame { return true }
        if isShareable(place) { return true }   // iCloud Drive
        for drive in ["Dropbox", "Google Drive", "OneDrive", "Box", "pCloud"] where place == drive || place.hasPrefix(drive + "/") {
            return true
        }
        return place.contains("/Library/CloudStorage/") || place.contains("/Library/Mobile Documents/")
    }

    // MARK: - Helpers

    private func clash(with url: URL, except: UUID?) -> AddResult? {
        let new = url.standardizedFileURL.resolvingSymlinksInPath().path
        for folder in folders where folder.id != except {
            guard let root = roots[folder.id] else { continue }
            let old = root.standardizedFileURL.resolvingSymlinksInPath().path
            if old == new { return .duplicate(folder.name) }
            if new.hasPrefix(old + "/") { return .covered(folder.name) }
            if old.hasPrefix(new + "/") { return .covers(folder.name) }
        }
        return nil
    }

    /// The folder just picked: its own URL carries the access the picker granted, so it is
    /// used as is (kept open while Senapso runs) and checked for writing at once.
    private func picked(_ url: URL, for id: UUID) -> URL {
        let scoped = url.startAccessingSecurityScopedResource()
        let ok = Self.canCreateFiles(in: url)
        if ok { writeRefused.remove(id) } else { writeRefused.insert(id) }
        folderLog.notice("folder picked: access \(scoped, privacy: .public), write check \(ok ? "passed" : "refused", privacy: .public)")
        return url
    }

    /// The copy people use: on the Mac the app in /Applications, not a build copy run from
    /// a build folder. iPhone and iPad: always.
    nonisolated static var isInstalledCopy: Bool {
        #if os(macOS)
        return Bundle.main.bundlePath.hasPrefix("/Applications/")
        #else
        return true
        #endif
    }

    /// Writes, replaces and removes a small hidden file: true when macOS lets Senapso write
    /// here. Replacing counts too: on Dec 1 2026 the Mac could make new files but not
    /// replace existing ones, so every edit failed.
    nonisolated static func canCreateFiles(in root: URL) -> Bool {
        let probe = root.appendingPathComponent(".senapso-write-check")
        guard (try? Data().write(to: probe)) != nil else { return false }
        defer { try? FileManager.default.removeItem(at: probe) }
        return (try? FolderFiles.write(Data("check".utf8), to: probe)) != nil
    }

    /// Once a day on each device (plan step 2): can Senapso still write in every folder it
    /// writes to? A refusal shows the "not saved" pill at once, before anything is saved.
    /// Launch and picking a folder check too (PR #182).
    func dailyWriteCheck() {
        let key = "senapso.folderWrites.dailyCheck"
        let now = Date().timeIntervalSince1970
        guard now - UserDefaults.standard.double(forKey: key) > 86_400 else { return }
        UserDefaults.standard.set(now, forKey: key)
        for folder in folders where folder.writable == true {
            guard let root = roots[folder.id] else { continue }
            if Self.canCreateFiles(in: root) { writeRefused.remove(folder.id) } else {
                writeRefused.insert(folder.id)
                folderLog.error("daily check: folder \(folder.name, privacy: .public) refuses writing")
            }
        }
    }

    /// A write error in plain words, for the "not saved" pill.
    nonisolated static func plainWords(_ error: Error) -> String {
        let ns = error as NSError
        guard ns.domain == NSCocoaErrorDomain else { return ns.localizedDescription }
        switch ns.code {
        case NSFileWriteNoPermissionError: return "The folder didn’t let Senapso write to it."
        case NSFileWriteOutOfSpaceError: return "The disk is full."
        case NSFileWriteVolumeReadOnlyError: return "The folder is read-only."
        default: return ns.localizedDescription
        }
    }

    private func resolve(_ folder: Folder) -> URL? {
        var stale = false
        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withSecurityScope]
        #else
        let options: URL.BookmarkResolutionOptions = []
        #endif
        guard let url = try? URL(resolvingBookmarkData: folder.bookmark, options: options,
                                 relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        // Belt and braces: Senapso Dev never opens a real folder, whatever its list says.
        if Self.devRefuses(url) { return nil }
        // Kept open while Senapso runs, so panels can reveal files at any time.
        let scoped = url.startAccessingSecurityScopedResource()
        if stale || !scoped {
            folderLog.notice("folder \(folder.name, privacy: .public): bookmark stale \(stale, privacy: .public), access \(scoped, privacy: .public)")
        }
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        // Can Senapso still write here? (Dec 2 2026: macOS kept reading open but refused every
        // write until the folder was picked again.)
        if folder.writable == true {
            if Self.canCreateFiles(in: url) { writeRefused.remove(folder.id) } else {
                writeRefused.insert(folder.id)
                folderLog.error("folder \(folder.name, privacy: .public) refuses writing: pick it again in Folders")
            }
        }
        // Only the installed app renews a stale bookmark. Build copies share its sandbox
        // data; one renewing it (Dec 1 2026) left a bookmark the installed app could read
        // through but not write through.
        if stale, Self.isInstalledCopy, let fresh = Self.makeBookmark(url),
           let i = folders.firstIndex(where: { $0.id == folder.id }) {
            folders[i].bookmark = fresh
            persist()
        }
        return url
    }

    func persist() {
        if let data = try? JSONEncoder().encode(folders) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }

    private static func makeBookmark(_ url: URL) -> Data? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        #if os(macOS)
        // Read and write (part 2): Senapso writes saves, edits and .trash moves.
        let options: URL.BookmarkCreationOptions = [.withSecurityScope]
        #else
        let options: URL.BookmarkCreationOptions = []
        #endif
        return try? url.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    /// "iCloud Drive/Senapso", "Dropbox/Senapso", "Google Drive/…", else the path with ~.
    nonisolated static func displayPath(_ url: URL) -> String {
        let path = url.standardizedFileURL.path
        let icloud = "/Library/Mobile Documents/com~apple~CloudDocs"
        if let r = path.range(of: icloud) {
            let rest = path[r.upperBound...].drop(while: { $0 == "/" })
            return rest.isEmpty ? "iCloud Drive" : "iCloud Drive/" + rest
        }
        if let r = path.range(of: "/Library/CloudStorage/") {
            let parts = path[r.upperBound...].split(separator: "/", maxSplits: 1).map(String.init)
            let provider = parts.first ?? ""
            let name = provider.hasPrefix("GoogleDrive") ? "Google Drive"
                : provider.hasPrefix("Dropbox") ? "Dropbox"
                : provider.hasPrefix("OneDrive") ? "OneDrive"
                : provider
            return parts.count > 1 ? "\(name)/\(parts[1])" : name
        }
        #if os(macOS)
        // The real home, not the sandbox container's.
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            let home = String(cString: dir)
            if path.hasPrefix(home + "/") { return "~/" + path.dropFirst(home.count + 1) }
        }
        #endif
        return path
    }

    private static func indexURL(_ id: UUID) -> URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FolderIndex", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("\(id.uuidString).json")
    }

    private static func loadIndex(_ id: UUID) -> [String: FolderIndexEntry] {
        guard let data = try? Data(contentsOf: indexURL(id)),
              let index = try? JSONDecoder().decode([String: FolderIndexEntry].self, from: data) else { return [:] }
        return index
    }

    static func saveIndex(_ id: UUID, _ index: [String: FolderIndexEntry]) {
        if let data = try? JSONEncoder().encode(index) { try? data.write(to: indexURL(id), options: .atomic) }
    }

    static func foundURL(_ id: UUID) -> URL {
        indexURL(id).deletingLastPathComponent().appendingPathComponent("\(id.uuidString).found.json")
    }

    static func loadFound(_ id: UUID) -> [String: FoundEntry] {
        guard let data = try? Data(contentsOf: foundURL(id)),
              let found = try? JSONDecoder().decode([String: FoundEntry].self, from: data) else { return [:] }
        return found
    }

    static func unreadURL(_ id: UUID) -> URL {
        indexURL(id).deletingLastPathComponent().appendingPathComponent("\(id.uuidString).unread.json")
    }

    static func brokenURL(_ id: UUID) -> URL {
        indexURL(id).deletingLastPathComponent().appendingPathComponent("\(id.uuidString).broken.json")
    }

    static func loadBroken(_ id: UUID) -> [String: FolderShow.BrokenFile] {
        guard let data = try? Data(contentsOf: brokenURL(id)),
              let list = try? JSONDecoder().decode([String: FolderShow.BrokenFile].self, from: data) else { return [:] }
        return list
    }

    static func saveBroken(_ id: UUID, _ list: [String: FolderShow.BrokenFile]) {
        if list.isEmpty { try? FileManager.default.removeItem(at: brokenURL(id)); return }
        if let data = try? JSONEncoder().encode(list) { try? data.write(to: brokenURL(id), options: .atomic) }
    }

    static func loadUnread(_ id: UUID) -> [String: Bool] {
        guard let data = try? Data(contentsOf: unreadURL(id)),
              let list = try? JSONDecoder().decode([String: Bool].self, from: data) else { return [:] }
        return list
    }

    static func saveUnread(_ id: UUID, _ list: [String: Bool]) {
        if list.isEmpty { try? FileManager.default.removeItem(at: unreadURL(id)); return }
        if let data = try? JSONEncoder().encode(list) { try? data.write(to: unreadURL(id), options: .atomic) }
    }

    static func saveFound(_ id: UUID, _ found: [String: FoundEntry]) {
        if let data = try? JSONEncoder().encode(found) { try? data.write(to: foundURL(id), options: .atomic) }
    }
}

/// One of the person's own files a folder reads links from (part 3): what it looked like
/// when read, and the items its links became. `stale`: changed since, to be read again.
nonisolated struct FoundEntry: Codable, Equatable, Sendable {
    var modified: Double
    var size: Int
    var links: [FoundLink]
    var stale: Bool?
    /// The item id of a written note Senapso made into an item (its links are still read).
    var note: String?
    /// A PDF or video: the item it is (`meta.file` points here).
    var file: String?
    /// A PDF or video that left this place: kept so a renamed or moved one keeps its item.
    var gone: Bool?

    struct FoundLink: Codable, Equatable, Sendable {
        var key: String
        var id: String
    }
}

/// One indexed file: its item id and what it looked like when read.
nonisolated struct FolderIndexEntry: Codable, Equatable, Sendable {
    var id: String
    var modified: Double
    var size: Int
    /// people/ and places/ files: what matching a name needs.
    var ent: EntityInfo?
    /// Item files: the header's `cover` (relative to the file), "" when it has none, nil
    /// when not read yet. Cards draw it straight from the folder (`FolderCovers`).
    var cover: String?
    /// PDF and video items: the header's `meta.file` (a folder path). Their card draws the
    /// file itself (Quick Look thumbnail) when the item has no cover.
    var file: String?

    struct EntityInfo: Codable, Equatable, Sendable {
        var name: String
        var kind: String?
        var aliases: [String]
    }
}

/// Walks a folder for Senapso .md files off the main thread, reading only the start of
/// files that changed since the last read. Pure apart from file reads (tests use a temp dir).
nonisolated enum FolderScanner {
    /// success: the index, plus the ids whose files changed since the previous read.
    enum Result: Sendable { case success([String: FolderIndexEntry], Set<String>), failure(String) }

    /// Folders that hold no items (media/, projects/) and private dot-folders.
    static func skipsDirectory(_ name: String) -> Bool {
        name.isEmpty || name.hasPrefix(".") || name == "media" || name == "projects" || name == "node_modules"
    }

    /// Item id from the start of a Senapso file: the `id:` line of its `---` header.
    static func headerID(_ text: String) -> String? {
        guard text.hasPrefix("---\n") || text.hasPrefix("---\r\n") else { return nil }
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).dropFirst()
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line == "---" { return nil }
            guard line.hasPrefix("id:") else { continue }
            var value = line.dropFirst(3).trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\""), let data = value.data(using: .utf8),
               let decoded = try? JSONDecoder().decode(String.self, from: data) {
                value = decoded
            }
            let id = value.trimmingCharacters(in: .whitespaces).lowercased()
            return id.isEmpty ? nil : id
        }
        return nil
    }

    /// name / kind / aliases of a people/ or places/ header (one JSON value per line).
    static func headerEntity(_ text: String) -> FolderIndexEntry.EntityInfo {
        var name = "", kind: String?, aliases: [String] = []
        for raw in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).dropFirst() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line == "---" { break }
            func value(_ key: String) -> FolderWriter.JSON? {
                guard line.hasPrefix(key + ":") else { return nil }
                return FolderWriter.parse(String(line.dropFirst(key.count + 1)).trimmingCharacters(in: .whitespaces))
            }
            if let v = value("name")?.string { name = v }
            if let v = value("kind")?.string { kind = v }
            if let v = value("aliases")?.array { aliases = v.compactMap(\.string) }
        }
        return .init(name: name, kind: kind, aliases: aliases)
    }

    /// The header's `cover` value (a path relative to the file), "" when it has none.
    static func headerCover(_ text: String) -> String {
        for raw in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).dropFirst() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line == "---" { break }
            guard line.hasPrefix("cover:") else { continue }
            return FolderWriter.parse(String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces))?.string ?? ""
        }
        return ""
    }

    /// The header's `meta.file` (a PDF or video's place in the folder), or nil.
    static func headerFile(_ text: String) -> String? {
        var inMeta = false
        for raw in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).dropFirst() {
            let line = String(raw)
            if line.trimmingCharacters(in: .whitespaces) == "---" { break }
            if !line.hasPrefix(" ") {
                inMeta = line.hasPrefix("meta:")
                // Senapso writes meta on one line: meta: {"file":"Docs/a.pdf"}
                let rest = inMeta ? String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces) : ""
                if !rest.isEmpty { return FolderWriter.parse(rest)?["file"]?.string }
                continue
            }
            guard inMeta else { continue }
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("file:") else { continue }
            return FolderWriter.parse(String(t.dropFirst(5)).trimmingCharacters(in: .whitespaces))?.string
        }
        return nil
    }

    static func scan(root: URL, previous: [String: FolderIndexEntry]) -> Result {
        scan(root: root, previous: previous, previousFound: [:], ingest: false).0
    }

    /// The Senapso files, plus (when `ingest`) the person's own files that can hold links
    /// (part 3): unchanged ones keep their links, changed ones come back `stale` for
    /// `FolderSources.ingest` to read in full.
    static func scan(root: URL, previous: [String: FolderIndexEntry], previousFound: [String: FoundEntry],
                     ingest: Bool) -> (Result, [String: FoundEntry]) {
        let (result, found, _, _) = scanCounting(root: root, previous: previous, previousFound: previousFound, ingest: ingest)
        return (result, found)
    }

    /// `scan`, plus how many Senapso files iCloud hasn't downloaded yet. Those are never opened
    /// here (opening one waits for its download, which on an iPhone with thousands of files
    /// kept "Reading…" up for many minutes): Senapso asks iCloud for them and keeps their last
    /// known entry meanwhile; a file it has never seen joins on a later read.
    static func scanCounting(root: URL, previous: [String: FolderIndexEntry], previousFound: [String: FoundEntry],
                             ingest: Bool) -> (Result, [String: FoundEntry], Int, [String: FolderShow.BrokenFile]) {
        let scoped = root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else {
            return (.failure("Senapso can’t find this folder. It may have moved or been renamed: use ⋯ › Pick again."), [:], 0, [:])
        }
        let keys: [URLResourceKey] = [.isDirectoryKey, .contentModificationDateKey, .fileSizeKey,
                                      .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]
        var waiting = 0
        guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsPackageDescendants]) else {
            return (.failure("Senapso can’t open this folder right now. If this stays, use ⋯ › Pick again."), [:], 0, [:])
        }
        let base = root.standardizedFileURL.path
        var out: [String: FolderIndexEntry] = [:]
        var found: [String: FoundEntry] = [:]
        var changed = Set<String>()
        // Senapso files that can't be read: plain cards (the one rule, FolderShow).
        var broken: [String: FolderShow.BrokenFile] = [:]
        func markBroken(_ path: String, _ kind: FolderShow.Kind?, _ modified: Double) {
            if case .broken(let reason) = kind { broken[path] = .init(reason: reason, modified: modified) }
        }
        func maybeFound(_ path: String, _ modified: Double, _ size: Int) {
            let media = FolderIngest.fileType(path) != nil
            guard ingest, media || size <= FolderIngest.maxFileBytes else { return }
            if let old = previousFound[path], old.gone != true, old.modified == modified, old.size == size, old.stale != true { found[path] = old; return }
            found[path] = FoundEntry(modified: modified, size: size, links: previousFound[path]?.links ?? [], stale: true,
                                     note: previousFound[path]?.note, file: previousFound[path]?.file)
        }
        for case let url as URL in walker {
            var name = url.lastPathComponent
            let values = try? url.resourceValues(forKeys: Set(keys))
            if values?.isDirectory == true {
                if skipsDirectory(name) { walker.skipDescendants() }
                continue
            }
            // An iCloud stand-in (".name.md.icloud"): the real file isn't on this device yet.
            if name.hasPrefix("."), name.hasSuffix(".md.icloud") {
                name = String(name.dropFirst().dropLast(7))
                let real = url.deletingLastPathComponent().appendingPathComponent(name)
                let full = real.standardizedFileURL.path
                guard full.hasPrefix(base + "/") else { continue }
                let path = String(full.dropFirst(base.count + 1))
                if let old = previous[path] { out[path] = old } else { markBroken(path, FolderShow.fileKind(path, head: nil, notDownloaded: true), 0) }
                try? fm.startDownloadingUbiquitousItem(at: real)
                waiting += 1
                continue
            }
            // A PDF or video iCloud hasn't downloaded: still an item (never downloaded here).
            if ingest, name.hasPrefix("."), name.hasSuffix(".icloud"), FolderIngest.fileType(String(name.dropFirst().dropLast(7))) != nil {
                let real = url.deletingLastPathComponent().appendingPathComponent(String(name.dropFirst().dropLast(7)))
                let full = real.standardizedFileURL.path
                guard full.hasPrefix(base + "/") else { continue }
                let path = String(full.dropFirst(base.count + 1))
                let old = previousFound[path]
                maybeFound(path, old?.modified ?? values?.contentModificationDate?.timeIntervalSince1970 ?? 0, old?.size ?? 0)
                continue
            }
            let isMD = name.lowercased().hasSuffix(".md") && !name.hasPrefix(".")
            guard isMD || (ingest && (FolderIngest.ingestType(name) != nil || FolderIngest.fileType(name) != nil)) else { continue }
            let full = url.standardizedFileURL.path
            guard full.hasPrefix(base + "/") else { continue }
            let path = String(full.dropFirst(base.count + 1))
            let modified = values?.contentModificationDate?.timeIntervalSince1970 ?? 0
            let size = values?.fileSize ?? 0
            guard isMD else { maybeFound(path, modified, size); continue }
            let isEntity = path.hasPrefix("people/") || path.hasPrefix("places/")
            // A written note Senapso made into an item: still read for the links it lists.
            let note = ingest ? previousFound[path]?.note : nil
            // An item file read before covers were kept: its head is read again for the
            // cover only, without counting it as changed.
            var coverOnly: FolderIndexEntry?
            if let old = previous[path], old.modified == modified, old.size == size, !(isEntity && old.ent == nil) {
                if isEntity || old.cover != nil {
                    out[path] = old
                    if let note, note == old.id { maybeFound(path, modified, size) }
                    continue
                }
                coverOnly = old
            }
            if ingest, let kept = previousFound[path], kept.modified == modified, kept.size == size, kept.stale != true {
                found[path] = kept
                continue
            }
            // In iCloud but not downloaded: ask for it, keep the last known entry, read it next time.
            if values?.isUbiquitousItem == true, let state = values?.ubiquitousItemDownloadingStatus, state != .current {
                if let old = previous[path] { out[path] = old } else { markBroken(path, FolderShow.fileKind(path, head: nil, notDownloaded: true), modified) }
                try? fm.startDownloadingUbiquitousItem(at: url)
                waiting += 1
                continue
            }
            guard let handle = try? FileHandle(forReadingFrom: url) else {
                markBroken(path, FolderShow.fileKind(path, head: nil), modified)
                continue
            }
            let head = (try? handle.read(upToCount: 4096)) ?? Data()
            try? handle.close()
            let text = String(decoding: head, as: UTF8.self)
            if var old = coverOnly {
                old.cover = headerCover(text)
                old.file = headerFile(text)
                out[path] = old
                if let note, note == old.id { maybeFound(path, modified, size) }
                continue
            }
            let kind = FolderShow.fileKind(path, head: text)
            if case .broken = kind { markBroken(path, kind, modified); continue }
            let id: String? = { switch kind { case .item(let i), .entity(let i): return i; default: return nil } }()
            if let id {
                var entry = FolderIndexEntry(id: id, modified: modified, size: size)
                if isEntity { entry.ent = headerEntity(text) } else {
                    entry.cover = headerCover(text)
                    entry.file = headerFile(text)
                }
                out[path] = entry
                changed.insert(id)
                if let note, note == id { maybeFound(path, modified, size) }
            } else {
                maybeFound(path, modified, size)
            }
        }
        // PDFs and videos that left their place: kept (marked gone) so a renamed or moved one
        // keeps its item (`FolderSources.ingest` matches it by size and date).
        if ingest {
            for (path, old) in previousFound where old.file != nil && found[path] == nil {
                var g = old
                g.gone = true
                g.stale = nil
                found[path] = g
            }
        }
        return (.success(out, changed), found, waiting, broken)
    }
}

// MARK: - The folder list shared between Mac, iPad and iPhone

/// iCloud Drive folders added on any Apple device show on the others (decided Nov 28 2026,
/// built Dec 3 2026 with plan step 4). Only names and iCloud Drive places are shared, through
/// iCloud's small key-value store: each device still asks for access once (Apple requires
/// the person to pick a folder on each device). Removing a folder on one device forgets it
/// on the others too; its files are never touched. Folders outside iCloud Drive (a Mac-only
/// folder, Dropbox) stay on the device that added them: the other devices can't reach them
/// at the same place.
extension FolderSources {
    /// One shared folder, keyed by its place ("iCloud Drive/Senapso Library").
    struct SharedFolder: Codable, Equatable, Identifiable {
        var id: String { place }
        var place: String
        var name: String
        /// When it was last added or removed on any device.
        var changedAt: Date
        var removed: Bool?
    }

    nonisolated static let sharedKey = "senapso.folders.shared"

    /// Only iCloud Drive folders: the same place on every Apple device.
    nonisolated static func isShareable(_ place: String) -> Bool {
        place == "iCloud Drive" || place.hasPrefix("iCloud Drive/")
    }

    /// The shared list as iCloud holds it now.
    var sharedFolders: [SharedFolder] {
        // Senapso Dev has no iCloud: it never offers, shares or forgets the real folders.
        if AppIdentity.isDev { return [] }
        guard let data = NSUbiquitousKeyValueStore.default.data(forKey: Self.sharedKey),
              let list = try? JSONDecoder().decode([SharedFolder].self, from: data) else { return [] }
        return list
    }

    /// Shared folders this device hasn't been given access to yet ("Allow access" in Folders).
    var sharedAwaitingAccess: [SharedFolder] {
        _ = sharedRevision  // redraws when the list changes
        let here = Set(folders.map(\.displayPath))
        return sharedFolders.filter { $0.removed != true && !here.contains($0.place) }
    }

    private func saveShared(_ list: [SharedFolder]) {
        if AppIdentity.isDev { return }
        guard let data = try? JSONEncoder().encode(list) else { return }
        NSUbiquitousKeyValueStore.default.set(data, forKey: Self.sharedKey)
        NSUbiquitousKeyValueStore.default.synchronize()
        sharedRevision += 1
    }

    func share(_ folder: Folder) {
        guard Self.isShareable(folder.displayPath) else { return }
        var list = sharedFolders.filter { $0.place != folder.displayPath }
        list.append(.init(place: folder.displayPath, name: folder.name, changedAt: Date()))
        saveShared(list)
    }

    func unshare(_ folder: Folder) {
        guard Self.isShareable(folder.displayPath) else { return }
        var list = sharedFolders.filter { $0.place != folder.displayPath }
        list.append(.init(place: folder.displayPath, name: folder.name, changedAt: Date(), removed: true))
        saveShared(list)
    }

    /// At launch: listen for changes from the other devices and bring both lists in step.
    func startSharing() {
        if AppIdentity.isDev { return }
        NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: NSUbiquitousKeyValueStore.default, queue: .main
        ) { _ in
            Task { @MainActor in FolderSources.shared.mergeShared() }
        }
        NSUbiquitousKeyValueStore.default.synchronize()
        mergeShared()
    }

    /// A folder removed on another device after it was added here is forgotten here too.
    /// A folder this device has that the list doesn't (added before sharing existed, or
    /// added again here after an older removal) joins the list.
    func mergeShared() {
        var list = sharedFolders
        var changed = false
        for folder in folders where Self.isShareable(folder.displayPath) {
            if let entry = list.first(where: { $0.place == folder.displayPath }) {
                if entry.removed == true, entry.changedAt > folder.addedAt {
                    folderLog.notice("folder \(folder.name, privacy: .public) was removed on another device")
                    forget(folder.id)
                } else if entry.removed == true {
                    list.removeAll { $0.place == folder.displayPath }
                    list.append(.init(place: folder.displayPath, name: folder.name, changedAt: folder.addedAt))
                    changed = true
                }
            } else {
                list.append(.init(place: folder.displayPath, name: folder.name, changedAt: folder.addedAt))
                changed = true
            }
        }
        if changed { saveShared(list) } else { sharedRevision += 1 }
    }
}
