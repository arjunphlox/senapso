import SwiftUI
import FoundationModels
import SwiftData
import Combine
import ImageIO
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif


/// World point `p` shows at screen `p * k + (x, y)` (the canvas's convention).
struct TimeGridCamera: Equatable {
    var x: CGFloat = 0
    var y: CGFloat = 0
    var k: CGFloat = 1

    func toScreen(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * k + x, y: p.y * k + y) }
    func toScreen(_ r: CGRect) -> CGRect { CGRect(x: r.minX * k + x, y: r.minY * k + y, width: r.width * k, height: r.height * k) }
    func toWorld(_ p: CGPoint) -> CGPoint { CGPoint(x: (p.x - x) / k, y: (p.y - y) / k) }
    func toWorld(_ r: CGRect) -> CGRect { CGRect(x: (r.minX - x) / k, y: (r.minY - y) / k, width: r.width / k, height: r.height / k) }
    func centre(_ size: CGSize) -> CGPoint { toWorld(CGPoint(x: size.width / 2, y: size.height / 2)) }

    mutating func zoom(to nk: CGFloat, anchor: CGPoint) {
        let w = toWorld(anchor)
        k = nk
        x = anchor.x - w.x * nk
        y = anchor.y - w.y * nk
    }

    /// A usable camera: a scale above zero and every number finite. A Mac trackpad's pinch
    /// adds up its steps, so a fast pinch-in reports a magnification of 0 or below; that
    /// zoomed to 0, the next fly took log(0) and the canvas went blank for good (Dec 3 2026).
    var isValid: Bool { k > 0 && k.isFinite && x.isFinite && y.isFinite }

    static func centred(on p: CGPoint, k: CGFloat, size: CGSize) -> TimeGridCamera {
        TimeGridCamera(x: size.width / 2 - p.x * k, y: size.height / 2 - p.y * k, k: k)
    }
}

/// A fly-to or a momentum glide, worked out from the clock so every layer (cards,
/// brackets, frame) moves together inside one `TimelineView`.
struct TimeGridMotion {
    enum Kind {
        case fly(from: TimeGridCamera, to: TimeGridCamera)
        case glide(from: TimeGridCamera, velocity: CGVector)
    }
    static let friction: Double = 4.2
    let id = UUID()
    let kind: Kind
    let start: Date
    let duration: Double
}

struct TimeGridView: View {
    let items: [Item]
    /// Slugs that pass search + filters; nil = everything.
    let matches: Set<String>?
    let libraryCount: Int
    /// Window safe area at the top (iPhone status bar).
    var topInset: CGFloat = 0
    /// Width of the window buttons that sit on the frame line, top left (0 = none).
    var windowButtons: CGFloat = 0
    /// The old grid's column count at this window width: the cards' title and
    /// pill sizes follow it, so they match the grid card exactly.
    var gridColumns: Int = 6
    /// Room the bottom bar takes.
    var bottomReserve: CGFloat = 64
    /// Details for a save (the side panel on Mac/iPad, the detail screen on iPhone).
    var onOpen: (Item) -> Void
    /// The full view opened (a save) or closed (nil): the bottom bar swaps search for its actions.
    var onFullView: (Item?) -> Void = { _ in }
    /// Set by the bottom bar's buttons: step to an older (-1) or newer (+1) save, or 0 to go back.
    var fullStep: TimeGridStep? = nil
    /// The save the details panel shows, if it's open: it follows the full view's steps.
    var detailsSlug: String? = nil
    /// Free arrangement (the old Constellation): the canvas on this same stage.
    var constellation = false
    /// Kind arrangement: a box per kind, side by side, newest first (Dec 1 2026).
    var kindArrange = false
    /// A saved view is shown: only these saves (nil = all of them).
    var showSlugs: Set<String>? = nil
    /// iPhone full view: the details sit under the picture in their own rounded box.
    var inlineDetails = false
    /// Filters picked in the tag strip above search (tags, and Needs review): shown as
    /// chips after the pills, each removable (web `.active-filter-pill` in `#tg-top`).
    var filterChips: [String] = []
    var onRemoveFilter: (String) -> Void = { _ in }

    static let col = TimeGridLayout.column
    #if DEBUG
    static let shotSlow: Double = UserDefaults.standard.integer(forKey: "screenshotCalendarFull") == 2 ? 6 : 1
    #else
    static let shotSlow: Double = 1
    #endif
    static let inset: CGFloat = 12   // 12 on every side (Arjun, Dec 3 2026; was 20)
    static let radius: CGFloat = 14
    /// Mac: the frame sits 24 in on the sides, the top and above the bar (top line through the window buttons'
    /// centre, where macOS puts them in a short title bar) with a 12 smooth corner,
    /// and its top-left corner opens around the buttons and the pill. Elsewhere the
    /// prototype's 16 / 14 with the corner drawn.
    #if os(macOS)
    private let inset = SenapsoLayout.calendarFrameInset
    private let frameTop = SenapsoLayout.calendarFrameTop
    private let radius = SenapsoLayout.calendarFrameRadius
    private var openCorner: Bool { windowButtons > 0 }
    #else
    private let inset = Self.inset
    private let frameTop = Self.inset
    private let radius = Self.radius
    private let openCorner = false
    #endif
    /// A column narrower than this on screen: paint small pictures instead of cards.
    static let paintColumn: CGFloat = 36
    /// More cards than this in view: paint.
    static let cardCap = 160
    static let taglines = ["Explore", "Stellate", "Connect the dots", "Think in constellations",
                           "See the pattern, not the pile", "Collect to connect", "Saved, not forgotten"]

    @Environment(\.appTheme) private var theme
    @Environment(\.modelContext) private var context
    @Environment(LibraryWindow.self) private var libraryWindow: LibraryWindow?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale

    @State private var year = TimeGridDates.homeWeek().year
    @State private var layout = TimeGridLayout()
    @State private var layoutKey = ""
    @State private var layoutSize: CGSize = .zero
    @State private var colors: [Int: Color] = [:]
    /// `items[i].id`, read once per layout: SwiftData getters are too slow to call per frame.
    @State private var ids: [UUID] = []
    @State private var cam = TimeGridCamera()
    @State private var motion: TimeGridMotion?
    @State private var filled = true
    @State private var placed = false
    @State private var size: CGSize = .zero
    @State private var panStart: TimeGridCamera?
    @State private var pinchStart: TimeGridCamera?
    /// Past an edge or a zoom limit right now (one haptic tap per push, Feel.swift).
    @State private var pastLimit = false
    #if os(macOS)
    /// A trackpad scroll's own camera, before the edges stretch it.
    @State private var scrollRaw: TimeGridCamera?
    /// The canvas sprang back from an edge: the trackpad's coasting is ignored until the next scroll.
    @State private var coastBlocked = false
    #endif
    @State private var settleToken = 0
    @State private var labelMain = ""
    @State private var labelSub = ""
    @State private var lastLabelAt = Date.distantPast
    @State private var coverNext = false
    @State private var months: [TimeGridMonth] = []
    /// Every save's slug, id and date (whole library, read in the background).
    @State private var saves: [TimeGridSave] = []
    /// Slugs of the saves the library on show holds (the Mac: only those in added folders).
    @State private var shownSlugSet: Set<String> = []
    /// A saved view was just picked: open on a year that holds its saves (web `pickYear`).
    @State private var viewYearDue = true
    @State private var tagIndex = 0
    @State private var thumbs = TimeGridThumbs()
    @State private var covers = TimeGridCovers()
    @State private var matchVersion = 0
    @State private var glowSlug: String?
    @State private var pendingSlug: String?
    /// The full view: the card (index into layout.cards) that fills the frame.
    @State private var full: Int?
    @State private var exportDoc: CanvasPackageDocument?
    @State private var exporting = false
    @State private var exportName = "senapso"
    /// Full view (Arjun, Dec 2 2026): zoom in from the detail view and what's open fits the
    /// whole window, every bar hidden; zoom and pan freely. Zooming out past the fit pulls
    /// back with friction; let go past the line (75% of the fit) for the detail view again.
    @State private var fullScreen = false
    /// Still zooming in from the detail view: no friction until the fit is reached.
    @State private var fullEntering = false
    /// Past the line out (a haptic tap marks it); letting go now leaves the full view.
    @State private var fullArmed = false
    /// The scale a trackpad zoom asks for in the full view (before friction).
    @State private var fullRaw: CGFloat?
    /// Where the last full-view zoom held still, for its spring back past 8×.
    @State private var fullAnchor: CGPoint?
    /// A pinch out of the detail view (Arjun, Dec 3 2026): the scale the fingers ask for
    /// (1 = the detail view). It stretches with friction and springs back; past the line
    /// (`detailExit`, a tap marks it) letting go goes out to the canvas.
    @State private var detailOut: CGFloat?
    @State private var detailArmed = false
    /// A swipe in the detail view (Arjun, Dec 3 2026): how far the finger has moved. The
    /// save follows with friction; past the line (a tap) letting go opens the save beside
    /// it that way, otherwise it springs back.
    @State private var swipe: CGSize?
    @State private var swipeArmed = false
    /// The picture the detail view shows when it isn't the cover (picked in the Details panel's pictures).
    private var fullImageID: PersistentIdentifier? { DetailViewState.shared.id }
    // Constellation (TimeGridConstellation.swift): the calendar's layout kept while the
    // canvas shows, the save being dragged, the one under the pointer, the drop-to-group box.
    @State private var calLayout = TimeGridLayout()
    @State private var slugIndex: [String: Int] = [:]
    @State private var conDrag: (i: Int, origin: CGPoint)?
    @State private var hoverCard: Int?
    @State private var conSuggest: ConSuggest?
    @State private var conFeatures = ConFeatures()
    @State private var savePrompt = false
    /// The copies list (look-alikes, Dec 6 2026).
    @State private var saveName = ""
    @State private var renameGroup: String?
    /// Group sum-ups (on-device model): groups being summed up, and the name it suggested.
    @State private var summing: Set<String> = []
    /// Sum up this view (Dec 6 2026): the view whose sum-up shows under the top bar, All's
    /// sum-up for this run (a saved view's is kept in its file), and one running now.
    @State private var sumUpFor: String?
    @State private var allSumUp: String?
    @State private var sumUpBusy = false
    @State private var suggestedNames: [String: String] = [:]
    @State private var renameText = ""
    @State private var groupDrag: (id: String, from: [String: CGPoint])?
    @State private var newestSeen: UUID?
    /// "Not related" on a group's + Maybe, by group id.
    @State private var conNo: [String: Set<String>] = [:]
    #if DEBUG
    @State private var conShotToken = 0
    #endif
    /// `-gridBench`: the scripted zoom that times the calendar's pictures (`gridBench`).
    @State private var benchStep = 0
    #if DEBUG
    @State private var shotFull = UserDefaults.standard.integer(forKey: "screenshotCalendarFull") > 0
    #endif
    @FocusState private var focused: Bool

    private var homeYear: Int { TimeGridDates.homeWeek().year }

    // MARK: - Frame

    /// The box saves fill (no line drawn since Nov 30). The detail view starts below the
    /// top toolbar, one inset under it, as its bottom sits one inset above the bar.
    /// The Senapso card's fill uses the same box as a save's detail view (Arjun, Nov 30).
    private func frameRect(_ s: CGSize) -> CGRect { full != nil || filled ? detailRect(s) : calendarRect(s) }
    private func calendarRect(_ s: CGSize) -> CGRect {
        CGRect(x: inset, y: toolbarTop, width: max(0, s.width - 2 * inset), height: max(0, s.height - bottomReserve - toolbarTop))
    }
    private func detailRect(_ s: CGSize) -> CGRect {
        let t = toolbarTop + barHeight + inset
        var h = max(0, s.height - bottomReserve - t)
        if full != nil && inlineDetails { h = max(160, (h * 0.42).rounded()) }   // the details take the rest
        return CGRect(x: inset, y: t, width: max(0, s.width - 2 * inset), height: h)
    }
    /// The top toolbar (window buttons, pills, back, older / newer): its top edge.
    private var toolbarTop: CGFloat { max(frameTop, topInset + 8) }
    /// The one pill height (36 on every device).
    private var barHeight: CGFloat { SenapsoLayout.pillHeight }
    /// iPhone: its bar uses the phone symbol size and padding.
    private var isPhone: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone
        #else
        false
        #endif
    }

    /// The full view's picture: the cover, or the one picked in the strip (its own shape).
    private var fullShownImage: ItemImage? {
        guard let id = fullImageID, let item = fullItem else { return nil }
        return (item.images ?? []).first { $0.persistentModelID == id }
    }
    private func fullRect(_ i: Int) -> CGRect {
        let r = layout.cards[i].rect
        guard i == full, let img = fullShownImage, let w = img.width, let h = img.height, w > 0, h > 0 else { return r }
        return CGRect(x: r.minX, y: r.minY, width: r.width, height: (r.width * CGFloat(h) / CGFloat(w)).rounded())
    }

    /// The window buttons (if any) start one inset from the left, then the time pill after them.
    private var gapStart: CGFloat { inset }
    private var pillX: CGFloat { gapStart + (windowButtons > 0 ? windowButtons + pillGap : 0) }
    #if os(macOS)
    private let pillGap = SenapsoLayout.calendarPillGap
    #else
    private let pillGap: CGFloat = 12
    #endif

    private func minK(_ s: CGSize) -> CGFloat {
        let b = layout.bounds.width
        guard b > 0 else { return 0.05 }
        // one row per year (Dec 1 2026): zooming all the way out fits the whole row, but
        // columns never get thinner than 6pt, so saves stay visible (Dec 3 2026: at 1.5pt
        // a far zoom-out left the canvas looking empty)
        let fit = s.width * 0.94 / b
        return max(Self.minColumn / Self.col, min((s.width < 600 ? 56 : 80) / Self.col, fit))
    }

    /// The thinnest a column gets when zoomed all the way out.
    private static let minColumn: CGFloat = 6

    private func maxK(_ s: CGSize) -> CGFloat { s.width / Self.col * 1.05 }

    private func outK(_ r: CGRect, _ s: CGSize) -> CGFloat {
        s.width < 600 ? 0.3 * s.width / r.width : 0.3 * s.height / r.height
    }

    /// The whole row at the far zoom: where a broken camera goes back to.
    private func homeCamera() -> TimeGridCamera {
        .centred(on: CGPoint(x: layout.bounds.midX, y: layout.bounds.midY), k: minK(size), size: size)
    }

    /// Draws a broken camera as the home camera, and puts the stored one right after the frame.
    private func sane(_ c: TimeGridCamera) -> TimeGridCamera {
        guard !c.isValid, size.width > 0 else { return c }
        Task { @MainActor in if !cam.isValid { motion = nil; cam = homeCamera() } }
        return homeCamera()
    }

    private func clamped(_ c: TimeGridCamera) -> TimeGridCamera {
        let b = layout.bounds
        guard b.width > 0, size.width > 0 else { return c }
        var c = c
        let ctr = c.centre(size)
        let cx = min(max(ctr.x, b.minX), b.maxX), cy = min(max(ctr.y, b.minY), b.maxY)
        c.x = size.width / 2 - cx * c.k
        c.y = size.height / 2 - cy * c.k
        return c
    }

    /// `clamped`, but while a finger still pulls, the canvas stretches past its edges
    /// instead of stopping dead (Feel.rubber), with one tap as it crosses.
    private func stretched(_ c: TimeGridCamera, zoomPast: Bool = false) -> TimeGridCamera {
        let b = layout.bounds
        guard b.width > 0, size.width > 0 else { return c }
        var c = c
        let ctr = c.centre(size)
        let cx = Feel.rubber(ctr.x, lo: b.minX, hi: b.maxX, span: size.width / c.k)
        let cy = Feel.rubber(ctr.y, lo: b.minY, hi: b.maxY, span: size.height / c.k)
        c.x = size.width / 2 - cx * c.k
        c.y = size.height / 2 - cy * c.k
        feelLimit(zoomPast || cx != ctr.x || cy != ctr.y)
        return c
    }

    private func feelLimit(_ past: Bool) {
        if past && !pastLimit { Feel.tap(.edge) }
        if past != pastLimit { pastLimit = past }
    }

    /// After a stretch: spring back inside the edges and zoom limits. False when nothing was past.
    @discardableResult
    private func springBack(anchor: CGPoint? = nil) -> Bool {
        pastLimit = false
        if !cam.isValid { cam = homeCamera(); return true }
        var t = cam
        let k = min(maxK(size), max(minK(size), cam.k))
        if k != cam.k { t.zoom(to: k, anchor: anchor ?? CGPoint(x: size.width / 2, y: size.height / 2)) }
        t = clamped(t)
        guard abs(t.x - cam.x) > 0.5 || abs(t.y - cam.y) > 0.5 || abs(t.k - cam.k) > 0.0001 else { return false }
        fly(to: t, duration: Feel.springBack)
        return true
    }

    // MARK: - Full view (a save fills the inside of the frame; web fillItem)

    /// The Senapso card and every save open the same way (Arjun, Dec 2 2026): the whole
    /// picture (or the card) fits the detail view's box, its own shape, no box around it.
    private var openRect: CGRect? {
        if let i = full, i < layout.cards.count { return fullRect(i) }
        return filled && layout.hasSenapso ? layout.headerRect : nil
    }

    private func fitCamera(_ r: CGRect, in box: CGRect) -> TimeGridCamera {
        let k = min(box.width / max(1, r.width), box.height / max(1, r.height))
        return TimeGridCamera(x: box.midX - r.midX * k, y: box.midY - r.midY * k, k: k)
    }

    /// The detail view: what's open fits the box between the toolbar and the bottom bar.
    private func detailCamera() -> TimeGridCamera {
        guard let r = openRect else { return cam }
        return fitCamera(r, in: detailRect(size))
    }

    /// The full view at rest: what's open fits the whole window.
    private func fullScreenCamera() -> TimeGridCamera {
        guard let r = openRect else { return cam }
        return fitCamera(r, in: CGRect(origin: .zero, size: size))
    }

    private func openCamera() -> TimeGridCamera { fullScreen ? fullScreenCamera() : detailCamera() }

    /// Full view: the picture stays in the window, centred while it's smaller than it.
    private func clampedFullScreen(_ c: TimeGridCamera) -> TimeGridCamera {
        guard let r = openRect else { return c }
        var c = c
        let w = r.width * c.k, h = r.height * c.k
        c.x = w <= size.width ? (size.width - w) / 2 - r.minX * c.k : min(-r.minX * c.k, max(size.width - r.maxX * c.k, c.x))
        c.y = h <= size.height ? (size.height - h) / 2 - r.minY * c.k : min(-r.minY * c.k, max(size.height - r.maxY * c.k, c.y))
        return c
    }

    /// `clampedFullScreen`, but while a finger still pulls, the picture stretches past its
    /// edges (Feel.rubber) instead of stopping dead, with one tap as it crosses (`tap`).
    private func stretchedFullScreen(_ raw: TimeGridCamera, tap: Bool = true) -> TimeGridCamera {
        let c = clampedFullScreen(raw)
        let dx = raw.x - c.x, dy = raw.y - c.y
        if tap { feelLimit(abs(dx) > 0.5 || abs(dy) > 0.5) }
        return TimeGridCamera(x: c.x + Feel.rubber(dx, span: size.width),
                              y: c.y + Feel.rubber(dy, span: size.height), k: raw.k)
    }

    /// After a stretch in the full view: back inside the edges and 8×. False when nothing was past.
    @discardableResult
    private func fullSpringBack() -> Bool {
        pastLimit = false
        let f = fullScreenCamera().k
        var t = cam
        if cam.k > f * Self.fullMax { t.zoom(to: f * Self.fullMax, anchor: fullAnchor ?? CGPoint(x: size.width / 2, y: size.height / 2)) }
        t = clampedFullScreen(t)
        guard abs(t.x - cam.x) > 0.5 || abs(t.y - cam.y) > 0.5 || abs(t.k - cam.k) > 0.0001 else { return false }
        fly(to: t, duration: Feel.springBack)
        return true
    }

    private static let fullMax: CGFloat = 8, fullExit: CGFloat = 0.75

    private func setFullScreen(_ on: Bool) {
        fullScreen = on; fullEntering = false; fullArmed = false; fullRaw = nil; fullAnchor = nil; pastLimit = false; detailOut = nil; detailArmed = false; swipe = nil; swipeArmed = false
        DetailViewState.shared.fullView = on
        if !on, full != nil { DetailViewState.shared.poke() }
    }

    private func enterFullScreen() {
        guard openRect != nil, !fullScreen else { return }
        setFullScreen(true)
        fly(to: fullScreenCamera(), duration: 0.42)
    }

    private func exitFullScreen() {
        guard fullScreen else { return }
        setFullScreen(false)
        fly(to: detailCamera(), duration: 0.42)
    }

    /// A zoom in the full view: raw is the scale the fingers ask for. Under the fit it
    /// moves less and less (friction), with no wall at the bottom; past the line out, a
    /// haptic tap. Past 8× it stretches (a tap as it crosses) and springs back on release.
    private func fullZoom(raw: CGFloat, anchor: CGPoint) {
        let f = fullScreenCamera().k, hi = f * Self.fullMax
        fullAnchor = anchor
        var k: CGFloat
        if fullEntering {
            if raw >= f { fullEntering = false }
            k = max(detailCamera().k, min(hi, raw))
        } else if raw >= f {
            k = Feel.rubberScale(raw, lo: f, hi: hi)
            feelLimit(raw > hi)
        } else {
            var s = pow(raw / f, 0.35)
            if s < 0.6 { s = 0.6 * exp(Feel.rubber(log(s / 0.6), span: 0.3)) }   // soft, never a wall
            k = f * s
            let armed = raw / f < Self.fullExit
            if armed != fullArmed { fullArmed = armed; if armed { Feel.tap(.edge) } }
        }
        var c = cam
        c.zoom(to: k, anchor: anchor)
        // the picture may drift a little past its edges under the fingers; it settles on release
        cam = stretchedFullScreen(c, tap: false)
    }

    /// Fingers off: out to the detail view, or back to the fit.
    private func endFullZoom() {
        guard fullScreen else { return }
        let armed = fullArmed, f = fullScreenCamera().k
        fullArmed = false; fullRaw = nil
        if fullEntering {
            fullEntering = false
            if cam.k <= detailCamera().k * 1.02 { exitFullScreen() } else { fly(to: fullScreenCamera(), duration: 0.36) }
            return
        }
        if armed { exitFullScreen(); return }
        if cam.k < f { pastLimit = false; fly(to: fullScreenCamera(), duration: 0.32); return }
        fullSpringBack()
    }

    private var fullItem: Item? {
        guard let i = full, i < layout.cards.count, layout.cards[i].index < items.count else { return nil }
        return items[layout.cards[i].index]
    }

    /// The save a held drag takes out as a file (Mac): the open picture, or the card under
    /// the pointer. Ghosts and plain cards (no item) stay put.
    private func dragOutItem(at p: CGPoint) -> Item? {
        let c = currentCam(at: .now)
        if let i = full {
            // an open PDF or video takes its own drags (select text, scrub)
            if fileRect?.contains(p) == true { return nil }
            return c.toScreen(fullRect(i)).contains(p) ? fullItem : nil
        }
        guard !filled, conDrag == nil, let i = layout.card(at: c.toWorld(p)), i < layout.cards.count,
              !layout.ghosts.contains(i), layout.cards[i].index < items.count else { return nil }
        let item = items[layout.cards[i].index]
        return item.modelContext != nil ? item : nil
    }

    /// The card the space bar opens: the one under the pointer, else the only selected card.
    private func peekCard() -> Int? {
        if let h = hoverCard, h < layout.cards.count, !layout.ghosts.contains(h) { return h }
        let picked = GridSelection.shared.ids
        guard picked.count == 1, let id = picked.first else { return nil }
        return layout.cards.indices.first { j in
            !layout.ghosts.contains(j) && layout.cards[j].index < items.count && items[layout.cards[j].index].id == id
        }
    }

    private func openFull(_ i: Int, animated: Bool = true) {
        guard i < layout.cards.count, layout.cards[i].index < items.count else { return }
        filled = false
        let first = full == nil
        if first && fullScreen { setFullScreen(false) }   // opening a save starts in its detail view
        if full != i { DetailViewState.shared.id = nil }
        full = i
        DetailViewState.shared.slug = items[layout.cards[i].index].slug
        DetailViewState.shared.startIdle()
        onFullView(items[layout.cards[i].index])
        let target = openCamera()   // older / newer in the full view stay full
        // the open details panel follows the save
        if !first, let d = detailsSlug, d != items[layout.cards[i].index].slug { onOpen(items[layout.cards[i].index]) }
        if animated && first { fly(to: target, duration: 0.64 * Self.shotSlow) } else { interrupt(); cam = target }
        labelMain = ""
    }

    /// Back to the calendar, the camera where it is.
    private func leaveFull() {
        guard full != nil else { return }
        if let item = fullItem, detailsSlug == item.slug { onOpen(item) }   // closes its details panel
        full = nil; setFullScreen(false)
        DetailViewState.shared.slug = nil; DetailViewState.shared.id = nil
        DetailViewState.shared.stopIdle()
        onFullView(nil)
        updateLabel(force: true)
    }

    private func closeFull() {
        guard let i = full, i < layout.cards.count else { leaveFull(); return }
        let r = layout.cards[i].rect
        let slug = layout.cards[i].index < items.count ? items[layout.cards[i].index].slug : nil
        leaveFull()
        fly(to: clamped(.centred(on: CGPoint(x: r.midX, y: r.midY), k: outK(r, size), size: size)), duration: 0.64) {
            glowSlug = slug
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(700))
                if glowSlug == slug { glowSlug = nil }
            }
        }
    }

    /// Newest first, only saves that pass search + filters.
    private var fullOrder: [Int] {
        layout.cards.indices
            .filter { i in
                let idx = layout.cards[i].index
                return idx < items.count && (matches.map { $0.contains(items[idx].slug) } ?? true)
            }
            .sorted { layout.cards[$0].date > layout.cards[$1].date }
    }

    private func stepFull(_ d: Int) {
        guard let i = full else { return }
        let ord = fullOrder
        guard let k = ord.firstIndex(of: i) else { return }
        let j = k - d
        guard j >= 0, j < ord.count else { return }
        openFull(ord[j], animated: false)
    }

    private var sameDay: [Int] {
        guard let i = full, i < layout.cards.count else { return [] }
        if layout.isConstellation {   // Near it on this canvas
            let c = layout.cards[i].rect
            let others = layout.cards.indices.filter { $0 != i && !layout.ghosts.contains($0) }
                .sorted { hypot(layout.cards[$0].rect.minX - c.minX, layout.cards[$0].rect.minY - c.minY) < hypot(layout.cards[$1].rect.minX - c.minX, layout.cards[$1].rect.minY - c.minY) }
            return [i] + others.prefix(10)
        }
        let cal = Calendar.current, day = layout.cards[i].date
        return fullOrder.filter { cal.isDate(layout.cards[$0].date, inSameDayAs: day) }
    }

    private static func shortTitle(_ t: String) -> String {
        var t = t
        for sep in [" | ", " • ", " · ", " – ", " — "] { if let r = t.range(of: sep) { t = String(t[..<r.lowerBound]) } }
        t = t.trimmingCharacters(in: .whitespaces)
        return t.count > 44 ? String(t.prefix(42)).replacingOccurrences(of: "\\s+\\S*$", with: "", options: .regularExpression) + "…" : t
    }

    private static func fullDate(_ d: Date) -> String {
        let cal = Calendar.current
        let m = TimeGridDates.months[cal.component(.month, from: d) - 1]
        let y = cal.component(.year, from: d)
        return "\(cal.component(.day, from: d)) \(m)" + (y != cal.component(.year, from: .now) ? " \(y)" : "")
    }

    /// The detail view pill (Arjun, Dec 2 2026): a shorter title, about 24 letters (web `pillTitle`).
    private static func pillTitle(_ t: String) -> String {
        let t = shortTitle(t)
        guard t.count > 24 else { return t }
        return String(t.prefix(23)).replacingOccurrences(of: "\\s+\\S*$", with: "", options: .regularExpression)
            .replacingOccurrences(of: "[\\s,.;:–—-]+$", with: "", options: .regularExpression) + "…"
    }

    /// …and a shorter date: "2 Dec", or "2 Dec ’24" for another year (web `pillDate`).
    private static func pillDate(_ d: Date) -> String {
        let cal = Calendar.current
        let m = TimeGridDates.months3[cal.component(.month, from: d) - 1]
        let y = cal.component(.year, from: d)
        return "\(cal.component(.day, from: d)) \(m)" + (y != cal.component(.year, from: .now) ? " ’\(String(y).suffix(2))" : "")
    }

    private static func clock(_ d: Date) -> String {
        let c = Calendar.current.dateComponents([.hour, .minute], from: d)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }

    /// The filled save, drawn as the grid card (its pill, badges and right-click menu),
    /// at its screen size over the calendar.
    @ViewBuilder
    private func fullLayer(_ c: TimeGridCamera) -> some View {
        if let i = full, i < layout.cards.count, let item = fullItem {
            let r = c.toScreen(fullRect(i))
            ItemCardView(item: item, resolvedColumns: gridColumns, columnWidth: r.width, coverDrawWidth: r.width,
                         fullView: true, shownImage: fullShownImage,
                         gridFallback: covers.slot(item.id).image, onOpen: nil)
                .frame(width: r.width, height: r.height, alignment: .top)
                // no box around the picture: its own 12-pt corners, square in the full view
                .clipShape(RoundedRectangle(cornerRadius: fullScreen ? 0 : radius, style: .continuous))
                .offset(x: r.minX, y: r.minY)
        }
    }

    /// A pill in the top toolbar: liquid glass like the bottom bar's, its height.
    private func glassPill<V: View>(_ v: V, accent: Bool = false) -> some View {
        v.font(.karst(size: SenapsoLayout.pillFontSize))
            .lineLimit(1)
            .foregroundStyle(accent ? theme.accentContrast : theme.textPrimary)
            .padding(.horizontal, SenapsoLayout.pillPadding)
            .frame(height: barHeight)
            .background(Capsule().fill(accent ? theme.accentColor : theme.surfaceRaised.opacity(SenapsoLayout.controlBarGlassFillOpacity)))
            .overlay(Capsule().stroke(accent ? .clear : theme.border, lineWidth: 1))
            .glassEffect(.regular.interactive(), in: .capsule)
            .contentShape(Capsule())
    }

    private func roundGlass(_ icon: String, _ help: String, _ act: @escaping () -> Void) -> some View {
        SenapsoGlassIconButton(systemName: icon, style: .controlBar, controlBarDiameter: barHeight,
                              controlBarSymbolSize: SenapsoLayout.controlBarSymbolSize(compactPhone: isPhone),
                              label: help, action: act)
    }

    /// The detail view's toolbar: back and the pill at the left, older / newer at the top right.
    private func fullPill(_ f: CGRect) -> some View {
        let item = fullItem
        let title = Self.pillTitle(item.map { $0.title.isEmpty ? $0.displayLink : $0.title } ?? "")
        let date = full.flatMap { $0 < layout.cards.count ? Self.pillDate(layout.cards[$0].date) : nil } ?? ""
        let nav: CGFloat = 2 * barHeight + 8
        return ZStack(alignment: .topLeading) {
            HStack(spacing: 8) {
                roundGlass("chevron.left", "Back (Esc)") { closeFull() }
                Menu {
                    Section(layout.isConstellation ? "Near it on this canvas" : "Saved the same day") {
                        ForEach(sameDay, id: \.self) { j in
                            let idx = layout.cards[j].index
                            Button("\(Self.shortTitle(items[idx].title.isEmpty ? items[idx].displayLink : items[idx].title)) · \(j == full ? "open" : Self.clock(layout.cards[j].date))") { if j != full { openFull(j, animated: false) } }
                        }
                    }
                } label: {
                    glassPill(HStack(spacing: 6) {
                        Text(title)
                        if !date.isEmpty { Text("· \(date)").opacity(0.6) }
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).opacity(0.7)
                    })
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: max(0, size.width - pillX - inset - nav - 16), alignment: .leading)
            .offset(x: pillX, y: toolbarTop)
            HStack(spacing: 8) {
                roundGlass("chevron.left", "Older (←)") { stepFull(-1) }
                roundGlass("chevron.right", "Newer (→)") { stepFull(1) }
            }
            .offset(x: size.width - inset - nav, y: toolbarTop)
        }
    }

    // MARK: - Export (top right)

    /// Export, top right of the toolbar: a Package (Markdown, JSON, images) of what the
    /// canvas shows now, in its arrangement, after search and filters (web `#tg-exp`).
    private var exportButton: some View {
        roundGlass("square.and.arrow.up", "Export") { exportPackage() }
            .offset(x: size.width - inset - barHeight, y: toolbarTop)
    }

    private func exportPackage() {
        var bySlug: [String: Item] = [:], rects: [String: CGRect] = [:], doc = CanvasDoc()
        for (i, c) in layout.cards.enumerated() where !layout.ghosts.contains(i) && c.index < items.count {
            let item = items[c.index]
            if let matches, !matches.contains(item.slug) { continue }
            guard bySlug[item.slug] == nil else { continue }
            bySlug[item.slug] = item
            rects[item.slug] = c.rect
            doc.cards.append(.init(slug: item.slug, x: Double(c.rect.minX), y: Double(c.rect.minY)))
        }
        guard !doc.cards.isEmpty else { CanvasStore.shared.notice = "Nothing on the canvas to export yet"; return }
        // Free: your groups. Kind: one box per kind. Time: one per month.
        var families: [CanvasFamily] = []
        let inside = { (x0: CGFloat, x1: CGFloat, y0: CGFloat, y1: CGFloat) in
            rects.filter { $0.value.minX >= x0 && $0.value.minX < x1 && $0.value.minY >= y0 - 1 && $0.value.minY <= y1 }.map(\.key).sorted()
        }
        if layout.isConstellation {
            for g in CanvasStore.shared.con?.groups ?? [] {
                let s = g.slugs.filter { rects[$0] != nil }
                if s.count >= 2 { families.append(CanvasFamily(id: g.id, name: g.name, groupID: g.id, slugs: s, pills: [g.name])) }
            }
        } else if layout.isKind {
            for b in layout.bands {
                let s = inside(b.x0, b.x1 + 1, -.infinity, .infinity)
                if !s.isEmpty { families.append(CanvasFamily(id: b.name, name: b.name, slugs: s, pills: [b.name])) }
            }
        } else {
            for g in layout.groups where g.kind == .month {
                let s = inside(g.x, g.x + g.width, g.top, g.bottom)
                if !s.isEmpty { families.append(CanvasFamily(id: g.text, name: g.text, slugs: s, pills: [g.text])) }
            }
        }
        doc.groups = families.filter { $0.groupID != nil }.map { .init(id: $0.id, name: $0.name ?? "Group", slugs: $0.slugs) }
        let arrange = layout.isConstellation ? "Free" : layout.isKind ? "Kind" : "Time"
        doc.name = "\(showSlugs == nil ? "Senapso" : CanvasStore.shared.showName) · \(arrange)"
        do {
            let data = try CanvasPackageExporter.makeZip(doc: doc, items: bySlug, rects: rects, families: families)
            exportDoc = CanvasPackageDocument(data: data)
            exportName = CanvasPackageExporter.slugName(doc.name) + ".zip"
            exporting = true
        } catch {
            CanvasStore.shared.notice = "Export failed: \(error.localizedDescription)"
        }
    }

    // MARK: - Body

    // Constellation's and the full view's hooks wrap the body (conChrome): a function on
    // this view, so their @State reads stay live (a separate ViewModifier would read defaults).
    var body: some View { conChrome(baseBody) }

    private var baseBody: some View {
        GeometryReader { geo in
            TimelineView(.animation(minimumInterval: nil, paused: motion == nil)) { tl in
                stage(cam: sane(currentCam(at: tl.date)), size: geo.size)
            }
            .onAppear { size = geo.size; relayout(); LaunchClock.mark("canvas_items_\(items.count)"); LaunchClock.mark("canvas") }
            .onChange(of: geo.size) { _, s in size = s; relayout() }
        }
        .onChange(of: items.count) { _, _ in relayout() }
        .onChange(of: items.first?.id) { _, _ in relayout() }
        // A saved date can change without the count or the newest save changing; a
        // save re-checks the dates (relayout skips when nothing moved). Not in body:
        // folding 10k dates on every body pass slowed panning (10k check p95 63 ms).
        .onReceive(NotificationCenter.default.publisher(for: ModelContext.didSave).debounce(for: .milliseconds(300), scheduler: RunLoop.main)) { _ in relayout() }
        .onChange(of: matches) { _, _ in
            matchVersion &+= 1; if constellation { layout = conLayout() }; updateLabel(force: true)
            if LookAlikeFilter.shared.jump, let m = matches, !m.isEmpty { LookAlikeFilter.shared.jump = false; toNewestMatch(m) }
        }
        .onChange(of: fullStep) { _, st in
            guard let st else { return }
            if st.delta == 0 { closeFull() } else { stepFull(st.delta) }
        }
        .task(id: items.count) { await refreshMonths() }
        #if DEBUG
        .onAppear { installScaleCheck() }
        #endif
        .task { await rotateTaglines() }
        .onAppear { if ProcessInfo.processInfo.arguments.contains("-screenshotCopies") { LookAlikeFilter.shared.toggleCopies(context.container) } }
        #if os(macOS)
        .focusedSceneValue(\.canvasMenu, menuActions)
        #endif
        .fileExporter(isPresented: $exporting, document: exportDoc, contentType: .zip,
                      defaultFilename: exportName) { result in
            if case .failure(let e) = result { CanvasStore.shared.notice = "Export failed: \(e.localizedDescription)" }
            exportDoc = nil
        }
        #if DEBUG
        .task { await conScreenshotState() }
        .onChange(of: conShotToken) { _, _ in conShot() }
        #endif
    }

    @ViewBuilder
    private func stage(cam c: TimeGridCamera, size s: CGSize) -> some View {
        let f = frameRect(s)
        let view = c.toWorld(CGRect(origin: .zero, size: s).insetBy(dx: -200, dy: -200))
        let inView = layout.cards(in: view)
        let open = filled || full != nil   // something is open: everything else fades out
        let painting = !open && (c.k * Self.col < Self.paintColumn || inView.count > Self.cardCap)
        let _ = thumbs.version
        let _ = covers.version
        let _ = covers.tick(painting: painting)
        let _ = painting ? (c.k * Self.col >= 10 ? requestThumbs(inView) : ()) : requestCovers(inView, c, s)
        ZStack(alignment: .topLeading) {
            // One full-screen canvas (each one costs a screen-size surface): world,
            // brackets and the Senapso title; the frame is a plain shape over the cards.
            Canvas { ctx, _ in
                drawWorld(ctx, c, s, painting: painting, inView: open ? [] : inView)
                drawOverlay(ctx, c, s, f)
            }
            // Drawn on the GPU (Metal), not into a bitmap on the CPU: far out it draws
            // thousands of pictures every frame of a pan or pinch (Dec 6 2026).
            .drawingGroup()
            .allowsHitTesting(false)
            if !painting {
                cardsLayer(inView, c)
                    .opacity(open ? 0 : 1)
                    .allowsHitTesting(!open)
                    .animation(.easeOut(duration: 0.25), value: open)
            } else { a11yList(inView) }
            // Free's group tints and drag lines; in every arrangement, the hovered save's lines
            if full == nil && (layout.isConstellation || hoverCard != nil) {
                Canvas { ctx, _ in drawCon(ctx, c, s) }.allowsHitTesting(false)
            }
            if layout.isConstellation && full == nil { conGroupPills(c, f) }
            if full != nil { fullLayer(c) }

            // Folders and the view pill stay whenever no save is open, the Senapso card too
            // (web `#tg-top`): a launch into a saved view once filled the card and hid both.
            if full == nil { topBar(f) }
            if full == nil && !cover && sumUpFor == store.show { viewSumUpCard(f) }
            if !filled && full == nil { exportButton }
        }
        .frame(width: s.width, height: s.height, alignment: .topLeading)
        .clipped()
        // the detail view's toolbar, above its picture (hidden in the full view)
        .overlay(alignment: .topLeading) {
            if full != nil {
                let hide = DetailViewState.shared.chromeHidden || fullScreen
                fullPill(f)
                    .opacity(hide ? 0 : 1)
                    .allowsHitTesting(!hide)
                    .animation(.easeOut(duration: 0.2), value: fullScreen)
            }
        }
        // iPhone: the details under the picture, in their own rounded box (its pictures first)
        .overlay(alignment: .topLeading) {
            if full != nil, inlineDetails, !fullScreen, let item = fullItem {
                let top = f.maxY + 8
                ScrollView { CardSubcards(item: item).padding(12) }
                    .frame(width: f.width, height: max(0, s.height - bottomReserve - top - 4))
                    .background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(theme.surfaceRaised))
                    .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).stroke(theme.border, lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                    .offset(x: f.minX, y: top)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            if full != nil, case .active = phase { DetailViewState.shared.poke() }
            guard full == nil, conDrag == nil else { if hoverCard != nil { hoverCard = nil }; return }
            if case .active(let p) = phase { let i = layout.card(at: cam.toWorld(p)); if i != hoverCard { hoverCard = i } } else if hoverCard != nil { hoverCard = nil }
        }
        .gesture(panGesture)
        .simultaneousGesture(pinchGesture)
        #if os(iOS)
        // touch: a finger resting on a save shows its lines; moving or lifting it hides them
        .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { v in
            guard full == nil, conDrag == nil else { return }
            let still = hypot(v.translation.width, v.translation.height) < 6
            let i = still ? layout.card(at: cam.toWorld(v.startLocation)) : nil
            if i != hoverCard { hoverCard = i }
        }.onEnded { _ in if hoverCard != nil { hoverCard = nil } })
        #endif
        .simultaneousGesture(SpatialTapGesture(count: 2).onEnded { doubleTap(at: $0.location) })
        // touch: a tap brings the hidden detail-view chrome back
        .simultaneousGesture(SpatialTapGesture(count: 1).onEnded { _ in if full != nil { DetailViewState.shared.poke() } })
        #if os(macOS)
        .background { CanvasScrollMonitor(onScroll: { e, p in scroll(e, at: p) }, passes: { fileRect?.contains($0) == true }) }
        .background { CanvasDragOutMonitor { dragOutItem(at: $0) } }
        #endif
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(phases: .down) { key($0) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Your saves as a calendar: one column per day, weeks in rows")
        // PDFs and videos: the file itself over the detail view's box, outside the canvas's
        // gestures so its pages scroll and its player takes taps (web `showFileView`).
        .overlay(alignment: .topLeading) { fileLayer }
    }

    /// An open PDF or video: where its file shows (the detail view's box, or the window in the full view).
    private var fileRect: CGRect? {
        guard full != nil, let item = fullItem, Self.isFileItem(item) else { return nil }
        return fullScreen ? CGRect(origin: .zero, size: size) : detailRect(size)
    }

    static func isFileItem(_ item: Item) -> Bool {
        (item.kind == "pdf" || item.kind == "video") && FolderIngest.metaFile(item.metadataJSON) != nil
    }

    @ViewBuilder private var fileLayer: some View {
        if let r = fileRect, let item = fullItem {
            FileItemViewer(item: item)
                .id(item.id)
                .frame(width: r.width, height: r.height)
                .clipShape(RoundedRectangle(cornerRadius: fullScreen ? 0 : radius, style: .continuous))
                .offset(x: r.minX, y: r.minY)
                .transition(.opacity.animation(.easeOut(duration: 0.2).delay(0.3)))
        }
    }

    // MARK: - Cards

    private func zoomBucket(_ k: CGFloat) -> CGFloat {
        [0.5, 1, 2, 4, 8].first { $0 >= k } ?? 8
    }

    static func layoutZoom(_ k: CGFloat) -> CGFloat {
        guard k > 0 else { return 1 }
        return pow(1.04, (log(k) / log(1.04)).rounded())
    }

    /// Far out the cards paint into the canvas, so VoiceOver gets a list of the saves
    /// in view instead, oldest first (web `#tg-list`). Activating one opens its full view.
    private func a11yList(_ vis: [Int]) -> some View {
        let ids = vis.filter { layout.cards[$0].index < items.count }
            .sorted { layout.cards[$0].date < layout.cards[$1].date }.prefix(60)
        return Color.clear
            .allowsHitTesting(false)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Saves in view, oldest first")
            .accessibilityChildren {
                ForEach(Array(ids), id: \.self) { i in
                    let item = items[layout.cards[i].index]
                    Button(Self.shortTitle(item.title.isEmpty ? (item.domain ?? "Untitled") : item.title)
                           + ", " + Self.fullDate(layout.cards[i].date)) { openFull(i) }
                }
            }
    }

    private func cardsLayer(_ vis: [Int], _ c: TimeGridCamera) -> some View {
        let bucket = zoomBucket(c.k)
        let overlays = c.k * Self.col >= 120
        // Cards are laid out at (about) their screen size, so the old card's title,
        // URL pill and badges keep their normal size at any zoom. k0 moves in 4%
        // steps: a pan reuses the layer (Equatable token); a pinch re-lays it only
        // every few frames, and the leftover scale is never more than 2%.
        let k0 = Self.layoutZoom(c.k)
        var shown: [Int] = []
        var placed: [TimeGridPlaced] = []
        var spots = 0
        for i in vis {
            let card = layout.cards[i]
            guard card.index < items.count else { continue }
            let item = items[card.index]
            // Every card in view is placed at once, with its title, pill and badges; its
            // picture fills in when `TimeGridCovers` has it (the card shows its colour until then).
            guard let id = itemID(card.index) else { continue }
            shown.append(i)
            let r = card.rect
            if layout.isConstellation { spots = spots &* 31 &+ Int(r.minX) &* 7 &+ Int(r.minY) &+ (layout.ghosts.contains(i) ? 1 : 0) }
            placed.append(TimeGridPlaced(item: item, rect: CGRect(x: r.minX * k0, y: r.minY * k0, width: r.width * k0, height: r.height * k0),
                                         miss: matches.map { !$0.contains(item.slug) } ?? false,
                                         glow: glowSlug == item.slug, ghost: layout.ghosts.contains(i),
                                         slot: covers.slot(id), color: colors[card.index] ?? theme.border))
        }
        return TimeGridCards(
            placed: placed,
            token: TimeGridCards.Token(ids: shown, bucket: bucket, k0: k0, overlays: overlays,
                                       matchVersion: matchVersion,
                                       glow: glowSlug, year: year, count: items.count, spots: spots),
            columnWidth: Self.col * k0,
            overlays: overlays,
            gridColumns: gridColumns,
            onOpen: onOpen
        )
        .equatable()
        .scaleEffect(c.k / k0, anchor: .topLeading)
        .offset(x: c.x, y: c.y)
    }

    /// The covers for the cards in view, nearest the middle of the screen first, at the
    /// sharp size for this zoom (`TimeGridCovers.tier`).
    private func requestCovers(_ inView: [Int], _ c: TimeGridCamera, _ s: CGSize) {
        // 60% headroom: a fast zoom in fetches the next size before the card outgrows this one.
        let drawn = Self.col * c.k * displayScale
        let tier = TimeGridCovers.tier(forWidthPixels: drawn * 1.6)
        let mid = c.toWorld(CGPoint(x: s.width / 2, y: s.height / 2))
        let screen = c.toWorld(CGRect(origin: .zero, size: s))
        let auditing = covers.audit.on
        var near: [(UUID, CGFloat)] = []
        var onScreen: Set<UUID> = []
        near.reserveCapacity(inView.count)
        for i in inView {
            let card = layout.cards[i]
            guard card.index < items.count, let id = itemID(card.index) else { continue }
            near.append((id, hypot(card.rect.midX - mid.x, card.rect.midY - mid.y)))
            if auditing, card.rect.intersects(screen) { onScreen.insert(id) }
        }
        near.sort { $0.1 < $1.1 }
        let ids = near.map(\.0)
        let container = context.container
        Task { @MainActor in covers.load(ids, tier: tier, drawn: drawn, onScreen: onScreen, container: container) }
    }

    private func itemID(_ idx: Int) -> UUID? {
        idx < ids.count ? ids[idx] : (idx < items.count ? items[idx].id : nil)
    }

    private func requestThumbs(_ inView: [Int]) {
        var want: [UUID] = []
        for i in inView {
            let idx = layout.cards[i].index
            guard let id = itemID(idx) else { continue }
            if thumbs.needs(id) { want.append(id); if want.count >= 96 { break } }
        }
        guard !want.isEmpty else { return }
        let container = context.container
        Task { @MainActor in thumbs.load(want, container: container) }
    }

    // MARK: - Drawing

    private func drawWorld(_ ctx: GraphicsContext, _ c: TimeGridCamera, _ s: CGSize, painting: Bool, inView: [Int]) {
        if layout.hasSenapso, full == nil {   // a save is open: the Senapso card steps aside too
            let r = c.toScreen(layout.headerRect)
            // open: 12-pt corners at any zoom, square in the full view (it fills the window)
            ctx.fill(Path(roundedRect: r, cornerRadius: filled ? (fullScreen ? 0 : radius) : 6 * c.k, style: .continuous), with: .color(theme.accentColor))
        }
        // Near: every card is placed over the canvas and draws its own picture or colour.
        if !painting { return }
        for i in inView {
            let card = layout.cards[i]
            let r = c.toScreen(card.rect)
            guard r.maxX > 0, r.minX < s.width, r.maxY > 0, r.minY < s.height, card.index < items.count else { continue }
            let item = items[card.index]
            var g = ctx
            if let m = matches, !m.contains(item.slug) { g.opacity = 0.12 }
            // Under 10pt a picture reads as its colour anyway, and each one drawn costs a texture.
            if r.width >= 10, let id = itemID(card.index), let img = thumbs.image(id) {
                g.draw(Image(decorative: img, scale: 1), in: r)
            } else {
                // Not surfaceRaised: in light mode it is the background's own colour, so far
                // out every save without a colour tag vanished (Dec 3 2026).
                g.fill(Path(r), with: .color(colors[card.index] ?? theme.border))
            }
        }
    }

    private enum LabelMode { case day, week, month }

    private func labelMode(_ c: TimeGridCamera, _ s: CGSize) -> LabelMode {
        let weeks = s.width / ((7 * Self.col + 7 * TimeGridLayout.gap) * c.k)
        return weeks <= 1.15 ? .day : weeks <= 4.6 ? .week : .month
    }

    private func drawOverlay(_ ctx: GraphicsContext, _ c: TimeGridCamera, _ s: CGSize, _ f: CGRect) {
        if !filled && full == nil { drawBrackets(ctx, c, s, f) }
        if full == nil { drawSenapsoTitle(ctx, c, s) }
    }

    private func drawBrackets(_ ctx: GraphicsContext, _ c: TimeGridCamera, _ s: CGSize, _ f: CGRect) {
        let mode = labelMode(c, s)
        let line = theme.textPrimary.opacity(0.45 * 0.5)
        for g in layout.groups {
            let on: Bool
            switch g.kind {
            case .day: on = mode == .day
            case .week: on = mode == .week || mode == .day
            case .month: on = mode == .month
            }
            guard on else { continue }
            var p = c.toScreen(CGPoint(x: g.x, y: g.top))
            var w = g.width * c.k
            var y0 = p.y, y1 = c.toScreen(CGPoint(x: g.x, y: g.bottom)).y
            // Zoomed out, a week or month's columns sit in one rounded box (same line colour) that clears them.
            // the day's label line sits 8 above its first save
            if g.kind == .day { y0 -= 8; y1 = y0 } else { let px = max(1, min(8, TimeGridLayout.weekGap * c.k / 2 - 1)); y0 -= mode == .day ? 26 : 10; y1 += 10; p.x -= px; w += 2 * px }   // clear of its saves, never over its neighbour
            guard p.x < s.width, p.x + w > 0, y0 - 20 < s.height, y1 > 0 else { continue }
            if g.kind == .day { ctx.fill(Path(CGRect(x: p.x, y: y0, width: w, height: 1)), with: .color(line)) }
            else {
                // a week or month shows its label and box only while at least half of it is inside the frame (each way)
                let fx = (min(p.x + w, f.maxX) - max(p.x, f.minX)) / max(1, w)
                let fy = (min(y1, f.maxY) - max(y0, f.minY)) / max(1, y1 - y0)
                guard fx >= 0.5, fy >= 0.5 else { continue }
                ctx.stroke(Path(roundedRect: CGRect(x: p.x + 0.5, y: y0 + 0.5, width: w - 1, height: y1 - y0 - 1), cornerRadius: 6), with: .color(line), lineWidth: 1)
            }
            guard w >= 44 else { continue }
            let size: CGFloat = g.kind == .day ? 11 : g.kind == .week ? 12 : 13
            let color = g.kind == .day ? theme.textDim.opacity(0.5) : theme.textPrimary.opacity(0.5)
            var text = ctx.resolve(Text(g.text).font(.karst(size: size)).foregroundStyle(color))
            // a label may wrap between words, never inside one: when a word is wider than the box, months shorten ("October" -> "Oct")
            if g.kind != .day {
                let aw = max(1, w - 18)
                let open = CGSize(width: CGFloat.infinity, height: CGFloat.infinity)
                let words: [String] = g.text.components(separatedBy: " ")
                var wordFits = true
                for word in words where ctx.resolve(Text(word).font(.karst(size: size))).measure(in: open).width > aw { wordFits = false; break }
                if text.measure(in: open).width > aw, !wordFits {
                    var short = g.text
                    for (i, m) in TimeGridDates.months.enumerated() { short = short.replacingOccurrences(of: m, with: TimeGridDates.months3[i]) }
                    if short != g.text { text = ctx.resolve(Text(short).font(.karst(size: size)).foregroundStyle(color)) }
                }
            }
            let topIn = y0 - 18 >= f.minY && y0 <= f.maxY
            let botIn = y1 >= f.minY && y1 + 18 <= f.maxY
            let at: CGPoint?
            let anchor: UnitPoint
            let lx = g.kind == .day ? p.x : p.x + 12
            if g.kind == .day || topIn { at = CGPoint(x: lx, y: y0 - 5); anchor = .bottomLeading }
            else if botIn { at = CGPoint(x: lx, y: y1 + 5); anchor = .topLeading }
            else { at = nil; anchor = .topLeading }
            guard let at else { continue }
            if g.kind == .day {
                var g2 = ctx
                g2.clip(to: Path(CGRect(x: p.x, y: at.y - 24, width: w - 6, height: 48)))
                g2.draw(text, at: at, anchor: anchor)
            } else {
                // a narrow week or month box: its label wraps onto more lines (away from the box), never cut off
                let aw = max(1, w - 18), sz = text.measure(in: CGSize(width: aw, height: .infinity))
                let y = anchor == .bottomLeading ? at.y - sz.height : at.y
                ctx.draw(text, in: CGRect(x: at.x, y: y, width: aw, height: sz.height + 1))
            }
        }
    }

    private func drawSenapsoTitle(_ ctx: GraphicsContext, _ c: TimeGridCamera, _ s: CGSize) {
        guard layout.hasSenapso else { return }
        let r = c.toScreen(layout.headerRect), k = c.k
        guard r.maxX > 0, r.minX < s.width, r.maxY > 0, r.minY < s.height else { return }
        // Zoomed far out (one row per year), the card is a few points wide: its words would
        // draw at the text system's smallest size, bigger than the card, over the saves.
        guard r.width >= 24 else { return }
        let ink = theme.accentContrast
        // Layout from Figma "Senapso Card" (135:93 / 135:108, Arjun Dec 14 2026): a 378 x 666
        // card with 20 padding, the count top-left and the tagline top-right in Karst 16, the
        // dotted wordmark across the bottom at the full inner width. Card units as on the web:
        // 200 across the card's longer side, so padding 6 and text 4.8. The count and tagline
        // show once they are 11pt (Claude assumed: the old never-under-11 rule).
        let u = k * max(1, layout.headerRect.height / max(1, layout.headerRect.width))
        let pad = 6 * u
        let wordW = r.width - 2 * pad, wordH = wordW * SenapsoWordmark.aspect
        ctx.fill(SenapsoWordmark().path(in: CGRect(x: r.minX + pad, y: r.maxY - pad - wordH, width: wordW, height: wordH)), with: .color(ink))
        let size = 4.8 * u
        guard size >= 11 else { return }
        let count = ctx.resolve(Text("\(libraryCount)").font(.karst(size: size)).foregroundStyle(ink))
        ctx.draw(count, at: CGPoint(x: r.minX + pad, y: r.minY + pad), anchor: .topLeading)
        let tag = ctx.resolve(Text(Self.taglines[tagIndex % Self.taglines.count]).font(.karst(size: size)).foregroundStyle(ink))
        ctx.draw(tag, at: CGPoint(x: r.maxX - pad, y: r.minY + pad), anchor: .topTrailing)
    }

    // MARK: - Top bar: Folders, the view pill, then the pill the view needs

    /// Cover (Arjun, Dec 2 2026): the home screen, the Senapso card filling the window over
    /// All by time. Only the view pill, reading "Cover", shows there.
    private var cover: Bool { filled && !constellation && !kindArrange && showSlugs == nil }

    /// Two pills, one job each (Arjun, Dec 3 2026): the view pill picks what you see (Cover,
    /// All, a saved view); the arrange pill picks how (Time, Kind, Free) and where (the
    /// years in Time, the kinds in Kind). Export alone sits at the top right. Folders moved
    /// into Settings.
    private func topBar(_ f: CGRect) -> some View {
        // One glass container for the row (HIG Materials › Liquid Glass; HIG review row 15,
        // Dec 15 2026): the pills are drawn together in one pass. Spacing 0 keeps each pill
        // its own shape at rest, so the bar looks as before.
        GlassEffectContainer(spacing: 0) { topBarRow }
            .fixedSize()
            .offset(x: pillX, y: toolbarTop)
    }

    private var topBarRow: some View {
        HStack(spacing: 8) {
            viewPill
                .accessibilityIdentifier("top.view")   // SenapsoUITests/TopBarLaunchTests
            if !cover { arrangePill.accessibilityIdentifier("top.arrange") }
            ForEach(filterChips, id: \.self) { name in
                Button { onRemoveFilter(name) } label: {
                    glassPill(HStack(spacing: 6) {
                        // A colour filter shows its colour (SaveFinders.colourChip "Colour #rrggbb").
                        if name.hasPrefix("Colour #") {
                            Circle().fill(Color(hex: String(name.dropFirst(7)))).frame(width: 14, height: 14)
                                .overlay(Circle().stroke(.white.opacity(0.6), lineWidth: 1))
                        }
                        Text(name.hasPrefix("Colour #") ? String(name.dropFirst(7)) : name)
                        Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).opacity(0.7)
                    })
                }
                .buttonStyle(.plain)
                .help("Remove filter \(name)")
                .accessibilityLabel("Remove filter \(name)")
            }
        }
    }

    /// The view pill: Cover, then All and the saved views, each with how many saves it shows.
    private var viewPill: some View {
        Menu {
            menuCheck("Cover", on: cover) { goCover() }
            Section {
                menuCheck("All · \(libraryCount)", on: !cover && store.show == CanvasStore.allID) { Task { await store.setShow(CanvasStore.allID) } }
                ForEach(store.canvases) { c in
                    menuCheck(viewCount(c.id).map { "\(c.name) · \($0)" } ?? c.name, on: store.show == c.id) { Task { await store.setShow(c.id) } }
                }
                Button("New view…") { saveName = ""; savePrompt = true }
            }
            if !cover {
                Section {
                    Button(sumUpFor == store.show ? "Sum up again" : keptSumUp != nil ? "Show sum-up" : "Sum up this view") {
                        if sumUpFor != store.show, keptSumUp != nil { sumUpFor = store.show } else { sumUpView() }
                    }
                    .disabled(sumUpBusy)
                }
            }
            if layout.isConstellation { conMenu() }
            // Onboarding comes back from here (Arjun, Dec 15 2026).
            Section { Button("Show the steps again") { Onboarding.reopen() } }
        } label: {
            glassPill(HStack(spacing: 6) {
                Text(cover ? "Cover" : labelMain.isEmpty ? store.showName : labelMain)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).opacity(0.7)
            })
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Change view")
    }

    // MARK: - Sum up this view (Dec 6 2026, Apple apps; "Senapso next to Finder" idea 6)

    /// The view's kept sum-up: a saved view's from its file, All's from this run.
    private var keptSumUp: String? {
        if store.show == CanvasStore.allID { return allSumUp }
        return store.currentID == store.show ? store.doc.summary : nil
    }

    /// Three lines on every save the view holds (in the added folders): main kinds and
    /// subjects, colours, the odd one out. Counted by rules, worded by the on-device model.
    private func sumUpView() {
        guard !sumUpBusy else { return }
        let id = store.show
        let slugs = id == CanvasStore.allID ? nil : store.slugs(of: id).map { Set($0) }
        let ids = FolderSources.showsOnlyFolders ? FolderSources.shared.held : nil
        let container = context.container
        let useModel = SetSumUpRunner.modelReady
        sumUpFor = id
        sumUpBusy = true
        Task {
            let text = await SetSumUpRunner.run(container: container, slugs: slugs, ids: ids, useModel: useModel)
            sumUpBusy = false
            if id == CanvasStore.allID { allSumUp = text }
            else if store.currentID == id { store.change { $0.summary = text } }
        }
    }

    /// Under the top bar: the three lines (or "Summing up…") and ✕ to hide them.
    private func viewSumUpCard(_ f: CGRect) -> some View {
        let text = sumUpBusy ? "Summing up…" : keptSumUp ?? ""
        let width = min(420, f.width - 2 * Self.inset)
        return HStack(alignment: .top, spacing: 4) {
            Text(text)
                .font(.karst(size: SenapsoLayout.pillFontSize))
                .foregroundStyle(sumUpBusy ? theme.textSecondary : theme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 10)
                .textSelection(.enabled)
            Button { sumUpFor = nil } label: {
                Image(systemName: "xmark").font(.system(size: SenapsoLayout.isTouch ? 13 : 10, weight: .semibold))
                    .foregroundStyle(theme.textSecondary)
                    .frame(width: barHeight, height: barHeight)   // 44 on touch, 36 on Mac
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Hide sum-up")
            .accessibilityLabel("Hide sum-up")
        }
        .padding(.leading, SenapsoLayout.pillPadding)
        .frame(width: width, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(theme.surfaceRaised))   // opaque: it sits over cards
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(theme.border, lineWidth: 1))
        .offset(x: pillX, y: toolbarTop + barHeight + 8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sum-up of \(store.showName)")
    }

    /// Where the arrange pill's places apply: Time and Kind, while the Senapso card isn't filling the window.
    private var showsPlaces: Bool { !filled && !layout.isConstellation && !labelSub.isEmpty }

    /// The arrange pill: Time, Kind, Free, then the places in this arrangement: Resume,
    /// Recent and the years (each a sub-menu of its months) in Time, the kinds in Kind.
    /// Reads "Time · 2026", "Kind · Website", "Free".
    private var arrangePill: some View {
        Menu {
            Section {
                ForEach(CanvasArrange.allCases) { a in
                    menuCheck(a == .free && store.show == CanvasStore.allID ? "Free · pick a view" : a.label, on: store.arrange == a) {
                        if store.arrange != a { Feel.tap(.tick) }
                        withAnimation(.smooth(duration: 0.25)) { store.arrange = a }
                    }
                    .disabled(a == .free && store.show == CanvasStore.allID)
                }
            }
            if showsPlaces {
                Section {
                    if layout.isKind {
                        ForEach(Array(layout.bands.enumerated()), id: \.offset) { _, b in
                            Button("\(b.name) · \(b.count)") { jumpBand(b) }
                        }
                    } else {
                        if showSlugs == nil, let r = TimeGridResume.load() {
                            Button("Resume · \(r.title)") { goResume(r) }
                        }
                        Button("Recent · \(showSlugs == nil ? libraryCount : months.reduce(0) { $0 + $1.count }) saves") { goRecent(fill: false) }
                        ForEach(menuYears) { y in
                            Menu("\(y.year == TimeGridDates.year(.now) ? "This year" : String(y.year)) · \(y.months.reduce(0) { $0 + $1.count })") {
                                ForEach(y.months) { m in
                                    Button("\(TimeGridDates.months[m.month]) · \(m.count)") { jump(to: m) }
                                }
                            }
                        }
                    }
                }
            }
        } label: {
            glassPill(HStack(spacing: 6) {
                Text(store.arrange.label)
                if showsPlaces { Text("· \(labelSub)").opacity(0.6) }
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).opacity(0.7)
            })
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Arrange, or go to a time or kind")
    }

    /// The newest save in `m`, brought into view (its year, then a fly to it), so the
    /// copies are in sight rather than off screen.
    private func toNewestMatch(_ m: Set<String>) {
        guard let idx = items.indices.filter({ m.contains(items[$0].slug) }).max(by: { items[$0].addedAt < items[$1].addedAt }) else { return }
        let y = TimeGridDates.isoWeek(items[idx].addedAt).year
        if y != year { setYear(y) }
        flyToItem(at: idx)
    }

    /// Cover always goes home: All, by time, this year, the Senapso card filling the window.
    private func goCover() {
        if !constellation && !kindArrange && showSlugs == nil { goRecent(fill: true); return }
        coverNext = true
        Task {
            if store.show != CanvasStore.allID { await store.setShow(CanvasStore.allID) }
            if store.arrange != .time { withAnimation(.smooth(duration: 0.25)) { store.arrange = .time } }
        }
    }

    private func menuCheck(_ title: String, on: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { if on { Label(title, systemImage: "checkmark") } else { Text(title) } }
    }


    private func jumpBand(_ b: TimeGridLayout.Band) {
        filled = false
        let f = frameRect(size)
        let k = max(minK(size), min(cam.k, f.width * 0.9 / (6 * (Self.col + TimeGridLayout.gap))))
        fly(to: .centred(on: CGPoint(x: b.x0 + (f.width / 2 - Self.inset) / k - 40, y: cam.centre(size).y), k: k, size: size), duration: 0.8) {
            Feel.tap(.tick)   // landed
        }
    }

    private struct MenuYear: Identifiable {
        let year: Int
        var months: [TimeGridMonth]
        var id: Int { year }
    }

    private var menuYears: [MenuYear] {
        var out: [MenuYear] = []
        for m in months {
            if out.last?.year == m.year { out[out.count - 1].months.append(m) } else { out.append(MenuYear(year: m.year, months: [m])) }
        }
        return out
    }

    // MARK: - Camera motion

    private func currentCam(at date: Date) -> TimeGridCamera {
        guard let m = motion else { return cam }
        let t = max(0, date.timeIntervalSince(m.start))
        switch m.kind {
        case let .fly(a, b):
            guard a.isValid else { return b }
            guard b.isValid else { return a }
            let u = min(1, t / max(m.duration, 0.001))
            let e = u < 0.5 ? 4 * u * u * u : 1 - pow(-2 * u + 2, 3) / 2
            let k = exp(log(a.k) + (log(b.k) - log(a.k)) * e)
            // Zoom on a straight line (web flyTo): the point that ends at the screen centre
            // travels there in a straight line while the scale changes smoothly.
            let p = b.centre(size), s0 = a.toScreen(p), s1 = b.toScreen(p)
            return TimeGridCamera(x: s0.x + (s1.x - s0.x) * e - p.x * k, y: s0.y + (s1.y - s0.y) * e - p.y * k, k: k)
        case let .glide(a, v):
            let tt = min(t, m.duration)
            let f = (1 - exp(-TimeGridMotion.friction * tt)) / TimeGridMotion.friction
            let g = TimeGridCamera(x: a.x + v.dx * f, y: a.y + v.dy * f, k: a.k)
            return fullScreen ? clampedFullScreen(g) : clamped(g)
        }
    }

    private func start(_ m: TimeGridMotion) {
        motion = m
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(m.duration))
            guard motion?.id == m.id else { return }
            cam = currentCam(at: m.start.addingTimeInterval(m.duration))
            motion = nil
            settled()
        }
    }

    private func interrupt() {
        guard motion != nil else { return }
        cam = currentCam(at: .now)
        motion = nil
    }

    private func fly(to target: TimeGridCamera, duration: Double = 0.52, then done: (() -> Void)? = nil) {
        interrupt()
        let d = reduceMotion ? 0.01 : duration
        start(TimeGridMotion(kind: .fly(from: cam, to: target), start: .now, duration: d))
        if let done {
            Task { @MainActor in try? await Task.sleep(for: .seconds(d)); done() }
        }
    }

    private func glide(_ v: CGVector) {
        let speed = hypot(v.dx, v.dy)
        guard speed > 60, !reduceMotion else { settled(); return }
        let d = log(speed / 12) / TimeGridMotion.friction
        start(TimeGridMotion(kind: .glide(from: cam, velocity: v), start: .now, duration: d))
    }

    /// Panning re-reads the pills now and then (Dec 2 2026: no accent flash; the week
    /// and month labels on the canvas say where you are).
    private func pulse() {
        if Date.now.timeIntervalSince(lastLabelAt) > 0.25 { updateLabel() }
    }

    private func settled() {
        updateLabel(force: true)
        growWindowIfNeeded()
        settleToken &+= 1
        let token = settleToken
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            if settleToken == token { noteResume() }
        }
    }

    // MARK: - Senapso fill

    private func fill(animated: Bool) {
        guard layout.hasSenapso else { return }
        if full != nil { leaveFull() }
        filled = true; setFullScreen(false)
        let target = detailCamera()
        if animated { fly(to: target, duration: 0.64) } else { interrupt(); cam = target }
    }

    private func zoomOutSenapso() {
        filled = false
        fly(to: .centred(on: .zero, k: outK(layout.headerRect, size), size: size), duration: 0.64)
    }

    /// A zoom that ends with a column (or the Senapso card) this wide, as a share of the
    /// window, opens the save nearest the centre (Arjun, Dec 3 2026: 75%, was 85%).
    private static let snapOpen: CGFloat = 0.75

    private func snapFill(after delay: Double = 0) {
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            guard !filled, full == nil, motion == nil, panStart == nil, pinchStart == nil, size.width > 0 else { return }
            let ctr = cam.centre(size)
            if layout.hasSenapso, layout.header.width * cam.k / size.width >= Self.snapOpen, hypot(ctr.x, ctr.y) < layout.header.width {
                fill(animated: true); return
            }
            guard Self.col * cam.k / size.width >= Self.snapOpen else { return }
            let view = cam.toWorld(CGRect(origin: .zero, size: size))
            if let i = layout.cards(in: view).min(by: { hypot(layout.cards[$0].rect.midX - ctr.x, layout.cards[$0].rect.midY - ctr.y)
                                                      < hypot(layout.cards[$1].rect.midX - ctr.x, layout.cards[$1].rect.midY - ctr.y) }) {
                openFull(i)
            }
        }
    }

    private func goRecent(fill wantsFill: Bool) {
        if kindArrange && !constellation { filled = false; fly(to: kindFitCamera(), duration: 0.7); return }
        if year != homeYear { setYear(homeYear) }
        guard layout.hasSenapso else { return }
        filled = false
        if wantsFill { fill(animated: true); return }
        let k = outK(layout.headerRect, size)
        fly(to: .centred(on: .zero, k: min(cam.k, k), size: size), duration: 0.7)
    }

    // MARK: - Gestures

    private var panGesture: some Gesture {
        DragGesture(minimumDistance: 4)
            .onChanged { v in
                if full != nil { DetailViewState.shared.poke() }
                if pinchStart != nil { return }
                if conDrag != nil || (panStart == nil && conBeginDrag(at: v.startLocation)) { conDragMove(v.translation); return }
                if panStart == nil {
                    interrupt(); panStart = cam; focused = true; Feel.warm()
                    // the full view pans the picture; a drag in the detail view swipes to the save beside it
                    if !fullScreen && (full != nil || filled) { swipe = .zero }
                    else if !fullScreen { filled = false; leaveFull() }
                }
                if swipe != nil { swipeMove(v.translation); return }
                guard let s = panStart else { return }
                var c = s
                c.y += v.translation.height
                c.x += v.translation.width
                if fullScreen { cam = stretchedFullScreen(c); return }
                cam = stretched(c)
                pulse()
            }
            .onEnded { v in
                if conDrag != nil { conDrop(); return }
                guard panStart != nil else { return }
                panStart = nil
                if swipe != nil { swipeEnd(velocity: CGVector(dx: v.velocity.width, dy: v.velocity.height)); return }
                if fullScreen ? fullSpringBack() : springBack() { return }
                var vel = CGVector(dx: v.velocity.width, dy: v.velocity.height)
                let sp = hypot(vel.dx, vel.dy)
                if sp > 3200 { vel.dx *= 3200 / sp; vel.dy *= 3200 / sp }
                glide(vel)
            }
    }

    private var pinchGesture: some Gesture {
        MagnifyGesture()
            .onChanged { v in pinchChanged(v.magnification, at: v.startLocation) }
            .onEnded { v in pinchEnded(at: v.startLocation) }
    }

    private func pinchChanged(_ magnification: CGFloat, at anchor: CGPoint) {
        let open = filled || full != nil
        if pinchStart == nil {
            // a still open save ignores a pinch's first wobble; zooming in goes to the full view
            if open && !fullScreen && abs(magnification - 1) < 0.03 { return }
            interrupt(); pinchStart = cam; panStart = nil; Feel.warm()
            if open && !fullScreen && magnification > 1 { setFullScreen(true); fullEntering = true }
            else if open && !fullScreen { detailOut = 1 }   // out of the detail view: friction first
            else if !fullScreen { filled = false; leaveFull() }
        }
        guard let s = pinchStart else { return }
        let mag = max(0.02, magnification)   // a fast Mac pinch-in reports 0 or below
        if detailOut != nil { detailZoom(mag, anchor: anchor); return }
        if fullScreen { fullZoom(raw: s.k * mag, anchor: anchor); return }
        var c = s
        let lo = minK(size), hi = maxK(size), want = s.k * mag
        c.zoom(to: Feel.rubberScale(want, lo: lo, hi: hi), anchor: anchor)
        cam = stretched(c, zoomPast: want < lo || want > hi)
        pulse()
    }

    private static let detailExit: CGFloat = 0.7

    /// How far a swipe must go before letting go moves to the next save.
    private var swipeLine: CGFloat { min(90, size.width * 0.18) }

    private func swipeMove(_ t: CGSize) {
        swipe = t
        let d = detailCamera()
        cam = TimeGridCamera(x: d.x + Feel.rubber(t.width, span: size.width * 0.5),
                             y: d.y + Feel.rubber(t.height, span: size.height * 0.5), k: d.k)
        let armed = hypot(t.width, t.height) >= swipeLine
        if armed != swipeArmed { swipeArmed = armed; if armed { Feel.tap(.tick) } }
    }

    private func swipeEnd(velocity v: CGVector) {
        guard let t = swipe else { return }
        swipe = nil; swipeArmed = false
        let dist = hypot(t.width, t.height)
        if dist >= swipeLine || (dist > 24 && hypot(v.dx, v.dy) > 700) {
            // dragging left brings in the save on the right, and so on
            if let i = neighbour(dx: -t.width / dist, dy: -t.height / dist) {
                let from = cam
                openFull(i, animated: false)
                let to = cam
                cam = from
                fly(to: to, duration: 0.36)
                Feel.tap(.tick)
                return
            }
            Feel.tap(.edge)   // nothing that way
        }
        fly(to: detailCamera(), duration: Feel.springBack)
    }

    /// The nearest save (that passes search and filters) within 45° of the direction.
    private func neighbour(dx: CGFloat, dy: CGFloat) -> Int? {
        let from: CGPoint
        if let i = full, i < layout.cards.count { from = CGPoint(x: layout.cards[i].rect.midX, y: layout.cards[i].rect.midY) }
        else if filled, layout.hasSenapso { from = CGPoint(x: layout.headerRect.midX, y: layout.headerRect.midY) }
        else { return nil }
        var best: (i: Int, score: CGFloat)?
        for i in fullOrder where i != full && !layout.ghosts.contains(i) {
            let r = layout.cards[i].rect
            let vx = r.midX - from.x, vy = r.midY - from.y
            let along = vx * dx + vy * dy
            guard along > 1 else { continue }
            let across = abs(vx * dy - vy * dx)
            guard across <= along else { continue }
            let score = along + 2 * across
            if best == nil || score < best!.score { best = (i, score) }
        }
        return best?.i
    }

    /// A pinch out of the detail view: `mag` is the fingers' scale (1 = where it started).
    /// The save shrinks less and less (pow .35, like the full view under its fit); a pinch
    /// back in stretches a little. Past `detailExit` a tap says letting go leaves.
    private func detailZoom(_ mag: CGFloat, anchor: CGPoint) {
        detailOut = mag
        let d = detailCamera()
        let s = mag >= 1 ? exp(Feel.rubber(log(mag), span: 0.3)) : pow(mag, 0.35)
        let armed = mag < Self.detailExit
        if armed != detailArmed { detailArmed = armed; if armed { Feel.tap(.edge) } }
        var c = d
        c.zoom(to: d.k * s, anchor: anchor)
        cam = c
    }

    /// Fingers off: past the line, out to the canvas; otherwise back to the detail view.
    private func endDetailZoom() {
        guard detailOut != nil else { return }
        let armed = detailArmed
        detailOut = nil; detailArmed = false
        if armed {
            if filled { zoomOutSenapso() } else { closeFull() }
        } else {
            fly(to: detailCamera(), duration: Feel.springBack)
        }
    }

    private func pinchEnded(at anchor: CGPoint) {
        guard pinchStart != nil else { return }
        pinchStart = nil
        if detailOut != nil { endDetailZoom(); return }
        if fullScreen { endFullZoom(); return }
        let back = springBack(anchor: anchor)
        settled()
        snapFill(after: back ? Feel.springBack + 0.06 : 0.06)
    }

    private func doubleTap(at p: CGPoint) {
        interrupt()
        if fullScreen { exitFullScreen(); return }   // full view: a double tap goes back to the detail view
        if filled { zoomOutSenapso(); return }
        if full != nil { closeFull(); return }
        let w = cam.toWorld(p)
        if layout.hasSenapso, layout.headerRect.contains(w) { fill(animated: true); return }
        if let i = layout.card(at: w), layout.cards[i].index < items.count { openFull(i) }
    }

    #if os(macOS)
    /// Trackpad two-finger scroll and the mouse wheel pan; ⌘ or ⌃ + scroll zooms at the pointer.
    private func scroll(_ e: NSEvent, at p: CGPoint) {
        // Past an edge, the trackpad's coasting stops pushing and the canvas springs back
        // at once (as a Mac scroll view does), rather than after the coast runs out.
        if e.phase == .began { coastBlocked = false }
        if !e.momentumPhase.isEmpty, full == nil, !filled {
            if coastBlocked { return }
            if pastLimit { scrollRaw = nil; coastBlocked = springBack(); return }
        }
        interrupt()
        if full != nil { DetailViewState.shared.poke() }
        var c = cam
        let zooms = e.modifierFlags.contains(.command) || e.modifierFlags.contains(.control)
        let m: CGFloat = e.hasPreciseScrollingDeltas ? 1 : 10
        if zooms, (filled || full != nil) {
            // ⌘/⌃ + scroll on what's open: in, to the full view; in the full view, zoom with friction
            let dy = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY : e.scrollingDeltaY * 8
            // Only the fingers zoom (as in the grid): the trackpad's coasting after they
            // lift kept zooming the picture (Dec 3 2026).
            if !e.momentumPhase.isEmpty { return }
            // out of the detail view: the same friction as a pinch
            if !fullScreen && (detailOut != nil || dy < 0) {
                let mag = min(2, max(0.05, (detailOut ?? 1) * exp(max(-40, min(40, dy)) * 0.01)))
                detailZoom(mag, anchor: p)
                endSoon { endDetailZoom() }
                return
            }
            if !fullScreen && dy > 0 { setFullScreen(true); fullEntering = true }
            if fullScreen {
                let f = fullScreenCamera().k
                // kept near the ends, so turning back answers at once
                let raw = min(f * Self.fullMax * 2, max(f * 0.05, (fullRaw ?? cam.k) * exp(max(-40, min(40, dy)) * 0.01)))
                fullZoom(raw: raw, anchor: p); fullRaw = raw
                endSoon { endFullZoom() }
                return
            }
        }
        if fullScreen {   // plain scroll pans the picture
            let dx = e.scrollingDeltaX * m, dy = e.scrollingDeltaY * m
            guard e.hasPreciseScrollingDeltas else {   // mouse wheel: no stretch
                c.x += dx; c.y += dy
                cam = clampedFullScreen(c)
                return
            }
            if !e.momentumPhase.isEmpty {
                // coasting: stops at the edges; if the fingers left it stretched, spring back now
                if coastBlocked { return }
                if pastLimit { scrollRaw = nil; coastBlocked = fullSpringBack(); return }
                c.x += dx; c.y += dy
                cam = clampedFullScreen(c)
                return
            }
            // fingers on the trackpad: stretch past the edges, spring back on lift
            var r = scrollRaw ?? cam
            r.x += dx; r.y += dy
            scrollRaw = r
            cam = stretchedFullScreen(r)
            if e.phase == .ended || e.phase == .cancelled { scrollRaw = nil; coastBlocked = fullSpringBack() }
            endSoon { if scrollRaw != nil { scrollRaw = nil; fullSpringBack() } }
            return
        }
        if !zooms && (full != nil || filled) {
            // the detail view: two fingers swipe to the save beside it, as a finger does on touch
            if !e.momentumPhase.isEmpty { return }
            var t = swipe ?? .zero
            t.width += e.scrollingDeltaX * m; t.height += e.scrollingDeltaY * m
            swipeMove(t)
            if e.phase == .ended || e.phase == .cancelled { swipeEnd(velocity: .zero) }
            else { endSoon { if swipe != nil { swipeEnd(velocity: .zero) } } }
            return
        }
        if zooms {
            // Only the fingers zoom: the trackpad's coasting after a flick kept zooming and
            // raced to the far limit (Dec 3 2026), and one event zooms at most ~1.5×.
            if !e.momentumPhase.isEmpty { return }
            filled = false; leaveFull()
            scrollRaw = nil
            let dy = max(-40, min(40, e.hasPreciseScrollingDeltas ? e.scrollingDeltaY : e.scrollingDeltaY * 8))
            let want = c.k * exp(dy * 0.01), lo = minK(size), hi = maxK(size)
            feelLimit(want < lo || want > hi)
            c.zoom(to: min(hi, max(lo, want)), anchor: p)
            cam = clamped(c)
        } else {
            leaveFull()
            filled = false
            let m: CGFloat = e.hasPreciseScrollingDeltas ? 1 : 10
            var dx = e.scrollingDeltaX * m, dy = e.scrollingDeltaY * m
            if e.modifierFlags.contains(.shift) && dx == 0 { dx = dy; dy = 0 }
            if e.hasPreciseScrollingDeltas {
                // trackpad: stretch past the edges while the fingers push, spring back on lift
                var r = scrollRaw ?? cam
                r.x += dx; r.y += dy
                scrollRaw = r
                cam = stretched(r)
                if e.phase == .ended || e.phase == .cancelled { scrollRaw = nil; coastBlocked = springBack() }
            } else {
                c.x += dx
                c.y += dy
                cam = clamped(c)
            }
        }
        pulse()
        endSoon {
            let back = scrollRaw != nil && springBack()
            scrollRaw = nil
            settled(); snapFill(after: back ? Feel.springBack + 0.02 : 0)
        }
    }

    /// Scrolls have no end event: run `done` once they stop for 180 ms.
    private func endSoon(_ done: @escaping () -> Void) {
        settleToken &+= 1
        let token = settleToken
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(180))
            if settleToken == token { done() }
        }
    }
    #endif

    private func key(_ press: KeyPress) -> KeyPress.Result {
        if full != nil { DetailViewState.shared.poke() }
        let step: CGFloat = 240
        func move(_ dx: CGFloat, _ dy: CGFloat) {
            if fullScreen {   // glide there; a tap when the picture's edge stops it
                let c = currentCam(at: .now)
                let want = TimeGridCamera(x: c.x + dx, y: c.y + dy, k: c.k), t = clampedFullScreen(want)
                if abs(t.x - want.x) > 0.5 || abs(t.y - want.y) > 0.5 { Feel.tap(.edge) }
                fly(to: t, duration: 0.24)
                return
            }
            if full != nil { return }
            filled = false
            var c = currentCam(at: .now)
            c.x += dx; c.y += dy
            fly(to: clamped(c), duration: 0.24)
        }
        switch press.key {
        case .escape:
            if fullScreen { exitFullScreen(); return .handled }
            if full != nil { closeFull(); return .handled }
            if filled { zoomOutSenapso(); return .handled }
            return .ignored
        case .leftArrow where full != nil: stepFull(-1)
        case .rightArrow where full != nil: stepFull(1)
        case .return where full != nil, .space where full != nil: if let item = fullItem { onOpen(item) }
        case .space:   // Quick Look's habit: the card under the pointer, else the one selected card
            guard let i = peekCard() else { return .ignored }
            openFull(i)
        case .upArrow: move(0, step)
        case .downArrow: move(0, -step)
        case .leftArrow: move(step, 0)
        case .rightArrow: move(-step, 0)
        case .home: goRecent(fill: true)
        default:
            switch press.characters {
            case "h", "H": goRecent(fill: true)
            case "+", "=": zoomIn()
            case "-", "_": zoomOut()
            default: return .ignored
            }
        }
        return .handled
    }

    // MARK: - Zoom (the + and - keys, and View › Zoom In, Zoom Out, Actual Size on the Mac)

    private func zoomIn() {
        let centre = CGPoint(x: size.width / 2, y: size.height / 2)
        if fullScreen {
            interrupt()
            let hi = fullScreenCamera().k * Self.fullMax
            if cam.k >= hi * 0.999 { Feel.tap(.edge) }
            fullZoom(raw: min(hi, cam.k * 1.25), anchor: centre); fullArmed = false
            cam = clampedFullScreen(cam); pastLimit = false
        } else if filled || full != nil {
            enterFullScreen()
        } else {
            interrupt(); filled = false; leaveFull()
            var c = cam; c.zoom(to: min(maxK(size), c.k * 1.25), anchor: centre); cam = clamped(c)
            settled(); snapFill(after: 0.2)
        }
    }

    private func zoomOut() {
        let centre = CGPoint(x: size.width / 2, y: size.height / 2)
        if fullScreen {
            interrupt()
            let f = fullScreenCamera().k
            if cam.k <= f * 1.01 { exitFullScreen() } else { fullZoom(raw: max(f, cam.k / 1.25), anchor: centre); fullArmed = false; cam = clampedFullScreen(cam) }
        } else {
            interrupt(); filled = false; leaveFull()
            var c = cam; c.zoom(to: max(minK(size), c.k / 1.25), anchor: centre); cam = clamped(c)
            settled()
        }
    }

    /// Actual Size (⌘0): out of any open save, back to the zoom the arrangement opens at:
    /// Time the year's row as it shows when you leave the Senapso card, Kind the row's
    /// left end, Free the whole canvas (Claude assumed, Dec 15 2026).
    private func actualSize() {
        leaveFull()
        filled = false
        let target: TimeGridCamera
        if constellation { target = conFitCamera() }
        else if kindArrange { target = kindFitCamera() }
        else if layout.hasSenapso { target = .centred(on: .zero, k: outK(layout.headerRect, size), size: size) }
        else { target = homeCamera() }
        fly(to: target, duration: 0.64)
    }

    #if os(macOS)
    /// What the menu bar's View and File commands do in this window (SenapsoCommands).
    private var menuActions: CanvasMenuActions {
        CanvasMenuActions(
            isCover: cover,
            canExport: !filled && full == nil,
            goCover: { goCover() },
            // All from the Senapso card: out to All by time, as zooming out does.
            showAll: { if cover { zoomOutSenapso() } else { Task { await store.setShow(CanvasStore.allID) } } },
            zoomIn: { if full != nil { DetailViewState.shared.poke() }; zoomIn() },
            zoomOut: { if full != nil { DetailViewState.shared.poke() }; zoomOut() },
            actualSize: { actualSize() },
            export: { exportPackage() }
        )
    }
    #endif

    // MARK: - Layout

    /// Every saved date folded into one number, so a card moves when its date
    /// changes (count and newest id alone miss an edit). Read only in relayout.
    private var datesKey: Int {
        items.reduce(0) { $0 &* 31 &+ Int($1.addedAt.timeIntervalSince1970) }
    }

    private func relayout() {
        guard size.width > 0, size.height > 0 else { return }
        pickViewYear()
        let key = "\(year):\(items.count):\(items.first?.id.uuidString ?? ""):\(datesKey):\(Int(size.width))x\(Int(size.height)):\(Int(topInset)):\(Int(bottomReserve)):\(kindArrange):\(showKey)"
        guard key != layoutKey else { return }
        let sizeChanged = layoutSize != size
        let keepFull = full.flatMap { $0 < layout.cards.count ? layout.cards[$0].index : nil }
            .flatMap { $0 < ids.count ? ids[$0] : nil }
        layoutSize = size
        layoutKey = key
        var entries: [TimeGridLayout.Entry] = []
        var tints: [Int: Color] = [:]
        var kinds: [(entry: TimeGridLayout.Entry, kind: String)] = []
        for (i, item) in items.enumerated() {
            if let only = showSlugs, !only.contains(item.slug) { continue }
            // a saved view shows every year that holds its saves (Arjun, Dec 2 2026)
            let inYear = showSlugs != nil || TimeGridDates.isoWeek(item.addedAt).year == year
            guard inYear || kindArrange else { continue }
            let aspect = item.coverAspect
            let h = aspect > 0 ? (Self.col / CGFloat(aspect)).rounded() : 140   // a card with no cover aspect (the old grid's fallback)
            let e = TimeGridLayout.Entry(index: i, date: item.addedAt, height: h)
            if inYear { entries.append(e) }
            if kindArrange { kinds.append((e, item.kind)) }
            if let tag = item.tags.filter({ $0.category == "color" }).max(by: { $0.weight < $1.weight }),
               let color = ItemCardView.namedColor(tag.name) { tints[i] = color }
        }
        let f = detailRect(size)   // the Senapso card's shape: the box it fills
        #if DEBUG
        let started = Date()
        defer {
            if ScaleCheck.isEnabled, items.count >= ScaleCheck.itemCount {
                ScaleCheck.gridRefreshSeconds = max(ScaleCheck.gridRefreshSeconds ?? 0, Date().timeIntervalSince(started))
            }
        }
        #endif
        layout = TimeGridLayout(entries: entries, year: year, now: .now, frameSize: f.size, allYears: showSlugs != nil)
        calLayout = layout
        colors = tints
        ids = items.map(\.id)
        var bySlug: [String: Int] = [:]
        for (i, item) in items.enumerated() { bySlug[item.slug] = i }
        slugIndex = bySlug
        if constellation { conNoteNewSave(); layout = conLayout() }
        else if kindArrange { layout = TimeGridLayout(kinds: kinds, header: calLayout.header) }
        if !placed {
            placed = true
            if constellation {
                interrupt(); filled = false; cam = conFitCamera()
            }
            else if kindArrange { filled = false; cam = kindFitCamera() }
            else if layout.hasSenapso { fill(animated: false) } else { filled = false; cam = .centred(on: .zero, k: minK(size), size: size) }
            #if DEBUG
            // Screenshot runs: `-screenshotCalendarZoom 0.6` starts zoomed out around Senapso.
            let shotZoom = UserDefaults.standard.double(forKey: "screenshotCalendarZoom")
            // `-screenshotCalendarPanY 1500`: and that far down from it (world points).
            let panY = CGFloat(UserDefaults.standard.double(forKey: "screenshotCalendarPanY"))
            if shotZoom > 0 { filled = false; cam = .centred(on: CGPoint(x: 0, y: panY), k: CGFloat(shotZoom), size: size) }
            // Launch tests: open with the Senapso card filling the window, whatever the view.
            if ProcessInfo.processInfo.arguments.contains("-uiTestFillSenapso") { fill(animated: false) }
            // `-screenshotPinch "0.6,0.2,-0.4"`: 2 s after launch, replays a pinch through the real
            // pinch handlers, one magnification per frame, then lifts the fingers (zoom-out checks).
            if let steps = UserDefaults.standard.string(forKey: "screenshotPinch") {
                let mags = steps.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }.map { CGFloat($0) }
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(2))
                    let at = CGPoint(x: size.width / 2, y: size.height / 2)
                    for m in mags { pinchChanged(m, at: at); try? await Task.sleep(for: .milliseconds(16)) }
                    pinchEnded(at: at)
                }
            }
            #endif
            updateLabel(force: true)
        } else if let keepFull {
            // the same save stays open after a resize (or a new save landing elsewhere)
            if let ci = layout.cards.indices.first(where: { layout.cards[$0].index < ids.count && ids[layout.cards[$0].index] == keepFull }) {
                full = ci; cam = openCamera()
            } else { leaveFull() }
        } else if filled {
            let keep = fullScreen
            fill(animated: false)
            if keep { setFullScreen(true); cam = fullScreenCamera() }
        } else if sizeChanged {
            cam = clamped(cam)
        }
        #if DEBUG
        // `-screenshotCalendarFull 1`: opens the newest save's full view once saves are in.
        // `-screenshotCalendarFull 2`: zooms in after 3 s, six times slower, to film the zoom.
        if shotFull, let i = fullOrder.first {
            shotFull = false
            if UserDefaults.standard.integer(forKey: "screenshotCalendarFull") == 2 {
                Task { @MainActor in try? await Task.sleep(for: .seconds(3)); openFull(i) }
            } else { openFull(i, animated: false) }
        }
        #endif
        if WidgetLinks.shared.openSlug != nil {
            takeWidgetLink()
        } else if let slug = pendingSlug, let idx = items.firstIndex(where: { $0.slug == slug }) {
            pendingSlug = nil
            if TimeGridDates.isoWeek(items[idx].addedAt).year != year { setYear(TimeGridDates.isoWeek(items[idx].addedAt).year) }
            flyToItem(at: idx)
        } else {
            updateLabel(force: true)
        }
    }

    /// Opens the save a widget link asked for (`WidgetLinks`) in the detail view, once the
    /// calendar (not Constellation) is laid out and the save is loaded. Saves older than
    /// the launch window load the rest of the library first; relayout calls back here.
    fileprivate func takeWidgetLink() {
        guard let slug = WidgetLinks.shared.openSlug, !constellation, placed, size.width > 0 else { return }
        guard let idx = items.firstIndex(where: { $0.slug == slug }) else {
            if libraryWindow?.limit != nil { libraryWindow?.loadAll(); return }
            // Every save is loaded and it isn't there yet: at launch the folders may still be
            // read (Dec 6 2026: links opened on the Cover did nothing). Keep the link; the
            // relayout that brings new saves calls back here. Give up after a while.
            if WidgetLinks.shared.waitedTooLong { WidgetLinks.shared.openSlug = nil; return }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(WidgetLinks.patience + 1))
                if WidgetLinks.shared.openSlug == slug, WidgetLinks.shared.waitedTooLong { WidgetLinks.shared.openSlug = nil }
            }
            return
        }
        WidgetLinks.shared.openSlug = nil
        let y = TimeGridDates.isoWeek(items[idx].addedAt).year
        if y != year { setYear(y) }
        if let ci = layout.cardOfItem[idx] { openFull(ci) } else { flyToItem(at: idx) }
    }

    /// Which saved view is shown, for the layout key.
    private var showKey: Int { showSlugs.map { $0.count &* 31 &+ $0.reduce(0) { $0 ^ $1.hashValue } } ?? -1 }

    /// Kind: the row's left end (the biggest kind, its newest saves), as tall as fits.
    private func kindFitCamera() -> TimeGridCamera {
        let b = layout.members, f = frameRect(size)
        let k = max(minK(size), min(maxK(size), f.width * 0.9 / max(1, min(b.width, 24 * (Self.col + TimeGridLayout.gap))),
                                    f.height * 0.8 / max(1, b.height)))
        let x = b.minX + (f.width / 2 - Self.inset) / k - 40
        return .centred(on: CGPoint(x: x, y: b.midY), k: k, size: size)
    }

    /// Time ↔ Kind, or a different view shown: each save glides to its new spot.
    func rearrange() {
        guard size.width > 0, placed, !constellation else { return }
        leaveFull()
        filled = false
        hoverCard = nil
        if kindArrange { libraryWindow?.loadAll() }
        if showSlugs != nil { viewYearDue = true }
        // relayout() builds the new layout; put the old one back so the change animates
        let saved = layout
        layoutKey = ""
        relayout()
        let next = layout
        layout = saved
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.7)) { layout = next }
        if kindArrange { fly(to: kindFitCamera(), duration: 0.7) }
        else if layout.hasSenapso { fly(to: clamped(.centred(on: .zero, k: max(minK(size), min(cam.k, outK(layout.headerRect, size))), size: size)), duration: 0.7) }
        else { fly(to: .centred(on: CGPoint(x: layout.bounds.midX, y: layout.bounds.midY), k: minK(size), size: size), duration: 0.7) }
        labelMain = ""
        updateLabel(force: true)
        if coverNext && !kindArrange && showSlugs == nil { coverNext = false; goRecent(fill: true) }
    }

    private func setYear(_ y: Int) {
        guard y != year else { return }
        // a saved view: every year is already on the stage, one row each
        if layout.yearRows.contains(where: { $0.year == y }) { year = y; return }
        leaveFull()
        if y != homeYear { libraryWindow?.loadAll() }
        year = y
        layoutKey = ""
        relayout()
        if y != homeYear {
            filled = false
            interrupt()
            cam = clamped(.centred(on: .zero, k: max(minK(size), cam.k), size: size))
        }
        labelMain = ""
        updateLabel(force: true)
    }

    private func flyToItem(at idx: Int) {
        guard let ci = layout.cardOfItem[idx] else { return }
        let card = layout.cards[ci]
        let slug = items[idx].slug
        filled = false
        fly(to: clamped(.centred(on: CGPoint(x: card.rect.midX, y: card.rect.midY), k: outK(card.rect, size), size: size)),
            duration: 0.8) {
            glowSlug = slug
            Feel.tap(.tick)   // landed
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(900))
                if glowSlug == slug { glowSlug = nil }
            }
        }
    }

    private func flyToNews() {
        if full != nil { closeFull() }
        let order = SaveFinders.shared.newsOrder
        guard !order.isEmpty else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(60))   // the filter lands first
            for id in order {
                if let idx = items.firstIndex(where: { $0.id == id }), layout.cardOfItem[idx] != nil {
                    flyToItem(at: idx); return
                }
            }
        }
    }

    private func jump(to m: TimeGridMonth) {
        let y = TimeGridDates.isoWeek(m.newest).year
        if y != year { setYear(y) }
        if let idx = items.firstIndex(where: { $0.slug == m.slug }) {
            flyToItem(at: idx)
        } else {
            pendingSlug = m.slug
            libraryWindow?.loadAll()
        }
    }

    private func goResume(_ r: TimeGridResume) {
        if r.year != year { setYear(r.year) }
        filled = false
        fly(to: clamped(.centred(on: CGPoint(x: r.x, y: r.y), k: r.k, size: size)), duration: 0.8)
    }

    private func noteResume() {
        guard !filled, full == nil, motion == nil, size.width > 0 else { return }
        let ctr = cam.centre(size)
        if layout.hasSenapso, hypot(ctr.x, ctr.y) < layout.header.width { return }
        var best: TimeGridLayout.Group?
        var bd = CGFloat.infinity
        for g in layout.groups where g.kind == .week {
            let d = max(0, g.x - ctr.x, ctr.x - g.x - g.width) + max(0, g.top - ctr.y, ctr.y - g.bottom)
            if d < bd { bd = d; best = g }
        }
        guard let best, bd <= 2000 else { return }
        TimeGridResume(year: year, x: ctr.x, y: ctr.y, k: cam.k,
                       title: best.short + (year != homeYear ? " \(year)" : "")).save()
    }

    /// The launch loads only the newest weeks (LibraryWindow): load more once the
    /// screen reaches weeks older than what's loaded, 1,500 saves at a time.
    private func growWindowIfNeeded() {
        guard let libraryWindow, libraryWindow.limit != nil, let oldest = items.last?.addedAt, size.width > 0 else { return }
        let view = cam.toWorld(CGRect(origin: .zero, size: size).insetBy(dx: -size.width, dy: -size.height))
        let reached = layout.groups.contains { g in
            g.kind == .week && g.start < oldest
                && g.x < view.maxX && g.x + g.width > view.minX && g.top < view.maxY && g.bottom > view.minY
        }
        if reached || year != homeYear { libraryWindow.gridReached(index: items.count, loaded: items.count) }
    }

    // MARK: - Label

    /// The view pill names the view ("All", "Aampe"); the arrange pill names the arrangement
    /// and, in Time or Kind, the year or kind in view (Arjun, Dec 3 2026).
    private func updateLabel(force: Bool = false) {
        guard !filled, full == nil, size.width > 0, !layout.cards.isEmpty || layout.hasSenapso else {
            if filled { lastLabelAt = .now }
            return
        }
        lastLabelAt = .now
        var main: String, sub = ""
        if layout.isConstellation, let con = CanvasStore.shared.con {
            main = con.name
        } else {
            main = CanvasStore.shared.showName
            if layout.isKind {
                let c = currentCam(at: .now)
                let mid = c.toWorld(CGRect(x: size.width * 0.2, y: size.height * 0.2, width: size.width * 0.6, height: size.height * 0.6))
                sub = layout.band(at: mid.midX)?.name ?? layout.bands.first?.name ?? ""
            } else if !layout.yearRows.isEmpty {
                // a saved view: the year of the row in the middle of the screen
                sub = String(layout.year(atY: currentCam(at: .now).centre(size).y))
            } else {
                sub = String(year)
            }
        }
        if main != labelMain || sub != labelSub {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                labelMain = main
                labelSub = sub
            }
        }
    }

    #if DEBUG
    /// `-scaleCheck -screenshotCleanStore -screenshotCalendar`: ScaleCheck visits every
    /// week, alternating card zoom and the painted far zoom.
    private func installScaleCheck() {
        guard ScaleCheck.isEnabled else { return }
        ScaleCheck.weekKeys = { layout.groups.filter { $0.kind == .week }.map(\.text) }
        ScaleCheck.scrollToWeek = { key in
            guard let g = layout.groups.first(where: { $0.kind == .week && $0.text == key }) else { return }
            interrupt()
            filled = false
            let far = (layout.groups.firstIndex { $0.text == key } ?? 0) % 2 == 1
            cam = clamped(.centred(on: CGPoint(x: g.x + g.width / 2, y: (g.top + g.bottom) / 2),
                                   k: far ? max(minK(size), 0.08) : 0.6, size: size))
            settled()
        }
    }
    #endif

    // MARK: - Months + taglines

    private func refreshMonths() async {
        let container = context.container
        saves = await Task.detached(priority: .utility) { Self.allSaves(container: container) }.value
        rebuildMonths()
    }

    /// The jump menu's months and the view menu's counts: the saves the library on show
    /// holds (the Mac: only items in the added folders), and in a saved view only its saves.
    private func rebuildMonths() {
        var list = saves
        if FolderSources.showsOnlyFolders {
            let held = FolderSources.shared.held
            list = list.filter { held.contains($0.id) }
        }
        shownSlugSet = Set(list.map(\.slug))
        if let only = showSlugs { list = list.filter { only.contains($0.slug) } }
        months = TimeGridMonth.index(list.map { ($0.slug, $0.date) })
    }

    /// How many saves view `id` shows (nil until its saves are known).
    private func viewCount(_ id: String) -> Int? {
        guard let list = store.slugs(of: id) else { return nil }
        return Set(list).reduce(0) { $0 + (shownSlugSet.contains($1) ? 1 : 0) }
    }

    /// Every save's slug, id and date, read on a background context so the jump menu and
    /// the view counts cover the whole library while the launch window holds the newest weeks.
    nonisolated private static func allSaves(container: ModelContainer) -> [TimeGridSave] {
        let ctx = ModelContext(container)
        var d = FetchDescriptor<Item>()
        d.propertiesToFetch = [\.id, \.slug, \.addedAt]
        let all = (try? ctx.fetch(d)) ?? []
        return all.map { TimeGridSave(slug: $0.slug, id: $0.id.uuidString.lowercased(), date: $0.addedAt) }
    }

    /// A saved view opens on the year of its newest save when the year on show holds none
    /// of them (web `pickYear`). Saves older than the launch window load first.
    private func pickViewYear() {
        guard viewYearDue else { return }
        guard let only = showSlugs, !kindArrange, !constellation else { viewYearDue = false; return }
        var newest: Date?
        for item in items where only.contains(item.slug) {
            if TimeGridDates.isoWeek(item.addedAt).year == year { viewYearDue = false; return }
            if newest.map({ item.addedAt > $0 }) ?? true { newest = item.addedAt }
        }
        if let newest {
            // the launch window loads newest first, so the newest loaded save is the newest
            viewYearDue = false
            year = TimeGridDates.isoWeek(newest).year
        } else if let libraryWindow, libraryWindow.limit != nil {
            libraryWindow.loadAll()   // relayout comes back here once the rest is loaded
        } else {
            viewYearDue = false       // the view holds nothing the library shows
        }
    }

    private func rotateTaglines() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(4))
            guard layout.hasSenapso, size.width > 0 else { continue }
            let r = cam.toScreen(layout.headerRect)
            // Only when the tagline shows, so an idle app doesn't redraw for nothing.
            if 3 * cam.k >= 9, r.maxX > 0, r.minX < size.width, r.maxY > 0, r.minY < size.height {
                tagIndex = (tagIndex + 1) % Self.taglines.count
            }
        }
    }
}

// MARK: - Cards layer

struct TimeGridPlaced {
    let item: Item
    let rect: CGRect
    let miss: Bool
    let glow: Bool
    var ghost = false
    let slot: TimeGridCoverSlot
    let color: Color
}

/// The cards near the screen, laid out at about screen size (TimeGridView.layoutZoom);
/// the camera scales the small leftover and moves the layer.
/// Equatable on a token so a pan that shows the same cards skips this body.
struct TimeGridCards: View, Equatable {
    struct Token: Equatable {
        let ids: [Int]
        let bucket: CGFloat
        let k0: CGFloat
        let overlays: Bool
        let matchVersion: Int
        let glow: String?
        let year: Int
        let count: Int
        /// Where the shown cards sit: Constellation moves cards without changing which ones show.
        var spots = 0
    }

    let placed: [TimeGridPlaced]
    let token: Token
    let columnWidth: CGFloat
    let overlays: Bool
    let gridColumns: Int
    let onOpen: (Item) -> Void

    @Environment(\.appTheme) private var theme

    nonisolated static func == (a: TimeGridCards, b: TimeGridCards) -> Bool { a.token == b.token }

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(placed, id: \.item.id) { p in
                TimeGridCard(p: p, columns: overlays ? gridColumns : 12, columnWidth: columnWidth, onOpen: onOpen)
                    .equatable()
                    .frame(width: p.rect.width, height: p.rect.height, alignment: .top)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .overlay {
                        if p.glow {
                            RoundedRectangle(cornerRadius: 4, style: .continuous).stroke(theme.accentColor, lineWidth: 2)
                        }
                    }
                    .overlay {
                        if p.ghost {
                            RoundedRectangle(cornerRadius: 6, style: .continuous).inset(by: -3)
                                .stroke(theme.textDim, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                        }
                    }
                    .opacity(p.miss ? 0.12 : p.ghost ? 0.5 : 1)
                    .offset(x: p.rect.minX, y: p.rect.minY)
            }
        }
    }
}

/// One calendar card. Equatable on what it shows, so a zoom or a card coming into view
/// re-lays the others without rebuilding them (their size is set outside; in the calendar
/// `columnWidth` doesn't change what a card draws).
struct TimeGridCard: View, Equatable {
    let p: TimeGridPlaced
    let columns: Int
    let columnWidth: CGFloat
    let onOpen: (Item) -> Void

    nonisolated static func == (a: TimeGridCard, b: TimeGridCard) -> Bool {
        a.p.item === b.p.item && a.p.slot === b.p.slot && a.columns == b.columns && a.p.color == b.p.color
    }

    var body: some View {
        ItemCardView(item: p.item, resolvedColumns: columns, columnWidth: columnWidth,
                     grid: .init(slot: p.slot, color: p.color), onOpen: { onOpen(p.item) })
    }
}

/// A press of the full view's bar buttons, passed down to the calendar.
struct TimeGridStep: Equatable {
    let id: Int
    /// -1 older, +1 newer, 0 back to the calendar.
    let delta: Int
}

// MARK: - Far-zoom pictures

/// Small cover bitmaps for the painted far zoom (web `keepBitmap`): 64 px, at most
/// 700 kept. The cover bytes are read and decoded on a background context that is
/// thrown away after each batch, so the far zoom never keeps full-size covers in
/// memory or reads them on the main thread.
@MainActor @Observable
final class TimeGridThumbs {
    private(set) var version = 0
    @ObservationIgnored private var images: [UUID: CGImage] = [:]
    @ObservationIgnored private var order: [UUID] = []
    @ObservationIgnored private var failed: Set<UUID> = []
    @ObservationIgnored private var pending: [UUID] = []
    @ObservationIgnored private var inFlight: Set<UUID> = []
    @ObservationIgnored private var busy = false
    @ObservationIgnored private var bumpPending = false
    /// 64 px covers a painted column up to 32pt at 2x; far zoom never needs more.
    static let cap = 2500   // ~30 MB: a whole zoomed-out year stays drawn while panning
    static let pixels = 64
    static let batch = 96

    /// Folder covers iCloud hasn't brought here yet: tried again after this time.
    @ObservationIgnored private var waitUntil: [UUID: Date] = [:]

    func image(_ id: UUID) -> CGImage? { images[id] }
    func needs(_ id: UUID) -> Bool {
        images[id] == nil && !failed.contains(id) && !inFlight.contains(id) && (waitUntil[id].map { $0 < .now } ?? true)
    }

    /// What's on screen now replaces whatever was still waiting.
    func load(_ ids: [UUID], container: ModelContainer) {
        pending = ids.filter { needs($0) }
        pump(container)
    }

    private func pump(_ container: ModelContainer) {
        guard !busy, !pending.isEmpty else { return }
        let ids = Array(pending.prefix(Self.batch))
        pending.removeFirst(ids.count)
        busy = true
        inFlight.formUnion(ids)
        Task { @MainActor in
            let began = ContinuousClock.now
            let (got, waiting) = await Task.detached(priority: .utility) { Self.decodeBatch(ids, container: container) }.value
            ThumbDiskCache.note(asked: ids.count, got: got.count, waiting: waiting.count, took: ContinuousClock.now - began)
            for (id, img) in got { keep(id, img) }
            for id in waiting { waitUntil[id] = .now + 3 }
            for id in ids where images[id] == nil && !waiting.contains(id) { failed.insert(id) }
            if !waiting.isEmpty { retryLater() }
            inFlight.subtract(ids)
            busy = false
            bump()
            pump(container)
        }
    }

    private func keep(_ id: UUID, _ img: CGImage) {
        images[id] = img
        order.append(id)
        if order.count > Self.cap {
            let drop = order.prefix(order.count - Self.cap)
            for d in drop { images[d] = nil }
            order.removeFirst(drop.count)
        }
    }

    /// One redraw per batch of arrivals, not one per picture.
    private func bump() {
        guard !bumpPending else { return }
        bumpPending = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(120))
            bumpPending = false
            version &+= 1
        }
    }

    /// A redraw once waiting covers may have arrived, so they're asked for again.
    private func retryLater() {
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            version &+= 1
        }
    }

    /// The decoded thumbnails, and the items whose folder cover isn't on this device yet.
    /// What to read comes off the database one item at a time; the pictures are then made
    /// on every core, and each one is kept on disk (`ThumbDiskCache`), so the next launch
    /// reads a tiny file instead of decoding the cover again (as Finder keeps its icons).
    nonisolated static func decodeBatch(_ ids: [UUID], container: ModelContainer) -> ([(UUID, CGImage)], Set<UUID>) {
        struct Job { let id: UUID; let key: String?; let file: URL? }
        let ctx = ModelContext(container)
        ctx.autosaveEnabled = false
        let d = FetchDescriptor<Item>(predicate: #Predicate { ids.contains($0.id) })
        let found = (try? ctx.fetch(d)) ?? []
        var jobs: [Job] = []
        var datas: [UUID: [Data]] = [:]
        for item in found {
            // Same pick as `Item.coverImage` (primary first), without its main-actor cache.
            let imgs = (item.images ?? []).sorted { $0.isPrimary && !$1.isPrimary }
            let file = FolderCovers.shared.url(for: item.id)
            let key = imgs.isEmpty ? file.flatMap { ThumbDiskCache.fileKey(item.id, $0) }
                                   : ThumbDiskCache.itemKey(item.id, updated: item.updatedAt)
            // Bytes are read here (the context isn't shared across threads), but only
            // when the disk copy is missing.
            if let key, ThumbDiskCache.has(key) {
                jobs.append(Job(id: item.id, key: key, file: file))
                continue
            }
            datas[item.id] = imgs.compactMap { $0.data }.filter { !$0.isEmpty }
            jobs.append(Job(id: item.id, key: key, file: file))
        }
        let lock = NSLock()
        var out: [(UUID, CGImage)] = []
        var waiting = Set<UUID>()
        let todo = jobs, bytes = datas
        DispatchQueue.concurrentPerform(iterations: todo.count) { i in
            let job = todo[i]
            var made: CGImage? = job.key.flatMap(ThumbDiskCache.read)
            let fromDisk = made != nil
            var away = false
            if made == nil {
                for data in bytes[job.id] ?? [] {
                    made = autoreleasepool { thumb(data) }
                    if made != nil { break }
                }
            }
            // No bytes in the library: the cover file in the folder.
            if made == nil, let url = job.file {
                made = CoverImageCache.fileThumbnail(url, maxPixels: pixels)
                if made == nil, !FolderCovers.isLocal(url) {
                    try? FileManager.default.startDownloadingUbiquitousItem(at: url)
                    away = true
                }
            }
            if !fromDisk, let made, let key = job.key { ThumbDiskCache.write(made, key: key) }
            if fromDisk { ThumbDiskCache.hit() }
            lock.withLock {
                if let made { out.append((job.id, made)) }
                if away { waiting.insert(job.id) }
            }
        }
        return (out, waiting)
    }

    nonisolated private static func thumb(_ data: Data) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
        ]
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let t = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else {
            return CoverImageCache.svgThumbnail(data: data, maxPixels: pixels)
        }
        return CoverImageCache.ownPixels(t)
    }
}

/// Far-zoom thumbnails kept on disk between launches (Caches/thumbs-64), one small PNG a
/// card, named by what it was made from: the item and its last change for stored bytes,
/// the cover file's size and date for a folder cover. A changed cover gets a new name, so
/// a stale picture is never shown. A file iCloud took away still shows its kept thumbnail.
nonisolated enum ThumbDiskCache {
    static let folder: URL? = {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let dir = caches.appendingPathComponent("thumbs-64", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static func itemKey(_ id: UUID, updated: Date) -> String {
        "\(id.uuidString)-u\(Int(updated.timeIntervalSince1970))"
    }

    static func fileKey(_ id: UUID, _ url: URL) -> String? {
        var url = url
        url.removeAllCachedResourceValues()   // a URL keeps what it read last time
        guard let v = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = v.fileSize, let date = v.contentModificationDate else { return nil }
        return "\(id.uuidString)-f\(size)-\(Int(date.timeIntervalSince1970 * 1000))"
    }

    static func url(_ key: String) -> URL? { folder?.appendingPathComponent(key + ".png") }

    static func has(_ key: String) -> Bool { url(key).map { FileManager.default.fileExists(atPath: $0.path) } ?? false }

    static func read(_ key: String) -> CGImage? {
        guard let url = url(key), let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
        return CGImageSourceCreateImageAtIndex(src, 0, options as CFDictionary)
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var hits = 0
    nonisolated(unsafe) private static var started: ContinuousClock.Instant?
    static func hit() { lock.withLock { hits += 1 } }

    /// Application Support/thumbs-last.txt, for the first 3 minutes after launch: each
    /// far-zoom batch, how many came from disk and how long it took.
    static func note(asked: Int, got: Int, waiting: Int, took: Duration) {
        let (h, first): (Int, ContinuousClock.Instant) = lock.withLock {
            let h = hits; hits = 0
            if started == nil { started = .now }
            return (h, started!)
        }
        guard ContinuousClock.now - first < .seconds(180),
              let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let ms = Int(took.components.seconds * 1_000 + took.components.attoseconds / 1_000_000_000_000_000)
        let since = Int((ContinuousClock.now - first).components.seconds)
        let line = "\(ISO8601DateFormatter().string(from: .now)) t=\(since)s asked=\(asked) got=\(got) from_disk=\(h) waiting=\(waiting) ms=\(ms)\n"
        let url = dir.appendingPathComponent("thumbs-last.txt")
        if since > 0, let f = try? FileHandle(forWritingTo: url), (try? f.seekToEnd()) ?? 0 < 200_000 {
            f.write(Data(line.utf8)); try? f.close()
        } else {
            try? line.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    static func write(_ image: CGImage, key: String) {
        guard let url = url(key),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
    }
}

/// One calendar card's picture. Each card watches only its own slot, so a picture that
/// lands redraws that card and nothing else.
@MainActor @Observable
final class TimeGridCoverSlot {
    var image: CGImage?
    /// The save has no picture to show (its card is the imageless tile).
    var none = false
    /// Width tier `image` was made for (`TimeGridCovers.tiers`), 0 = none yet.
    @ObservationIgnored var px = 0
    @ObservationIgnored var bytes = 0
    @ObservationIgnored var stamp = 0
}

/// Near zoom: the calendar cards' pictures. Each is made once per size tier, off the main
/// thread on every core, nearest the middle of the screen first, and kept on disk
/// (`CoverTierDisk`), so the next launch reads a small file instead of the full cover.
/// Tiers double (128 to 2048 px wide), so a card's bitmap is never smaller than it is
/// drawn and never more than twice its size: a pinch inside a tier decodes nothing, and
/// crossing one keeps the old bitmap on screen until the sharper one lands. Bitmaps are
/// held here under a byte budget; the cards in view are never let go (Dec 6 2026).
@MainActor @Observable
final class TimeGridCovers {
    private(set) var version = 0
    @ObservationIgnored private var slots: [UUID: TimeGridCoverSlot] = [:]
    @ObservationIgnored private var held: Set<UUID> = []
    @ObservationIgnored private var heldBytes = 0
    @ObservationIgnored private var clock = 0
    @ObservationIgnored private var inView: [UUID] = []
    @ObservationIgnored private var inViewSet: Set<UUID> = []
    @ObservationIgnored private var tier = 512
    @ObservationIgnored private var pending: [UUID] = []
    @ObservationIgnored private var inFlight: Set<UUID> = []
    /// Batches running at once: a small batch is mostly the database fetch, so a few
    /// overlap to keep every core busy.
    @ObservationIgnored private var running = 0
    static let lanes = 3
    /// The tier an item's picture couldn't be made at (unreadable bytes).
    @ObservationIgnored private var failedAt: [UUID: Int] = [:]
    /// Folder covers iCloud hasn't brought here yet: tried again after this time.
    @ObservationIgnored private var waitUntil: [UUID: Date] = [:]
    @ObservationIgnored private var pressure: DispatchSourceMemoryPressure?
    /// When the cards in view stopped all being sharp (for the log).
    @ObservationIgnored private var softSince: ContinuousClock.Instant?
    @ObservationIgnored var audit = Audit()

    /// Every frame the calendar draws while the test zoom runs, near or far.
    func tick(painting: Bool) {
        guard audit.on else { return }
        audit.frames += 1
        if painting { audit.painted += 1 }
        let now = ContinuousClock.now
        if let last = audit.last { audit.maxGapMs = max(audit.maxGapMs, GridLog.ms(now - last)) }
        audit.last = now
    }
    @ObservationIgnored private var loggedFirst = false

    static let tiers = [128, 256, 512, 1024, 2048]
    /// ~256 MB, less on a device with under 8 GB.
    static let budget = Int(min(256 << 20, ProcessInfo.processInfo.physicalMemory / 32))
    static let batch = max(8, ProcessInfo.processInfo.activeProcessorCount * 2)

    static func tier(forWidthPixels w: CGFloat) -> Int { tiers.first { CGFloat($0) >= w } ?? tiers.last! }

    init() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.evict(to: 0) } }
        source.resume()
        pressure = source
        CoverTierDisk.trimSoon()
    }

    func slot(_ id: UUID) -> TimeGridCoverSlot {
        if let s = slots[id] { return s }
        let s = TimeGridCoverSlot()
        slots[id] = s
        return s
    }

    private func needs(_ id: UUID, _ tier: Int) -> Bool {
        if let s = slots[id], s.none || s.px >= tier { return false }
        if inFlight.contains(id) { return false }
        if let f = failedAt[id], f <= tier { return false }
        if let w = waitUntil[id], w > .now { return false }
        return true
    }

    private func sharp(_ id: UUID, _ tier: Int) -> Bool {
        guard let s = slots[id] else { return false }
        return s.none || s.px >= tier || failedAt[id] != nil || waitUntil[id] != nil
    }

    /// The cards in view, nearest the middle first, and the tier they're drawn at.
    /// What's on screen now replaces whatever was still waiting.
    func load(_ ids: [UUID], tier: Int, drawn: CGFloat = 0, onScreen: Set<UUID> = [], container: ModelContainer) {
        if !loggedFirst { loggedFirst = true; GridLog.line("first cards placed=\(ids.count) tier=\(tier) batch=\(Self.batch) budget=\(Self.budget >> 20)MB") }
        inView = ids
        inViewSet = Set(ids)
        self.tier = tier
        // Cards with no picture yet come before sharper copies of ones already drawn.
        let want = ids.filter { needs($0, tier) }
        pending = want.filter { slots[$0]?.image == nil } + want.filter { slots[$0]?.image != nil }
        if audit.on {
            var blank = 0, soft = 0
            for id in ids where onScreen.contains(id) {
                let s = slots[id]
                if s?.none == true || failedAt[id] != nil || waitUntil[id] != nil { continue }
                // soft: the picture is narrower than the card is drawn (really low-res)
                if s?.image == nil { blank += 1 } else if CGFloat(s?.image?.width ?? 0) < drawn - 1 && (s?.px ?? 0) < tier { soft += 1 }
            }
            audit.loads += 1
            audit.maxBlank = max(audit.maxBlank, blank)
            audit.maxSoft = max(audit.maxSoft, soft)
            if blank > 0 { audit.blankFrames += 1 }
            if soft > 0 { audit.softFrames += 1 }
        }
        if softSince == nil, ids.contains(where: { !sharp($0, tier) }) { softSince = .now }
        pump(container)
    }

    /// Every card in view has its picture at the sharp size (or has none to show).
    var allSharp: Bool { inView.allSatisfy { sharp($0, tier) } }

    private func pump(_ container: ModelContainer) {
        while running < Self.lanes, !pending.isEmpty { startBatch(container) }
    }

    private func startBatch(_ container: ModelContainer) {
        let ids = Array(pending.prefix(Self.batch))
        pending.removeFirst(ids.count)
        let tier = self.tier
        running += 1
        inFlight.formUnion(ids)
        Task { @MainActor in
            let began = ContinuousClock.now
            let r = await Task.detached(priority: .userInitiated) { Self.makeBatch(ids, tier: tier, container: container) }.value
            for (pid, n) in r.bytes { ItemImage.noteRenderableBytes(n, for: pid) }
            for pid in r.unreadable { ItemImage.noteNotRenderable(pid) }
            for (id, img) in r.images { keep(id, img, tier: tier) }
            for id in r.none { slot(id).none = true }
            for id in r.failed { failedAt[id] = tier }
            for id in r.waiting { waitUntil[id] = .now + 3 }
            inFlight.subtract(ids)
            running -= 1
            GridLog.line("batch tier=\(tier) asked=\(ids.count) disk=\(r.fromDisk) made=\(r.made) none=\(r.none.count) waiting=\(r.waiting.count) failed=\(r.failed.count) ms=\(GridLog.ms(ContinuousClock.now - began)) held=\(heldBytes >> 20)MB")
            if heldBytes > Self.budget { evict(to: Self.budget * 9 / 10) }
            if let since = softSince, allSharp {
                GridLog.line("sharp visible=\(inView.count) tier=\(tier) took_ms=\(GridLog.ms(ContinuousClock.now - since))")
                softSince = nil
            }
            if !r.waiting.isEmpty {
                // Asked again once iCloud may have brought them.
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(3))
                    for id in r.waiting where (waitUntil[id] ?? .distantFuture) <= .now { waitUntil[id] = nil }
                    version &+= 1
                }
            }
            pump(container)
        }
    }

    private func keep(_ id: UUID, _ img: CGImage, tier: Int) {
        let s = slot(id)
        // A bigger one already here (made for a closer zoom) stays: it's sharp at this size too.
        guard s.px < tier else { return }
        let bytes = img.bytesPerRow * img.height
        heldBytes += bytes - s.bytes
        s.image = img
        s.px = tier
        s.bytes = bytes
        clock += 1
        s.stamp = clock
        held.insert(id)
    }

    /// Lets go of the bitmaps longest out of view until `limit` bytes are held. Cards in
    /// view are never let go.
    private func evict(to limit: Int) {
        guard heldBytes > limit else { return }
        let out = held.filter { !inViewSet.contains($0) }.sorted { (slots[$0]?.stamp ?? 0) < (slots[$1]?.stamp ?? 0) }
        var dropped = 0
        for id in out where heldBytes > limit {
            guard let s = slots[id] else { continue }
            heldBytes -= s.bytes
            s.image = nil
            s.px = 0
            s.bytes = 0
            held.remove(id)
            dropped += 1
        }
        GridLog.line("evict dropped=\(dropped) held=\(heldBytes >> 20)MB limit=\(limit >> 20)MB")
    }

    /// Cards in view without a picture (blank) or below the sharp size (soft), counted on
    /// every frame while the test zoom runs (`-gridBench`).
    struct Audit {
        var on = false
        var frames = 0, loads = 0, painted = 0, blankFrames = 0, softFrames = 0, maxBlank = 0, maxSoft = 0, maxGapMs = 0
        var last: ContinuousClock.Instant?
    }

    struct Batch: @unchecked Sendable {
        var images: [(UUID, CGImage)] = []
        var none: [UUID] = []
        var waiting: [UUID] = []
        var failed: [UUID] = []
        var bytes: [(PersistentIdentifier, Int)] = []
        var unreadable: [PersistentIdentifier] = []
        var fromDisk = 0
        var made = 0
    }

    /// What to read comes off the database one item at a time (a context isn't shared
    /// across threads), reading cover bytes only when the disk copy is missing; the
    /// pictures are then made on every core.
    nonisolated static func makeBatch(_ ids: [UUID], tier: Int, container: ModelContainer) -> Batch {
        struct Job { let id: UUID; let key: String?; let file: URL?; let datas: [Data]; var disk = false }
        let ctx = ModelContext(container)
        ctx.autosaveEnabled = false
        let d = FetchDescriptor<Item>(predicate: #Predicate { ids.contains($0.id) })
        let found = (try? ctx.fetch(d)) ?? []
        var out = Batch()
        var jobs: [Job] = []
        for item in found {
            // Same pick as `Item.coverImage` (primary first), without the main actor.
            let imgs = (item.images ?? []).sorted { $0.isPrimary && !$1.isPrimary }
            let file = FolderCovers.shared.url(for: item.id)
            let base = imgs.isEmpty ? file.flatMap { ThumbDiskCache.fileKey(item.id, $0) }
                                    : ThumbDiskCache.itemKey(item.id, updated: item.updatedAt)
            let key = base.map { "\($0)-w\(tier)" }
            if let key, CoverTierDisk.has(key) {
                jobs.append(Job(id: item.id, key: key, file: file, datas: [], disk: true))
                continue
            }
            var datas: [Data] = []
            for image in imgs {
                autoreleasepool {
                    guard let data = image.data, !data.isEmpty,
                          image.sourceURL != nil || CoverImageDecoder.canDecode(data) else {
                        out.unreadable.append(image.persistentModelID)
                        return
                    }
                    out.bytes.append((image.persistentModelID, data.count))
                    datas.append(data)
                }
            }
            if datas.isEmpty && file == nil { out.none.append(item.id); continue }
            jobs.append(Job(id: item.id, key: key, file: file, datas: datas))
        }
        let lock = NSLock()
        let todo = jobs
        DispatchQueue.concurrentPerform(iterations: todo.count) { i in
            let job = todo[i]
            var made: CGImage?
            var fromDisk = false, away = false, alpha = false
            if job.disk, let key = job.key {
                made = CoverTierDisk.read(key)
                fromDisk = made != nil
            }
            if made == nil {
                for data in job.datas {
                    if let r = autoreleasepool(invoking: { tierImage(data: data, width: tier) }) { made = r.0; alpha = r.1; break }
                }
            }
            // No bytes in the library: the cover file in the folder. Not on this device
            // yet: asked for, and the card keeps its colour until it arrives.
            if made == nil, !job.disk, let url = job.file {
                if FolderCovers.isLocal(url) {
                    if let r = autoreleasepool(invoking: { tierImage(url: url, width: tier) }) { made = r.0; alpha = r.1 }
                } else {
                    try? FileManager.default.startDownloadingUbiquitousItem(at: url)
                    away = true
                }
            }
            if let made, !fromDisk, let key = job.key { CoverTierDisk.write(made, key: key, alpha: alpha) }
            lock.withLock {
                if let made {
                    out.images.append((job.id, made))
                    if fromDisk { out.fromDisk += 1 } else { out.made += 1 }
                } else if away {
                    out.waiting.append(job.id)
                } else if job.disk {
                    // The kept file couldn't be read (and is gone): made again when next asked.
                } else {
                    out.failed.append(job.id)
                }
            }
        }
        return out
    }

    nonisolated static func tierImage(data: Data, width: Int) -> (CGImage, Bool)? {
        if let src = CGImageSourceCreateWithData(data as CFData, nil), let r = tierImage(src, width: width) { return r }
        return CoverImageCache.svgThumbnail(data: data, maxPixels: width).map { ($0, true) }
    }

    nonisolated static func tierImage(url: URL, width: Int) -> (CGImage, Bool)? {
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil), let r = tierImage(src, width: width) { return r }
        return CoverImageCache.svgThumbnail(url, maxPixels: width).map { ($0, true) }
    }

    /// The picture `width` pixels wide (its long side scaled to match), never bigger than
    /// the original, and whether it has see-through parts.
    nonisolated static func tierImage(_ src: CGImageSource, width: Int) -> (CGImage, Bool)? {
        var long = width
        if let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int, w > 0, h > 0 {
            // EXIF orientations 5–8 swap width and height.
            let turned = (5...8).contains(p[kCGImagePropertyOrientation] as? Int ?? 1)
            let (ww, hh) = turned ? (h, w) : (w, h)
            long = min(max(ww, hh), Int((CGFloat(width) * max(1, CGFloat(hh) / CGFloat(ww))).rounded(.up)))
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: long,
        ]
        guard let t = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else { return nil }
        let alpha: Bool
        switch t.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: alpha = false
        default: alpha = true
        }
        return CoverImageCache.ownPixels(t).map { ($0, alpha) }
    }
}

/// The calendar's sharp pictures kept between launches (Caches/covers-tier, which the
/// system may empty when space runs low): named like `ThumbDiskCache` plus the tier
/// ("-w512"), JPEG (quality 0.85) when the picture is opaque, PNG when it has see-through
/// parts. Kept under 250 MB: past that, the oldest go first.
nonisolated enum CoverTierDisk {
    static let folder: URL? = {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let dir = caches.appendingPathComponent("covers-tier", isDirectory: true)
        // `-gridCold`: start empty, to time a first launch.
        if ProcessInfo.processInfo.arguments.contains("-gridCold") { try? FileManager.default.removeItem(at: dir) }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
    static let cap = 250 << 20

    static func url(_ key: String, alpha: Bool) -> URL? { folder?.appendingPathComponent(key + (alpha ? ".png" : ".jpg")) }

    private static func existing(_ key: String) -> URL? {
        for a in [false, true] {
            if let u = url(key, alpha: a), FileManager.default.fileExists(atPath: u.path) { return u }
        }
        return nil
    }

    static func has(_ key: String) -> Bool { existing(key) != nil }

    static func read(_ key: String) -> CGImage? {
        guard let u = existing(key), let src = CGImageSourceCreateWithURL(u as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
        guard let img = CGImageSourceCreateImageAtIndex(src, 0, options as CFDictionary) else {
            try? FileManager.default.removeItem(at: u)   // unreadable: made again
            return nil
        }
        return img
    }

    static func write(_ image: CGImage, key: String, alpha: Bool) {
        guard let u = url(key, alpha: alpha),
              let dest = CGImageDestinationCreateWithURL(u as CFURL, (alpha ? "public.png" : "public.jpeg") as CFString, 1, nil) else { return }
        let props: [CFString: Any] = alpha ? [:] : [kCGImageDestinationLossyCompressionQuality: 0.85]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        CGImageDestinationFinalize(dest)
    }

    /// Past the cap, deletes the oldest files down to 200 MB, in the background.
    static func trimSoon() {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 30) {
            guard let folder else { return }
            let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
            guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys) else { return }
            var list: [(URL, Int, Date)] = []
            var total = 0
            for f in files {
                let v = try? f.resourceValues(forKeys: Set(keys))
                let n = v?.fileSize ?? 0
                total += n
                list.append((f, n, v?.contentModificationDate ?? .distantPast))
            }
            GridLog.line("disk files=\(list.count) MB=\(total >> 20)")
            guard total > cap else { return }
            for (f, n, _) in list.sorted(by: { $0.2 < $1.2 }) where total > 200 << 20 {
                try? FileManager.default.removeItem(at: f)
                total -= n
            }
        }
    }
}

/// Application Support/grid-last.txt, for the first 5 minutes after launch: each batch of
/// calendar pictures (from disk or made, how long), when the cards in view all turned
/// sharp, and the test zoom's counts (`-gridBench`). Read on a device with devicectl.
nonisolated enum GridLog {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var fresh = true

    /// Seconds since this process started.
    static func sinceLaunch() -> Double {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return 0 }
        let t = info.kp_proc.p_un.__p_starttime
        return Date().timeIntervalSince1970 - (Double(t.tv_sec) + Double(t.tv_usec) / 1e6)
    }

    static func ms(_ d: Duration) -> Int {
        Int(d.components.seconds * 1_000 + d.components.attoseconds / 1_000_000_000_000_000)
    }

    static func line(_ text: String) {
        let t = sinceLaunch()
        guard t < 300, let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let line = String(format: "t=%.2fs ", t) + text + "\n"
        let url = dir.appendingPathComponent("grid-last.txt")
        lock.withLock {
            if !fresh, let f = try? FileHandle(forWritingTo: url), (try? f.seekToEnd()) ?? 0 < 400_000 {
                f.write(Data(line.utf8)); try? f.close()
            } else {
                fresh = false
                try? line.write(to: url, atomically: true, encoding: .utf8)
            }
        }
    }
}

// MARK: - Picture timing test

extension TimeGridView {
    /// `-gridBench` (any build): once the calendar is up, a scripted look at the cards that
    /// logs to grid-last.txt and saves screenshots (Application Support/grid-shot-*.png):
    /// A, the newest saves at a 160-pt column, until every picture in view is sharp; B, a
    /// 1.5 s zoom in to the closest grid zoom, counting blank and soft cards on each frame;
    /// C, the same zoom back out; D, a zoom out to a 40-pt column (the most cards). The task only waits (it holds an old copy of the view);
    /// `gridBench` runs each step on the live one.
    func gridBenchWait() async {
        guard ProcessInfo.processInfo.arguments.contains("-gridBench") else { return }
        try? await Task.sleep(for: .seconds(4))
        if ProcessInfo.processInfo.arguments.contains("-gridBenchAll") {
            benchStep = 100
            try? await Task.sleep(for: .seconds(12))
        }
        benchStep = 1
        await waitSharp("A")
        benchStep = 2
        try? await Task.sleep(for: .seconds(1.7))
        benchStep = 3
        Self.gridShot("B0")
        await waitSharp("B")
        benchStep = 4
        try? await Task.sleep(for: .seconds(1.7))
        benchStep = 5
        Self.gridShot("C")
        await waitSharp("C")
        benchStep = 6
        try? await Task.sleep(for: .seconds(1.7))
        benchStep = 7
        Self.gridShot("D0")
        await waitSharp("D")
        GridLog.line("bench done")
    }

    private func waitSharp(_ name: String) async {
        let began = ContinuousClock.now
        while ContinuousClock.now - began < .seconds(30) {
            if covers.allSharp { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        GridLog.line("bench \(name) sharp=\(covers.allSharp) wait_ms=\(GridLog.ms(ContinuousClock.now - began))")
        try? await Task.sleep(for: .milliseconds(300))
        Self.gridShot(name)
    }

    fileprivate func benchHooks<V: View>(_ v: V) -> some View {
        v.task { await gridBenchWait() }
            .onChange(of: benchStep) { _, n in gridBench(n) }
    }

    func gridBench(_ step: Int) {
        let kNear = 160 / TimeGridView.col   // a column 160 pt wide
        let kClose = size.width * 0.9 / TimeGridView.col
        switch step {
        case 100:
            libraryWindow?.loadAll()
            GridLog.line("bench loading the whole library (\(items.count) loaded)")
        case 1:
            full = nil
            filled = false
            // -gridBenchAll: the busiest week of the whole library; else the newest save.
            let all = ProcessInfo.processInfo.arguments.contains("-gridBenchAll")
            var pick: Int?
            if all {
                var perWeek: [Int: [Int]] = [:]
                for i in layout.cards.indices { perWeek[Int(layout.cards[i].date.timeIntervalSince1970 / 604_800), default: []].append(i) }
                pick = perWeek.values.max(by: { $0.count < $1.count })?.first
            }
            guard let newest = pick ?? layout.cards.indices.max(by: { layout.cards[$0].date < layout.cards[$1].date }) else { return }
            let r = layout.cards[newest].rect
            interrupt()
            cam = .centred(on: CGPoint(x: r.midX, y: r.midY), k: kNear, size: size)
            GridLog.line("bench A start k=\(kNear) column_pt=160 cards=\(layout.cards.count) items=\(items.count) all=\(all)")
        case 2, 4, 6:
            covers.audit = .init(on: true)
            var c = cam
            c.zoom(to: step == 2 ? kClose : step == 4 ? kNear : 40 / TimeGridView.col, anchor: CGPoint(x: size.width / 2, y: size.height / 2))
            fly(to: c, duration: 1.5)
            GridLog.line("bench zoom \(step) to k=\(c.k)")
        case 3, 5, 7:
            let a = covers.audit
            covers.audit = .init()
            GridLog.line("bench zoom \(step - 1) frames=\(a.frames) painted=\(a.painted) loads=\(a.loads) blank_frames=\(a.blankFrames) max_blank=\(a.maxBlank) soft_frames=\(a.softFrames) max_soft=\(a.maxSoft) worst_frame_ms=\(a.maxGapMs)")
        default: break
        }
    }

    /// The window as it is now, to Application Support/grid-shot-<name>.png (iPhone, iPad).
    static func gridShot(_ name: String) {
        #if os(iOS)
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let w = scene.keyWindow ?? scene.windows.first,
              let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let img = UIGraphicsImageRenderer(bounds: w.bounds).image { _ in _ = w.drawHierarchy(in: w.bounds, afterScreenUpdates: false) }
        try? img.pngData()?.write(to: dir.appendingPathComponent("grid-shot-\(name).png"))
        #endif
    }
}

// MARK: - Resume

/// Where you last looked (web `senapso.calendar.resume`), in world space.
struct TimeGridResume: Codable {
    let year: Int
    let x: CGFloat
    let y: CGFloat
    let k: CGFloat
    let title: String

    static let key = "senapso.calendar.resume"

    static func load() -> TimeGridResume? {
        guard let d = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(TimeGridResume.self, from: d)
    }

    func save() {
        if let d = try? JSONEncoder().encode(self) { UserDefaults.standard.set(d, forKey: Self.key) }
    }
}

// MARK: - Constellation (the canvas on the calendar's stage)

/// Where a dragged save would group if you let go now (web `suggestOf`).
struct ConSuggest: Equatable {
    var slugs: [String]
    var name: String
    var join: String?
    var with: String
}

extension TimeGridView {
    /// Constellation's and the full view's hooks on the body (split out so the body type-checks quickly).
    fileprivate func conChrome<V: View>(_ v: V) -> some View {
        benchHooks(v)
            .onChange(of: constellation) { _, on in switchView(on); takeWidgetLink() }
            // A widget was tapped on a save: open it in the detail view.
            .onChange(of: WidgetLinks.shared.openSlug, initial: true) { _, _ in takeWidgetLink() }
            // A colour or a view picked in the detail view: back to the saves (SaveFinders).
            .onChange(of: SaveFinders.shared.closeToken) { _, _ in if full != nil { closeFull() } }
            // "New · N" in the search tag row: fly to the newest of them, so the filter never
            // lands on an empty stretch.
            .onChange(of: SaveFinders.shared.newsToken) { _, _ in flyToNews() }
            .onChange(of: kindArrange) { _, _ in if !constellation { rearrange() } }
            .onChange(of: showKey) { _, _ in rebuildMonths(); if !constellation { rearrange() } }
            .onChange(of: FolderSources.shared.held.count) { _, _ in rebuildMonths() }
            #if os(macOS)
            // the window buttons are part of the toolbar: they hide with it
            .onChange(of: DetailViewState.shared.chromeHidden) { _, hidden in
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = hidden ? 0.3 : 0.2
                    for w in NSApp.windows where w.isVisible && w.standardWindowButton(.closeButton) != nil {
                        for b in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { w.standardWindowButton(b)?.animator().alphaValue = hidden ? 0 : 1 }
                        if !hidden { WindowChromeController.shared.repositionTrafficLights(in: w) }
                    }
                }
            }
            #endif
            .onChange(of: DetailViewState.shared.id) { _, _ in if full != nil { interrupt(); cam = openCamera() } }
            .onChange(of: filled) { _, f in if !f && full == nil && fullScreen { setFullScreen(false) } }
        .onChange(of: inlineDetails) { _, _ in if full != nil { withAnimation(.smooth(duration: 0.3)) { interrupt(); cam = openCamera() } } }
            .onChange(of: CanvasStore.shared.con) { _, _ in if constellation, conDrag == nil, groupDrag == nil { layout = conLayout(); updateLabel(force: true) } }
            .overlay(alignment: .top) {
            if let notice = CanvasStore.shared.notice {
                Text(notice)
                    .font(.karst(size: SenapsoLayout.pillFontSize)).foregroundStyle(.white)
                    .padding(.horizontal, SenapsoLayout.pillPadding).frame(height: SenapsoLayout.pillHeight)
                    .background(Capsule().fill(.black))
                    .padding(.top, toolbarTop + barHeight + 8)
                    .transition(.opacity)
                    .task(id: notice) { try? await Task.sleep(for: .seconds(2.4)); if CanvasStore.shared.notice == notice { CanvasStore.shared.notice = nil } }
            }
        }
            .onChange(of: CanvasStore.shared.currentID) { _, _ in if constellation { conReload(animated: true) } }
            .onChange(of: CanvasStore.shared.doc.cards.count) { _, _ in if constellation, conDrag == nil { conReload(animated: false) } }
            .alert("Name the new view", isPresented: $savePrompt) {
            TextField("View name", text: $saveName)
            Button("Create") { let n = saveName; Task { await CanvasStore.shared.newView(n); updateLabel(force: true) } }
            Button("Cancel", role: .cancel) {}
        }
            .alert("Rename group", isPresented: Binding(get: { renameGroup != nil }, set: { if !$0 { renameGroup = nil } })) {
            TextField("Group name", text: $renameText)
            Button("Rename") { if let id = renameGroup { conRenameGroup(id, renameText) }; renameGroup = nil }
            Button("Cancel", role: .cancel) { renameGroup = nil }
        }
    }

    static func cardHeight(_ item: Item) -> CGFloat {
        let aspect = item.coverAspect
        return aspect > 0 ? (col / CGFloat(aspect)).rounded() : 140
    }

    private var store: CanvasStore { .shared }

    private func heightOf(_ slug: String) -> CGFloat? {
        guard let i = slugIndex[slug], i < items.count else { return nil }
        return Self.cardHeight(items[i])
    }

    /// This week's saves (or the last 7 days when the week has just begun) not yet in
    /// the view, newest first, placed loosely around what's there (web conMenuAct 'fresh').
    private func conAddThisWeek() {
        guard var con = store.con else { return }
        let (ty, tw) = TimeGridDates.isoWeek(.now)
        // Plain cards (files not read yet) are dated by the file, not saved this week.
        let saves = items.filter { FolderSources.shared.plain(for: $0.id) == nil }
        var list = saves.filter { let w = TimeGridDates.isoWeek($0.addedAt); return w.year == ty && w.week == tw }
        if list.count < 6 { let since = Date.now.addingTimeInterval(-7 * 86_400); list = saves.filter { $0.addedAt >= since } }
        list = Array(list.filter { con.pos[$0.slug] == nil }.sorted { $0.addedAt > $1.addedAt }.prefix(60))
        guard !list.isEmpty else { store.notice = "This week's saves are all here"; return }
        var avoid = [calLayout.headerRect.insetBy(dx: -40, dy: -40)]
        for (slug, p) in con.pos { avoid.append(CGRect(origin: p, size: CGSize(width: Self.col, height: heightOf(slug) ?? 200))) }
        let box = avoid.reduce(CGRect.null) { $0.union($1) }
        let f = frameRect(size)
        let pos = TimeGridCon.loosePlace(list.map { ($0.slug, Self.cardHeight($0)) }, avoid: avoid, seed: 45,
                                         r0: con.pos.isEmpty ? 140 : max(abs(box.minY), abs(box.maxY)) + 120, aspect: f.width / max(1, f.height))
        for (k, v) in pos { con.pos[k] = v }
        con.edited = true
        store.con = con
        store.conPersist(Array(pos.keys))
        let next = conLayout()
        withAnimation(.smooth(duration: 0.6)) { layout = next }
        fly(to: conFitCamera(), duration: 0.6)
        updateLabel(force: true)
    }

    /// A view with nothing in it yet: empty, so saves can be added from All or by search.
    private func conEmpty() -> ConstellationCanvas {
        ConstellationCanvas(id: store.currentID, name: store.showName, pos: [:], groups: [], edited: true)
    }

    private func conEnsure() {
        if store.con == nil || (store.con?.id != nil && store.con?.id != store.currentID) {
            store.con = store.conFromDoc(header: calLayout.headerRect, height: heightOf) ?? conEmpty()
        }
    }

    func conLayout() -> TimeGridLayout {
        conEnsure()
        guard let con = store.con else { return calLayout }
        var placed: [(index: Int, rect: CGRect, date: Date, ghost: Bool)] = []
        var occupied: [CGRect] = [calLayout.headerRect.insetBy(dx: -40, dy: -40)]
        for (slug, p) in con.pos {
            guard let i = slugIndex[slug], i < items.count else { continue }
            let r = CGRect(x: p.x, y: p.y, width: Self.col, height: Self.cardHeight(items[i]))
            placed.append((i, r, items[i].addedAt, false)); occupied.append(r)
        }
        // Searching: matches that aren't on the canvas show faintly around it; drag one in to keep it.
        if let m = matches {
            var list: [Item] = []
            for item in items where m.contains(item.slug) && con.pos[item.slug] == nil { list.append(item); if list.count >= 24 { break } }
            let box = occupied.reduce(CGRect.null) { $0.union($1) }
            let f = frameRect(size)
            let spots = TimeGridCon.loosePlace(list.map { ($0.slug, Self.cardHeight($0)) }, avoid: occupied, seed: 7,
                                               r0: max(abs(box.minY), abs(box.maxY)) + 160, aspect: f.width / max(1, f.height))
            for item in list {
                guard let p = spots[item.slug], let i = slugIndex[item.slug] else { continue }
                placed.append((i, CGRect(x: p.x, y: p.y, width: Self.col, height: Self.cardHeight(item)), item.addedAt, true))
            }
        }
        return TimeGridLayout(constellation: placed, header: calLayout.header)
    }

    func conFitCamera() -> TimeGridCamera {
        let b = layout.members.isEmpty ? calLayout.headerRect : layout.members
        let f = frameRect(size)
        let k = max(minK(size), min(maxK(size), f.width * 0.8 / max(1, b.width), f.height * 0.85 / max(1, b.height)))
        return .centred(on: CGPoint(x: b.midX, y: b.midY), k: k, size: size)
    }

    /// Into or out of Free: each save glides to its spot in the other arrangement, the camera with it.
    func switchView(_ on: Bool) {
        // Not laid out yet (the switch came before the first layout): relayout places it.
        guard size.width > 0, placed else { return }
        leaveFull()
        filled = false
        hoverCard = nil
        guard on else { rearrange(); return }   // back to Time or Kind
        let next = conLayout()
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.7)) { layout = next }
        newestSeen = items.first?.id
        fly(to: conFitCamera(), duration: 0.7)
        labelMain = ""
        updateLabel(force: true)
    }

    /// The open canvas changed (switched, or changed elsewhere): show it as it is now.
    func conReload(animated: Bool) {
        store.con = store.conFromDoc(header: calLayout.headerRect, height: heightOf) ?? conEmpty()
        let next = conLayout()
        if animated { withAnimation(.smooth(duration: 0.6)) { layout = next }; fly(to: conFitCamera(), duration: 0.6) } else { layout = next }
        updateLabel(force: true)
    }

    /// A new save while Constellation shows lands in the middle of the view.
    func conNoteNewSave() {
        guard let first = items.first else { return }
        defer { newestSeen = first.id }
        guard let seen = newestSeen, seen != first.id, Date.now.timeIntervalSince(first.addedAt) < 120,
              var con = store.con, con.pos[first.slug] == nil else { return }
        let w = cam.toWorld(CGPoint(x: size.width / 2, y: size.height / 2))
        con.pos[first.slug] = CGPoint(x: (w.x - Self.col / 2).rounded(), y: (w.y - Self.cardHeight(first) / 2).rounded())
        con.edited = true
        store.con = con
        store.conPersist([first.slug])
    }

    /// The pill's "This view" part in Free (Dec 1 2026: views are picked under Show).
    @ViewBuilder func conMenu() -> some View {
        Section("This view") {
            Button("Add this week's saves") { conAddThisWeek() }
            if let id = store.con?.id, id != CanvasStore.libraryID {
                Button("Delete “\(store.con?.name ?? "")”", role: .destructive) {
                    Task { await store.deleteCurrent(); await store.setShow(CanvasStore.allID) }
                }
            }
        }
    }

    // MARK: Drag a save: lines to what it shares, a dotted box when it would group

    func conBeginDrag(at p: CGPoint) -> Bool {
        guard layout.isConstellation, full == nil, let i = layout.card(at: cam.toWorld(p)) else { return false }
        interrupt(); focused = true
        conDrag = (i, layout.cards[i].rect.origin)
        hoverCard = nil
        Feel.tap(.lift)
        return true
    }

    func conDragMove(_ t: CGSize) {
        guard let d = conDrag else { return }
        let o = CGPoint(x: (d.origin.x + t.width / cam.k).rounded(), y: (d.origin.y + t.height / cam.k).rounded())
        layout.move(card: d.i, to: o)
        let sg = suggest(for: d.i)
        if let sg, sg.with != conSuggest?.with || sg.join != conSuggest?.join { Feel.tap(.tick) }   // a group box appears
        conSuggest = sg
    }

    func conDrop() {
        guard let d = conDrag, var con = store.con, d.i < layout.cards.count else { conDrag = nil; return }
        conDrag = nil
        Feel.tap(.drop)
        let card = layout.cards[d.i], slug = items[card.index].slug
        con.pos[slug] = card.rect.origin
        con.edited = true
        // Dropped next to a save: they group. Dropped clear of its group: it leaves it.
        let cur = con.groups.firstIndex { $0.slugs.contains(slug) }
        if let sg = conSuggest {
            if let cur, con.groups[cur].id != sg.join { con.groups[cur].slugs.removeAll { $0 == slug } }
            if let j = sg.join, let gi = con.groups.firstIndex(where: { $0.id == j }) {
                if !con.groups[gi].slugs.contains(slug) { con.groups[gi].slugs.append(slug) }
            } else {
                for gi in con.groups.indices { con.groups[gi].slugs.removeAll { $0 == sg.with } }
                con.groups.append(.init(id: CanvasDoc.newID(), name: sg.name, slugs: [sg.with, slug]))
            }
        } else if let cur {
            let rest = con.groups[cur].slugs.filter { $0 != slug }
            let box = rest.compactMap { s in layout.cardOfItem[slugIndex[s] ?? -1].map { layout.cards[$0].rect } }.reduce(CGRect.null) { $0.union($1) }
            if box.isNull || !box.insetBy(dx: -60, dy: -60).contains(CGPoint(x: card.rect.midX, y: card.rect.midY)) { con.groups[cur].slugs = rest }
        }
        con.groups.removeAll { $0.slugs.count < 2 }
        conSuggest = nil
        store.con = con
        store.conPersist([slug])
        layout = conLayout()
        updateLabel(force: true)
    }

    private func suggest(for i: Int) -> ConSuggest? {
        let c = layout.cards[i].rect, slug = items[layout.cards[i].index].slug
        var best: (j: Int, g: CGFloat)?
        for j in layout.cards.indices where j != i && !layout.ghosts.contains(j) {
            let m = layout.cards[j].rect
            let gx = max(0, m.minX - c.maxX, c.minX - m.maxX), gy = max(0, m.minY - c.maxY, c.minY - m.maxY), g = hypot(gx, gy)
            if g <= TimeGridCon.snap, best == nil || g < best!.g { best = (j, g) }
        }
        guard let b = best, let con = store.con else { return nil }
        let other = items[layout.cards[b.j].index]
        let mine = con.groups.first { $0.slugs.contains(slug) }, theirs = con.groups.first { $0.slugs.contains(other.slug) }
        if let theirs, theirs.id == mine?.id { return nil }
        let slugs = theirs.map { $0.slugs.filter { $0 != slug } + [slug] } ?? [other.slug, slug]
        var name = theirs?.name
        if name == nil { conFeatures.prepare(items); name = conFeatures.rel(items[layout.cards[i].index], other).best.map { TimeGridCon.nice($0.tag) } ?? "New group" }
        return ConSuggest(slugs: slugs, name: name ?? "New group", join: theirs?.id, with: other.slug)
    }

    private func groupBox(_ slugs: [String]) -> CGRect? {
        let r = slugs.compactMap { s -> CGRect? in
            guard let i = slugIndex[s], let ci = layout.cardOfItem[i] else { return nil }
            return layout.cards[ci].rect
        }.reduce(CGRect.null) { $0.union($1) }
        return r.isNull ? nil : r
    }

    // MARK: Drawing: group tints, the drop box, lines (screen space, thin at any zoom)

    func drawCon(_ ctx: GraphicsContext, _ c: TimeGridCamera, _ s: CGSize) {
        let con = layout.isConstellation ? store.con : nil
        let accent = theme.accentColor
        for g in con?.groups ?? [] {
            guard let b = groupBox(g.slugs) else { continue }
            let r = c.toScreen(b.insetBy(dx: -16, dy: -16))
            ctx.fill(Path(roundedRect: r, cornerRadius: 14), with: .color(accent.opacity(0.07)))
        }
        if con != nil, let sg = conSuggest, let b = groupBox(sg.slugs) {
            let r = c.toScreen(b.insetBy(dx: -16, dy: -16)), p = Path(roundedRect: r, cornerRadius: 14)
            ctx.fill(p, with: .color(accent.opacity(0.06)))
            ctx.stroke(p, with: .color(accent), style: StrokeStyle(lineWidth: 2, dash: [6, 5]))
            tag(ctx, at: CGPoint(x: r.midX, y: r.minY - 14), (sg.join != nil ? "Drop to add to " : "Drop to group · ") + sg.name, bg: accent, fg: theme.accentContrast)
        }
        // lines: while dragging (Free), to nearby saves that share something; otherwise, in every
        // arrangement, from the save under the pointer (or finger) to its 3 closest saves on screen,
        // each labelled with what they share (Arjun, Dec 2 2026: nothing shows at rest; web drawCon).
        conFeatures.prepare(items)
        var lines: [(a: Int, b: Int, kind: ConKind, tag: String, alpha: Double, label: Bool)] = []
        if con != nil, let d = conDrag {
            let a = layout.cards[d.i]
            var near: [(Int, CGFloat, ConFeature)] = []
            for j in layout.cards.indices where j != d.i && !layout.ghosts.contains(j) {
                let b = layout.cards[j], dist = hypot(b.rect.midX - a.rect.midX, b.rect.midY - a.rect.midY)
                guard dist <= TimeGridCon.near else { continue }
                let r = conFeatures.rel(items[a.index], items[b.index])
                if r.score >= 1.8, let best = r.best { near.append((j, dist, best)) }
            }
            for (j, dist, f) in near.sorted(by: { $0.1 < $1.1 }).prefix(8) {
                lines.append((d.i, j, f.kind, f.tag, max(0.3, 1 - Double(dist / TimeGridCon.near)), dist < TimeGridCon.near * 0.65))
            }
        } else if let h = hoverCard, h < layout.cards.count, !layout.ghosts.contains(h) {
            let a = items[layout.cards[h].index]
            let shown = layout.cards(in: c.toWorld(CGRect(origin: .zero, size: s)))
            var all: [(Int, Double, ConFeature)] = []
            // painted (far out, many saves in view): no lines, as on the web
            for j in shown.count <= Self.cardCap ? shown : [] where j != h && !layout.ghosts.contains(j) {
                let b = items[layout.cards[j].index]
                if let matches, !matches.contains(b.slug) { continue }
                let r = conFeatures.rel(a, b)
                if r.score >= 1.8, let best = r.best { all.append((j, r.score, best)) }
            }
            for (j, _, f) in all.sorted(by: { $0.1 > $1.1 }).prefix(3) { lines.append((h, j, f.kind, f.tag, 0.95, true)) }
        }
        for l in lines {
            let ra = c.toScreen(layout.cards[l.a].rect), rb = c.toScreen(layout.cards[l.b].rect)
            let pa = edge(ra, toward: CGPoint(x: rb.midX, y: rb.midY)), pb = edge(rb, toward: CGPoint(x: ra.midX, y: ra.midY))
            let col = (l.kind.color ?? theme.textPrimary).opacity(l.alpha)
            var p = Path(); p.move(to: pa); p.addLine(to: pb)
            ctx.stroke(p, with: .color(col), style: StrokeStyle(lineWidth: 1.6, dash: l.kind.dashed ? [6, 5] : []))
            for q in [pa, pb] { ctx.fill(Path(ellipseIn: CGRect(x: q.x - 3, y: q.y - 3, width: 6, height: 6)), with: .color(col)) }
            if l.label, hypot(pb.x - pa.x, pb.y - pa.y) > 90 {
                tag(ctx, at: CGPoint(x: (pa.x + pb.x) / 2, y: (pa.y + pb.y) / 2), TimeGridCon.nice(l.tag), bg: l.kind.color ?? theme.textPrimary, fg: .white)
            }
        }
    }

    private func edge(_ r: CGRect, toward p: CGPoint) -> CGPoint {
        let dx = p.x - r.midX, dy = p.y - r.midY
        let k = min(abs((r.width / 2) / (dx == 0 ? 1e-6 : dx)), abs((r.height / 2) / (dy == 0 ? 1e-6 : dy)), 1)
        return CGPoint(x: r.midX + dx * k, y: r.midY + dy * k)
    }

    private func tag(_ ctx: GraphicsContext, at p: CGPoint, _ text: String, bg: Color, fg: Color) {
        let t = ctx.resolve(Text(text).font(.karst(size: 11, weight: .medium)).foregroundStyle(fg))
        let sz = t.measure(in: CGSize(width: 400, height: 40))
        let r = CGRect(x: p.x - sz.width / 2 - 8, y: p.y - 10, width: sz.width + 16, height: 20)
        ctx.fill(Path(roundedRect: r, cornerRadius: 10), with: .color(bg))
        ctx.draw(t, at: p, anchor: .center)
    }

    // MARK: Group pills: the name (drag to move the group, tap to rename), shared traits, + Maybe

    @ViewBuilder func conGroupPills(_ c: TimeGridCamera, _ f: CGRect) -> some View {
        if let con = store.con {
            ZStack(alignment: .topLeading) {
                ForEach(con.groups, id: \.id) { g in
                    if let b = groupBox(g.slugs) {
                        let r = c.toScreen(b.insetBy(dx: -16, dy: -16))
                        let x = max(r.minX, f.minX + 12), y = max(r.minY - 32, f.minY + 12)
                        groupRow(g)
                            .fixedSize()
                            .offset(x: x, y: y)
                        // The kept sum-up sits just above the pills, growing upwards.
                        sumUpBlock(g)
                            .frame(width: 0, height: 0, alignment: .bottomLeading)
                            .offset(x: x, y: y - 6)
                    }
                }
            }
        }
    }

    private func groupMeta(_ g: CanvasDoc.Group) -> (traits: [ConFeature], maybe: Item?) {
        conFeatures.prepare(items)
        var common: [String: ConFeature]?
        for s in g.slugs {
            guard let i = slugIndex[s] else { continue }
            let m = Dictionary(conFeatures.feats(items[i]).map { ($0.f, $0) }, uniquingKeysWith: { a, _ in a })
            common = common.map { $0.filter { m[$0.key] != nil } } ?? m
        }
        let traits = Array((common.map { Array($0.values) } ?? []).sorted { $0.kind.weight > $1.kind.weight }.filter { $0.tag.lowercased() != g.name.lowercased() }.prefix(2))
        let on = Set(store.con?.pos.keys.map { $0 } ?? []).union(conNo[g.id] ?? [])
        return (traits, conFeatures.maybe(for: g, onCanvas: on, items: items))
    }

    private func groupRow(_ g: CanvasDoc.Group) -> some View {
        let meta = groupMeta(g)
        return HStack(spacing: 6) {
            Text(g.name)
                .font(.karst(size: 12))
                .foregroundStyle(theme.accentColor)
                .padding(.horizontal, 10).frame(height: 24)
                .background(Capsule().fill(theme.surfaceRaised.opacity(0.85)))
                .overlay(Capsule().stroke(theme.border, lineWidth: 1))
                .contentShape(Capsule())
                .onTapGesture { renameText = g.name; renameGroup = g.id }
                .gesture(DragGesture(minimumDistance: 4)
                    .onChanged { v in conMoveGroup(g, by: v.translation) }
                    .onEnded { _ in conEndGroupMove(g) })
                .help("Drag to move the group, click to rename")
            ForEach(meta.traits, id: \.f) { t in
                HStack(spacing: 6) {
                    Circle().fill(t.kind.color ?? theme.textSecondary).frame(width: 6, height: 6)
                    Text(TimeGridCon.nice(t.tag)).font(.karst(size: 12)).foregroundStyle(theme.textSecondary)
                }
                .padding(.horizontal, 10).frame(height: 24)
                .background(Capsule().fill(theme.surfaceRaised.opacity(0.85)))
                .overlay(Capsule().stroke(theme.border, lineWidth: 1))
            }
            if let m = meta.maybe {
                Button { conAcceptMaybe(m, into: g) } label: {
                    Text("+ Maybe: " + Self.shortTitle(m.title.isEmpty ? (m.domain ?? "") : m.title))
                        .font(.karst(size: 12)).foregroundStyle(theme.textSecondary)
                        .padding(.horizontal, 10).frame(height: 24)
                        .overlay(Capsule().stroke(theme.border, style: StrokeStyle(lineWidth: 1, dash: [3, 2])))
                }
                .buttonStyle(.plain)
                .help("Shares a few things with this group. Click to add it.")
                Button { conNo[g.id, default: []].insert(m.slug) } label: {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).foregroundStyle(theme.textSecondary)
                        .frame(width: 24, height: 24).overlay(Circle().stroke(theme.border, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Not related")
            }
            if g.summary == nil, SystemLanguageModel.default.isAvailable {
                let busy = summing.contains(g.id)
                Button { conSumUp(g) } label: {
                    Text(busy ? "Summing up…" : "Sum up")
                        .font(.karst(size: 12)).foregroundStyle(theme.textSecondary)
                        .padding(.horizontal, 10).frame(height: 24)
                        .overlay(Capsule().stroke(theme.border, style: StrokeStyle(lineWidth: 1, dash: [3, 2])))
                }
                .buttonStyle(.plain)
                .disabled(busy)
                .help("Say what ties this group together, written on this device")
            }
        }
    }

    // MARK: Group sum-ups (Apple's on-device model)

    /// The kept sum-up, the name the model suggested ("Name it …") and ✕ to remove it.
    @ViewBuilder private func sumUpBlock(_ g: CanvasDoc.Group) -> some View {
        if let summary = g.summary {
            VStack(alignment: .leading, spacing: 6) {
                Text(summary)
                    .font(.karst(size: 12)).foregroundStyle(theme.textSecondary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: 300, alignment: .leading)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 6).fill(theme.surfaceRaised))   // opaque: it can sit over a card
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(theme.border, lineWidth: 1))
                HStack(spacing: 6) {
                    if let name = suggestedNames[g.id], name.caseInsensitiveCompare(g.name) != .orderedSame {
                        Button { conSetSummary(g.id, summary, name: name) } label: {
                            Text("Name it " + name)
                                .font(.karst(size: 12)).foregroundStyle(theme.textSecondary)
                                .padding(.horizontal, 10).frame(height: 24)
                                .overlay(Capsule().stroke(theme.border, style: StrokeStyle(lineWidth: 1, dash: [3, 2])))
                        }
                        .buttonStyle(.plain)
                        .help("Rename the group")
                    }
                    Button { conSetSummary(g.id, nil) } label: {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).foregroundStyle(theme.textSecondary)
                            .frame(width: 24, height: 24).overlay(Circle().stroke(theme.border, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .help("Remove sum-up")
                    .accessibilityLabel("Remove sum-up")
                }
            }
            .fixedSize()
        }
    }

    /// Up to 12 members' titles, short summaries and top tags go to the on-device model.
    func conSumUp(_ g: CanvasDoc.Group) {
        guard !summing.contains(g.id) else { return }
        let lines = g.slugs.prefix(12).compactMap { slug -> String? in
            guard let i = slugIndex[slug] else { return nil }
            let item = items[i]
            var extra: [String] = []
            if let s = item.summary?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                extra.append(String(s.prefix(140)))
            }
            let tags = item.tags.sorted { $0.weight > $1.weight }.prefix(4).map(\.name)
            if !tags.isEmpty { extra.append(tags.joined(separator: ", ")) }
            return "- " + item.title + (extra.isEmpty ? "" : " (" + extra.joined(separator: "; ") + ")")
        }
        guard lines.count >= 2 else { return }
        summing.insert(g.id)
        Task {
            defer { summing.remove(g.id) }
            guard let r = try? await EnrichmentRunner.sumUpGroup(lines.joined(separator: "\n")),
                  !r.summary.isEmpty else { return }
            conSetSummary(g.id, r.summary)
            if !r.name.isEmpty { suggestedNames[g.id] = r.name }
        }
    }

    /// Keep (or remove, with nil) a group's sum-up, optionally renaming it; saved in the canvas.
    private func conSetSummary(_ id: String, _ summary: String?, name: String? = nil) {
        guard var con = store.con, let gi = con.groups.firstIndex(where: { $0.id == id }) else { return }
        con.groups[gi].summary = summary
        if let name, !name.isEmpty { con.groups[gi].name = name }
        con.edited = true
        store.con = con
        store.conPersist([])
        suggestedNames[id] = nil
    }

    private func conAcceptMaybe(_ it: Item, into g: CanvasDoc.Group) {
        guard var con = store.con, let b = groupBox(g.slugs), let gi = con.groups.firstIndex(where: { $0.id == g.id }) else { return }
        let h = Self.cardHeight(it)
        var p = CGPoint(x: (b.maxX + 24).rounded(), y: b.minY.rounded())
        let r = CGRect(origin: p, size: CGSize(width: Self.col, height: h))
        if layout.cards.contains(where: { $0.rect.intersects(r) }) {
            let f = frameRect(size)
            p = TimeGridCon.loosePlace([(it.slug, h)], avoid: [calLayout.headerRect] + layout.cards.map(\.rect), seed: 3, r0: 0, aspect: f.width / max(1, f.height))[it.slug] ?? p
        }
        con.pos[it.slug] = p
        con.groups[gi].slugs.append(it.slug)
        con.edited = true
        store.con = con
        store.conPersist([it.slug])
        layout = conLayout()
        updateLabel(force: true)
    }

    private func conMoveGroup(_ g: CanvasDoc.Group, by t: CGSize) {
        guard let con = store.con else { return }
        if groupDrag?.id != g.id { groupDrag = (g.id, con.pos.filter { g.slugs.contains($0.key) }); Feel.tap(.lift) }
        guard let from = groupDrag?.from else { return }
        for (slug, p) in from {
            guard let i = slugIndex[slug], let ci = layout.cardOfItem[i] else { continue }
            layout.move(card: ci, to: CGPoint(x: (p.x + t.width / cam.k).rounded(), y: (p.y + t.height / cam.k).rounded()))
        }
    }

    private func conEndGroupMove(_ g: CanvasDoc.Group) {
        guard var con = store.con else { return }
        groupDrag = nil
        Feel.tap(.drop)
        for slug in g.slugs { if let i = slugIndex[slug], let ci = layout.cardOfItem[i] { con.pos[slug] = layout.cards[ci].rect.origin } }
        con.edited = true
        store.con = con
        store.conPersist(g.slugs)
        layout = conLayout()
        updateLabel(force: true)
    }

    func conRenameGroup(_ id: String, _ name: String) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, var con = store.con, let gi = con.groups.firstIndex(where: { $0.id == id }) else { return }
        con.groups[gi].name = n; con.edited = true
        store.con = con
        store.conPersist([])
    }
}

#if DEBUG
extension TimeGridView {
    /// `-screenshotConGroup`: the first two saves grouped; `-screenshotConHover`: lines for the save with the most;
    /// `-screenshotViewSumUp`: the view on show summed up.
    /// The task only waits (it holds an old copy of the view); `conShot` runs on the live one.
    func conScreenshotState() async {
        let args = ProcessInfo.processInfo.arguments
        guard args.contains("-screenshotConGroup") || args.contains("-screenshotConHover")
                || args.contains("-screenshotViewSumUp") else { return }
        try? await Task.sleep(for: .seconds(2.5))
        conShotToken += 1
    }

    func conShot() {
        let args = ProcessInfo.processInfo.arguments
        // -screenshotViewSumUp: sum up the view on show (any arrangement), on this device.
        if args.contains("-screenshotViewSumUp") { sumUpView(); return }
        guard constellation, layout.cards.count >= 3 else { print("con shot: no cards"); return }
        if args.contains("-screenshotConGroup"), var con = CanvasStore.shared.con {
            let a = items[layout.cards[0].index].slug, b = items[layout.cards[1].index].slug
            con.groups = [.init(id: "shot", name: "Typographic", slugs: [a, b])]
            if var p = con.pos[a] { p.x += 216; con.pos[b] = p }
            CanvasStore.shared.con = con
            // -screenshotSumUp: sum the group up on this device.
            if args.contains("-screenshotSumUp"), let g = con.groups.first { conSumUp(g) }
        }
        if args.contains("-screenshotConHover") {
            conFeatures.prepare(items)
            var best = (0, 0)
            for i in layout.cards.indices {
                var n = 0
                for j in layout.cards.indices where j != i { if conFeatures.rel(items[layout.cards[i].index], items[layout.cards[j].index]).score >= 1.8 { n += 1 } }
                if n > best.1 { best = (i, n) }
            }
            print("con shot: hover \(best.0) lines \(best.1)")
            hoverCard = best.0
        }
    }
}
#endif


#if os(macOS)
/// Scroll-wheel and trackpad scroll events over the canvas (SwiftUI has no pan-by-scroll
/// gesture on macOS). A local monitor, so clicks and drags still reach SwiftUI.
struct CanvasScrollMonitor: NSViewRepresentable {
    let onScroll: (NSEvent, CGPoint) -> Void
    /// Points whose scrolls go to the view under them instead (an open PDF's pages).
    var passes: ((CGPoint) -> Bool)? = nil

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.onScroll = onScroll
        view.passes = passes
        return view
    }

    func updateNSView(_ view: MonitorView, context: Context) { view.onScroll = onScroll; view.passes = passes }

    static func dismantleNSView(_ view: MonitorView, coordinator: ()) { view.stop() }

    final class MonitorView: NSView {
        var onScroll: ((NSEvent, CGPoint) -> Void)?
        var passes: ((CGPoint) -> Bool)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                let consumed = MainActor.assumeIsolated { self?.handle(event) ?? false }
                return consumed ? nil : event
            }
        }

        private func handle(_ event: NSEvent) -> Bool {
            guard event.window === window else { return false }
            let p = convert(event.locationInWindow, from: nil)
            guard bounds.contains(p) else { return false }
            // NSView is bottom-left; SwiftUI's canvas space is top-left.
            let top = CGPoint(x: p.x, y: isFlipped ? p.y : bounds.height - p.y)
            if passes?(top) == true { return false }
            onScroll?(event, top)
            return true
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
#endif


