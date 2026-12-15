import SwiftUI
import SwiftData

/// Bottom control row — account, search, Filter, Add (web order, PR #99) — floats over the grid.
/// Folders live in Settings, behind the picture (Arjun, Dec 3 2026); a dot on the picture
/// says a folder needs you.
struct GridBottomControlBar: View {
    @Binding var searchText: String
    var hasActiveFilters: Bool = false
    var isFilterPanelOpen: Bool = false
    var isImportPanelOpen: Bool = false
    var isSettingsPanelOpen: Bool = false
    var forceFilterHover: Bool = false
    /// iPhone compact — 44pt controls.
    var compactPhone: Bool = false
    /// The calendar: no filter button (search and its tag pills do its job), account and
    /// add open as popovers above their buttons, and search reports its focus.
    var calendar: Bool = false
    var settingsPopover: Binding<Bool>? = nil
    var addPopover: Binding<Bool>? = nil
    var onSearchFocus: (Bool) -> Void = { _ in }
    /// Goes up by one to put the cursor in search (Edit › Find on the Mac).
    var searchFocusRequest = 0
    let onAdd: () -> Void
    let onFilter: () -> Void
    let onSettings: () -> Void

    @Environment(UserProfileStore.self) private var profile
    @Environment(\.appTheme) private var theme

    private var buttonSize: CGFloat {
        SenapsoLayout.controlBarButtonDiameter(compactPhone: compactPhone)
    }

    private var symbolSize: CGFloat {
        SenapsoLayout.controlBarSymbolSize(compactPhone: compactPhone)
    }

    var body: some View {
        // One glass container for the bar (HIG review row 15): drawn in one pass; spacing 0
        // keeps every button its own shape, so the bar looks as before.
        GlassEffectContainer(spacing: 0) { row }.frame(maxWidth: .infinity)
    }

    /// The Settings popover's width; its anchor below keeps it inside the window.
    static let settingsWidth: CGFloat = 380

    /// On the Mac a popover is centred on its button, and the profile picture sits at the
    /// window's left edge, so Settings hung half outside the window (Dec 6 2026). There it
    /// is anchored to a strip as wide as the popover, starting at the picture, so its left
    /// edge lines up with the picture's. iPad keeps its popover inside the window itself.
    static func settingsAnchor(_ button: CGFloat) -> PopoverAttachmentAnchor {
        #if os(macOS)
        return .rect(.rect(CGRect(x: 0, y: 0, width: settingsWidth, height: button)))
        #else
        return .rect(.bounds)
        #endif
    }

    private var row: some View {
        HStack(spacing: SenapsoLayout.controlBarSpacing) {
            SenapsoGlassIconButton(
                systemName: "person.crop.circle.fill",
                style: .controlBarAvatar,
                isActive: isSettingsPanelOpen,
                avatarImage: profile.avatarImage(),
                controlBarDiameter: buttonSize,
                controlBarSymbolSize: symbolSize,
                label: "Settings",
                action: { if let p = settingsPopover { p.wrappedValue.toggle() } else { onSettings() } }
            )
            .id(profile.avatarRevision)
            .overlay(alignment: .topTrailing) { FolderAttentionDot() }
            .accessibilityIdentifier("bottom.settings")   // SenapsoUITests/TopBarLaunchTests
            .popover(isPresented: settingsPopover ?? .constant(false), attachmentAnchor: Self.settingsAnchor(buttonSize),
                      arrowEdge: SenapsoLayout.bottomBarPopoverEdge) {
                SettingsScroll(bottom: 16)
                .frame(width: Self.settingsWidth, height: 560)
                .environment(\.appTheme, theme)
                .environment(UserProfileStore.shared)
                .preferredColorScheme(theme.colorScheme)
            }
            // Only while changes aren't saved to a folder (plan step 2, Dec 2 2026).
            UnsavedPill(compactPhone: compactPhone)
            // Only while iCloud is still downloading folder files (HIG review row 11).
            DownloadingPill(compactPhone: compactPhone)
            FloatingSearchField(text: $searchText, compactPhone: compactPhone, focusRequest: searchFocusRequest, onFocus: onSearchFocus)
            if !calendar {
                SenapsoGlassIconButton(
                    systemName: "line.3.horizontal.decrease",
                    style: .controlBar,
                    isActive: isFilterPanelOpen || hasActiveFilters,
                    forceHover: forceFilterHover,
                    controlBarDiameter: buttonSize,
                    controlBarSymbolSize: symbolSize,
                    label: "Filters",
                    action: onFilter
                )
            }
            SenapsoGlassIconButton(
                systemName: "plus",
                style: .controlBar,
                isActive: isImportPanelOpen || (addPopover?.wrappedValue ?? false),
                controlBarDiameter: buttonSize,
                controlBarSymbolSize: symbolSize,
                label: "Add",
                action: { if let p = addPopover { p.wrappedValue.toggle() } else { onAdd() } }
            )
            .popover(isPresented: addPopover ?? .constant(false), arrowEdge: SenapsoLayout.bottomBarPopoverEdge) {
                CaptureContent(onComplete: { addPopover?.wrappedValue = false })
                    .frame(width: 380, height: 520)
                    .environment(\.appTheme, theme)
                    .preferredColorScheme(theme.colorScheme)
            }
        }
    }
}

/// Capsule Liquid Glass search field — shares material with the bottom control bar buttons.
struct FloatingSearchField: View {
    @Binding var text: String
    var compactPhone: Bool = false
    /// Goes up by one to put the cursor here (Edit › Find on the Mac).
    var focusRequest = 0
    var onFocus: (Bool) -> Void = { _ in }

    @Environment(\.appTheme) private var theme
    @FocusState private var focused: Bool

    private var barHeight: CGFloat {
        SenapsoLayout.controlBarHeight(compactPhone: compactPhone)
    }

    private var symbolSize: CGFloat {
        SenapsoLayout.controlBarSymbolSize(compactPhone: compactPhone)
    }

    var body: some View {
        ZStack {
            Capsule()
                .fill(theme.surfaceRaised.opacity(SenapsoLayout.controlBarGlassFillOpacity))
            Capsule()
                .stroke(theme.border, lineWidth: 1)
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: symbolSize, weight: .medium))
                    .foregroundStyle(theme.textPrimary)
                TextField(
                    "",
                    text: $text,
                    prompt: Text("Search").foregroundStyle(theme.textSecondary)
                )
                .textFieldStyle(.plain)
                .foregroundStyle(theme.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .focused($focused)
                .onChange(of: focused) { _, f in onFocus(f) }
                .onChange(of: focusRequest) { _, _ in focused = true }
            }
            .padding(.horizontal, SenapsoLayout.pillPadding)
        }
        .frame(height: barHeight)
        // Room for the prompt; ViewThatFits in the bar folds the view switch first.
        .frame(minWidth: 120, maxWidth: .infinity)
        .glassEffect(.regular.interactive(), in: .capsule)
    }
}

/// Legacy alias — use `GridBottomControlBar` for the full row.
struct FloatingSearchBar: View {
    @Binding var text: String

    var body: some View {
        FloatingSearchField(text: $text)
    }
}

/// The calendar's full view (web `#tg-acts`): the search bar's place holds what you can do
/// with the open save. Separate glass pills on Mac and iPad; one shared container on
/// iPhone, like Photos.
struct TimeGridActionBar: View {
    let item: Item
    var compactPhone: Bool = false
    var isSettingsPanelOpen: Bool = false
    var isImportPanelOpen: Bool = false
    var detailsOpen: Bool = false
    let onDetails: () -> Void
    let onAdd: () -> Void
    let onSettings: () -> Void

    @Environment(UserProfileStore.self) private var profile
    @Environment(\.appTheme) private var theme
    @Environment(\.openURL) private var openURL
    @State private var canvasVersion = 0

    private var height: CGFloat { SenapsoLayout.controlBarHeight(compactPhone: compactPhone) }
    private var buttonSize: CGFloat { SenapsoLayout.controlBarButtonDiameter(compactPhone: compactPhone) }
    private var symbolSize: CGFloat { SenapsoLayout.controlBarSymbolSize(compactPhone: compactPhone) }
    private var url: URL? { item.sourceURL.flatMap { URL(string: $0) } }
    private var onCanvas: Bool {
        let _ = canvasVersion
        let store = CanvasStore.shared
        if store.viewMode == .canvas, let con = store.con { return con.pos[item.slug] != nil }
        return store.doc.contains(item.slug)
    }

    var body: some View {
        HStack(spacing: SenapsoLayout.controlBarSpacing) {
            SenapsoGlassIconButton(
                systemName: "person.crop.circle.fill", style: .controlBarAvatar, isActive: isSettingsPanelOpen,
                avatarImage: profile.avatarImage(), controlBarDiameter: buttonSize, controlBarSymbolSize: symbolSize,
                label: "Settings", action: onSettings)
            .id(profile.avatarRevision)
            .overlay(alignment: .topTrailing) { FolderAttentionDot() }
            .accessibilityIdentifier("bottom.settings")
            Spacer(minLength: 0)
            actions
            Spacer(minLength: 0)
            SenapsoGlassIconButton(
                systemName: "plus", style: .controlBar, isActive: isImportPanelOpen,
                controlBarDiameter: buttonSize, controlBarSymbolSize: symbolSize, label: "Add", action: onAdd)
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private var actions: some View {
        if compactPhone {
            HStack(spacing: 0) { buttons(labels: false) }
                .padding(.horizontal, 4)
                .frame(height: height)
                .frame(maxWidth: .infinity)
                .background(Capsule().fill(theme.surfaceRaised.opacity(SenapsoLayout.controlBarGlassFillOpacity)))
                .overlay(Capsule().stroke(theme.border, lineWidth: 1))
                .glassEffect(.regular.interactive(), in: .capsule)
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { buttons(labels: true) }
                HStack(spacing: 8) { buttons(labels: false) }
            }
        }
    }

    @ViewBuilder private func buttons(labels: Bool) -> some View {
        if let url {
            pill("arrow.up.right.square", "Open link", labels: labels) { openURL(url) }
        }
        pill("info.circle", "Details", labels: labels, on: detailsOpen, action: onDetails)
        pill("point.3.connected.trianglepath.dotted", onCanvas ? "On canvas" : "Add to canvas", labels: labels, on: onCanvas) {
            if CanvasStore.shared.viewMode == .canvas, CanvasStore.shared.con != nil { CanvasStore.shared.conToggle(item) }
            else if !onCanvas { _ = BulkActions.addToCanvas([item]) }
            canvasVersion &+= 1
        }
        if let url {
            ShareLink(item: url) { pillLabel("square.and.arrow.up", "Share", labels: labels, on: false) }
                .buttonStyle(.plain)
        }
        Menu {
            if let url {
                Button("Copy link") { Self.copy(url.absoluteString) }
            }
            Button("Copy title") { Self.copy(item.title) }
        } label: {
            pillLabel("ellipsis", "More", labels: false, on: false)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    private func pill(_ icon: String, _ text: String, labels: Bool, on: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) { pillLabel(icon, text, labels: labels, on: on) }
            .buttonStyle(.plain)
            .help(text)
            .accessibilityLabel(text)
    }

    @ViewBuilder private func pillLabel(_ icon: String, _ text: String, labels: Bool, on: Bool) -> some View {
        let content = HStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 15, weight: .medium))
            if labels { Text(text).font(.karst(size: 14)).lineLimit(1) }
        }
        .foregroundStyle(on ? theme.accentContrast : theme.textPrimary)
        .padding(.horizontal, labels ? 16 : (compactPhone ? 12 : 0))
        .frame(minWidth: labels ? nil : height, minHeight: compactPhone ? height - 8 : height)
        .contentShape(Capsule())
        if compactPhone {
            content.background(Capsule().fill(on ? theme.accentColor : .clear)).frame(maxWidth: .infinity)
        } else {
            content
                .background(Capsule().fill(on ? theme.accentColor : theme.surfaceRaised.opacity(SenapsoLayout.controlBarGlassFillOpacity)))
                .overlay(Capsule().stroke(on ? .clear : theme.border, lineWidth: 1))
                .glassEffect(.regular.interactive(), in: .capsule)
        }
    }

    private static func copy(_ s: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        #else
        UIPasteboard.general.string = s
        #endif
    }
}

/// The calendar's search (web `#tg-sugg`): grouped tag pills just above the bar while
/// search is focused or holds text. Picked tags become chips top-left; Copies (pictures
/// saved more than once), "New · N" (what arrived or changed in the folders since the last
/// look) and Needs review lead the row. Replaces the filter panel.
struct TimeGridTagPills: View {
    let allItems: [Item]
    @Binding var searchText: String
    @Binding var selectedTagNames: Set<String>
    @Binding var needsReviewOnly: Bool

    @Environment(\.appTheme) private var theme
    @Environment(\.modelContext) private var context
    @State private var index: [String: (category: String, count: Int)] = [:]
    @State private var indexKey = ""
    /// Words from the on-device model that find something (see `SearchSuggestions`).
    @State private var tryWords: [Tag] = []
    /// Groups opened or closed by hand, against their default (open when the search matches them).
    @State private var flipped: Set<String> = []
    @State private var finders = SaveFinders.shared
    @State private var news = FolderNews.shared
    /// Every save's id, so news of a save that has gone isn't counted.
    @State private var itemIDs: Set<UUID> = []

    private struct Group: Identifiable { let id: String; let name: String }
    private struct Tag: Identifiable { let id: String; let count: Int }
    private static let groups: [Group] = [
        .init(id: "subject", name: "Subject"), .init(id: "style", name: "Style"), .init(id: "format", name: "Format"),
        .init(id: "domain", name: "Field"), .init(id: "tool", name: "Tool"), .init(id: "location", name: "Place"),
        .init(id: "mood", name: "Mood"), .init(id: "color", name: "Colour"),
    ]

    var body: some View {
        let q = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if q.isEmpty {
                    let fresh = finders.newsIDs == nil ? news.unseen.map { $0.id }.filter { itemIDs.contains($0) } : []
                    // Pictures saved more than once (look-alikes, Dec 6 2026): same filter as the chip.
                    let copiesOn = LookAlikeFilter.shared.copiesOn
                    group(nil) {
                        if let n = LookAlikes.shared.copyCount, n > 0 || copiesOn {
                            pill("Copies", count: n, on: copiesOn) { LookAlikeFilter.shared.toggleCopies(context.container) }
                        }
                        if finders.newsIDs != nil {
                            pill("New", count: finders.newsIDs?.count, on: true) { finders.clearNews() }
                        } else if !fresh.isEmpty {
                            pill("New", count: fresh.count, on: false) { finders.showNews(fresh) }
                        }
                        pill("Needs review", on: needsReviewOnly) { needsReviewOnly.toggle() }
                    }
                } else if !tryWords.isEmpty {
                    group("Try", id: "try", open: !flipped.contains("try")) {
                        ForEach(tryWords) { t in
                            pill(t.id, count: t.count, on: false) {
                                searchText = SearchQuery.parse(searchText).replacingWords(with: t.id)
                            }
                        }
                    }
                }
                // Each group is a button that opens its tags beside it; a search opens the groups it matches.
                ForEach(Self.groups) { g in
                    let (tags, matched) = top(g.id, q)
                    if !tags.isEmpty {
                        group(g.name, id: g.id, open: matched != flipped.contains(g.id)) {
                            ForEach(tags) { t in
                                pill(t.id, count: t.count, on: false) {
                                    selectedTagNames.insert(t.id)
                                    if !searchText.isEmpty { searchText = "" }
                                }
                            }
                        }
                    }
                }
            }
            .padding(.vertical, 2)
        }
        .onAppear(perform: rebuild)
        .onChange(of: allItems.count) { _, _ in rebuild() }
        // The Copies count, worked out off the main thread once the row shows.
        .task(id: LookAlikes.shared.version) { await LookAlikes.shared.countCopies(context.container) }
        // A new search resets the groups opened or closed by hand.
        .onChange(of: q) { _, _ in flipped = [] }
        // Ask the on-device model once typing pauses; a new keystroke cancels the ask.
        .task(id: q) {
            tryWords = []
            guard !q.isEmpty else { return }
            try? await Task.sleep(for: .milliseconds(600))
            if Task.isCancelled { return }
            let words = await SearchSuggestions.words(for: q, items: allItems)
            if Task.isCancelled { return }
            tryWords = words.map { Tag(id: $0.word, count: $0.count) }
        }
    }

    private func rebuild() {
        let key = "\(allItems.count):\(allItems.first?.id.uuidString ?? "")"
        guard key != indexKey else { return }
        indexKey = key
        var m: [String: (category: String, count: Int)] = [:]
        for item in allItems {
            for t in item.tags where t.category != "intent" && t.weight >= 0.5 && !t.name.isEmpty {
                if let e = m[t.name] { m[t.name] = (e.category, e.count + 1) } else { m[t.name] = (t.category, 1) }
            }
        }
        index = m
        itemIDs = Set(allItems.map(\.id))
    }

    /// A group's tags, and whether the search matched any. With no match it lists its top tags.
    private func top(_ cat: String, _ q: String) -> ([Tag], Bool) {
        let mine = index.filter { $0.value.category == cat && !selectedTagNames.contains($0.key) }
        let hits = q.isEmpty ? [:] : mine.filter { $0.key.lowercased().contains(q) }
        let list = (hits.isEmpty ? mine : hits)
            .map { Tag(id: $0.key, count: $0.value.count) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.id < $1.id }
        return (Array(list.prefix(q.isEmpty ? 5 : 8)), !hits.isEmpty)
    }

    private func group<C: View>(_ title: String?, id: String = "", open: Bool = true, @ViewBuilder _ content: () -> C) -> some View {
        HStack(spacing: 4) {
            if let title {
                // Group button: the same glass as the tags, quieter text and a chevron that turns when open.
                Button {
                    withAnimation(.smooth(duration: 0.16)) {
                        if flipped.contains(id) { flipped.remove(id) } else { flipped.insert(id) }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(title).font(.karst(size: SenapsoLayout.pillFontSize)).lineLimit(1)
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                            .rotationEffect(.degrees(open ? 180 : 0))
                    }
                    .foregroundStyle(open ? theme.textPrimary : theme.textSecondary)
                    .padding(.leading, SenapsoLayout.pillPadding).padding(.trailing, 14)
                    .frame(height: SenapsoLayout.pillHeight)
                    .background(Capsule().fill(theme.surfaceRaised.opacity(0.72)))
                    .overlay(Capsule().stroke(theme.border, lineWidth: 1))
                    .glassEffect(.regular, in: .capsule)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityValue(open ? "Open" : "Closed")
            }
            if title == nil || open { content() }
        }
        .padding(.vertical, 3)
    }

    private func pill(_ text: String, count: Int? = nil, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(text).font(.karst(size: SenapsoLayout.pillFontSize)).lineLimit(1)
                if let count { Text("\(count)").font(.karst(size: 11)).foregroundStyle(on ? theme.accentContrast : theme.textSecondary) }
            }
            .foregroundStyle(on ? theme.accentContrast : theme.textPrimary)
            .padding(.horizontal, SenapsoLayout.pillPadding)
            .frame(height: SenapsoLayout.pillHeight)
            .background(Capsule().fill(on ? theme.accentColor : theme.surfaceRaised.opacity(0.72)))
            .overlay(Capsule().stroke(on ? .clear : theme.border, lineWidth: 1))
            .glassEffect(.regular, in: .capsule)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// Orange dot on the Settings picture while a folder can't be reached or written to
/// (Dec 3 2026; it sat on the Folders pill before that pill moved into Settings).
struct FolderAttentionDot: View {
    @State private var sources = FolderSources.shared

    var body: some View {
        if sources.needsAttention {
            // A "!" inside, so the sign doesn't rest on colour alone (HIG Accessibility ›
            // Convey information with more than color; HIG review row 13, Dec 15 2026).
            Circle()
                .fill(Color.orange)
                .frame(width: 12, height: 12)
                .overlay {
                    Text("!")
                        .font(.karst(size: 9, weight: .semibold))
                        .foregroundStyle(.black)
                }
                .offset(x: -1, y: 1)
                .allowsHitTesting(false)
                .accessibilityLabel("A folder needs attention")
        }
    }
}
