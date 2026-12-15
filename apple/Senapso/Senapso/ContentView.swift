import SwiftUI
import SwiftData
import os
#if os(macOS)
import AppKit
#endif

struct ContentView: View {
    @Environment(\.appTheme) private var theme
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.modelContext) private var context
    @Environment(\.enrichmentCoordinator) private var enrichmentCoordinator

    @Query(sort: \Item.addedAt, order: .reverse) private var allItems: [Item]
    /// Newest-first launch window (nil in previews: the whole library).
    @Environment(LibraryWindow.self) private var libraryWindow: LibraryWindow?

    /// `libraryLimit`: load only the newest this-many items (nil = the whole library).
    init(libraryLimit: Int? = nil) {
        var descriptor = FetchDescriptor<Item>(sortBy: [SortDescriptor(\Item.addedAt, order: .reverse)])
        descriptor.fetchLimit = libraryLimit
        _allItems = Query(descriptor)
    }

    /// The header count is the whole library, even while only the newest weeks are loaded.
    /// With folders it is the cards the one rule shows (`FolderShow`): items with a file in
    /// the added folders, read in or not, plus files Senapso can't read.
    private var libraryCount: Int {
        if FolderSources.showsOnlyFolders { return folderSources.shownCount }
        return libraryWindow?.count(loaded: allItems.count) ?? allItems.count
    }

    /// Senapso shows only what's in the added folders (Mac, iPad, iPhone). SwiftData stays as
    /// the safety copy for now; Settings › Folders lists anything in it no folder holds.
    @State private var folderSources = FolderSources.shared
    private var shownItems: [Item] {
        guard FolderSources.showsOnlyFolders else { return allItems }
        let held = folderSources.held
        let items = allItems.filter { held.contains($0.id.uuidString.lowercased()) }
        // Plain cards (the one rule): files Senapso can't read, and item files not read in yet.
        // A file whose item just arrived (a new save) is already a real card.
        let plain = folderSources.plainItems
        guard !plain.isEmpty else { return items }
        let have = Set(items.map { $0.id.uuidString.lowercased() })
        return items + plain.filter { p in
            guard let id = folderSources.plain(for: p.id)?.itemID else { return true }
            return !have.contains(id)
        }
    }

    /// A plain card has no details to show: its file opens in Finder (Files on iPad and iPhone).
    private func openPlain(_ item: Item) -> Bool {
        guard let p = folderSources.plain(for: item.id) else { return false }
        folderSources.reveal(p)
        return true
    }

    @AppStorage(Onboarding.activeKey) private var onboardingActive = false

    /// Screenshot runs: `-screenshotFirstRun` shows onboarding whatever folders are added
    /// (`-onboarding.step N` picks the step).
    private static var firstRunShot: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("-screenshotFirstRun")
        #else
        return false
        #endif
    }

    /// Why the grid is empty when the folders hold nothing. (No folder at all shows the
    /// split-screen `OnboardingView` instead of the grid.)
    @ViewBuilder private var folderEmptyNote: some View {
        if FolderSources.showsOnlyFolders, shownItems.isEmpty {
            let waiting = folderSources.sharedAwaitingAccess.first
            Text(waiting.map { "Your other device uses \($0.place). Allow access to it in Settings › Folders." }
                 ?? "Your folders hold no Senapso items yet.")
                .font(.karst(.body))
                .foregroundStyle(theme.textSecondary)
                .multilineTextAlignment(.center)
                .padding(40)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)
        }
    }

    @AppStorage("panel.widthFraction") private var panelWidthFraction: Double = 0.25
    @State private var selectedItem: Item?
    @State private var panelContent: SidePanelContent = .none
    @State private var selectedTagNames: Set<String> = []
    @State private var needsReviewOnly = false
    @State private var scrollOffset: CGFloat = 0
    @State private var isResizingPanel = false
    @State private var isDropTargeted = false
    private var canvasStore: CanvasStore { .shared }

    private var isRegular: Bool { hSizeClass == .regular }

    /// While the divider is dragged past its narrowest or widest, the panel stretches a
    /// little (Feel.rubber) and springs back on release.
    private var clampedPanelFraction: Double {
        isResizingPanel
            ? Double(Feel.rubber(CGFloat(panelWidthFraction), lo: 0.25, hi: 0.5, span: 0.12))
            : min(0.5, max(0.25, panelWidthFraction))
    }

    var body: some View {
        Group {
            // No folder yet: a folder is required, so onboarding is all there is (first run).
            // It stays up through its last steps after the folder is added, and comes back
            // from the view menu's "Show the steps again".
            if FolderSources.showsOnlyFolders && folderSources.folders.isEmpty || onboardingActive || Self.firstRunShot {
                OnboardingView()
            } else if isRegular {
                regularLayout
            } else {
                compactLayout
            }
        }
        .background {
            theme.background.ignoresSafeArea()
        }
        .environment(\.font, .karst(.body))
        #if DEBUG
        .task { await ScaleCheck.run(context: context) }
        #endif
        .task {
            // Demo catalog only for in-memory (preview/screenshot) stores; the
            // synced library is prepared in SenapsoApp.init before any view renders.
            if SeedData.isInMemory(context) {
                await SeedData.prepareStore(in: context)
            }
            applyScreenshotLaunchState()
        }
        .task(priority: .background) {
            // Sample catalog stays out of the synced library too.
            if SeedData.isInMemory(context) {
                await OptacosImporter.importIfNeeded(in: context)
                // Also demo-only: on the real library it would refetch pages one at a
                // time every launch, drop covers still waiting to download, and sync
                // generated placeholders.
                await SeedData.backfillSeedCovers(in: context)
            }
            await enrichmentCoordinator.enrichPendingItems(context: context)
            if !AppIdentity.isDevOrTestRun {
                await WebLibraryImporter.classifyPending(context: context, coordinator: enrichmentCoordinator)
            }
        }
        .task(priority: .background) {
            // Colours and words from each cover, read after launch, never during an import.
            // Unit tests drive the pass themselves; screenshot runs (sample library) keep it.
            guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
            await ImageInsightsPass.run(container: context.container)
        }
        .task(priority: .background) {
            // Picture fingerprints for look-alikes and copies, same rules as the colours pass.
            guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
            await LookAlikePass.run(container: context.container)
        }
        .onReceive(NotificationCenter.default.publisher(for: WebLibraryImporter.savesQueued)) { _ in
            // New saves arrived from the folders as plain links: give them kinds now, not next launch.
            guard !AppIdentity.isDevOrTestRun else { return }
            Task(priority: .background) {
                await WebLibraryImporter.classifyPending(context: context, coordinator: enrichmentCoordinator)
            }
        }
        .onAppear {
            applyScreenshotLaunchState()
            scheduleScreenshotLaunchStateRetryIfNeeded()
        }
        .onChange(of: allItems.count) { _, _ in
            applyScreenshotLaunchState()
            libraryWindow?.refreshTotal(in: context)
        }
        // Filters count tags across the whole library: load the rest first.
        .onChange(of: panelContent) { _, content in
            if content == .filters { libraryWindow?.loadAll() }
        }
        .onChange(of: selectedTagNames) { _, names in
            if !names.isEmpty { libraryWindow?.loadAll() }
        }
        .onChange(of: needsReviewOnly) { _, on in
            if on { libraryWindow?.loadAll() }
        }
        .onChange(of: selectedItem) { oldValue, _ in
            // Viewing an item counts as reviewing it. This fires on every path that stops
            // viewing `oldValue`: switching selection to another item, closing the panel
            // (selectedItem → nil), opening a different tool panel while an item was open
            // (togglePanel nils selectedItem), and the iPhone sheet being dismissed (SwiftUI
            // nils the `.sheet(item:)` binding). Guarded on `needsReview` so already-reviewed
            // items don't take a gratuitous `updatedAt` bump.
            markPreviouslyViewedItemReviewed(oldValue)
        }
        .onDrop(of: DropImportService.windowDropTypes, isTargeted: $isDropTargeted) { providers in
            DropImportService.importAsNewItem(
                from: providers,
                context: context,
                coordinator: enrichmentCoordinator
            )
        }
    }

    /// Screenshot launch args — applied after seed I/O so items exist in the store.
    private func applyScreenshotLaunchState() {
        let args = ProcessInfo.processInfo.arguments
        guard args.contains(where: { $0.hasPrefix("-screenshot") }) else { return }

        let sortedItems = screenshotItems

        // Canvas screenshots: a throwaway local canvas with the first few items, shown in Free.
        if args.contains("-screenshotCanvas") {
            canvasStore.viewMode = .canvas
            // -screenshotLayer1: a tight 4 × 3 block instead of one row of six.
            let layer1 = args.contains("-screenshotLayer1")
            let count = layer1 ? 12 : 6
            // -screenshotCanvasEmpty: leave the canvas empty.
            if canvasStore.doc.cards.isEmpty, sortedItems.count >= count, !args.contains("-screenshotCanvasEmpty") {
                for (i, item) in sortedItems.prefix(count).enumerated() {
                    let img = item.coverImage
                    let h = CanvasMetrics.cardHeight(imageWidth: img?.width, imageHeight: img?.height,
                                                     hasImage: !(img?.data?.isEmpty ?? true))
                    let col = layer1 ? i % 4 : i, row = layer1 ? i / 4 : 0
                    let x = CGFloat(col) * (CanvasMetrics.cardWidth + (layer1 ? 40 : 60)) + CanvasMetrics.cardWidth / 2
                    let y = CGFloat(row) * 420 + h / 2
                    canvasStore.add([item.slug], at: CGPoint(x: x, y: y), height: { _ in h })
                }
            }
        }

        if args.contains("-screenshotPanelHalf") {
            panelWidthFraction = 0.5
        }

        if args.contains("-screenshotEnrichmentDemo") {
            selectedItem = SeedData.ensureEnrichmentDemo(in: context)
            panelContent = .itemDetail
        } else if isRegular, let kind = screenshotKind(from: args),
                  let match = sortedItems.first(where: { $0.kind == kind }) {
            selectedItem = match
            panelContent = .itemDetail
        } else if isRegular && args.contains("-screenshotLookAlike") {
            // The newest save that has a copy, its detail open (look-alikes screenshots).
            Task { @MainActor in
                await LookAlikes.shared.prepare(context.container)
                let ids = Set(LookAlikes.shared.allCopies().flatMap { $0 })
                let all = (try? context.fetch(FetchDescriptor<Item>(sortBy: [SortDescriptor(\.addedAt, order: .reverse)]))) ?? []
                if let pick = all.first(where: { ids.contains($0.id) }) { selectedItem = pick; panelContent = .itemDetail }
            }
        } else if isRegular && args.contains("-screenshotItemPanel"), let first = sortedItems.first {
            selectedItem = first
            panelContent = .itemDetail
        } else if isRegular && args.contains("-screenshotItemPanelSecond") {
            let pick = sortedItems.indices.contains(1) ? sortedItems[1] : sortedItems.first
            selectedItem = pick
            panelContent = .itemDetail
        } else if isRegular && args.contains("-screenshotSelectionEdge") {
            // Third item lands in the rightmost column at typical 3-col iPad widths.
            let pick = sortedItems.indices.contains(2) ? sortedItems[2] : sortedItems.first
            selectedItem = pick
            panelContent = .itemDetail
        } else if isRegular && args.contains("-screenshotFiltersPanel") {
            panelContent = .filters
        } else if isRegular && args.contains("-screenshotImportPanel") {
            panelContent = .import
        } else if args.contains("-screenshotSettingsPanel")
                    || args.contains("-screenshotUserPrefs")
                    || args.contains("-screenshotAccentsDark")
                    || args.contains("-screenshotAccentsLight") {
            panelContent = .settings
        } else if isRegular && args.contains("-screenshotFiltersActive") {
            selectedTagNames = ["figma"]
        } else if !isRegular && args.contains("-screenshotDetailSheet"), let first = sortedItems.first {
            selectedItem = first
        } else if args.contains("-screenshotDropState") {
            isDropTargeted = true
        } else if args.contains("-screenshotAwaitingReview") {
            SeedData.ensureAwaitingReviewFixtures(in: context)
        } else if args.contains("-screenshotLocalLink") {
            ensureScreenshotLocalItem()
        }
    }

    /// Inserts a dropped-style local item (no URL) for screenshot fixtures.
    private func ensureScreenshotLocalItem() {
        let descriptor = FetchDescriptor<Item>(
            predicate: #Predicate<Item> { $0.slug == "screenshot-local-drop" }
        )
        if let existing = try? context.fetch(descriptor), let first = existing.first {
            selectedItem = first
            if isRegular { panelContent = .itemDetail }
            return
        }
        let item = Item(
            slug: "screenshot-local-drop",
            title: "Dropped Notes",
            sourceURL: nil,
            summary: "A local file drop with no source URL.",
            enrichmentStatus: "text_done"
        )
        context.insert(item)
        try? context.save()
        selectedItem = item
        if isRegular { panelContent = .itemDetail }
    }

    private func scheduleScreenshotLaunchStateRetryIfNeeded() {
        let args = ProcessInfo.processInfo.arguments
        guard args.contains(where: { $0.hasPrefix("-screenshot") }) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            applyScreenshotLaunchState()
        }
    }

    private func screenshotKind(from args: [String]) -> String? {
        guard let idx = args.firstIndex(of: "-screenshotKind"), idx + 1 < args.count else { return nil }
        let kind = args[idx + 1]
        return kind.isEmpty ? nil : kind
    }

    /// Prefer live `@Query` items; fall back to a direct fetch when hooks run before Query refreshes.
    private var screenshotItems: [Item] {
        if !allItems.isEmpty { return allItems }
        let descriptor = FetchDescriptor<Item>(sortBy: [SortDescriptor(\.addedAt, order: .reverse)])
        return (try? context.fetch(descriptor)) ?? []
    }

    // MARK: - Regular width (Mac / iPad): HStack panel column

    private var regularLayout: some View {
        GeometryReader { geo in
            // Edge gutter and card gap follow the window width, as on the web.
            let _ = SenapsoLayout.applyWidth(geo.size.width)
            let scrollTopInset = SenapsoLayout.headerOverlayScrollInset
            let panelOpen = panelContent != .none
            let panelWidth = panelOpen
                ? SidePanelContent.width(for: geo.size.width, fraction: clampedPanelFraction, stretch: isResizingPanel)
                : 0
            let contentWidth = geo.size.width - 2 * SenapsoLayout.windowInset
            let gridWidth = max(
                0,
                contentWidth - (panelOpen ? panelWidth + SenapsoLayout.columnGap : 0)
            )

            // Grid column absorbs the leading window inset so the timeline overlay can
            // render in the window-edge↔grid-edge gutter without being clipped.
            // Cards + header keep their exact baseline x via compensating padding/frames.
            let gridColumnWidth = gridWidth + SenapsoLayout.windowInset

            // Calendar / Constellation (Split is gone: CanvasStore reads an old saved
            // Split as Constellation). Constellation: the calendar leaves the hierarchy
            // entirely, so nothing renders behind it (web #98 lesson).
            let mode = canvasStore.viewMode
            let shownGridWidth = gridWidth
            let canvasFullBleed = mode == .canvas && !panelOpen
            // The calendar draws its own frame inset on both sides, so it takes the
            // whole window width (else its right margin gets an extra window inset).
            let calendarFullBleed = !panelOpen
            let gridColumnFrame = calendarFullBleed ? geo.size.width : shownGridWidth + SenapsoLayout.windowInset

            HStack(alignment: .top, spacing: SenapsoLayout.columnGap) {
                // Constellation is the calendar's own stage now (prototype): the same view, switched.
                if true {
                ZStack(alignment: .topTrailing) {
                    MasonryGridView(
                        embedInPanelLayout: true,
                        scrollTopInset: scrollTopInset,
                        scrollOffset: $scrollOffset,
                        catalogItems: shownItems,
                        selectedTagNames: $selectedTagNames,
                        needsReviewOnly: $needsReviewOnly,
                        selectedItem: selectedItem,
                        panelContent: panelContent,
                        onCardTap: handleCardTap,
                        onFilters: { togglePanel(.filters) },
                        onImport: { togglePanel(.import) },
                        onSettings: { togglePanel(.settings) },
                        autoColumnsWidth: contentWidth
                    )
                    .frame(width: gridColumnFrame)
                    .frame(maxHeight: .infinity)
                    .overlay { folderEmptyNote }

                }
                .frame(width: gridColumnFrame)
                .frame(maxHeight: .infinity)
                // Horizontal outset keeps the selection ring visible on edge cards,
                // which sit flush with the header edges (ring slack, not card inset).
                .clipShape(HorizontalOutsetClip(outset: SenapsoLayout.gridRingClipOutset))
                .layoutPriority(0)
                }

                if panelOpen {
                    SidePanelView(
                        content: panelContent,
                        selectedItem: selectedItem,
                        allItems: shownItems,
                        selectedTagNames: $selectedTagNames,
                        needsReviewOnly: $needsReviewOnly,
                        onClose: closePanel,
                        onSelectItem: { item in
                            selectedItem = item
                            panelContent = .itemDetail
                        }
                    )
                    .frame(width: panelWidth)
                    .overlay(alignment: .leading) {
                        PanelResizeHandle(
                            fraction: $panelWidthFraction,
                            viewportWidth: geo.size.width,
                            isDragging: $isResizingPanel
                        )
                    }
                    .padding(.top, SenapsoLayout.windowInset)
                    // Same bottom gap as the control bar: max(gutter, safe area).
                    .padding(.bottom, SenapsoLayout.bottomEdgeGap())
                    .layoutPriority(1)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .padding(.trailing, canvasFullBleed || calendarFullBleed ? 0 : SenapsoLayout.windowInset)
        }
        .clipped()
        #if os(macOS)
        .ignoresSafeArea(edges: .top)
        #else
        // iPad: the grid scrolls under the home indicator; the bar and panel keep
        // their own max(gutter, safe area) gap instead of gutter + safe area.
        .ignoresSafeArea(edges: .bottom)
        #endif
        .animation(.spring(duration: 0.28), value: panelContent)
        .animation(isResizingPanel ? nil : .default, value: clampedPanelFraction)
        .background(theme.background)
        #if os(macOS)
        .background(MacWindowConfigurator())
        // The calendar's frame line carries the window buttons (Grid and Split show it).
        .onChange(of: canvasStore.viewMode, initial: true) { _, mode in
            WindowChromeController.shared.calendarChrome = true
        }
        #endif
    }

    // MARK: - Compact width (iPhone): sheet detail + tool sheets

    private var compactLayout: some View {
        NavigationStack {
            // Phones keep the 12pt gutter and card gap (web, under 500px).
            let _ = SenapsoLayout.applyWidth(0)
            // Phones: the one canvas (Time, Kind or Free on the same stage).
            MasonryGridView(
                catalogItems: shownItems,
                selectedTagNames: $selectedTagNames,
                needsReviewOnly: $needsReviewOnly,
                onCardTap: { selectedItem = $0 },
                isDropTargeted: isDropTargeted
            )
        }
        #if os(iOS)
        .toolbarBackground(.hidden, for: .navigationBar)
        .containerBackground(.clear, for: .navigation)
        #endif
        .sheet(item: $selectedItem) { item in
            DetailView(item: item)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .environment(\.appTheme, theme)
                .environment(\.detailOpenItem, { selectedItem = $0 })
                .preferredColorScheme(theme.colorScheme)
        }
    }

    // MARK: - Panel actions (regular width)

    private func handleCardTap(_ item: Item) {
        if openPlain(item) { return }
        if selectedItem?.persistentModelID == item.persistentModelID && panelContent == .itemDetail {
            closePanel()
        } else {
            selectedItem = item
            panelContent = .itemDetail
        }
    }

    /// Double-click / Open on a canvas card: the item panel, as in the grid.
    private func openFromCanvas(_ item: Item) {
        if openPlain(item) { return }
        if isRegular {
            selectedItem = item
            panelContent = .itemDetail
        } else {
            selectedItem = item
        }
    }

    private func togglePanel(_ tool: SidePanelContent) {
        if panelContent == tool {
            closePanel()
        } else {
            selectedItem = nil
            panelContent = tool
        }
    }

    private func closePanel() {
        panelContent = .none
        selectedItem = nil
    }

    /// Clears the review nag for an item the user just stopped viewing (see the
    /// `onChange(of: selectedItem)` hook above). Idempotent — safe to call even when the
    /// item was already reviewed or `nil`.
    private func markPreviouslyViewedItemReviewed(_ item: Item?) {
        guard let item, item.needsReview else { return }
        try? AwaitingReviewFilter.markReviewed(for: item, context: context)
    }

    private var compactSafeTop: CGFloat {
        #if os(iOS)
        SenapsoLayout.windowSafeArea.top
        #else
        0
        #endif
    }

    private var isMac: Bool {
        #if os(macOS)
        true
        #else
        false
        #endif
    }

}

// MARK: - Panel resize handle

private struct PanelResizeHandle: View {
    @Binding var fraction: Double
    let viewportWidth: CGFloat
    @Binding var isDragging: Bool

    @Environment(\.appTheme) private var theme
    @State private var dragStartFraction: Double?
    @State private var pastLimit = false

    var body: some View {
        ZStack {
            Color.clear
                .frame(width: 12)
                .contentShape(Rectangle())

            Capsule()
                .fill(theme.border.opacity(isDragging ? 0.95 : 0.55))
                .frame(width: 3, height: 36)
        }
        .frame(width: 8)
        .gesture(
            DragGesture(minimumDistance: 1)
                .onChanged { value in
                    if dragStartFraction == nil {
                        dragStartFraction = fraction
                        isDragging = true
                    }
                    let start = dragStartFraction ?? fraction
                    let delta = -value.translation.width / viewportWidth
                    let want = start + delta
                    let past = want < 0.25 || want > 0.5
                    if past && !pastLimit { Feel.tap(.edge) }
                    pastLimit = past
                    fraction = want   // ContentView stretches it past the ends
                }
                .onEnded { _ in
                    dragStartFraction = nil
                    pastLimit = false
                    withAnimation(.spring(duration: Feel.springBack)) {   // spring back inside the ends
                        isDragging = false
                        fraction = min(0.5, max(0.25, fraction))
                    }
                }
        )
        #if os(macOS)
        .onHover { hovering in
            if hovering {
                NSCursor.resizeLeftRight.push()
            } else {
                NSCursor.pop()
            }
        }
        #endif
    }
}

#Preview("iPhone", traits: .sizeThatFitsLayout) {
    ContentView()
        .modelContainer(SeedData.previewContainer)
        .environment(\.appTheme, AppTheme(mode: .dark, accent: .amber))
        .preferredColorScheme(.dark)
}

#Preview("iPad") {
    ContentView()
        .modelContainer(SeedData.previewContainer)
        .environment(\.appTheme, AppTheme(mode: .dark, accent: .amber))
        .preferredColorScheme(.dark)
        .frame(width: 1024, height: 820)
}

#Preview("Mac") {
    ContentView()
        .modelContainer(SeedData.previewContainer)
        .environment(\.appTheme, AppTheme(mode: .dark, accent: .amber))
        .preferredColorScheme(.dark)
        .frame(width: 1280, height: 900)
}

// MARK: - Newest weeks first

/// Launch loads only the newest weeks, so the grid shows at once; the rest loads as
/// you scroll toward the end, or all at once when search, filters or the timeline
/// need the whole library. Every load of the library runs on the main thread
/// (SwiftData `@Query`), so a smaller first load is a faster first frame.
@MainActor @Observable
final class LibraryWindow {
    /// Items loaded; nil = the whole library.
    private(set) var limit: Int?
    /// Items in the whole library (for the header count while partly loaded).
    private(set) var total = 0

    static let launchWeeks = 4
    /// Never start with fewer than this many (a quiet month still fills the screen).
    static let minimumLaunch = 300
    /// Each step as you scroll near the end of what's loaded.
    static let growStep = 1_500
    /// Load the rest in one go when this little is left.
    static let finishSlack = 300

    init(limit: Int?, total: Int = 0) {
        self.limit = limit
        self.total = total
    }

    /// The launch window for this store: the last few weeks of saves, or everything
    /// when the library is small.
    static func atLaunch(in context: ModelContext) -> LibraryWindow {
        let total = (try? context.fetchCount(FetchDescriptor<Item>())) ?? 0
        let since = Calendar.current.date(byAdding: .day, value: -7 * launchWeeks, to: .now) ?? .distantPast
        let recent = (try? context.fetchCount(FetchDescriptor<Item>(predicate: #Predicate<Item> { $0.addedAt >= since }))) ?? 0
        let first = max(recent, minimumLaunch)
        return LibraryWindow(limit: first + finishSlack >= total ? nil : first, total: total)
    }

    func count(loaded: Int) -> Int { limit == nil ? loaded : max(total, loaded) }

    /// Called as the grid scrolls; grows the window when the built cards near its end.
    func gridReached(index: Int, loaded: Int) {
        guard let limit, loaded >= limit, index >= loaded - 200 else { return }
        let next = limit + Self.growStep
        self.limit = next + Self.finishSlack >= total ? nil : next
    }

    func loadAll() {
        if limit != nil { limit = nil }
    }

    func refreshTotal(in context: ModelContext) {
        guard limit != nil else { return }
        total = (try? context.fetchCount(FetchDescriptor<Item>())) ?? total
    }
}

/// Time from app start to the grid's first appearance, in the unified log
/// (`log show --predicate 'subsystem == "com.arjunphlox.Senapso"'`), so launch speed
/// can be measured on a real library.
enum LaunchClock {
    static let start = ContinuousClock.now
    private static var reported = false
    private static let log = Logger(subsystem: "com.arjunphlox.Senapso", category: "perf")

    static func gridAppeared(loaded: Int) {
        guard !reported else { return }
        reported = true
        let ms = (ContinuousClock.now - start).components
        let elapsed = Double(ms.seconds) * 1_000 + Double(ms.attoseconds) / 1e15
        log.notice("grid first appeared after \(elapsed, format: .fixed(precision: 0), privacy: .public) ms with \(loaded, privacy: .public) items loaded")
    }

    /// Launch steps, in Application Support/launch-last.txt ("store=… dedupe=… canvas=…",
    /// ms since start), plus the longest time the main thread didn't answer in the first
    /// 30 s, so a slow launch on a device can be read without a debugger.
    private static var steps: [String] = []
    private static var written = false

    static func mark(_ step: String) {
        guard !written else { return }
        steps.append("\(step)=\(sinceStart())")
        if step == "canvas" || step == "grid" { written = true; Task { await save() } }
    }

    private static func sinceStart() -> Int {
        let c = (ContinuousClock.now - start).components
        return Int(c.seconds) * 1_000 + Int(c.attoseconds / 1_000_000_000_000_000)
    }

    private static func save() async {
        // Watch the main thread for 30 s after the first screen.
        let stall = await Task.detached(priority: .utility) { () -> Int in
            var worst = 0
            let until = ContinuousClock.now + .seconds(30)
            while ContinuousClock.now < until {
                let asked = ContinuousClock.now
                await MainActor.run { }
                let c = (ContinuousClock.now - asked).components
                worst = max(worst, Int(c.seconds) * 1_000 + Int(c.attoseconds / 1_000_000_000_000_000))
                try? await Task.sleep(for: .milliseconds(50))
            }
            return worst
        }.value
        let line = "\(ISO8601DateFormatter().string(from: .now)) \(steps.joined(separator: " ")) worst_main_stall_ms=\(stall)\n"
        guard let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let url = dir.appendingPathComponent("launch-last.txt")
        if let h = try? FileHandle(forWritingTo: url), (try? h.seekToEnd()) ?? 0 < 100_000 {
            h.write(Data(line.utf8)); try? h.close()
        } else {
            try? line.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}
