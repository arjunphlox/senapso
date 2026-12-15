import AppIntents
import Foundation
import SwiftData

// What Spotlight, Siri and Shortcuts can do with a save or a saved view (HIG rows 1 and 10,
// Dec 15 2026). Opening uses the same path as a widget tap (`WidgetLinks.open`).

/// A tapped Spotlight result, or "Open Kometa in Senapso": the save in the detail view.
struct OpenSaveIntent: OpenIntent {
    static let title: LocalizedStringResource = "Open Save"
    static let description = IntentDescription("Opens a save in Senapso's detail view.")

    @Parameter(title: "Save", requestValueDialog: "Which save?")
    var target: SaveEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        WidgetLinks.shared.open(target.id)
        return .result()
    }
}

/// "Open Small Wins in Senapso": shows that saved view.
struct OpenSavedViewIntent: OpenIntent {
    static let title: LocalizedStringResource = "Open Saved View"
    static let description = IntentDescription("Shows one of your saved views in Senapso.")

    @Parameter(title: "Saved view", requestValueDialog: "Which saved view?")
    var target: SavedViewEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        await CanvasStore.shared.setShow(target.id)
        return .result()
    }
}

/// "Add this to Small Wins": the open save (or any save) goes onto a saved view, the
/// same as Add to view in the card menu, without opening Senapso.
struct AddSaveToViewIntent: AppIntent {
    static let title: LocalizedStringResource = "Add Save to View"
    static let description = IntentDescription("Adds a save to one of your saved views.")
    static let openAppWhenRun = false

    @Parameter(title: "Save", requestValueDialog: "Which save?")
    var save: SaveEntity

    @Parameter(title: "Saved view", requestValueDialog: "Which saved view?")
    var view: SavedViewEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Add \(\.$save) to \(\.$view)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let slug = save.id
        var height = (CanvasMetrics.cardWidth * 0.62).rounded()
        if let context = SenapsoStore.live?.mainContext,
           let item = try? context.fetch(FetchDescriptor<Item>(predicate: #Predicate { $0.slug == slug })).first {
            height = SafariInbox.cardHeight(item)
        }
        let cardHeight = height
        guard let placed = await CanvasStore.shared.place([slug], in: view.id, newName: nil, groupName: nil,
                                                          height: { _ in cardHeight }) else {
            return .result(dialog: "Couldn't add it to \(view.name).")
        }
        return .result(dialog: "Added \(save.title) to \(placed.name).")
    }
}

/// "Show what I saved on this day in Senapso": saves from today's date in earlier years,
/// newest year first. Each one opens in the detail view when tapped.
struct SavesOnThisDayIntent: AppIntent {
    static let title: LocalizedStringResource = "Saves on This Day"
    static let description = IntentDescription("Lists what you saved on today's date in earlier years.")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[SaveEntity]> & ProvidesDialog {
        guard let context = SenapsoStore.live?.mainContext else {
            return .result(value: [], dialog: "Senapso isn't ready yet. Open it once, then try again.")
        }
        let calendar = Calendar.current
        let today = calendar.dateComponents([.year, .month, .day], from: .now)
        var light = FetchDescriptor<Item>(sortBy: [SortDescriptor(\.addedAt, order: .reverse)])
        light.propertiesToFetch = [\.slug, \.addedAt]
        let rows = (try? context.fetch(light)) ?? []
        var seen = Set<String>()
        let slugs = rows.filter { row in
            let d = calendar.dateComponents([.year, .month, .day], from: row.addedAt)
            return d.month == today.month && d.day == today.day && d.year != today.year
                && seen.insert(row.slug).inserted
        }.prefix(20).map(\.slug)
        guard !slugs.isEmpty else {
            return .result(value: [], dialog: "Nothing saved on this day in earlier years.")
        }
        let wanted = Array(slugs)
        let items = (try? context.fetch(FetchDescriptor<Item>(predicate: #Predicate { wanted.contains($0.slug) }))) ?? []
        let bySlug = Dictionary(items.map { ($0.slug, $0) }, uniquingKeysWith: { a, _ in a })
        let entities = wanted.compactMap { bySlug[$0] }.map { SaveEntity.make($0, cover: SpotlightIndexer.thumbnail(for: $0)) }
        let dialog: IntentDialog = entities.count == 1
            ? "You saved \(entities[0].title) on this day."
            : "You saved \(entities.count) things on this day."
        return .result(value: entities, dialog: dialog)
    }
}
