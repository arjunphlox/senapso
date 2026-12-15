import AppIntents
import SwiftUI
import WidgetKit

// MARK: - Picking the view (Edit widget)

struct ViewEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "View"
    static let defaultQuery = ViewQuery()

    let id: String
    let name: String

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

struct ViewQuery: EntityQuery {
    private func all() -> [ViewEntity] {
        let views = WidgetCache.read()?.views ?? []
        let list = views.map { ViewEntity(id: $0.id, name: $0.name) }
        return list.isEmpty ? [ViewEntity(id: WidgetCache.allViewID, name: "All")] : list
    }

    func entities(for identifiers: [String]) async throws -> [ViewEntity] {
        all().filter { identifiers.contains($0.id) }
    }

    func suggestedEntities() async throws -> [ViewEntity] { all() }

    func defaultResult() async -> ViewEntity? { all().first }
}

/// How long each picture stays (Edit widget). A minute is the shortest Apple keeps to.
enum PictureTiming: String, AppEnum {
    case minute, fiveMinutes, fifteenMinutes, hour

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Change picture"
    static let caseDisplayRepresentations: [PictureTiming: DisplayRepresentation] = [
        .minute: "About every minute",
        .fiveMinutes: "Every 5 minutes",
        .fifteenMinutes: "Every 15 minutes",
        .hour: "Every hour",
    ]

    var seconds: TimeInterval {
        switch self {
        case .minute: WidgetCache.pictureSeconds
        case .fiveMinutes: 300
        case .fifteenMinutes: 900
        case .hour: 3600
        }
    }
}

struct PickViewIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Pictures"
    static let description = IntentDescription("Choose which saves this widget shows pictures from, and how often it changes.")

    @Parameter(title: "View")
    var view: ViewEntity?

    @Parameter(title: "Change picture", default: .minute)
    var timing: PictureTiming
}

/// The widget's arrow: the next picture now, without opening the app.
struct NextPictureIntent: AppIntent {
    static let title: LocalizedStringResource = "Next picture"
    static let isDiscoverable = false

    func perform() async throws -> some IntentResult {
        PictureFlips.bump()
        return .result()
    }
}

/// The arrow's presses, shared by every copy of the widget.
enum PictureFlips {
    private static let key = "widget.pictures.flips"
    private static var defaults: UserDefaults? { UserDefaults(suiteName: WidgetCache.groupID) }
    static var count: Int { defaults?.integer(forKey: key) ?? 0 }
    static func bump() { defaults?.set(count + 1, forKey: key) }
}

// MARK: - Timeline

struct PictureEntry: TimelineEntry {
    let date: Date
    let viewName: String
    let picture: WidgetSnapshot.Picture?
    /// No cache yet: the app hasn't run since the widget arrived.
    let noCache: Bool
}

struct PictureProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> PictureEntry {
        PictureEntry(date: .now, viewName: "All", picture: nil, noCache: false)
    }

    func snapshot(for configuration: PickViewIntent, in context: Context) async -> PictureEntry {
        entries(configuration, from: .now, count: 1).first!
    }

    func timeline(for configuration: PickViewIntent, in context: Context) async -> Timeline<PictureEntry> {
        // One picture per step, queued ahead; Apple shows each one when it redraws the widget.
        let list = entries(configuration, from: .now, count: WidgetCache.timelineLength)
        return Timeline(entries: list, policy: .atEnd)
    }

    private func entries(_ configuration: PickViewIntent, from start: Date, count: Int) -> [PictureEntry] {
        let snap = WidgetCache.read()
        let views = snap?.views ?? []
        let view = configuration.view.flatMap { v in views.first { $0.id == v.id } } ?? views.first
        let pictures = view?.pictures ?? []
        let flips = PictureFlips.count
        let seconds = configuration.timing.seconds
        // Line the steps up with whole steps so every copy of the widget turns together.
        let first = Date(timeIntervalSince1970: (start.timeIntervalSince1970 / seconds).rounded(.down) * seconds)
        let n = pictures.count > 1 ? count : 1
        return (0..<n).map { i in
            let at = i == 0 ? start : first.addingTimeInterval(Double(i) * seconds)
            let pic = pictures.isEmpty ? nil : pictures[WidgetPictures.index(at: at, count: pictures.count, flips: flips, seconds: seconds)]
            return PictureEntry(date: at, viewName: view?.name ?? "All", picture: pic, noCache: snap == nil)
        }
    }
}

// MARK: - Widget

struct ViewPicturesWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: WidgetCache.picturesKind, intent: PickViewIntent.self,
                               provider: PictureProvider()) { entry in
            ViewPicturesView(entry: entry)
        }
        .configurationDisplayName("Pictures")
        .description("See pictures from your saves, one at a time, from All or a saved view.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .systemExtraLarge])
        .contentMarginsDisabled()
    }
}

struct ViewPicturesView: View {
    let entry: PictureEntry
    @Environment(\.colorScheme) private var scheme
    @Environment(\.widgetFamily) private var family

    var body: some View {
        content
            .containerBackground(for: .widget) { WidgetStyle.background(scheme) }
            .widgetURL(entry.picture.map { WidgetCache.itemLink($0.slug) })
    }

    @ViewBuilder private var content: some View {
        if let pic = entry.picture {
            WidgetCover(thumb: pic.thumb, title: pic.title, radius: 0)
                .contentTransition(.opacity)
                .id(pic.slug)
                .transition(.opacity)
                .overlay(alignment: .bottomLeading) {
                    GlassLabel(text: family == .systemSmall ? entry.viewName : "\(entry.viewName) · \(pic.title)",
                               size: family == .systemSmall ? 10 : 11)
                        .padding(10)
                }
                .overlay(alignment: .topTrailing) { flipButton.padding(8) }
        } else {
            WidgetNote(text: entry.noCache ? "Open Senapso once to fill this in."
                                           : "No pictures in \(entry.viewName) yet.")
                .padding(14)
        }
    }

    private var flipButton: some View {
        Button(intent: NextPictureIntent()) {
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(WidgetStyle.text(scheme))
                .frame(width: 26, height: 26)
                .glassEffect(.regular.interactive(), in: .circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Next picture")
    }
}
