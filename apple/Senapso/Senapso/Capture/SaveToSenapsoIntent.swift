import AppIntents
import Foundation
import SwiftData
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// "Save to Senapso": one save action for everything outside the app window (Shortcuts,
/// Siri, Spotlight and the Action button). It runs inside
/// the app, in the background, so the save writes its file into the folder that takes new
/// saves and syncs through iCloud straight away. Given nothing, it saves what was copied.
struct SaveToSenapsoIntent: AppIntent {
    static let title: LocalizedStringResource = "Save to Senapso"
    static let description = IntentDescription(
        "Saves links, text or pictures into Senapso. Given nothing, it saves what you copied."
    )
    static let openAppWhenRun = false

    @Parameter(title: "Link")
    var link: URL?

    @Parameter(title: "Text")
    var text: String?

    @Parameter(title: "Pictures", supportedContentTypes: [.image])
    var pictures: [IntentFile]?

    static var parameterSummary: some ParameterSummary {
        Summary("Save \(\.$link) to Senapso") {
            \.$text
            \.$pictures
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        var inputs: [CaptureInput] = []
        if let link { inputs.append(.url(link)) }
        if let text { inputs += CaptureService.classify(text: text) }
        for file in pictures ?? [] where !file.data.isEmpty { inputs.append(.image(file.data)) }
        if inputs.isEmpty { inputs = QuickSave.clipboard() }
        guard !inputs.isEmpty else {
            return .result(dialog: "Nothing to save. Copy a link, some text or a picture first.")
        }
        let items = try await QuickSave.save(inputs)
        let first = items.first?.title ?? ""
        return .result(dialog: items.count == 1 ? "Saved \(first) to Senapso." : "Saved \(items.count) items to Senapso.")
    }
}

/// Saves made outside a window: capture, then write the file at once (the folder writer
/// that follows SwiftData history may not be running when the app was opened just for this).
@MainActor
enum QuickSave {
    enum Failure: LocalizedError {
        case notReady
        case folderRefused
        var errorDescription: String? {
            switch self {
            case .notReady: "Senapso isn't ready yet. Open it once, then try again."
            case .folderRefused: "Saved in Senapso, but it can't write to your folder. Open Settings, and under Folders use ⋯ › Pick again."
            }
        }
    }

    /// What's on the clipboard, as capture inputs: a picture, else links, else text.
    static func clipboard() -> [CaptureInput] {
        #if os(macOS)
        // Same reading as a drop on the menu bar icon (copied Finder files included).
        return MenuBarDrop.inputs(from: .general)
        #else
        let board = UIPasteboard.general
        if board.hasImages, let image = board.image, let data = image.jpegData(compressionQuality: 0.9) { return [.image(data)] }
        if board.hasURLs, let url = board.url { return [.url(url)] }
        if board.hasStrings, let s = board.string { return CaptureService.classify(text: s) }
        return []
        #endif
    }

    /// Saves each input, writes its file, and returns the items (an already-saved link
    /// returns the item it already is).
    static func save(_ inputs: [CaptureInput]) async throws -> [Item] {
        guard let container = SenapsoStore.live else { throw Failure.notReady }
        let context = container.mainContext
        var items: [Item] = []
        for input in inputs.prefix(20) {
            switch input {
            case .url(let url): items.append(try await CaptureService.captureURL(url, context: context))
            case .text(let t): items.append(try CaptureService.captureText(t, context: context))
            case .image(let data): items.append(try CaptureService.captureImage(data, context: context))
            }
        }
        let sources = FolderSources.shared
        guard sources.canWrite else {
            for item in items { sources.owe(item.id) }
            if !sources.folders.isEmpty { throw Failure.folderRefused }
            return items
        }
        var refused = false
        for item in items where sources.write(item) == nil { refused = true }
        if refused { throw Failure.folderRefused }
        return items
    }
}

/// Puts "Save to Senapso", "Open [view]" and "On this day" in Shortcuts, Spotlight and
/// Siri without any set-up.
struct SenapsoShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: SaveToSenapsoIntent(),
            phrases: [
                "Save to \(.applicationName)",
                "Save this to \(.applicationName)",
                "Save what I copied to \(.applicationName)",
            ],
            shortTitle: "Save to Senapso",
            systemImageName: "tray.and.arrow.down"
        )
        // HIG row 10 (Dec 15 2026): a saved view by name. The names come from
        // `SavedViewQuery`; `SpotlightIndexer` refreshes them when the views change.
        AppShortcut(
            intent: OpenSavedViewIntent(),
            phrases: [
                "Open \(\.$target) in \(.applicationName)",
                "Show \(\.$target) in \(.applicationName)",
                "Open a saved view in \(.applicationName)",
            ],
            shortTitle: "Open Saved View",
            systemImageName: "rectangle.stack"
        )
        AppShortcut(
            intent: SavesOnThisDayIntent(),
            phrases: [
                "Show what I saved on this day in \(.applicationName)",
                "What did I save on this day in \(.applicationName)",
            ],
            shortTitle: "On This Day",
            systemImageName: "calendar"
        )
    }
}
