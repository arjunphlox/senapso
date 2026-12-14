import CoreData
import Foundation
import SwiftData

enum SeedData {

    /// Bump when seed URLs or metadata change so persisted stores re-fetch OG covers.
    private static let catalogVersion = 3
    private static let catalogVersionKey = "senapso.seedCatalogVersion"

    /// Outcome of the launch-time slug dedupe / stale-seed cleanup pass.
    struct DedupeResult: Sendable {
        let countBefore: Int
        let countAfter: Int
        var removedCount: Int { countBefore - countAfter }
    }

    static var previewContainer: ModelContainer = {
        let schema = Schema([Item.self, ItemImage.self, Snippet.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try! ModelContainer(for: schema, configurations: [config])
        let ctx = ModelContext(container)
        for item in makeSeedItems() { insertItemGraph(item, in: ctx) }
        try! ctx.save()
        return container
    }()

    static var sampleItem: Item { makeSeedItems()[0] }

    /// Item with AI enrichment output for previews and screenshot fixtures.
    static var enrichedSampleItem: Item {
        let item = Item(
            slug: "figma-auto-layout-guide",
            title: "Auto Layout Demystified",
            sourceURL: "https://www.figma.com/blog/design-systems-101-what-is-a-design-system/",
            domain: "figma.com",
            summary: "A comprehensive walkthrough of Figma's auto layout — constraints, gap, padding, and frame resizing.",
            enrichmentStatus: "candidates_done",
            whySavedSuggestionsJSON: EnrichmentService.encodeWhySavedSuggestions([
                "layout-reference",
                "auto-layout-patterns",
                "design-system-tips",
            ])
        )
        item.tags = [
            ItemTag(name: "tutorial", category: "format", weight: 0.9, source: "rule"),
            ItemTag(name: "figma", category: "tool", weight: 0.95, source: "rule"),
            ItemTag(name: "teal", category: "color", weight: 0.85, source: "ai"),
            ItemTag(name: "minimalist", category: "style", weight: 0.7, source: "ai"),
            ItemTag(name: "calm", category: "mood", weight: 0.6, source: "ai"),
        ]
        item.snippets = [
            Snippet(text: "Auto layout handles the hardest part of responsive design.", source: "ai"),
            Snippet(text: "Constraints and padding work together in Figma frames.", source: "ai"),
        ]
        return item
    }

    /// True for preview / screenshot / test stores that never sync to iCloud.
    static func isInMemory(_ context: ModelContext) -> Bool {
        context.container.configurations.allSatisfy(\.isStoredInMemoryOnly)
    }

    private static let demoSeedsRemovedKey = "senapso.demoSeedsRemoved.v1"
    private static let entitiesDecodedKey = "senapso.entitiesDecoded.v1"

    /// Both one-time cleanups have run: a launch only needs the duplicate-slug check.
    static var oneTimeLaunchWorkDone: Bool {
        UserDefaults.standard.bool(forKey: demoSeedsRemovedKey)
            && UserDefaults.standard.bool(forKey: entitiesDecodedKey)
    }

    /// The usual launch: the slugs are read off the main thread, after the window is up,
    /// and the main thread is used only when a slug is held twice (rare: CloudKit
    /// delivering one item from two devices). Reading every slug on the main thread before
    /// the window held the first frame ~200 ms on the Mac (Dec 11 2026 launch profile).
    static func checkDuplicateSlugsInBackground(_ container: ModelContainer) {
        Task.detached(priority: .utility) {
            guard Self.hasDuplicateSlugs(container) else { return }
            await MainActor.run { _ = prepareSyncedStore(in: container.mainContext) }
        }
    }

    /// A slug or an id held by two rows. Both are removed by the pass, so a hit doesn't
    /// come back at the next launch (Dec 11 2026: when same-id pairs were kept, one pair
    /// woke the pass at every launch for nothing).
    nonisolated static func hasDuplicateSlugs(_ container: ModelContainer) -> Bool {
        let ctx = ModelContext(container)
        var slugsOnly = FetchDescriptor<Item>()
        slugsOnly.propertiesToFetch = [\.slug, \.id]
        var slugs = Set<String>(), ids = Set<UUID>()
        for item in (try? ctx.fetch(slugsOnly)) ?? [] {
            if !slugs.insert(item.slug).inserted || !ids.insert(item.id).inserted { return true }
        }
        return false
    }

    /// Same check after each CloudKit import, while the app runs: a device whose library is
    /// still arriving from iCloud can read an item from its folder file just before the
    /// same item arrives (iPhone, Dec 14 2026: 78 pairs on a fresh install).
    static func watchCloudKitImports(_ container: ModelContainer) {
        guard !watchingImports else { return }
        watchingImports = true
        NotificationCenter.default.addObserver(
            forName: NSPersistentCloudKitContainer.eventChangedNotification, object: nil, queue: .main
        ) { note in
            guard let event = note.userInfo?[NSPersistentCloudKitContainer.eventNotificationUserInfoKey]
                    as? NSPersistentCloudKitContainer.Event, event.type == .import else { return }
            let ended = event.endDate != nil
            MainActor.assumeIsolated { FolderSources.shared.noteCloudImport(event.identifier, ended: ended) }
            guard ended, event.succeeded else { return }
            MainActor.assumeIsolated {
                importCheck?.cancel()
                importCheck = Task {
                    try? await Task.sleep(for: .seconds(5))
                    guard !Task.isCancelled else { return }
                    checkDuplicateSlugsInBackground(container)
                }
            }
        }
    }
    private static var watchingImports = false
    private static var importCheck: Task<Void, Never>?

    /// Launch pass for the real iCloud-synced library. Runs before any view renders,
    /// so no card is on screen while a row is deleted. The demo catalog is never
    /// seeded here: the library is the user's own data, shared by every device.
    @discardableResult
    static func prepareSyncedStore(in context: ModelContext) -> DedupeResult {
        let countBefore = (try? context.fetchCount(FetchDescriptor<Item>())) ?? 0
        let oneTimeDone = UserDefaults.standard.bool(forKey: demoSeedsRemovedKey)
            && UserDefaults.standard.bool(forKey: entitiesDecodedKey)
        let items: [Item]
        if oneTimeDone {
            // The usual launch: only the slugs, then the rows of slugs held twice. Loading
            // every item in full here held the white launch screen on an iPad with ~8,000
            // items (Dec 6 2026).
            var slugsOnly = FetchDescriptor<Item>()
            slugsOnly.propertiesToFetch = [\.slug, \.id]
            var seen = Set<String>(), twice = Set<String>()
            var seenIDs = Set<UUID>(), twiceIDs = Set<UUID>()
            for item in (try? context.fetch(slugsOnly)) ?? [] {
                if !seen.insert(item.slug).inserted { twice.insert(item.slug) }
                if !seenIDs.insert(item.id).inserted { twiceIDs.insert(item.id) }
            }
            guard !twice.isEmpty || !twiceIDs.isEmpty else {
                let result = DedupeResult(countBefore: countBefore, countAfter: countBefore)
                logDedupeResult(result)
                return result
            }
            let held = Array(twice), heldIDs = Array(twiceIDs)
            items = (try? context.fetch(FetchDescriptor<Item>(predicate: #Predicate { held.contains($0.slug) || heldIDs.contains($0.id) }))) ?? []
        } else {
            guard let all = try? context.fetch(FetchDescriptor<Item>()) else {
                return DedupeResult(countBefore: countBefore, countAfter: countBefore)
            }
            items = all
        }
        let catalogURLs = seedURLCatalog()
        var deleted = 0
        var remaining = items

        // One-time cleanup of demo rows earlier builds seeded (and synced).
        if !UserDefaults.standard.bool(forKey: demoSeedsRemovedKey) {
            let demoSlugs = Set(makeSeedItems().map(\.slug)).union(ephemeralSeedSlugs())
            var removedIDs = Set<PersistentIdentifier>()
            for item in items where demoSlugs.contains(item.slug) {
                let url = item.sourceURL
                guard url == nil || url == catalogURLs[item.slug] else { continue }
                removedIDs.insert(item.persistentModelID)
                context.delete(item)
                deleted += 1
            }
            remaining = items.filter { !removedIDs.contains($0.persistentModelID) }
            UserDefaults.standard.set(true, forKey: demoSeedsRemovedKey)
        }

        // CloudKit can deliver the same item twice from two devices.
        deleted += collapseDuplicateSlugs(in: context, items: remaining, catalogURLs: catalogURLs)
        // Or one item twice under its one id (read from its file while iCloud was still
        // bringing it): one row stays.
        deleted += collapseDuplicateIDs(in: context, items: remaining.filter { !$0.isDeleted })

        // One-time: titles and descriptions older imports left with HTML entities
        // (&amp;, &#39;, &amp;#x27;) read as plain text from now on.
        var decoded = 0
        if !UserDefaults.standard.bool(forKey: entitiesDecodedKey) {
            for item in remaining where !item.isDeleted {
                let t = CaptureService.decodeBasicEntities(item.title)
                if t != item.title { item.title = t; decoded += 1 }
                if let s = item.summary {
                    let d = CaptureService.decodeBasicEntities(s)
                    if d != s { item.summary = d; decoded += 1 }
                }
            }
            UserDefaults.standard.set(true, forKey: entitiesDecodedKey)
        }

        if deleted > 0 || decoded > 0 { try? context.save() }
        let result = DedupeResult(
            countBefore: countBefore,
            countAfter: (try? context.fetchCount(FetchDescriptor<Item>())) ?? countBefore
        )
        logDedupeResult(result)
        return result
    }

    /// Launch pipeline: dedupe persisted rows, upsert catalog seeds, refresh URLs.
    static func prepareStore(in context: ModelContext) async {
        let result = deduplicateAndCleanSeedStore(in: context)
        logDedupeResult(result)
        await seedIfNeeded(in: context)
        await refreshSeedCatalogIfNeeded(in: context)
    }

    /// Collapses duplicate slug rows, catalog-URL duplicates, and stale/ephemeral seeds. Safe to re-run.
    @discardableResult
    static func deduplicateAndCleanSeedStore(in context: ModelContext) -> DedupeResult {
        let countBefore = (try? context.fetchCount(FetchDescriptor<Item>())) ?? 0
        guard var liveItems = try? context.fetch(FetchDescriptor<Item>()) else {
            return DedupeResult(countBefore: countBefore, countAfter: countBefore)
        }

        let catalogURLs = seedURLCatalog()
        let currentSlugs = Set(makeSeedItems().map(\.slug))
        let catalogURLSet = Set(catalogURLs.values)
        var deleted = 0

        deleted += collapseDuplicateSlugs(in: context, items: liveItems, catalogURLs: catalogURLs)
        if deleted > 0 {
            try? context.save()
            liveItems = (try? context.fetch(FetchDescriptor<Item>())) ?? liveItems
        }

        deleted += collapseCatalogURLDuplicates(in: context, items: liveItems, catalogURLs: catalogURLs)
        if deleted > 0 {
            try? context.save()
            liveItems = (try? context.fetch(FetchDescriptor<Item>())) ?? liveItems
        }

        deleted += removeStaleSeedItems(in: context, items: liveItems, currentSlugs: currentSlugs, catalogURLSet: catalogURLSet)

        if deleted > 0 { try? context.save() }
        let countAfter = (try? context.fetchCount(FetchDescriptor<Item>())) ?? countBefore
        return DedupeResult(countBefore: countBefore, countAfter: countAfter)
    }

    private static func collapseDuplicateSlugs(
        in context: ModelContext,
        items: [Item],
        catalogURLs: [String: String]
    ) -> Int {
        var bySlug: [String: [Item]] = [:]
        for item in items { bySlug[item.slug, default: []].append(item) }

        var deleted = 0
        for (slug, group) in bySlug where group.count > 1 {
            let keeper = pickCanonicalItem(from: group, slug: slug, catalogURLs: catalogURLs)
            for item in group where item.id != keeper.id {
                context.delete(item)
                deleted += 1
            }
        }
        return deleted
    }

    /// Rows that share one id: the oldest edit stays (then the one with a cover), the rest go.
    /// Their files are untouched: the folder observer skips a delete while the id lives on.
    /// The second row is one a folder read made while iCloud was bringing the first, stamped
    /// with the time of the read: keeping it deleted the row iCloud holds, so every other
    /// device lost the item and got it back as a new one (iPad, Dec 14 2026: 897 pairs, the
    /// newer row always won). The oldest is the one iCloud already has, on every device.
    static func collapseDuplicateIDs(in context: ModelContext, items: [Item]) -> Int {
        var byID: [UUID: [Item]] = [:]
        for item in items { byID[item.id, default: []].append(item) }
        var deleted = 0
        for (_, group) in byID where group.count > 1 {
            let keeper = group.min(by: { a, b in
                if a.updatedAt != b.updatedAt { return a.updatedAt < b.updatedAt }
                return a.hasRenderableCover && !b.hasRenderableCover
            })!
            for item in group where item.persistentModelID != keeper.persistentModelID {
                context.delete(item)
                deleted += 1
            }
        }
        return deleted
    }

    /// CloudKit can re-sync legacy rows under a different slug for the same catalog URL.
    private static func collapseCatalogURLDuplicates(
        in context: ModelContext,
        items: [Item],
        catalogURLs: [String: String]
    ) -> Int {
        let catalogURLSet = Set(catalogURLs.values)
        var byURL: [String: [Item]] = [:]
        for item in items {
            guard let url = item.sourceURL, catalogURLSet.contains(url) else { continue }
            byURL[url, default: []].append(item)
        }

        var deleted = 0
        for (url, group) in byURL where group.count > 1 {
            let expectedSlug = catalogURLs.first(where: { $0.value == url })?.key
            let keeper = pickCanonicalForCatalogURL(from: group, expectedSlug: expectedSlug, catalogURLs: catalogURLs)
            for item in group where item.id != keeper.id {
                context.delete(item)
                deleted += 1
            }
        }
        return deleted
    }

    private static func removeStaleSeedItems(
        in context: ModelContext,
        items: [Item],
        currentSlugs: Set<String>,
        catalogURLSet: Set<String>
    ) -> Int {
        var deleted = 0
        for item in items where !currentSlugs.contains(item.slug) {
            guard isStaleSeedItem(item, catalogURLSet: catalogURLSet) else { continue }
            context.delete(item)
            deleted += 1
        }
        return deleted
    }

    private static func isStaleSeedItem(_ item: Item, catalogURLSet: Set<String>) -> Bool {
        if ephemeralSeedSlugs().contains(item.slug) { return true }
        if retiredSeedSlugs().contains(item.slug) { return true }
        if let url = item.sourceURL, catalogURLSet.contains(url) { return true }
        if item.domain == nil, item.sourceURL == nil, item.slug.hasPrefix("note-") { return true }
        return false
    }

    private static func pickCanonicalForCatalogURL(
        from group: [Item],
        expectedSlug: String?,
        catalogURLs: [String: String]
    ) -> Item {
        if let expectedSlug, let match = group.first(where: { $0.slug == expectedSlug }) {
            return match
        }
        return pickCanonicalItem(from: group, slug: expectedSlug ?? group[0].slug, catalogURLs: catalogURLs)
    }

    /// Upserts every catalog seed by slug — never inserts a second row for an existing slug.
    static func seedIfNeeded(in context: ModelContext) async {
        var touched = false
        for template in makeSeedItems() {
            if upsertSeedItem(template, in: context) { touched = true }
        }
        if touched {
            try? context.save()
            UserDefaults.standard.set(catalogVersion, forKey: catalogVersionKey)
        }
    }

    /// Updates persisted seed slugs to resolvable URLs and clears stale covers so backfill re-fetches OG images.
    static func refreshSeedCatalogIfNeeded(in context: ModelContext) async {
        let stored = UserDefaults.standard.integer(forKey: catalogVersionKey)
        guard stored < catalogVersion else { return }

        guard let items = try? context.fetch(FetchDescriptor<Item>()) else { return }
        let catalog = seedURLCatalog()
        var touched = false

        for item in items {
            guard let newURL = catalog[item.slug] else { continue }
            if item.sourceURL != newURL {
                item.sourceURL = newURL
                if let host = URL(string: newURL)?.host?.replacingOccurrences(of: "www.", with: "") {
                    item.domain = host
                }
                touched = true
            }
            if purgeAllCovers(for: item, in: context) { touched = true }
        }

        if touched { try? context.save() }
        UserDefaults.standard.set(catalogVersion, forKey: catalogVersionKey)
    }

    /// Idempotent launch migration: URL-backed items without renderable covers get an OG image
    /// via `CaptureService` (falls back to procedural gradient when offline or fetch fails).
    @discardableResult
    static func backfillSeedCovers(in context: ModelContext) async -> Int {
        guard let items = try? context.fetch(FetchDescriptor<Item>()) else { return 0 }
        var patched = 0
        for item in items where item.domain != nil {
            purgeBrokenGeneratedCovers(for: item, in: context)

            if let cover = item.coverImage, cover.source == "og", cover.hasRenderableCoverData {
                continue
            }

            var attached = false
            if let urlString = item.sourceURL, let url = URL(string: urlString) {
                attached = await attachOGCover(to: item, url: url, in: context)
            }

            if attached {
                removeGeneratedCovers(from: item, in: context)
                patched += 1
                continue
            }

            guard !item.hasRenderableCover else { continue }
            guard let cover = SampleCoverGenerator.cover(seed: SampleCoverGenerator.stableSeed(item.slug)) else {
                continue
            }
            demoteExistingPrimaries(on: item)
            let img = ItemImage(
                data: cover.data, source: "generated", isPrimary: true,
                width: cover.width, height: cover.height
            )
            context.insert(img)
            img.item = item
            if item.images == nil { item.images = [] }
            item.images?.append(img)
            patched += 1
        }
        if patched > 0 { try? context.save() }
        return patched
    }

    /// Marks recent enriched seed rows for the awaiting-review strip screenshot (`-screenshotAwaitingReview`).
    static func ensureAwaitingReviewFixtures(in context: ModelContext) {
        guard context.container.configurations.allSatisfy(\.isStoredInMemoryOnly) else { return }

        let descriptor = FetchDescriptor<Item>(
            sortBy: [SortDescriptor(\.addedAt, order: .reverse)]
        )
        guard let items = try? context.fetch(descriptor) else { return }

        let suggestionSets = [
            ["layout-reference"],
            ["layout-reference", "inspiration"],
            ["layout-reference", "inspiration", "design-system-tips"],
            ["typography-reference", "color-palette"],
        ]

        for (index, item) in items.filter({ $0.enrichmentStatus != "pending" }).prefix(4).enumerated() {
            item.needsReview = true
            if EnrichmentService.decodeWhySavedSuggestions(from: item.whySavedSuggestionsJSON).isEmpty {
                let suggestions = suggestionSets[min(index, suggestionSets.count - 1)]
                item.whySavedSuggestionsJSON = EnrichmentService.encodeWhySavedSuggestions(suggestions)
            }
        }

        if let pending = items.first(where: { $0.enrichmentStatus == "pending" }) {
            pending.needsReview = true
        } else {
            let pending = Item(
                slug: "awaiting-review-pending-fixture",
                title: "Pending enrichment",
                needsReview: true,
                enrichmentStatus: "pending"
            )
            context.insert(pending)
        }
        try? context.save()
    }

    /// Inserts a fixed AI-enrichment demo item for simulator screenshots (`-screenshotEnrichmentDemo`).
    static func ensureEnrichmentDemo(in context: ModelContext) -> Item {
        let slug = "enrichment-demo"
        let descriptor = FetchDescriptor<Item>(predicate: #Predicate<Item> { $0.slug == slug })
        if let existing = try? context.fetch(descriptor), let first = existing.first {
            return first
        }
        let item = enrichedSampleItem
        item.slug = slug
        context.insert(item)
        for snippet in item.snippets ?? [] {
            context.insert(snippet)
            snippet.item = item
        }
        try? context.save()
        return item
    }

    // MARK: - Private

    private static func logDedupeResult(_ result: DedupeResult) {
        NSLog(
            "Seed store dedupe: %d -> %d items (%d removed)",
            result.countBefore, result.countAfter, result.removedCount
        )
        let line = "before=\(result.countBefore) after=\(result.countAfter) removed=\(result.removedCount)\n"
        if let group = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: SenapsoStore.appGroupID
        ) {
            try? line.write(to: group.appendingPathComponent("dedupe-last.txt"), atomically: true, encoding: .utf8)
        }
        if let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first {
            try? line.write(to: appSupport.appendingPathComponent("dedupe-last.txt"), atomically: true, encoding: .utf8)
        }
    }

    /// Slugs owned by the seed catalog (current + retired). User captures use unique slugs outside this set.
    static func catalogManagedSlugs() -> Set<String> {
        Set(makeSeedItems().map(\.slug)).union(retiredSeedSlugs())
    }

    /// Slugs removed from the catalog across version bumps — safe to delete on sync.
    private static func retiredSeedSlugs() -> Set<String> {
        []
    }

    /// Screenshot/demo rows that must not persist in the real store.
    private static func ephemeralSeedSlugs() -> Set<String> {
        ["enrichment-demo"]
    }

    @discardableResult
    private static func upsertSeedItem(_ template: Item, in context: ModelContext) -> Bool {
        let slug = template.slug
        let descriptor = FetchDescriptor<Item>(predicate: #Predicate<Item> { $0.slug == slug })
        if let existing = try? context.fetch(descriptor), let item = existing.first {
            applySeedTemplate(template, to: item, in: context)
            return true
        }
        insertItemGraph(template, in: context)
        return true
    }

    private static func applySeedTemplate(_ template: Item, to item: Item, in context: ModelContext) {
        item.title = template.title
        item.sourceURL = template.sourceURL
        item.domain = template.domain
        item.summary = template.summary
        item.needsReview = template.needsReview
        item.addedAt = template.addedAt
        item.updatedAt = template.updatedAt
        item.enrichmentStatus = template.enrichmentStatus

        item.tags = template.tags
    }

    private static func pickCanonicalItem(
        from group: [Item],
        slug: String,
        catalogURLs: [String: String]
    ) -> Item {
        let expectedURL = catalogURLs[slug]
        return group.max(by: { canonicalScore($0, expectedURL: expectedURL) < canonicalScore($1, expectedURL: expectedURL) })!
    }

    private static func canonicalScore(_ item: Item, expectedURL: String?) -> Int {
        var score = 0
        if item.hasRenderableCover { score += 100 }
        if item.coverImage?.source == "og" { score += 50 }
        if let expectedURL, item.sourceURL == expectedURL { score += 25 }
        if item.enrichmentStatus == "candidates_done" { score += 10 }
        score += Int(item.updatedAt.timeIntervalSince1970)
        return score
    }

    /// Inserts an item and every related model so external-storage blobs persist on first save.
    private static func insertItemGraph(_ item: Item, in context: ModelContext) {
        for img in item.images ?? [] {
            context.insert(img)
            img.item = item
        }
        for snippet in item.snippets ?? [] {
            context.insert(snippet)
            snippet.item = item
        }
        context.insert(item)
    }

    /// Drops generated covers whose bytes never persisted (CloudKit shell rows, failed external storage).
    private static func purgeBrokenGeneratedCovers(for item: Item, in context: ModelContext) {
        guard let images = item.images else { return }
        let broken = images.filter {
            ($0.source == "generated" || $0.source == "og") && !$0.hasRenderableCoverData
        }
        guard !broken.isEmpty else { return }
        for img in broken { context.delete(img) }
        item.images = images.filter { !broken.contains($0) }
    }

    @discardableResult
    private static func purgeAllCovers(for item: Item, in context: ModelContext) -> Bool {
        guard let images = item.images, !images.isEmpty else { return false }
        for img in images { context.delete(img) }
        item.images = []
        return true
    }

    /// Slug → canonical resolvable URL for seed items (real pages with og:image).
    private static func seedURLCatalog() -> [String: String] {
        [
            "figma-auto-layout-guide": "https://www.figma.com/blog/design-systems-101-what-is-a-design-system/",
            "figma-variables-tokens": "https://www.figma.com/blog/config-2024-recap/",
            "swift-composable-architecture": "https://github.com/pointfreeco/swift-composable-architecture",
            "dribbble-liquid-glass": "https://developer.apple.com/design/human-interface-guidelines/",
            "instagram-verte-studio": "https://tailwindcss.com/blog/tailwindcss-v4",
            "robin-rendle-display-type": "https://rsms.me/inter/",
            "alist-apart-web-typography": "https://alistapart.com/article/on-web-typography/",
            "youtube-helvetica-doc": "https://www.typewolf.com/",
            "are-na-visual-systems": "https://www.nngroup.com/articles/ten-usability-heuristics/",
            "producthunt-linear": "https://www.notion.so/product",
            "letterboxd-2001": "https://letterboxd.com/film/2001-a-space-odyssey/",
            "spotify-eno-ambient": "https://open.spotify.com/album/063f8Ej8rLVTz9KkjQKEMa",
            "goodreads-design-everyday-things": "https://www.goodreads.com/book/show/840.The_Design_of_Everyday_Things",
            "arxiv-attention-paper": "https://arxiv.org/abs/1706.03762",
            "vercel-v0-launch": "https://vercel.com/blog/ai-sdk-3-generative-ui",
            "github-swiftformat": "https://github.com/nicklockwood/SwiftFormat",
            "css-tricks-grid-guide": "https://css-tricks.com/snippets/css/complete-guide-grid/",
            "css-tricks-flexbox-gap": "https://css-tricks.com/minding-the-gap/",
        ]
    }

    private static func demoteExistingPrimaries(on item: Item) {
        for img in item.images ?? [] where img.isPrimary {
            img.isPrimary = false
        }
    }

    private static func removeGeneratedCovers(from item: Item, in context: ModelContext) {
        guard let images = item.images else { return }
        let generated = images.filter { $0.source == "generated" }
        guard !generated.isEmpty else { return }
        for img in generated { context.delete(img) }
        item.images = images.filter { !generated.contains($0) }
    }

    @discardableResult
    private static func attachOGCover(to item: Item, url: URL, in context: ModelContext) async -> Bool {
        let og = await CaptureService.fetchOG(url: url)
        guard let imgURL = og.imageURL,
              let (data, w, h) = await CaptureService.downloadImage(url: imgURL) else { return false }
        demoteExistingPrimaries(on: item)
        let img = ItemImage(data: data, source: "og", isPrimary: true, width: w, height: h)
        context.insert(img)
        img.item = item
        if item.images == nil { item.images = [] }
        item.images?.append(img)
        return true
    }

    private static func daysAgo(_ n: Int) -> Date {
        Calendar.current.date(byAdding: .day, value: -n, to: .now)!
    }

    private static func makeSeedItems() -> [Item] {
        [
            seed("figma-auto-layout-guide",
                 title: "Auto Layout Demystified",
                 domain: "figma.com",
                 url: "https://www.figma.com/blog/design-systems-101-what-is-a-design-system/",
                 summary: "A comprehensive walkthrough of Figma's auto layout — constraints, gap, padding, and frame resizing.",
                 daysAgo: 1,
                 tags: [("tutorial","format",0.9),("figma","tool",0.95),("design-systems","domain",0.8),("layout","subject",0.85),("clean","style",0.6)]),

            seed("figma-variables-tokens",
                 title: "Config 2024 Recap",
                 domain: "figma.com",
                 url: "https://www.figma.com/blog/config-2024-recap/",
                 summary: "Variables, dev mode, and the design-token workflow shipped at Figma Config 2024.",
                 daysAgo: 2,
                 tags: [("reference","format",0.85),("figma","tool",0.95),("tokens","subject",0.9),("design-systems","domain",0.85),("systematic","style",0.7)]),

            seed("swift-composable-architecture",
                 title: "pointfreeco/swift-composable-architecture",
                 domain: "github.com",
                 url: "https://github.com/pointfreeco/swift-composable-architecture",
                 summary: "A library for building applications in a consistent and understandable way, with composition, testing, and ergonomics in mind.",
                 daysAgo: 0,
                 tags: [("library","format",0.9),("swift","tool",0.95),("architecture","subject",0.9),("ios","domain",0.85),("functional","style",0.8)]),

            seed("dribbble-liquid-glass",
                 title: "Materials — Human Interface Guidelines",
                 domain: "developer.apple.com",
                 url: "https://developer.apple.com/design/human-interface-guidelines/",
                 summary: "Apple's guidance on materials, vibrancy, and the Liquid Glass system across platforms.",
                 daysAgo: 4,
                 tags: [("inspiration","format",0.85),("ui-kit","domain",0.8),("translucent","style",0.9),("blue","color",0.6),("speculative","mood",0.7)]),

            seed("instagram-verte-studio",
                 title: "Tailwind CSS v4.0",
                 domain: "tailwindcss.com",
                 url: "https://tailwindcss.com/blog/tailwindcss-v4",
                 summary: "A ground-up rewrite of the utility-first framework — faster engine, native cascade layers, design tokens.",
                 daysAgo: 5,
                 tags: [("article","format",0.9),("css","tool",0.9),("layout","subject",0.95),("web","domain",0.85),("calm","mood",0.8)]),

            seed("robin-rendle-display-type",
                 title: "Inter — The Typeface",
                 domain: "rsms.me",
                 url: "https://rsms.me/inter/",
                 summary: "How large-scale type creates hierarchy, mood, and meaning in editorial design.",
                 daysAgo: 6,
                 tags: [("reference","format",0.9),("typography","subject",0.95),("editorial","domain",0.8),("expressive","style",0.85),("thoughtful","mood",0.75)]),

            seed("alist-apart-web-typography",
                 title: "On Web Typography",
                 domain: "alistapart.com",
                 url: "https://alistapart.com/article/on-web-typography/",
                 summary: "A deep dive into selecting, pairing, and using typefaces for the web.",
                 daysAgo: 7,
                 tags: [("article","format",0.9),("typography","subject",0.95),("web","domain",0.85),("classic","style",0.7),("reference","intent",0.9)]),

            seed("youtube-helvetica-doc",
                 title: "Typewolf — Typography Inspiration",
                 domain: "typewolf.com",
                 url: "https://www.typewolf.com/",
                 summary: "A daily showcase of typography in the wild — font pairings, type trends, and lettering on real sites.",
                 daysAgo: 8,
                 tags: [("reference","format",0.95),("typography","subject",0.95),("editorial","domain",0.85),("classic","style",0.8),("neutral","color",0.6)]),

            seed("are-na-visual-systems",
                 title: "Ten Usability Heuristics — NN/g",
                 domain: "nngroup.com",
                 url: "https://www.nngroup.com/articles/ten-usability-heuristics/",
                 summary: "A curated channel exploring grid systems, modular design, and visual order.",
                 daysAgo: 10,
                 tags: [("article","format",0.85),("ux","subject",0.9),("research","intent",0.9),("systematic","style",0.85)]),

            seed("producthunt-linear",
                 title: "Notion — The Connected Workspace",
                 domain: "notion.so",
                 url: "https://www.notion.so/product",
                 summary: "Docs, projects, and knowledge in one place — the workspace used by modern product teams.",
                 daysAgo: 10,
                 tags: [("product-launch","format",0.85),("productivity","subject",0.9),("tool","domain",0.95),("minimal","style",0.8),("energetic","mood",0.7)]),

            seed("letterboxd-2001",
                 title: "2001: A Space Odyssey (1968)",
                 domain: "letterboxd.com",
                 url: "https://letterboxd.com/film/2001-a-space-odyssey/",
                 summary: "Kubrick's landmark sci-fi epic exploring human evolution, AI, and the cosmos.",
                 daysAgo: 11,
                 tags: [("film","format",0.95),("cinema","domain",0.9),("sci-fi","subject",0.85),("transcendent","mood",0.9),("blue","color",0.65)]),

            seed("spotify-eno-ambient",
                 title: "Brian Eno — Ambient 1: Music for Airports",
                 domain: "spotify.com",
                 url: "https://open.spotify.com/album/063f8Ej8rLVTz9KkjQKEMa",
                 summary: "The 1978 album that defined the ambient genre. Designed to induce calm and a sense of space.",
                 daysAgo: 12,
                 tags: [("album","format",0.95),("ambient","subject",0.95),("music","domain",0.9),("calm","mood",0.9),("white","color",0.5)]),

            seed("goodreads-design-everyday-things",
                 title: "The Design of Everyday Things",
                 domain: "goodreads.com",
                 url: "https://www.goodreads.com/book/show/840.The_Design_of_Everyday_Things",
                 summary: "Norman's essential text on user-centered design, affordances, and mental models.",
                 daysAgo: 13,
                 tags: [("book","format",0.95),("ux","subject",0.9),("design","domain",0.85),("foundational","intent",0.9),("analytical","style",0.7)]),

            seed("arxiv-attention-paper",
                 title: "Attention Is All You Need (2017)",
                 domain: "arxiv.org",
                 url: "https://arxiv.org/abs/1706.03762",
                 summary: "The Transformer architecture paper by Vaswani et al. that underpins modern LLMs.",
                 daysAgo: 14,
                 tags: [("paper","format",0.95),("ml","subject",0.95),("research","domain",0.9),("foundational","intent",0.9),("dense","style",0.6)]),

            seed("note-senapso-sprint-1",
                 title: "Ideas for Senapso Sprint 1",
                 domain: nil, url: nil,
                 summary: "Detail view redesign, tag editor, search with embeddings, capture sheet.",
                 daysAgo: 3,
                 tags: [("note","format",0.9),("planning","intent",0.9),("product","subject",0.85),("energetic","mood",0.7)]),

            seed("note-typography-reading-list",
                 title: "Typography Reading List",
                 domain: nil, url: nil,
                 summary: "Thinking With Type, The Elements of Typographic Style, Fonts & Encodings.",
                 daysAgo: 9,
                 tags: [("note","format",0.9),("typography","subject",0.95),("reading","intent",0.85)]),

            seed("vercel-v0-launch",
                 title: "Generative UI with the Vercel AI SDK",
                 domain: "vercel.com",
                 url: "https://vercel.com/blog/ai-sdk-3-generative-ui",
                 summary: "Stream React components straight from the model — generative UI with the Vercel AI SDK.",
                 daysAgo: 13,
                 tags: [("article","format",0.85),("ai","subject",0.9),("web-dev","domain",0.85),("tool","intent",0.9),("modern","style",0.75)]),

            seed("github-swiftformat",
                 title: "nicklockwood/SwiftFormat",
                 domain: "github.com",
                 url: "https://github.com/nicklockwood/SwiftFormat",
                 summary: "A code library and command-line tool for reformatting Swift code on save.",
                 daysAgo: 15,
                 tags: [("tool","format",0.9),("swift","tool",0.95),("dev-tools","domain",0.85),("practical","intent",0.9)]),

            seed("css-tricks-grid-guide",
                 title: "A Complete Guide to CSS Grid",
                 domain: "css-tricks.com",
                 url: "https://css-tricks.com/snippets/css/complete-guide-grid/",
                 summary: "The definitive reference for CSS Grid — properties for the container and children.",
                 daysAgo: 16,
                 tags: [("reference","format",0.9),("css","tool",0.9),("web","domain",0.85),("layout","subject",0.85),("systematic","style",0.7)]),

            seed("css-tricks-flexbox-gap",
                 title: "The New Flexbox Gap Property",
                 domain: "css-tricks.com",
                 url: "https://css-tricks.com/minding-the-gap/",
                 summary: "How the gap property finally works in Flexbox, and why it matters for layout.",
                 daysAgo: 16,
                 tags: [("article","format",0.85),("css","tool",0.9),("web","domain",0.85),("layout","subject",0.8)]),
        ]
    }

    private static func seed(
        _ slug: String,
        title: String,
        domain: String?,
        url: String?,
        summary: String?,
        daysAgo: Int,
        tags: [(String, String, Double)]
    ) -> Item {
        let item = Item(
            slug: slug,
            title: title,
            sourceURL: url,
            domain: domain,
            summary: summary,
            needsReview: false,
            addedAt: Self.daysAgo(daysAgo),
            updatedAt: Self.daysAgo(daysAgo),
            enrichmentStatus: "candidates_done"
        )
        item.tags = tags.map { ItemTag(name: $0.0, category: $0.1, weight: $0.2) }
        return item
    }
}
