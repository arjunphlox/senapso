import Foundation
import Observation

/// Opens what the widget was tapped on: `senapso://item/<slug>` shows that save in the
/// calendar's detail view.
@MainActor @Observable
final class WidgetLinks {
    static let shared = WidgetLinks()

    /// A save to open in the detail view. The calendar takes it and sets it back to nil.
    var openSlug: String? {
        didSet { if openSlug != nil { askedAt = .now } }
    }

    /// When the link came in. A save Senapso hasn't loaded yet (a link that opens the app,
    /// or a file still being read from a folder) is waited for this long, then dropped.
    @ObservationIgnored private(set) var askedAt = Date.distantPast
    static let patience: TimeInterval = 30
    var waitedTooLong: Bool { Date.now.timeIntervalSince(askedAt) > Self.patience }

    /// Returns false for links that aren't Senapso's (files dropped on the app, say).
    func handle(_ url: URL) -> Bool {
        guard let link = WidgetCache.parse(url) else { return url.scheme == AppIdentity.urlScheme }
        switch link {
        case .item(let slug):
            open(slug)
        }
        return true
    }

    /// Shows one save in the calendar's detail view: from a widget link, a Spotlight
    /// result or Siri (`OpenSaveIntent`).
    func open(_ slug: String) {
        let store = CanvasStore.shared
        store.viewMode = .grid
        // A save outside the view on screen: show All so the calendar can open it.
        if store.show != CanvasStore.allID, !store.slugs.contains(slug) { store.show = CanvasStore.allID }
        openSlug = slug
    }
}
