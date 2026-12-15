import SwiftUI
import SwiftData
#if os(macOS)
import AppKit
#endif

// MARK: - Scroll offset tracking

private struct ScrollOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// Rectangle clip extended horizontally past the view bounds, so the 4pt outset
/// selection ring on edge cards survives the grid's clip while vertical scroll
/// containment stays exact.
struct HorizontalOutsetClip: Shape {
    var outset: CGFloat
    func path(in rect: CGRect) -> Path {
        Path(rect.insetBy(dx: -outset, dy: 0))
    }
}

private struct ScrollContentBottomKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct MasonryGridView: View {
    /// When true, header lives in `ContentView` and card taps call `onCardTap`.
    var embedInPanelLayout: Bool = false
    /// Top scroll inset when header floats over the grid (regular Mac/iPad layout).
    var scrollTopInset: CGFloat = 0
    /// Bound scroll offset for header transparency (regular Mac/iPad layout).
    var scrollOffset: Binding<CGFloat>? = nil
    @Binding var selectedTagNames: Set<String>
    @Binding var needsReviewOnly: Bool
    var selectedItem: Item? = nil
    var panelContent: SidePanelContent = .none
    var onCardTap: ((Item) -> Void)? = nil

    /// iPhone callbacks — open tool sheets from header buttons.
    var onFilters: (() -> Void)? = nil
    var onImport: (() -> Void)? = nil
    var onSettings: (() -> Void)? = nil
    /// Window drag hover — drives compact header drop-state UI.
    var isDropTargeted: Bool = false
    /// When set, avoids a second `@Query` in the grid (pass from `ContentView`).
    var catalogItems: [Item]? = nil
    /// Width the automatic column count is picked from: the grid's width with no
    /// side panel and no Split. Opening the detail panel or the split canvas then
    /// narrows the cards but keeps the columns; only a pinch changes them.
    var autoColumnsWidth: CGFloat? = nil

    init(
        embedInPanelLayout: Bool = false,
        scrollTopInset: CGFloat = 0,
        scrollOffset: Binding<CGFloat>? = nil,
        catalogItems: [Item]? = nil,
        selectedTagNames: Binding<Set<String>> = .constant([]),
        needsReviewOnly: Binding<Bool> = .constant(false),
        selectedItem: Item? = nil,
        panelContent: SidePanelContent = .none,
        onCardTap: ((Item) -> Void)? = nil,
        onFilters: (() -> Void)? = nil,
        onImport: (() -> Void)? = nil,
        onSettings: (() -> Void)? = nil,
        isDropTargeted: Bool = false,
        autoColumnsWidth: CGFloat? = nil
    ) {
        self.autoColumnsWidth = autoColumnsWidth
        self.embedInPanelLayout = embedInPanelLayout
        self.scrollTopInset = scrollTopInset
        self.scrollOffset = scrollOffset
        _selectedTagNames = selectedTagNames
        _needsReviewOnly = needsReviewOnly
        self.selectedItem = selectedItem
        self.panelContent = panelContent
        self.onCardTap = onCardTap
        self.onFilters = onFilters
        self.onImport = onImport
        self.onSettings = onSettings
        self.isDropTargeted = isDropTargeted
        self.catalogItems = catalogItems
        // The library comes from ContentView's query: don't run (and keep
        // re-running on every save) a second full fetch here.
        if catalogItems != nil {
            _queriedItems = Query(filter: #Predicate<Item> { _ in false })
        }
    }

    @Query(sort: \Item.addedAt, order: .reverse) private var queriedItems: [Item]
    @Environment(\.modelContext) private var context
    @Environment(LibraryWindow.self) private var libraryWindow: LibraryWindow?
    @Environment(\.appTheme) private var theme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var allItems: [Item] { catalogItems ?? queriedItems }
    private var isCompactPhone: Bool { !embedInPanelLayout && horizontalSizeClass == .compact }

    @State private var searchText = ""
    /// What the first-saves note says after Save What I Copied found nothing or failed.
    @State private var firstSaveMessage: String?
    @State private var showFilterSheet = false
    @State private var showSettings = false
    @State private var showCapture = false
    @State private var screenshotDetailItem: Item?
    /// The calendar's full view: the open save (the bar shows its actions) and the bar's step presses.
    @State private var fullItem: Item?
    @State private var fullStep: TimeGridStep?
    /// iPhone full view: Details shows under the picture.
    @State private var inlineDetails = UserDefaults.standard.bool(forKey: "screenshotInlineDetails")
    /// The calendar (Mac/iPad): account and add open as popovers; search shows tag pills.
    @State private var settingsPopover = false
    @State private var addPopover = false
    @State private var searchFocused = false

    @State private var cachedTagFilteredItems: [Item] = []
    /// Calendar: slugs that pass search + filters (nil = everything shows).
    @State private var cachedMatchSlugs: Set<String>?
    @State private var filterCacheToken: UInt = 0
    /// Selection for bulk actions (the calendar's ⌘/⇧-click and Select).
    @State private var selection = GridSelection.shared
    @State private var lookAlike = LookAlikeFilter.shared
    /// Colour search, "New · N" and side by side (SaveFinders.swift).
    @State private var finders = SaveFinders.shared

    /// Ring headroom for the 4pt outset selection ring. Applied vertically inside the
    /// card stack; horizontally it lives in the HorizontalOutsetClip boundaries so the
    /// outer card edges stay flush with the header edges.
    private static let phoneBarSide: CGFloat = 28
    private static let selectionOutlineInset: CGFloat = SenapsoLayout.gridRingClipOutset

    private func refreshFilterCaches() {
        #if DEBUG
        let refreshStart = Date()
        defer {
            if ScaleCheck.isEnabled, allItems.count >= ScaleCheck.itemCount {
                ScaleCheck.gridRefreshSeconds = Date().timeIntervalSince(refreshStart)
            }
        }
        #endif
        var tagFiltered = ItemFilter.apply(
            allItems,
            searchText: searchText,
            selectedTagNames: selectedTagNames,
            needsReviewOnly: needsReviewOnly,
            colour: finders.colour,
            onlyIDs: finders.newsIDs
        )
        // "More like this": only the save and its look-alikes.
        if let alike = lookAlike.slugs { tagFiltered = tagFiltered.filter { alike.contains($0.slug) } }
        cachedTagFilteredItems = tagFiltered
        // The calendar dims what doesn't match.
        let narrowed = tagFiltered.count != allItems.count
        let slugs = narrowed ? Set(tagFiltered.map(\.slug)) : nil
        if slugs != cachedMatchSlugs { cachedMatchSlugs = slugs }
        filterCacheToken &+= 1
        selection.gridChanged(tagFiltered)
    }

    private static func compactSafeTop(_ viewport: GeometryProxy) -> CGFloat {
        #if os(iOS)
        SenapsoLayout.windowSafeArea.top
        #else
        viewport.safeAreaInsets.top
        #endif
    }

    var body: some View {
        mainSurface
        .frame(maxHeight: .infinity)
        // Horizontal outset keeps the selection ring visible on edge cards now that
        // the card stack sits flush with the header edges (see gridScrollContent).
        .clipShape(HorizontalOutsetClip(outset: Self.selectionOutlineInset))
        .background {
            theme.background.ignoresSafeArea()
        }
        // Side by side (the selection's Compare Side by Side), over the whole main screen.
        .overlay {
            if let list = finders.comparing {
                CompareView(items: list) { finders.comparing = nil }
                    .environment(\.appTheme, theme)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: finders.comparing != nil)
        #if os(iOS)
        .navigationBarHidden(true)
        // Compact: the grid runs edge to edge (top and bottom) and places the header
        // and the control bar itself from the window's safe area. Respecting the top
        // safe area here as well put the header a second safe area lower (iPhone
        // showed ~136pt above the header instead of 62 + 12).
        .ignoresSafeArea(edges: embedInPanelLayout ? [] : [.top, .bottom])
        #endif
        .sheet(isPresented: $showFilterSheet) {
            TagFilterSheet(allItems: allItems, selectedTagNames: $selectedTagNames, needsReviewOnly: $needsReviewOnly)
                .environment(\.appTheme, theme)
                .preferredColorScheme(theme.colorScheme)
        }
        .sheet(isPresented: $showSettings) {
            SettingsView()
                .environment(\.appTheme, theme)
                .environment(UserProfileStore.shared)
                .preferredColorScheme(theme.colorScheme)
        }
        .task {
            refreshFilterCaches()
            openScreenshotDetailIfNeeded()
            if !embedInPanelLayout && ProcessInfo.processInfo.arguments.contains("-screenshotFilterSheet") {
                showFilterSheet = true
            }
            // The sheet is the compact (iPhone) Settings; wider layouts show the side
            // panel, so -screenshotSettingsPanel there must not open both.
            let args = ProcessInfo.processInfo.arguments
            // Screenshot runs: `-screenshotSearch "blue packaging from march"` types a search.
            if let i = args.firstIndex(of: "-screenshotSearch"), i + 1 < args.count {
                searchText = args[i + 1]
            }
            let wantsSettings = args.contains(where: {
                ["-screenshotSettings", "-screenshotUserPrefs", "-screenshotSettingsPanel",
                 "-screenshotAccentsDark", "-screenshotAccentsLight"].contains($0)
            })
            if wantsSettings && !(embedInPanelLayout && args.contains("-screenshotSettingsPanel")) {
                showSettings = true
            }
        }
        .onAppear { refreshFilterCaches() }
        .onChange(of: allItems.count) { _, _ in
            refreshFilterCaches()
            openScreenshotDetailIfNeeded()
        }
        .onChange(of: searchText) { _, text in
            if !text.isEmpty { libraryWindow?.loadAll() }
            refreshFilterCaches()
        }
        .onChange(of: selectedTagNames) { _, _ in refreshFilterCaches() }
        // Search, filters and the timeline work on the whole library.
        .onChange(of: showFilterSheet) { _, open in
            if open { libraryWindow?.loadAll() }
        }
        .onChange(of: needsReviewOnly) { _, _ in refreshFilterCaches() }
        .onChange(of: lookAlike.slugs) { _, slugs in
            if slugs != nil { libraryWindow?.loadAll() }
            refreshFilterCaches()
        }
        .onChange(of: finders.colour) { _, _ in refreshFilterCaches() }
        .onChange(of: finders.newsIDs) { _, _ in refreshFilterCaches() }
        // Reviewing an item flips needsReview at the store layer; the cached filter results
        // must follow so a just-reviewed card leaves the "Needs review"-filtered grid live.
        .background {
            LibraryChangeWatcher(
                items: allItems,
                onReviewChange: { if needsReviewOnly { refreshFilterCaches() } },
                onCoverChange: {}
            )
            .equatable()
        }
        .modifier(BulkActionPresenters(selection: selection, libraryWindow: libraryWindow, theme: theme))
        .sheet(isPresented: $showCapture) {
            CaptureSheet()
                .environment(\.appTheme, theme)
                .preferredColorScheme(theme.colorScheme)
        }
        .navigationDestination(item: $screenshotDetailItem) { DetailView(item: $0) }
    }

    private var mainSurface: some View { calendarSurface }

    /// The calendar, with the same bottom bar, search and filters as the grid.
    private var calendarSurface: some View {
        GeometryReader { viewport in
            let safeTop = embedInPanelLayout ? 0 : Self.compactSafeTop(viewport)
            let bar = SenapsoLayout.controlBarHeight(compactPhone: isCompactPhone)
            let bottom = Self.calendarBarEdge != nil ? Self.calendarBarBottom : SenapsoLayout.bottomEdgeGap(proxySafeBottom: viewport.safeAreaInsets.bottom)
            TimeGridView(
                items: allItems,
                matches: cachedMatchSlugs,
                libraryCount: libraryWindow?.count(loaded: allItems.count) ?? allItems.count,
                topInset: safeTop,
                windowButtons: calendarWindowButtons(viewport.size),
                gridColumns: min(9, MasonryLayout(forcedColumns: nil).resolvedColumnCount(for: autoColumnsWidth ?? viewport.size.width)),
                // Mac: the frame keeps its 32 margin above the bar too (even all round).
                bottomReserve: bar + bottom + Self.calendarBarGap,
                onOpen: { item in
                    if let onCardTap { onCardTap(item) } else { screenshotDetailItem = item }
                },
                onFullView: { fullItem = $0; if $0 == nil { inlineDetails = false } },
                fullStep: fullStep,
                detailsSlug: panelContent == .itemDetail ? selectedItem?.slug : nil,
                constellation: CanvasStore.shared.viewMode == .canvas,
                kindArrange: CanvasStore.shared.arrange == .kind,
                showSlugs: CanvasStore.shared.arrange == .free ? nil : CanvasStore.shared.shownSlugs,
                inlineDetails: isCompactPhone && inlineDetails,
                filterChips: calendarFilterChips,
                onRemoveFilter: removeCalendarFilter
            )
            .frame(width: viewport.size.width, height: viewport.size.height)
            // Nothing to show: say why and offer the one step that brings saves back
            // (HIG Searching › Best practices; HIG review row 6, Dec 15 2026).
            .overlay {
                if fullItem == nil, let note = calendarEmptyNote {
                    CanvasEmptyNote(note: note)
                        .padding(.bottom, bar + bottom)
                        .transition(.opacity)
                }
            }
            .animation(.smooth(duration: 0.2), value: calendarEmptyNote?.title)
            .overlay(alignment: .bottom) {
                // tag pills just above the bar while search is in use
                if fullItem == nil && (searchFocused || !searchText.isEmpty) {
                    TimeGridTagPills(allItems: allItems, searchText: $searchText,
                                     selectedTagNames: $selectedTagNames, needsReviewOnly: $needsReviewOnly)
                        // edge to edge of the window: the strip scrolls under both sides,
                        // its first and last pills line up with the bar
                        .contentMargins(.horizontal, Self.calendarBarEdge ?? SenapsoLayout.windowInset, for: .scrollContent)
                        .padding(.bottom, bar + bottom + 10)
                        .transition(.opacity.combined(with: .offset(y: 6)))
                }
            }
            .animation(.smooth(duration: 0.16), value: searchFocused || !searchText.isEmpty)
            .overlay(alignment: .bottom) {
                bottomControlOverlay(safeBottom: viewport.safeAreaInsets.bottom, edge: Self.calendarBarEdge)
                    // With no panel open the calendar spans the whole window (ContentView),
                    // so the bar needs its own trailing window inset.
                    .padding(.trailing, Self.calendarBarEdge == nil && embedInPanelLayout && panelContent == .none ? SenapsoLayout.windowInset : 0)
            }
        }
        .onAppear { LaunchClock.gridAppeared(loaded: allItems.count); LaunchClock.mark("grid") }
    }

    /// The filters picked, as chips in the top bar.
    private var calendarFilterChips: [String] {
        [lookAlike.chip].compactMap { $0 } + (finders.newsIDs != nil ? [SaveFinders.newsChip] : []) + (finders.colourChip.map { [$0] } ?? [])
            + (needsReviewOnly ? [Self.needsReviewChip] : []) + selectedTagNames.sorted()
    }

    private func removeCalendarFilter(_ name: String) {
        if name == lookAlike.chip { lookAlike.clear() }
        else if name == SaveFinders.newsChip { finders.clearNews() }
        else if name == finders.colourChip { finders.colour = nil }
        else if name == Self.needsReviewChip { needsReviewOnly = false } else { selectedTagNames.remove(name) }
    }

    /// What the canvas says when nothing shows (HIG review rows 5 and 6): an empty library,
    /// a search or filters that match no save in the view on screen (the Cover included), or
    /// a saved view with no saves yet. Free arrangement keeps its own look.
    private var calendarEmptyNote: CanvasEmptyNote.Note? {
        if firstSaves {
            return .init(title: "Your library is ready.",
                         detail: firstSaveMessage ?? "Add your first saves:",
                         button: "Save What I Copied",
                         action: saveCopied,
                         lines: Self.firstSaveWays)
        }
        let store = CanvasStore.shared
        guard store.arrange != .free else { return nil }
        let inView = store.shownSlugs
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let chips = calendarFilterChips
        if let m = cachedMatchSlugs {
            let none = inView.map { $0.isDisjoint(with: m) } ?? m.isEmpty
            guard none else { return nil }
            let place = inView == nil ? "" : " in \(store.showName)"
            if !query.isEmpty {
                return .init(title: "No saves\(place) match “\(query)”.",
                             detail: chips.isEmpty ? "Try fewer or other words." : "Try fewer words, or remove a filter.",
                             button: "Clear Search", action: { searchText = "" })
            }
            if let last = chips.last {
                let n = chips.count
                return .init(title: n == 1 ? "No saves\(place) match “\(last)”." : "No saves\(place) match all \(n) filters.",
                             detail: nil,
                             button: n == 1 ? "Remove Filter" : "Remove “\(last)”",
                             action: { removeCalendarFilter(last) })
            }
            return nil
        }
        if let inView, inView.isEmpty, store.show != CanvasStore.allID {
            return .init(title: "Nothing in \(store.showName) yet.",
                         detail: "Saves you add to this view show up here.",
                         button: nil, action: nil)
        }
        return nil
    }

    /// A folder is added and read, and it holds no saves yet: the canvas shows how to make
    /// the first ones (HIG Onboarding › Teach through interactivity, context tips; HIG review
    /// row 5, Dec 15 2026). Goes away by itself with the first save; never a sheet.
    private var firstSaves: Bool {
        #if DEBUG
        // Screenshots: the note without adding a folder (Dev can't add one from a script).
        if ProcessInfo.processInfo.arguments.contains("-screenshotFirstSaves") { return searchText.isEmpty }
        #endif
        let sources = FolderSources.shared
        guard allItems.isEmpty, searchText.isEmpty, !sources.folders.isEmpty, sources.downloading.isEmpty else { return false }
        return !sources.folders.contains { sources.status[$0.id] == .reading }
    }

    private static var firstSaveWays: [String] {
        #if os(macOS)
        ["Drop links or pictures on this window, or on the Senapso icon in the menu bar.",
         "In Safari or any app, use Share › Senapso.",
         "Copy a link, then click Save What I Copied."]
        #else
        ["In Safari or any app, tap Share, then Senapso.",
         "Copy a link, then tap Save What I Copied.",
         "Or ask Siri: “Save to Senapso”."]
        #endif
    }

    private func saveCopied() {
        let inputs = QuickSave.clipboard()
        guard !inputs.isEmpty else { firstSaveMessage = "Nothing is copied yet. Copy a link or a picture, then try again."; return }
        firstSaveMessage = nil
        Task { @MainActor in
            do { _ = try await QuickSave.save(inputs) } catch { firstSaveMessage = error.localizedDescription }
        }
    }

    /// The chip Needs review shows as in the top bar.
    private static let needsReviewChip = "Needs review"

    /// Mac: the bar keeps the frame's 32 margin on the left and right.
    private static var calendarBarEdge: CGFloat? {
        #if os(macOS)
        SenapsoLayout.calendarFrameInset
        #else
        nil
        #endif
    }

    private static var calendarBarBottom: CGFloat {
        #if os(macOS)
        SenapsoLayout.calendarBarBottom
        #else
        0
        #endif
    }

    private static var calendarBarGap: CGFloat {
        #if os(macOS)
        SenapsoLayout.calendarFrameInset
        #else
        12   // 12 above the bottom bar, as on every side (Arjun, Dec 3 2026)
        #endif
    }

    /// Width of the window buttons on the calendar's frame line: the real ones on
    /// the Mac, the 64pt zone the prototype keeps for iPad window controls; none on iPhone.
    private func calendarWindowButtons(_ size: CGSize) -> CGFloat {
        #if os(macOS)
        WindowChromeController.shared.buttonsWidth
        #else
        // iPad: only a window smaller than the screen has window controls top-left.
        let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene
        let screen = scene?.screen.bounds.size ?? size, window = scene?.windows.first?.bounds.size ?? screen
        let windowed = abs(window.width - screen.width) > 1 || abs(window.height - screen.height) > 1
        return isCompactPhone || !windowed ? 0 : SenapsoLayout.calendarButtonsWidth
        #endif
    }

    /// `edge`: the Mac calendar's frame margin, so the bar lines up with the frame
    /// on the left, right and bottom.
    private func bottomControlOverlay(safeBottom: CGFloat, edge: CGFloat? = nil) -> some View {
        let screenshotHoverFilters = ProcessInfo.processInfo.arguments.contains("-screenshotHeaderHover")
        // One gap per edge: max(gutter, safe area), never summed (web --gap-bottom).
        #if os(macOS)
        let bottomPadding = edge != nil ? SenapsoLayout.calendarBarBottom : SenapsoLayout.bottomEdgeGap(proxySafeBottom: safeBottom)
        #else
        let bottomPadding = SenapsoLayout.bottomEdgeGap(proxySafeBottom: safeBottom)
        #endif

        return Group {
            if selection.isActive {
                GridSelectionBar(selection: selection, compactPhone: isCompactPhone)
                    .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .bottom)))
            } else if let item = fullItem {
                TimeGridActionBar(
                    item: item,
                    compactPhone: isCompactPhone,
                    isSettingsPanelOpen: panelContent == .settings,
                    isImportPanelOpen: panelContent == .import,
                    detailsOpen: isCompactPhone ? inlineDetails : panelContent == .itemDetail && selectedItem?.persistentModelID == item.persistentModelID,
                    // iPhone: the details open under the picture, in their own box (not a sheet)
                    onDetails: { if isCompactPhone { withAnimation(.smooth(duration: 0.3)) { inlineDetails.toggle() } } else if let onCardTap { onCardTap(item) } else { screenshotDetailItem = item } },
                    onAdd: { onImport?() ?? (showCapture = true) },
                    onSettings: { onSettings?() ?? (showSettings = true) }
                )
                // hidden with the detail view's toolbar after 4 s idle (DetailViewState)
                .opacity(DetailViewState.shared.chromeHidden ? 0 : 1)
                .allowsHitTesting(!DetailViewState.shared.chromeHidden)
                .transition(.opacity)
            } else {
                bottomBar(screenshotHoverFilters: screenshotHoverFilters)
                    .transition(.opacity)
            }
        }
        .animation(.smooth(duration: 0.2), value: selection.isActive)
        .animation(.smooth(duration: 0.2), value: fullItem?.persistentModelID)
        // the full view hides every bar (Arjun, Dec 2 2026)
        .opacity(DetailViewState.shared.fullView ? 0 : 1)
        .allowsHitTesting(!DetailViewState.shared.fullView)
        .animation(.easeOut(duration: 0.2), value: DetailViewState.shared.fullView)
        // Embed: leading pad compensates the gutter now included in the grid column
        // (see gridScrollContent); trailing sits flush with the column. iPhone: the
        // grid's own 12pt gutter on both sides, so the bar lines up with the cards.
        // iPhone: its own wider side gaps (not matched to the frame's width), Arjun Nov 30.
        .padding(.leading, edge ?? (isCompactPhone ? Self.phoneBarSide : SenapsoLayout.windowInset))
        .padding(.trailing, edge ?? (embedInPanelLayout ? 0 : isCompactPhone ? Self.phoneBarSide : SenapsoLayout.windowInset))
        .padding(.bottom, bottomPadding)
        .frame(maxWidth: .infinity, alignment: .bottom)
    }

    private func bottomBar(screenshotHoverFilters: Bool) -> some View {
        let cal = true
        let pops = !isCompactPhone
        return GridBottomControlBar(
            searchText: $searchText,
            hasActiveFilters: !selectedTagNames.isEmpty || needsReviewOnly || finders.colour != nil || finders.newsIDs != nil,
            isFilterPanelOpen: panelContent == .filters,
            isImportPanelOpen: panelContent == .import,
            isSettingsPanelOpen: panelContent == .settings,
            forceFilterHover: screenshotHoverFilters,
            compactPhone: isCompactPhone,
            calendar: cal,
            settingsPopover: pops ? $settingsPopover : nil,
            addPopover: pops ? $addPopover : nil,
            onSearchFocus: { searchFocused = $0 },
            onAdd: { onImport?() ?? (showCapture = true) },
            onFilter: { onFilters?() ?? (showFilterSheet = true) },
            onSettings: { onSettings?() ?? (showSettings = true) }
        )
    }

    private func openScreenshotDetailIfNeeded() {
        guard ProcessInfo.processInfo.arguments.contains("-screenshotDetailDemo"),
              screenshotDetailItem == nil,
              !embedInPanelLayout,
              let first = allItems.first else { return }
        screenshotDetailItem = first
    }

}


// MARK: - Previews

#Preview("iPhone 17 Pro") {
    NavigationStack {
        MasonryGridView()
            .navigationDestination(for: Item.self) { DetailView(item: $0) }
    }
    .modelContainer(SeedData.previewContainer)
    .environment(\.appTheme, AppTheme(mode: .dark, accent: .amber))
    .preferredColorScheme(.dark)
    .frame(width: 393)
}

#Preview("iPad Pro 13\"") {
    ContentView()
        .modelContainer(SeedData.previewContainer)
        .environment(\.appTheme, AppTheme(mode: .dark, accent: .amber))
        .preferredColorScheme(.dark)
        .frame(width: 1032, height: 1376)
}

#Preview("Mac 1280") {
    ContentView()
        .modelContainer(SeedData.previewContainer)
        .environment(\.appTheme, AppTheme(mode: .dark, accent: .amber))
        .preferredColorScheme(.dark)
        .frame(width: 1280, height: 900)
}


/// Watches per-item values in a view of its own: reading them in the grid's body would
/// walk the whole library on every scroll tick.
private struct LibraryChangeWatcher: View, Equatable {
    let items: [Item]
    let onReviewChange: () -> Void
    let onCoverChange: () -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.items.count == rhs.items.count
    }

    var body: some View {
        let sig = signatures
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: sig.review) { _, _ in onReviewChange() }
            .onChange(of: sig.cover) { _, _ in onCoverChange() }
    }

    /// One pass, no arrays: two hashes standing in for the per-item lists.
    private var signatures: (review: Int, cover: Int) {
        var review = Hasher(), cover = Hasher()
        for item in items {
            review.combine(item.needsReview)
            cover.combine(item.coverAspect)
        }
        return (review.finalize(), cover.finalize())
    }
}

/// The bulk-action sheet and delete confirmation, kept out of `MasonryGridView.body`
/// so its modifier chain stays within the type checker's time limit.
private struct BulkActionPresenters: ViewModifier {
    let selection: GridSelection
    let libraryWindow: LibraryWindow?
    let theme: AppTheme
    @Environment(\.modelContext) private var context

    private var tagEditorBinding: Binding<Bool> {
        Binding(get: { selection.showTagEditor }, set: { selection.showTagEditor = $0 })
    }

    private var deleteBinding: Binding<Bool> {
        Binding(get: { selection.confirmDelete }, set: { selection.confirmDelete = $0 })
    }

    private var deleteTitle: String {
        selection.count == 1 ? "Delete 1 item?" : "Delete \(selection.count) items?"
    }

    private var deleteMessage: String {
        FolderSources.shared.folders.isEmpty
            ? "You can’t undo this."
            : "Their files move to the .trash folder inside your Senapso folder."
    }

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: tagEditorBinding) {
                BulkTagEditor(selection: selection)
                    .environment(\.appTheme, theme)
                    .preferredColorScheme(theme.colorScheme)
                    #if os(iOS)
                    .presentationDetents([.medium, .large])
                    #endif
            }
            .confirmationDialog(deleteTitle, isPresented: deleteBinding, titleVisibility: .visible) {
                Button(selection.count == 1 ? "Delete 1 Item" : "Delete \(selection.count) Items", role: .destructive) {
                    let n = BulkActions.delete(selection.items, context: context)
                    selection.clear()
                    selection.say(n == 1 ? "Deleted 1 item" : "Deleted \(n) items")
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(deleteMessage)
            }
            .onAppear { selection.loadAll = { [weak window = libraryWindow] in window?.loadAll() } }
    }
}

/// The canvas's own words when nothing shows (HIG review row 6, Dec 15 2026): a search or
/// filters with no match, or a saved view with no saves yet. Drawn in the canvas, never a
/// sheet; the theme's raised surface, not glass, because it sits in the content layer
/// (HIG Materials › Don’t use Liquid Glass in the content layer). Text grows with Larger Text.
struct CanvasEmptyNote: View {
    struct Note {
        let title: String
        let detail: String?
        let button: String?
        let action: (() -> Void)?
        /// Ways to do it, one per line (first saves).
        var lines: [String] = []
    }

    let note: Note
    @Environment(\.appTheme) private var theme

    /// The first-saves note sits on the Cover. In dark mode it takes the Cover's own colours,
    /// so it doesn't read as a dark slab on the light Cover (Arjun picked "Follow the Cover",
    /// Dec 15 2026). Light mode and the other notes keep the theme's surface.
    private var onCover: Bool { !note.lines.isEmpty && theme.mode == .dark }
    private var card: Color { onCover ? theme.accentColor : theme.surfaceRaised }
    private var ink: Color { onCover ? theme.accentContrast : theme.textPrimary }
    private var inkSecondary: Color { onCover ? theme.accentContrast.opacity(0.8) : theme.textSecondary }
    private var buttonFill: Color { onCover ? theme.accentContrast : theme.accentColor }
    private var buttonInk: Color { onCover ? theme.accentColor : theme.accentContrast }
    private var edge: Color { onCover ? theme.accentContrast.opacity(0.25) : theme.border }

    var body: some View {
        VStack(spacing: 8) {
            Text(note.title)
                .font(.karst(.title3))
                .foregroundStyle(ink)
            if let detail = note.detail {
                Text(detail)
                    .font(.karst(.body))
                    .foregroundStyle(inkSecondary)
            }
            if !note.lines.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(note.lines, id: \.self) { line in
                        Label { Text(line) } icon: { Image(systemName: "circle.fill").font(.system(size: 5)) }
                            .labelStyle(.titleAndIcon)
                    }
                }
                .font(.karst(.body))
                .foregroundStyle(inkSecondary)
                .multilineTextAlignment(.leading)
                .padding(.top, 4)
            }
            if let button = note.button, let action = note.action {
                Button(button, action: action)
                    .font(.karst(size: SenapsoLayout.pillFontSize))
                    .foregroundStyle(buttonInk)
                    .padding(.horizontal, SenapsoLayout.pillPadding)
                    .frame(minHeight: SenapsoLayout.pillHeight)
                    .background(buttonFill, in: Capsule())
                    .contentShape(Capsule())
                    .buttonStyle(.plain)
                    .padding(.top, 6)
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 24)
        .padding(.vertical, 20)
        .frame(maxWidth: 360)
        // The theme's raised surface, not a material: a material came out as a flat grey
        // slab on the light Cover and the second line lost contrast (Mac shot, Dec 15 2026).
        .background(card, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(edge, lineWidth: 1))
        .accessibilityElement(children: .contain)
    }
}
