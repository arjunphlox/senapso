import SwiftUI
import SwiftData
import Security
#if os(macOS)
import SQLite3
#endif

#if os(macOS)
import AppKit
#else
import UIKit
#endif

@main
struct SenapsoApp: App {
    #if os(macOS)
    @NSApplicationDelegateAdaptor(SenapsoAppDelegate.self) private var appDelegate
    #else
    @UIApplicationDelegateAdaptor(SenapsoAppDelegate.self) private var appDelegate
    #endif

    let container: ModelContainer

    init() {
        #if os(macOS)
        // `scripts/sync-health.sh`: the shell can't open the sandbox, so the app prints.
        if ProcessInfo.processInfo.arguments.contains("-syncHealth") { SyncHealth.printAndQuit() }
        #endif
        _ = LaunchClock.start
        SenapsoFont.registerBundledKarstFonts()
        Self.applyScreenshotLaunchFixtures()

        // Screenshot runs use a clean in-memory store so CloudKit-synced legacy records
        // (stale titles / duplicates) don't pollute the captured grid.
        // Unit tests are hosted by the app: never let a test run open the real iCloud library.
        #if DEBUG
        // The 10k scale check needs a store that keeps image bytes on disk like the real
        // library; an in-memory store holds every cover in RAM and swamps the budget.
        if ScaleCheck.isEnabled {
            container = try! SenapsoStore.makeScaleCheckContainer()
            SenapsoStore.live = container
            return
        }
        #endif
        if ProcessInfo.processInfo.arguments.contains("-screenshotCleanStore")
            || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            container = try! SenapsoStore.makeInMemoryContainer()
            SenapsoStore.live = container
            return
        }
        do {
            container = try SenapsoStore.makeContainer()
        } catch {
            // App Group container unavailable (e.g. entitlement not yet provisioned);
            // fall back to local store so the app still launches.
            print("⚠️ App Group container failed (\(error)); falling back to local store")
            container = try! SenapsoStore.makeLocalContainer()
        }
        SenapsoStore.live = container
        Self.clearOldServerState()
        LaunchClock.mark("store")
        if SeedData.oneTimeLaunchWorkDone {
            SeedData.checkDuplicateSlugsInBackground(container)
        } else {
            SeedData.prepareSyncedStore(in: container.mainContext)
        }
        SeedData.watchCloudKitImports(container)
        LaunchClock.mark("dedupe")
        _ = SyncChildTracking.install
        _ = CoverImageCache.watchMemoryPressure
    }

    /// Once, on the first launch of a build without server code: drop what the old web
    /// sync, web inbox and one-time move-in left behind (settings and the saved sign-in
    /// token). Nothing in the library or the folders is touched.
    private static func clearOldServerState() {
        let d = UserDefaults.standard
        let doneKey = "senapso.oldServerCleared.v1"
        guard !d.bool(forKey: doneKey) else { return }
        for key in [
            "webSync.cursor", "webSync.historyToken", "webSync.linked", "webSync.linkedAt",
            "webInbox.subscribed.v1", "senapso.moveIn.canvases.v2", "senapso.moveIn.items.v1",
        ] { d.removeObject(forKey: key) }
        let token: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.arjunphlox.Senapso.webSync",
            kSecUseDataProtectionKeychain as String: true,
        ]
        let status = SecItemDelete(token as CFDictionary)
        // Keep trying on later launches if the keychain is locked (before first unlock).
        guard status == errSecSuccess || status == errSecItemNotFound else { return }
        d.set(true, forKey: doneKey)
    }

    var body: some Scene {
        WindowGroup {
            RootView(container: container)
                // Links and files go to the window that's open (Dec 6 2026: on the Mac a widget
                // link opened a second window behind, and the one on screen did nothing).
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        }
        .handlesExternalEvents(matching: ["*"])
        #if os(macOS)
        .defaultSize(width: 1200, height: 800)
        .commands { SenapsoCommands() }
        #endif
    }

    private static func applyScreenshotLaunchFixtures() {
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-screenshotAccentsDark") {
            UserDefaults.standard.set(ColorMode.dark.rawValue, forKey: ThemeAppearancePreference.storageKey)
        } else if args.contains("-screenshotAccentsLight") {
            UserDefaults.standard.set(ColorMode.light.rawValue, forKey: ThemeAppearancePreference.storageKey)
        }
        if args.contains("-screenshotUserPrefs") {
            UserDefaults.standard.set("Arjun", forKey: "profile.name")
            UserDefaults.standard.set("Designer", forKey: "profile.designation")
        }
        if args.contains("-screenshotPanelHalf") {
            UserDefaults.standard.set(0.5, forKey: "panel.widthFraction")
        }
    }
}

/// Resolves stored appearance preference (`system` / `light` / `dark`) against the device scheme.
private struct RootView: View {
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.modelContext) private var context
    @AppStorage(ThemeAppearancePreference.storageKey) private var rawMode: String = ThemeAppearancePreference.defaultMode
    @AppStorage("theme.accent") private var rawAccent: String = AccentColor.senapso.rawValue
    /// Once (Dec 14 2026): the switch to the Senapso accent moves every device onto it;
    /// the picker still offers the other accents afterwards.
    @AppStorage("theme.accent.senapsoMoved") private var accentMoved = false

    let container: ModelContainer
    private let enrichmentCoordinator = EnrichmentCoordinator()
    @State private var libraryWindow: LibraryWindow

    init(container: ModelContainer) {
        self.container = container
        _libraryWindow = State(initialValue: LibraryWindow.atLaunch(in: container.mainContext))
    }

    private var theme: AppTheme {
        let mode = ThemeAppearancePreference.resolvedColorMode(rawMode: rawMode, systemScheme: systemScheme)
        let accent = AccentColor.resolved(storedRawValue: rawAccent, for: mode)
        return AppTheme(mode: mode, accent: accent)
    }

    var body: some View {
        ContentView(libraryLimit: libraryWindow.limit)
            .environment(libraryWindow)
            .modelContainer(container)
            .environment(\.appTheme, theme)
            .environment(\.enrichmentCoordinator, enrichmentCoordinator)
            .environment(UserProfileStore.shared)
            .preferredColorScheme(ThemeAppearancePreference.preferredColorScheme(rawMode: rawMode, theme: theme))
            .onAppear {
                LaunchClock.mark("first_view")
                if !accentMoved { rawAccent = AccentColor.senapso.rawValue; accentMoved = true }
            }
            .onOpenURL { url in
                // senapso:// links come from the widgets; anything else is a file to import.
                if WidgetLinks.shared.handle(url) { return }
                DropImportService.importFileURL(url, context: context, coordinator: enrichmentCoordinator)
            }
            // Keep the Home Screen / desktop widgets' cache in step with the library.
            .task { WidgetCacheWriter.shared.start(container: container) }
            // Saves and saved views in Spotlight and Siri, in small background batches.
            .task { SpotlightIndexer.shared.start(container: container) }
            // Write saves, edits and deletes to the folders in Settings › Folders.
            .task { FolderWriteObserver.shared.start(container: container) }
            // Safari extension test: let Senapso in Safari read the folders through this app.
            .task { SafariBridge.start() }
            // Saves from Safari (menu, drop shelf, popup) and the share sheet's canvas row.
            .task { SafariInbox.shared.start(context: container.mainContext, coordinator: enrichmentCoordinator) }
            // Re-read the folders in Settings › Folders (changed files only).
            .task { FolderSources.shared.refreshAll() }
            // Canvases and saved views are files in the folder: read them again.
            .task { await CanvasStore.shared.syncWithFolder() }
            #if os(macOS)
            // On the Mac, switching back from Finder or an editor doesn't change scenePhase:
            // read the folders again when Senapso comes to the front, and every minute while
            // it's in front, so edits made in the files show up.
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                FolderSources.shared.refreshAll()
                Task { await CanvasStore.shared.syncWithFolder() }
            }
            .task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(60))
                    if NSApp.isActive { FolderSources.shared.refreshAll() }
                }
            }
            #endif
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    FolderSources.shared.refreshAll()
                    Task { await CanvasStore.shared.syncWithFolder() }
                    SafariBridge.publishBookmarks()
                    FolderWriteObserver.shared.poke()
                    SafariInbox.shared.processSoon()
                }
                if phase == .background { WidgetCacheWriter.shared.flush() }
            }
    }
}

// MARK: - App delegate

/// Registers for CloudKit silent pushes, so the library's iCloud copy stays current.
#if os(macOS)
final class SenapsoAppDelegate: NSObject, NSApplicationDelegate {
    /// Read before launch finishes, while the launch event is still the current one.
    private var openedAtLogin = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        openedAtLogin = LoginLaunch.launchedAtLogin
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Senapso Dev has no iCloud, so no CloudKit pushes to ask for.
        if !AppIdentity.isDev { NSApplication.shared.registerForRemoteNotifications() }
        // The menu bar drop icon. Opened at login, Senapso stays hidden behind it.
        MenuBarDropZone.shared.install()
        if openedAtLogin { NSApp.hide(nil) }
    }

    /// Continuity Camera ("Import from iPhone" in the menu bar icon's menu) asks the app,
    /// through its delegate, who takes the picture.
    @objc func validRequestor(forSendType sendType: NSPasteboard.PasteboardType?,
                              returnType: NSPasteboard.PasteboardType?) -> Any? {
        MenuBarDropZone.shared.requestor(sendType: sendType, returnType: returnType)
    }
}
#else
final class SenapsoAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        if !AppIdentity.isDev { application.registerForRemoteNotifications() }
        // Spotlight's big passes run here, while charging (`SpotlightIndexer`).
        SpotlightIndexer.registerBackgroundTask()
        return true
    }
}
#endif

#if os(macOS)
/// Prints this Mac's sync health and quits (`Senapso -syncHealth`, Dec 14 2026): rows,
/// distinct ids, rows iCloud hasn't got, deletes not sent, records waiting to be deleted,
/// last change. Reads the store read-only before anything opens it, so it is safe while
/// the app runs. Same query as `scripts/sync-health.sql`.
enum SyncHealth {
    static let query = """
    SELECT (SELECT count(*) FROM ZITEM), (SELECT count(DISTINCT ZID) FROM ZITEM),
      (SELECT count(*) FROM ZITEM i LEFT JOIN ANSCKRECORDMETADATA m
         ON m.ZENTITYPK = i.Z_PK AND m.ZENTITYID = i.Z_ENT WHERE m.Z_PK IS NULL),
      (SELECT count(*) FROM ANSCKRECORDMETADATA m LEFT JOIN ZITEM i ON m.ZENTITYPK = i.Z_PK
         WHERE m.ZENTITYID = (SELECT Z_ENT FROM Z_PRIMARYKEY WHERE Z_NAME = 'Item') AND i.Z_PK IS NULL),
      (SELECT count(*) FROM ANSCKRECORDMETADATA WHERE ZNEEDSCLOUDDELETE = 1),
      (SELECT datetime(max(ZTIMESTAMP) + 978307200, 'unixepoch') FROM ATRANSACTION)
    """

    static func printAndQuit() -> Never {
        guard let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: SenapsoStore.appGroupID) else {
            print("no app group container"); exit(1)
        }
        let path = group.appending(path: "Library/Application Support/default.store").path
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            print("could not open \(path)"); exit(1)
        }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK, sqlite3_step(stmt) == SQLITE_ROW else {
            print("query failed: \(String(cString: sqlite3_errmsg(db)))"); exit(1)
        }
        let cols = (0..<6).map { i -> String in
            sqlite3_column_text(stmt, Int32(i)).map { String(cString: $0) } ?? ""
        }
        sqlite3_finalize(stmt)
        print(cols.joined(separator: "|"))
        exit(0)
    }
}
#endif

#if os(macOS)
// MARK: - Menu bar (Apple HIG row 14, Arjun Dec 15 2026)

/// What the canvas in the front window can do from the menu bar (TimeGridView).
struct CanvasMenuActions {
    var isCover: Bool
    var canExport: Bool
    var goCover: () -> Void
    var showAll: () -> Void
    var zoomIn: () -> Void
    var zoomOut: () -> Void
    var actualSize: () -> Void
    var export: () -> Void
}

/// What the bottom bar in the front window can do from the menu bar (MasonryGridView).
struct BarMenuActions {
    var canFind: Bool
    var find: () -> Void
    var newSave: () -> Void
}

extension FocusedValues {
    @Entry var canvasMenu: CanvasMenuActions?
    @Entry var barMenu: BarMenuActions?
}

/// File › New Save (⌘N) and Export… (⌘E); Edit › Find… (⌘F); View › Cover, All and the
/// saved views (⌘1, ⌘2, ⌘3…), Time, Kind, Free (⌥⌘1–3), Zoom In (⌘+), Zoom Out (⌘−),
/// Actual Size (⌘0). The same commands as the window's pills and buttons; greyed out where
/// the window can't do them now (the first-run welcome, a save's detail view).
struct SenapsoCommands: Commands {
    @FocusedValue(\.canvasMenu) private var canvas
    @FocusedValue(\.barMenu) private var bar
    private var store: CanvasStore { .shared }

    var body: some Commands {
        // One window, one library: New Save takes New Window's place and key.
        CommandGroup(replacing: .newItem) {
            Button("New Save") { bar?.newSave() }
                .keyboardShortcut("n")
                .disabled(bar == nil)
        }
        CommandGroup(replacing: .importExport) {
            Button("Export…") { canvas?.export() }
                .keyboardShortcut("e")
                .disabled(canvas?.canExport != true)
        }
        // Replaces the text Find submenu, whose Use Selection for Find held ⌘E.
        CommandGroup(replacing: .textEditing) {
            Button("Find…") { bar?.find() }
                .keyboardShortcut("f")
                .disabled(bar?.canFind != true)
        }
        CommandGroup(before: .toolbar) {
            Toggle("Cover", isOn: Binding(get: { canvas?.isCover == true }, set: { _ in canvas?.goCover() }))
                .keyboardShortcut("1")
                .disabled(canvas == nil)
            Toggle("All", isOn: Binding(
                get: { canvas.map { !$0.isCover } == true && store.show == CanvasStore.allID },
                set: { _ in canvas?.showAll() }))
                .keyboardShortcut("2")
                .disabled(canvas == nil)
            ForEach(Array(store.canvases.enumerated()), id: \.element.id) { i, view in
                Toggle(view.name, isOn: Binding(
                    get: { store.show == view.id },
                    set: { _ in Task { await store.setShow(view.id) } }))
                    // ⌘3 to ⌘9 for the first seven saved views
                    .keyboardShortcut(i < 7 ? KeyboardShortcut(KeyEquivalent(Character("\(i + 3)")), modifiers: .command) : nil)
                    .disabled(canvas == nil)
            }
            Divider()
            ForEach(Array(CanvasArrange.allCases.enumerated()), id: \.element) { i, a in
                Toggle(a.label, isOn: Binding(
                    get: { canvas.map { !$0.isCover } == true && store.arrange == a },
                    set: { _ in
                        // Time on the Senapso card: out to All by time, as zooming out does.
                        if canvas?.isCover == true, store.arrange == a { canvas?.showAll(); return }
                        guard store.arrange != a else { return }
                        Feel.tap(.tick)
                        withAnimation(.smooth(duration: 0.25)) { store.arrange = a }
                    }))
                    .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: [.command, .option])
                    // Free needs a saved view, as in the arrange pill.
                    .disabled(canvas == nil || (a == .free && store.show == CanvasStore.allID))
            }
            Divider()
            Button("Zoom In") { canvas?.zoomIn() }
                .keyboardShortcut("+")
                .disabled(canvas == nil)
            Button("Zoom Out") { canvas?.zoomOut() }
                .keyboardShortcut("-")
                .disabled(canvas == nil)
            Button("Actual Size") { canvas?.actualSize() }
                .keyboardShortcut("0")
                .disabled(canvas == nil)
            Divider()
        }
    }
}
#endif
