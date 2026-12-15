import AppIntents
import CoreSpotlight
import Foundation
import ImageIO
import Observation
import SwiftData
import UniformTypeIdentifiers
import os
#if os(macOS)
import AppKit
import Security
#else
import BackgroundTasks
import UIKit
#endif

/// Keeps Senapso's Spotlight index in step with the library (HIG row 1, Dec 15 2026).
///
/// The library is what the app read from the folder, so the index follows the folder and
/// never writes back. Only saves that changed since the last pass are indexed again (a
/// stamp per save: `updatedAt` and `imagesChangedAt`), in batches of 20 with a pause
/// between, on a background context off the main thread, so the grid never waits on it.
/// Saves gone from the library leave the index in the same pass. Saved views are few and
/// are indexed whole whenever their list changes.
///
/// While Senapso is in front, a pass indexes at most `foregroundLimit` saves (a new save
/// or an edit), so scrolling never competes with it. Bigger passes (the first one, or a
/// re-index) carry on when Senapso goes behind other windows on the Mac, and on iPhone and
/// iPad in a background processing task while charging. The 10k scale check showed why:
/// indexing beside the scroll added about 100 MB and 90 ms to the worst stall (Dec 15 2026).
///
/// Off for screenshot runs and tests, on Macs where the build isn't signed by a team (Core
/// Spotlight refuses unsigned bundles), and where the device can't index. The 10k scale
/// check runs it on a throwaway index (`scaleIndexName`) and empties that afterwards.
@MainActor
final class SpotlightIndexer {
    static let shared = SpotlightIndexer()

    nonisolated static let indexName = "Senapso"
    nonisolated static let scaleIndexName = "SenapsoScaleCheck"
    nonisolated static let batchSize = 20
    nonisolated static let pause: Duration = .milliseconds(250)
    /// Saves a pass indexes while Senapso is in front before it waits for the background.
    nonisolated static let foregroundLimit = 20
    nonisolated static let backgroundTaskID = "com.arjunphlox.Senapso.spotlight"
    /// Bump to index every save again (a new field in `SaveEntity`, say).
    nonisolated static let version = 1
    nonisolated private static let log = Logger(subsystem: "com.arjunphlox.Senapso", category: "spotlight")

    private var container: ModelContainer?
    private var name = SpotlightIndexer.indexName
    private var debounce: Task<Void, Never>?
    private var current: Task<Bool, Never>?
    private var running = false
    private var again = false
    /// Saves Spotlight asked for again (`IndexedEntityQuery.reindexEntities`).
    private var asked = Set<String>()
    private var askedAll = false
    private var viewsKey: String?
    /// Saves indexed this launch (the scale check reports it).
    private(set) var indexedThisLaunch = 0

    func start(container: ModelContainer) {
        guard self.container == nil, Self.canIndex else { return }
        #if DEBUG
        if ScaleCheck.isEnabled { name = Self.scaleIndexName }
        #endif
        self.container = container
        NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { SpotlightIndexer.shared.poke() }
        }
        // Saved views come and go without a SwiftData save: follow the view menu's list.
        Task { [weak self] in
            let names = Observations { CanvasStore.shared.canvases.map { "\($0.id)\u{1}\($0.name)" } }
            for await _ in names { self?.schedule(after: .seconds(5)) }
        }
        // Behind other windows / in the background: carry on with what's left.
        #if os(macOS)
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { SpotlightIndexer.shared.schedule(after: .seconds(2)) }
        }
        #else
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { SpotlightIndexer.shared.askForBackgroundTime() }
        }
        #endif
        schedule(after: .seconds(8))
    }

    /// Whether Senapso is the app in front (then big passes wait).
    static var appIsActive: Bool {
        #if os(macOS)
        NSApp.isActive
        #else
        UIApplication.shared.applicationState == .active
        #endif
    }

    /// A pass stopped with saves left, because Senapso is in front.
    private var leftOver = false

    /// Something changed: index again once things settle.
    func poke() { schedule(after: .seconds(30)) }

    func reindex(slugs: [String]) async {
        asked.formUnion(slugs)
        schedule(after: .zero)
    }

    func reindexAll() async {
        askedAll = true
        viewsKey = nil
        schedule(after: .zero)
    }

    func reindexViews() async {
        viewsKey = nil
        schedule(after: .zero)
    }

    private func schedule(after delay: Duration) {
        guard container != nil else { return }
        debounce?.cancel()
        debounce = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
            await self?.run()
        }
    }

    private func run() async {
        guard let container else { return }
        if running { again = true; return }
        running = true
        defer { running = false }
        repeat {
            again = false
            await indexViews()
            let slugs = asked
            let all = askedAll
            asked = []
            askedAll = false
            let name = self.name
            let task = Task.detached(priority: .background) {
                await Self.indexSaves(container: container, name: name, forced: slugs, forceAll: all,
                                      progress: { count in
                                          await MainActor.run { SpotlightIndexer.shared.indexedThisLaunch += count }
                                      },
                                      inFront: { await MainActor.run { SpotlightIndexer.appIsActive } })
            }
            current = task
            leftOver = await task.value
            current = nil
            #if !os(macOS)
            if leftOver { Self.scheduleBackgroundTask() }
            #endif
        } while again && !Task.isCancelled
    }

    // MARK: - Saved views

    private func indexViews() async {
        let views = SavedViewQuery.all()
        let key = views.map { "\($0.id)\u{1}\($0.name)\u{1}\($0.count)" }.joined(separator: "\n")
        guard key != viewsKey else { return }
        let index = CSSearchableIndex(name: name)
        do {
            try await index.deleteAppEntities(ofType: SavedViewEntity.self)
            if !views.isEmpty { try await index.indexAppEntities(views) }
            viewsKey = key
            // "Open <view> in Senapso" offers the views by name.
            SenapsoShortcuts.updateAppShortcutParameters()
        } catch {
            Self.log.error("views not indexed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Saves

    /// What was indexed, so a launch only indexes what changed.
    nonisolated private struct Stamps: Codable {
        var version: Int
        var saves: [String: Double]
    }

    nonisolated private static func stampsURL(_ name: String) -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        return base.appending(path: "Spotlight/\(name).json")
    }

    nonisolated private static func readStamps(_ name: String) -> Stamps {
        guard let url = stampsURL(name), let data = try? Data(contentsOf: url),
              let s = try? JSONDecoder().decode(Stamps.self, from: data), s.version == version
        else { return Stamps(version: version, saves: [:]) }
        return s
    }

    nonisolated private static func writeStamps(_ s: Stamps, _ name: String) {
        guard let url = stampsURL(name), let data = try? JSONEncoder().encode(s) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    nonisolated private static func stamp(_ updated: Date, _ images: Date?) -> Double {
        max(updated.timeIntervalSince1970, images?.timeIntervalSince1970 ?? 0)
    }

    /// One pass: index changed and asked-for saves in batches, drop saves that are gone.
    /// Returns true when it stopped with saves left because Senapso is in front.
    @discardableResult
    nonisolated private static func indexSaves(container: ModelContainer, name: String, forced: Set<String>,
                                               forceAll: Bool, progress: @Sendable (Int) async -> Void,
                                               inFront: @Sendable () async -> Bool) async -> Bool {
        let started = ContinuousClock.now
        let ctx = ModelContext(container)
        ctx.autosaveEnabled = false
        let index = CSSearchableIndex(name: name)
        var stamps = forceAll ? Stamps(version: version, saves: [:]) : readStamps(name)

        // The whole library, light: slug and the two change times.
        var light = FetchDescriptor<Item>()
        light.propertiesToFetch = [\.slug, \.updatedAt, \.imagesChangedAt]
        guard let rows = try? ctx.fetch(light) else { return false }
        var now: [String: Double] = [:]
        for row in rows where !row.slug.isEmpty {
            now[row.slug] = max(now[row.slug] ?? 0, stamp(row.updatedAt, row.imagesChangedAt))
        }

        let gone = stamps.saves.keys.filter { now[$0] == nil }
        if !gone.isEmpty {
            do {
                try await index.deleteAppEntities(identifiedBy: Array(gone), ofType: SaveEntity.self)
                for slug in gone { stamps.saves[slug] = nil }
                writeStamps(stamps, name)
            } catch {
                log.error("deletes failed: \(error.localizedDescription, privacy: .public)")
            }
        }

        // Newest first, so recent saves are findable soonest on a first pass.
        let todo = now.filter { stamps.saves[$0.key] != $0.value || forced.contains($0.key) }
            .sorted { $0.value > $1.value }.map(\.key)
        guard !todo.isEmpty else { return false }
        log.info("indexing \(todo.count) saves into \(name, privacy: .public)")

        var done = 0
        var waiting = false
        for start in stride(from: 0, to: todo.count, by: batchSize) {
            if Task.isCancelled { break }
            if done >= foregroundLimit, await inFront() {
                log.info("waiting for the background: \(todo.count - start) saves left")
                waiting = true
                break
            }
            let wanted = Array(todo[start..<min(start + batchSize, todo.count)])
            // A fresh context per batch, so each batch's rows and image bytes are let go.
            let batch = ModelContext(container)
            batch.autosaveEnabled = false
            var d = FetchDescriptor<Item>(predicate: #Predicate { wanted.contains($0.slug) })
            d.relationshipKeyPathsForPrefetching = [\.images]
            let items = (try? batch.fetch(d)) ?? []
            var seen = Set<String>()
            // Image bytes and decoded thumbnails are autoreleased: drain them per batch, since
            // a task's pool would otherwise hold every batch's covers until the pass ends.
            let entities = autoreleasepool {
                items.filter { seen.insert($0.slug).inserted }
                    .map { SaveEntity.make($0, cover: thumbnail(for: $0)) }
            }
            do {
                try await index.indexAppEntities(entities)
                for slug in wanted { stamps.saves[slug] = now[slug] }
                writeStamps(stamps, name)
                done += entities.count
                await progress(entities.count)
            } catch {
                log.error("batch failed: \(error.localizedDescription, privacy: .public)")
                break   // try again on the next pass
            }
            try? await Task.sleep(for: pause)
        }
        let elapsed = ContinuousClock.now - started
        log.info("indexed \(done) of \(todo.count) saves in \(elapsed.components.seconds) s")
        return waiting
    }

    // MARK: - iPhone and iPad background time

    #if !os(macOS)
    /// Just sent to the background: use the few seconds iOS gives to carry on.
    func askForBackgroundTime() {
        guard leftOver, container != nil else { return }
        var id = UIBackgroundTaskIdentifier.invalid
        id = UIApplication.shared.beginBackgroundTask(withName: "Spotlight") {
            // Time's up: stop after this batch (the next pass picks up from the stamps).
            MainActor.assumeIsolated { SpotlightIndexer.shared.current?.cancel() }
        }
        let taskID = id
        Task {
            await run()
            UIApplication.shared.endBackgroundTask(taskID)
        }
    }

    /// Registers the overnight pass. Call once before launch finishes (app delegate).
    static func registerBackgroundTask() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: backgroundTaskID, using: .main) { task in
            MainActor.assumeIsolated {
                let indexer = SpotlightIndexer.shared
                if indexer.container == nil, let live = SenapsoStore.live { indexer.start(container: live) }
                task.expirationHandler = { MainActor.assumeIsolated { indexer.current?.cancel() } }
                Task {
                    await indexer.run()
                    task.setTaskCompleted(success: !indexer.leftOver)
                }
            }
        }
    }

    /// Saves are left: ask iOS for a processing window, while charging.
    private static func scheduleBackgroundTask() {
        let request = BGProcessingTaskRequest(identifier: backgroundTaskID)
        request.requiresExternalPower = true
        request.requiresNetworkConnectivity = false
        try? BGTaskScheduler.shared.submit(request)
    }
    #endif

    // MARK: - Cover thumbnails

    /// A small JPEG of the save's cover (180 px on the long side), read from the image the
    /// card uses or the folder's cover file. Nil when there is none or it can't be read.
    /// Stored fields only, so it runs off the main thread.
    nonisolated static func thumbnail(for item: Item) -> Data? {
        let images = item.images ?? []
        for image in images.filter(\.isPrimary) + images.filter({ !$0.isPrimary }) {
            if let data = image.data, !data.isEmpty,
               let source = CGImageSourceCreateWithData(data as CFData, nil), let jpeg = smallJPEG(source) {
                return jpeg
            }
        }
        if let url = FolderCovers.shared.url(for: item.id),
           let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
            return smallJPEG(source)
        }
        return nil
    }

    nonisolated private static func smallJPEG(_ source: CGImageSource) -> Data? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 180,
            kCGImageSourceShouldCacheImmediately: false,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    // MARK: - When to index

    /// Screenshot runs and tests never touch Spotlight; the scale check does, on its own index.
    private static var canIndex: Bool {
        guard CSSearchableIndex.isIndexingAvailable() else { return false }
        let info = ProcessInfo.processInfo
        #if DEBUG
        let scale = ScaleCheck.isEnabled
        #else
        let scale = false
        #endif
        if !scale, info.arguments.contains(where: { $0.hasPrefix("-screenshot") }) { return false }
        if info.environment["XCTestConfigurationFilePath"] != nil { return false }
        #if os(macOS)
        guard hasTeamSignature else {
            log.info("Spotlight indexing off: this build isn't signed by a team")
            return false
        }
        #endif
        return true
    }

    #if os(macOS)
    /// Core Spotlight treats a custom index used from an unsigned bundle as a programming
    /// error, so unsigned test builds leave Spotlight alone.
    private static var hasTeamSignature: Bool {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return false }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return false }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return false }
        return (dict[kSecCodeInfoTeamIdentifier as String] as? String)?.isEmpty == false
    }
    #endif

    #if DEBUG
    /// End of the scale check: stop, and empty the throwaway index.
    func finishScaleCheck() async {
        guard name == Self.scaleIndexName else { return }
        debounce?.cancel()
        current?.cancel()
        await current?.value
        let index = CSSearchableIndex(name: name)
        try? await index.deleteAppEntities(ofType: SaveEntity.self)
        try? await index.deleteAppEntities(ofType: SavedViewEntity.self)
        if let url = Self.stampsURL(name) { try? FileManager.default.removeItem(at: url) }
        container = nil
    }
    #endif
}
