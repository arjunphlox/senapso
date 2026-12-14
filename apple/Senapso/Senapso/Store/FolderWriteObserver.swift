import Foundation
import SwiftData
import os

/// Finds saves, edits and deletes in SwiftData history and hands them to `FolderSources`
/// (folder engine plan 4b, part 2). Its own history position means it sees every change:
/// made here, pulled from the web, or arriving from another Apple device through CloudKit.
/// Opening an item (last opened, open count) is not an edit and writes nothing.
///
/// The first run only records the time (a baseline), so turning writes on never rewrites
/// the folder: only changes made after it are written.
@MainActor
final class FolderWriteObserver {
    static let shared = FolderWriteObserver()
    private static let tokenKey = "senapso.folderWrites.token"
    private static let sinceKey = "senapso.folderWrites.since"
    /// Fields whose change alone is not an edit. `enrichment_status` alone is the background
    /// queue moving an item on (awaiting_ai → awaiting_open): bookkeeping, not content. On
    /// Dec 14 2026 one Mac launch moved 4,490 items that way and rewrote all their files,
    /// which iCloud then pushed to the iPhone to read again (heat, a 28 s launch). The file
    /// takes the new value with the item's next real edit.
    nonisolated private static let notEdits: Set<String> = ["last_opened_at", "open_count", "enrichment_status"]

    private var container: ModelContainer?
    private var debounce: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var running = false
    private var again = false

    func start(container: ModelContainer) {
        guard self.container == nil else { return }
        self.container = container
        // Part 3: items made from a folder's own files are saved here; read any waiting now.
        FolderSources.shared.modelContainer = container
        FolderSources.shared.ingestAll()
        // Grid part 1: changed Senapso files waiting to be read (edits made outside Senapso).
        for folder in FolderSources.shared.folders { FolderSources.shared.readChanged(folder.id) }
        NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { FolderWriteObserver.shared.scheduleSoon() }
        }
        // didSave doesn't fire for every save path (autosave can lag), so also look every 20 s.
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                await self?.run()
            }
        }
        scheduleSoon()
    }

    /// App came to the front: look now.
    func poke() { scheduleSoon() }

    private func scheduleSoon() {
        debounce?.cancel()
        debounce = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await self?.run()
        }
    }

    private func run() async {
        guard let container else { return }
        if running { again = true; return }
        running = true
        defer { running = false }
        // Share-sheet saves already wrote their file: take those first, so they aren't written twice.
        FolderSources.shared.adoptExtensionWrites()
        // Once a day: can every folder still be written to? (plan step 2)
        FolderSources.shared.dailyWriteCheck()
        // Writes a folder refused earlier (or that had nowhere to go): try them again.
        FolderSources.shared.oweCatchUpOnce(context: container.mainContext)
        await FolderSources.shared.writePending(context: container.mainContext)
        repeat {
            again = false
            let tokenData = UserDefaults.standard.data(forKey: Self.tokenKey)
            // Baseline: the first run only notes the time; history after it is what gets written.
            guard let since = UserDefaults.standard.object(forKey: Self.sinceKey) as? Double else {
                UserDefaults.standard.set(Date.now.timeIntervalSince1970, forKey: Self.sinceKey)
                return
            }
            let scanned: ([(UUID, Change)], Set<UUID>, Data?)
            do {
                scanned = try await Task.detached(priority: .utility, operation: {
                    try Self.scan(container: container, after: tokenData, since: Date(timeIntervalSince1970: since))
                }).value
            } catch {
                folderLog.error("history read failed: \(String(describing: error), privacy: .public)")
                return
            }
            let (all, imported, last) = scanned
            // Changes that only arrived through iCloud from another Apple device: that device
            // wrote its own file (the folders are shared through iCloud Drive), so writing it
            // again here doubles the work. On Dec 2 2026 the Mac's image pass changed ~7,900
            // items and the iPhone rewrote every file on its main thread, which made it crawl.
            // Kept: a new item no folder here has a file for yet (made on a device with no
            // folder added), so it still becomes a file.
            let changes = all.filter { change in
                guard imported.contains(change.0) else { return true }
                return change.1 == .changed && FolderSources.shared.canWrite && !Self.hasFile(change.0)
            }
            if all.count != changes.count {
                folderLog.info("history: \(all.count - changes.count) change(s) from other devices left to them")
            }
            if !changes.isEmpty {
                folderLog.info("history: \(changes.count) item change(s), can write: \(FolderSources.shared.canWrite)")
            }
            if let last { UserDefaults.standard.set(last, forKey: Self.tokenKey) }
            // Nothing to write to: remember what is owed, then move the history position on.
            guard FolderSources.shared.canWrite, !changes.isEmpty else {
                FolderSources.shared.owe(changes.filter { $0.1 == .changed }.map(\.0))
                continue
            }
            let sources = FolderSources.shared
            let context = container.mainContext
            sources.beginWriteBatch()
            defer { sources.endWriteBatch() }
            for (id, kind) in changes {
                switch kind {
                case .deleted:
                    // A duplicate row removed while the item lives on (launch pass,
                    // `collapseDuplicateIDs`): its file stays where it is.
                    var alive = FetchDescriptor<Item>(predicate: #Predicate { $0.id == id })
                    alive.fetchLimit = 1
                    if ((try? context.fetchCount(alive)) ?? 0) > 0 { continue }
                    sources.trash(itemID: id)
                case .changed:
                    var d = FetchDescriptor<Item>(predicate: #Predicate { $0.id == id })
                    d.fetchLimit = 1
                    if let item = try? context.fetch(d).first { sources.write(item) }
                }
                await Task.yield()
            }
        } while again
    }

    nonisolated enum Change: Sendable, Equatable { case changed, deleted }

    /// A folder here already holds this item's file (known from the folder index or a
    /// past write; no disk read, so it stays cheap for thousands of items).
    private static func hasFile(_ id: UUID) -> Bool {
        let sources = FolderSources.shared
        return !sources.locations(for: id).isEmpty || sources.written[id.uuidString.lowercased()] != nil
    }

    /// Item changes after `tokenData` (latest wins per item), the items whose every change
    /// came through iCloud from another Apple device, and the newest history token.
    nonisolated private static func scan(container: ModelContainer, after tokenData: Data?, since: Date) throws -> ([(UUID, Change)], Set<UUID>, Data?) {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        var descriptor = HistoryDescriptor<DefaultHistoryTransaction>()
        if let tokenData, let token = try? JSONDecoder().decode(DefaultHistoryToken.self, from: tokenData) {
            descriptor.predicate = #Predicate { $0.token > token }
        } else {
            descriptor.predicate = #Predicate { $0.timestamp > since }
        }
        let transactions = try context.fetchHistory(descriptor)
        var order: [UUID] = []
        var latest: [UUID: Change] = [:]
        var last: DefaultHistoryToken?
        var idFor: [PersistentIdentifier: UUID?] = [:]
        func itemID(_ pid: PersistentIdentifier) -> UUID? {
            if let known = idFor[pid] { return known }
            var d = FetchDescriptor<Item>(predicate: #Predicate { $0.persistentModelID == pid })
            d.fetchLimit = 1
            let id = (try? context.fetch(d))?.first?.id
            idFor[pid] = .some(id)
            return id
        }
        var local = Set<UUID>()
        var isImport = false
        func note(_ id: UUID, _ c: Change) {
            if latest[id] == nil { order.append(id) }
            latest[id] = c
            if !isImport { local.insert(id) }
        }
        for transaction in transactions {
            last = transaction.token
            // CloudKit's own author: changes it brings from other devices.
            isImport = transaction.author?.hasPrefix("NSCloudKitMirroringDelegate") == true
            for change in transaction.changes {
                switch change {
                case .insert(let insert as DefaultHistoryInsert<Item>):
                    if let id = itemID(insert.changedPersistentIdentifier) { note(id, .changed) }
                case .update(let update as DefaultHistoryUpdate<Item>):
                    let fields = Set(update.updatedAttributes.compactMap { SyncWire.fieldForKeyPath[$0] ?? SyncWire.folderOnlyFieldForKeyPath[$0] })
                    guard !fields.isEmpty, !fields.isSubset(of: notEdits), let id = itemID(update.changedPersistentIdentifier) else { continue }
                    note(id, .changed)
                case .delete(let delete as DefaultHistoryDelete<Item>):
                    if let id = delete.tombstone[\.id] as? UUID { note(id, .deleted) }
                default:
                    continue
                }
            }
        }
        return (order.compactMap { id in latest[id].map { (id, $0) } },
                Set(order).subtracting(local),
                last.flatMap { try? JSONEncoder().encode($0) })
    }
}

/// Marks an item when its images or snippets change, so the change shows up in
/// SwiftData history as an Item update that `FolderWriteObserver` writes to the item's
/// file (child rows don't name their item once they're deleted).
enum SyncChildTracking {
    static let install: Void = {
        NotificationCenter.default.addObserver(forName: ModelContext.willSave, object: nil, queue: nil) { note in
            guard Thread.isMainThread, let context = note.object as? ModelContext else { return }
            nonisolated(unsafe) let saving = context
            MainActor.assumeIsolated { mark(saving) }
        }
    }()

    private static func mark(_ context: ModelContext) {
        let now = Date.now
        var images = Set<PersistentIdentifier>()
        var snippets = Set<PersistentIdentifier>()
        for model in context.insertedModelsArray + context.changedModelsArray + context.deletedModelsArray {
            if let image = model as? ItemImage, let item = image.item, !item.isDeleted, images.insert(item.persistentModelID).inserted {
                item.imagesChangedAt = now
            } else if let snippet = model as? Snippet, let item = snippet.item, !item.isDeleted, snippets.insert(item.persistentModelID).inserted {
                item.snippetsChangedAt = now
            }
        }
    }
}
