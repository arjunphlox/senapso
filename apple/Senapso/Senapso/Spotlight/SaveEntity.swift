import AppIntents
import CoreSpotlight
import CoreTransferable
import Foundation
import SwiftData
import UniformTypeIdentifiers

// Saves and saved views as App Intents entities (HIG row 1, Dec 15 2026; WWDC26 session 240).
// Spotlight finds them (`SpotlightIndexer` puts them in a named index), a tapped result
// opens them (`OpenSaveIntent`, `OpenSavedViewIntent`), and Siri can resolve them by name
// or as "this" (the detail view's user activity carries the open save's identifier).

/// One save. Its identifier is the save's slug, the same one `senapso://item/<slug>` and
/// the save's file in the folder use, so the index entry, the link and the file agree.
nonisolated struct SaveEntity: IndexedEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(
        name: "Save", numericFormat: "\(placeholder: .int) saves")
    static let defaultQuery = SaveEntityQuery()

    let id: String

    @Property(title: "Title")
    var title: String

    /// `typeface`, `website`, `place`… as the card shows it ("Typeface").
    @Property(title: "Kind")
    var kind: String

    @Property(title: "Tags")
    var tags: [String]

    /// The save's place tags (the search bar's "Place"), plus a place card's city and country.
    @Property(title: "Place")
    var place: String?

    /// The person's own note on the save (the Notes card).
    @Property(title: "Note")
    var note: String?

    @Property(title: "Summary")
    var summary: String?

    @Property(title: "Link")
    var link: URL?

    var domain: String?
    var addedAt: Date
    var openedAt: Date?
    /// A small JPEG of the cover (about 180 px), or nil.
    var cover: Data?

    init(id: String, title: String, kind: String, tags: [String], place: String?, note: String?,
         summary: String?, link: URL?, domain: String?, addedAt: Date, openedAt: Date?, cover: Data?) {
        self.id = id
        self.domain = domain
        self.addedAt = addedAt
        self.openedAt = openedAt
        self.cover = cover
        self.title = title
        self.kind = kind
        self.tags = tags
        self.place = place
        self.note = note
        self.summary = summary
        self.link = link
    }

    var displayRepresentation: DisplayRepresentation {
        let subtitle = [kind, domain].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · ")
        return DisplayRepresentation(
            title: "\(title.isEmpty ? "Untitled save" : title)",
            subtitle: subtitle.isEmpty ? nil : "\(subtitle)",
            image: cover.map { DisplayRepresentation.Image(data: $0) } ?? DisplayRepresentation.Image(systemName: "square.on.square"))
    }

    /// Everything Spotlight matches on. Built on `defaultAttributeSet` (a fresh set hides
    /// entities from results, Apple FB16044433).
    var attributeSet: CSSearchableItemAttributeSet {
        let a = defaultAttributeSet
        a.title = title
        a.displayName = title
        a.keywords = tags + [kind]
        a.namedLocation = place
        a.comment = note
        a.contentDescription = summary ?? note
        a.url = link
        a.contentCreationDate = addedAt
        a.addedDate = addedAt
        a.lastUsedDate = openedAt
        a.thumbnailData = cover
        if let domain { a.publishers = [domain] }
        a.setValue(kind as NSString, forCustomKey: Self.kindKey)
        return a
    }

    /// The detail view's user activity (listed under `NSUserActivityTypes` in Info.plist).
    static let viewingActivity = "com.arjunphlox.Senapso.viewSave"

    nonisolated(unsafe) static let kindKey = CSCustomAttributeKey(keyName: "com_arjunphlox_Senapso_save_kind")!
}

extension SaveEntity {
    /// The entity for a save as the library holds it. Reads stored fields only (no `Item`
    /// extensions, which are main-actor), so the indexer can build entities off the main
    /// thread, as `WidgetCacheWriter` does. `cover` comes from `SpotlightIndexer.thumbnail`.
    nonisolated static func make(_ item: Item, cover: Data?) -> SaveEntity {
        let tags = ItemTag.decode(item.tagsJSON)
        var places = tags.filter { $0.category == "location" }.map(\.name)
        if item.kind == "place", let json = item.metadataJSON,
           let meta = try? JSONDecoder().decode(PlaceMeta.self, from: Data(json.utf8)) {
            places += [meta.city, meta.country].compactMap { $0 }
        }
        var seen = Set<String>()
        places = places.filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        let names = tags.filter { $0.category != "location" }.map(\.name)
        let note = item.bodyMarkdown?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let summary = item.summary ?? ""
        return SaveEntity(
            id: item.slug,
            title: item.title,
            kind: kindName(item.kind),
            tags: Array(Set(names)).sorted(),
            place: places.isEmpty ? nil : places.joined(separator: ", "),
            note: note.isEmpty ? nil : String(note.prefix(2000)),
            summary: summary.isEmpty ? nil : summary,
            link: item.sourceURL.flatMap(URL.init(string:)),
            domain: item.domain,
            addedAt: item.addedAt,
            openedAt: item.lastOpenedAt,
            cover: cover)
    }

    /// "typeface" → "Typeface"; the default `link` kind reads as "Link".
    nonisolated static func kindName(_ kind: String) -> String {
        kind.isEmpty ? "Link" : kind.prefix(1).uppercased() + kind.dropFirst()
    }

    /// What "share this" sends: the title and the link.
    nonisolated var shareText: String {
        [title, link?.absoluteString].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: "\n")
    }
}

extension SaveEntity: Transferable {
    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation(exporting: \.shareText)
    }
}

/// Finds saves for Siri and Shortcuts: by identifier, by words, and recent ones to suggest.
/// Spotlight's own reindex requests come here too.
nonisolated struct SaveEntityQuery: EntityStringQuery, IndexedEntityQuery {
    @MainActor
    func entities(for identifiers: [String]) async throws -> [SaveEntity] {
        guard let context = SenapsoStore.live?.mainContext else { return [] }
        let wanted = identifiers
        let items = (try? context.fetch(FetchDescriptor<Item>(predicate: #Predicate { wanted.contains($0.slug) }))) ?? []
        return Self.unique(items).map { SaveEntity.make($0, cover: SpotlightIndexer.thumbnail(for: $0)) }
    }

    @MainActor
    func entities(matching string: String) async throws -> [SaveEntity] {
        guard let context = SenapsoStore.live?.mainContext else { return [] }
        let words = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return [] }
        var d = FetchDescriptor<Item>(
            predicate: #Predicate { $0.title.localizedStandardContains(words) },
            sortBy: [SortDescriptor(\.addedAt, order: .reverse)])
        d.fetchLimit = 20
        var items = (try? context.fetch(d)) ?? []
        if items.isEmpty {
            // Siri may mishear a name ("comet a" for KOMETA). Try a loose match on titles.
            var all = FetchDescriptor<Item>(sortBy: [SortDescriptor(\.addedAt, order: .reverse)])
            all.propertiesToFetch = [\.title, \.slug, \.addedAt]
            let pool = (try? context.fetch(all)) ?? []
            items = LooseMatch.rank(pool, query: words, name: { $0.title }, limit: 20)
        }
        return Self.unique(items).map { SaveEntity.make($0, cover: SpotlightIndexer.thumbnail(for: $0)) }
    }

    @MainActor
    func suggestedEntities() async throws -> [SaveEntity] {
        guard let context = SenapsoStore.live?.mainContext else { return [] }
        var d = FetchDescriptor<Item>(sortBy: [SortDescriptor(\.addedAt, order: .reverse)])
        d.fetchLimit = 12
        let items = (try? context.fetch(d)) ?? []
        return Self.unique(items).map { SaveEntity.make($0, cover: SpotlightIndexer.thumbnail(for: $0)) }
    }

    func reindexEntities(for identifiers: [String], indexDescription: CSSearchableIndexDescription) async throws {
        await SpotlightIndexer.shared.reindex(slugs: identifiers)
    }

    func reindexAllEntities(indexDescription: CSSearchableIndexDescription) async throws {
        await SpotlightIndexer.shared.reindexAll()
    }

    /// One entity per slug (a library can hold two rows for one save until dedupe runs).
    @MainActor
    private static func unique(_ items: [Item]) -> [Item] {
        var seen = Set<String>()
        return items.filter { !$0.slug.isEmpty && seen.insert($0.slug).inserted }
    }
}

// MARK: - Saved views

/// One saved view (a canvas in the folder's `canvases/`). Named `SavedViewEntity` because
/// the widget extension has its own `ViewEntity` for its picker.
nonisolated struct SavedViewEntity: IndexedEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(
        name: "Saved view", numericFormat: "\(placeholder: .int) saved views")
    static let defaultQuery = SavedViewQuery()

    let id: String

    @Property(title: "Name")
    var name: String

    @Property(title: "Saves")
    var count: Int

    init(id: String, name: String, count: Int) {
        self.id = id
        self.name = name
        self.count = count
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(name)",
            subtitle: count == 1 ? "1 save" : "\(count) saves",
            image: .init(systemName: "rectangle.stack"))
    }

    var attributeSet: CSSearchableItemAttributeSet {
        let a = defaultAttributeSet
        a.title = name
        a.displayName = name
        a.keywords = ["view", "saved view", "canvas"]
        return a
    }
}

nonisolated struct SavedViewQuery: EntityStringQuery, IndexedEntityQuery {
    /// Every saved view this device knows, as the view menu lists them.
    @MainActor
    static func all() -> [SavedViewEntity] {
        let store = CanvasStore.shared
        return store.canvases
            .filter { !$0.id.hasPrefix("local-screenshot") }
            .map { entry in
                let name = entry.name.isEmpty ? "Untitled view" : entry.name
                return SavedViewEntity(id: entry.id, name: name,
                                       count: store.slugs(of: entry.id)?.count ?? entry.cards ?? 0)
            }
    }

    @MainActor
    func entities(for identifiers: [String]) async throws -> [SavedViewEntity] {
        Self.all().filter { identifiers.contains($0.id) }
    }

    @MainActor
    func entities(matching string: String) async throws -> [SavedViewEntity] {
        let views = Self.all()
        let exact = views.filter { $0.name.localizedStandardContains(string) }
        return exact.isEmpty ? LooseMatch.rank(views, query: string, name: { $0.name }, limit: 10) : exact
    }

    @MainActor
    func suggestedEntities() async throws -> [SavedViewEntity] { Self.all() }

    func reindexEntities(for identifiers: [String], indexDescription: CSSearchableIndexDescription) async throws {
        await SpotlightIndexer.shared.reindexViews()
    }

    func reindexAllEntities(indexDescription: CSSearchableIndexDescription) async throws {
        await SpotlightIndexer.shared.reindexViews()
    }
}

// MARK: - Loose matching

/// Finds names close to what Siri heard, for when a plain "contains" finds nothing.
/// Case, accents, spaces and punctuation are ignored, and a few letters may differ:
/// none up to 3 letters, 1 up to 7, then 2. "comet a" finds "KOMETA Typefaces".
nonisolated enum LooseMatch {
    static func fold(_ s: String) -> [Character] {
        Array(s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .filter { $0.isLetter || $0.isNumber })
    }

    static func allowedEdits(_ length: Int) -> Int {
        length <= 3 ? 0 : (length <= 7 ? 1 : 2)
    }

    /// The fewest edits that turn `query` into some run of letters inside `text`
    /// (approximate substring match, Sellers' algorithm).
    static func distance(_ query: [Character], in text: [Character], cap: Int) -> Int {
        guard !query.isEmpty else { return 0 }
        var prev = Array(0...query.count)
        var best = prev[query.count]
        var cur = prev
        for t in text {
            cur[0] = 0
            for i in 1...query.count {
                let cost = query[i - 1] == t ? 0 : 1
                cur[i] = min(prev[i - 1] + cost, prev[i] + 1, cur[i - 1] + 1)
            }
            best = min(best, cur[query.count])
            if best == 0 { return 0 }
            swap(&prev, &cur)
        }
        return min(best, cap + 1)
    }

    /// The elements whose name is within the allowed edits, closest first, keeping the
    /// input order (newest first) among equals.
    static func rank<T>(_ pool: [T], query: String, name: (T) -> String, limit: Int) -> [T] {
        let q = fold(query)
        let cap = allowedEdits(q.count)
        guard !q.isEmpty else { return [] }
        let scored = pool.enumerated().compactMap { (i, e) -> (Int, Int, T)? in
            let d = distance(q, in: fold(name(e)), cap: cap)
            return d <= cap ? (d, i, e) : nil
        }
        return scored.sorted { ($0.0, $0.1) < ($1.0, $1.1) }.prefix(limit).map(\.2)
    }
}
