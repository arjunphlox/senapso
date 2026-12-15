import SwiftUI
import UniformTypeIdentifiers
import SwiftData
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Where onboarding keeps its place. `active` keeps the steps up once a folder is added
/// (so steps 3 to 5 still show) and when the view menu's "Show the steps again" reopens
/// them; `step` brings you back to the same step after a quit (Arjun, Dec 6 2026: anything
/// unfinished must be easy to get back to). Screenshot runs pass `-onboarding.step N`.
enum Onboarding {
    static let activeKey = "onboarding.active"
    static let stepKey = "onboarding.step"
    static let steps = 5

    /// The view menu's "Show the steps again".
    static func reopen() {
        UserDefaults.standard.set(0, forKey: stepKey)
        UserDefaults.standard.set(true, forKey: activeKey)
    }
}

/// First run and "Show the steps again" (Arjun, Dec 15 2026; layout A on Scratch picks):
/// a split screen. Left, one step at a time, typeset like a page: "2 of 5" with the small
/// dotted wordmark on the same line, the heading, the words, then Back, Skip and Next.
/// Right, a small canvas of demo saves around the Senapso card that shows each step
/// (`OnboardingCanvas`). iPhone, and iPad held upright: the canvas on top (60 to 67% of the
/// screen), the steps under it at the height their words need.
///
/// Step 2 is where saves live: two equally weighted choices, "Make my Senapso Library in
/// iCloud Drive" (Apple's own sheet, filled in) or "Use folders I already have" (any number).
/// A folder is required, so until one is added Skip takes you to step 2, not past it.
/// Anything saved before the folder exists (share sheet, Shortcuts) is owed a file
/// (`FolderSources.pendingWrites`), written right after. On a second device, when the
/// shared list already names a folder, step 2 offers "Allow access" to it instead.
struct OnboardingView: View {
    @Environment(\.appTheme) private var theme
    @Environment(\.modelContext) private var context
    @Environment(\.enrichmentCoordinator) private var enrichmentCoordinator
    @State private var sources = FolderSources.shared
    @AppStorage(Onboarding.stepKey) private var step = 0
    @AppStorage(Onboarding.activeKey) private var active = false
    @State private var picking = false
    @State private var message: String?
    /// Start pressed: the panel slides away, then the app takes the window.
    @State private var closing = false
    @State private var dropTargeted = false
    /// The library's count when "Try it" opened: one more means the first save landed.
    @State private var countAtTry: Int?
    @State private var panelHeight: CGFloat = 0
    /// Keyboard focus starts on Next (Mac showed it on Skip or Back, the first button).
    @Namespace private var focusSpace

    /// Senapso Dev makes its own test library on the device, never the real one (Dec 6 2026).
    static let folderName = AppIdentity.isDev ? "Senapso Dev Library" : "Senapso Library"

    private var waiting: FolderSources.SharedFolder? { sources.sharedAwaitingAccess.first }
    private var hasFolder: Bool { !sources.folders.isEmpty }
    private var current: Int { min(max(step, 0), Onboarding.steps - 1) }
    private var firstSaved: Bool { countAtTry.map { sources.shownCount > $0 } ?? false }

    var body: some View {
        GeometryReader { geo in
            let stacked = SenapsoLayout.isPhone || geo.size.width < geo.size.height
            Group {
                if stacked {
                    VStack(spacing: 0) {
                        demo(stacked: true)
                        if !closing {
                            // The steps take the height their words need (the canvas keeps 55% or
                            // more; Arjun asked for 60 to 70%); a long one (larger text) scrolls.
                            ScrollView {
                                panel(stacked: true)
                                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { panelHeight = $0 }
                            }
                            .scrollBounceBehavior(.basedOnSize)
                            .frame(height: min(max(panelHeight, 1), geo.size.height * 0.45))
                            .background(theme.backgroundSubtle.ignoresSafeArea(edges: .bottom))
                            .overlay(alignment: .top) { Rectangle().fill(theme.borderSubtle).frame(height: 1) }
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                    }
                } else {
                    HStack(spacing: 0) {
                        if !closing {
                            panel(stacked: false)
                                .frame(width: max(340, geo.size.width * 0.4))
                                .background(theme.backgroundSubtle.ignoresSafeArea())
                                .overlay(alignment: .trailing) { Rectangle().fill(theme.borderSubtle).frame(width: 1) }
                                .transition(.move(edge: .leading).combined(with: .opacity))
                        }
                        demo(stacked: false)
                    }
                }
            }
        }
        .background(theme.background.ignoresSafeArea())
        #if os(macOS)
        // The app's own window chrome: no title bar, the window buttons over the panel.
        .ignoresSafeArea(edges: .top)
        .background(MacWindowConfigurator())
        .onAppear { WindowChromeController.shared.calendarChrome = true }
        #endif
        .onAppear {
            // First run: keep the steps up after the folder is added, until Start or Skip.
            if !hasFolder { active = true }
            if current == 3 { countAtTry = sources.shownCount }
        }
        .onChange(of: step) { _, s in
            message = nil
            countAtTry = s == 3 ? sources.shownCount : nil
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder], allowsMultipleSelection: waiting == nil) { result in
            guard case .success(let urls) = result else { return }
            for url in urls { finish(url) }
        }
        #if os(macOS)
        .fileDialogDefaultDirectory(waiting.map { Self.iCloudDrive.appendingPathComponent(String($0.place.dropFirst("iCloud Drive/".count))) } ?? Self.makeIn)
        #endif
    }

    // MARK: - The right side

    private func demo(stacked: Bool) -> some View {
        OnboardingCanvas(step: closing ? Onboarding.steps - 1 : current,
                         libraryCount: sources.shownCount,
                         stacked: stacked,
                         dropTargeted: dropTargeted,
                         firstSave: firstSaved)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            // Once a folder is added, a drop anywhere on the canvas is a real save (step 4,
            // "Try it", asks for one). Before that there's nowhere to put it.
            .onDrop(of: DropImportService.windowDropTypes, isTargeted: $dropTargeted) { providers in
                guard hasFolder else { return false }
                return DropImportService.importAsNewItem(from: providers, context: context, coordinator: enrichmentCoordinator)
            }
            .accessibilityHidden(true)
    }

    // MARK: - The left side (the bottom on iPhone)

    private var touch: Bool { SenapsoLayout.isTouch }
    private var headingSize: CGFloat { SenapsoLayout.isPhone ? 28 : touch ? 36 : 34 }
    private var bodySize: CGFloat { touch ? 17 : 15 }
    private var smallSize: CGFloat { touch ? 15 : 13 }

    private func panel(stacked: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center) {
                Text("\(current + 1) of \(Onboarding.steps)")
                    .font(.karst(size: smallSize))
                    .foregroundStyle(theme.textSecondary)
                Spacer(minLength: 12)
                // Arjun's dotted wordmark, small, on the step line (Dec 15 2026).
                let w: CGFloat = touch ? 96 : 84
                SenapsoWordmark()
                    .fill(theme.textPrimary)
                    .frame(width: w, height: w * SenapsoWordmark.aspect)
                    .accessibilityElement()
                    .accessibilityLabel("Senapso")
            }
            Text(heading)
                .font(.karst(size: headingSize))
                .foregroundStyle(theme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, stacked ? 14 : 28)
                .padding(.bottom, 10)
                .accessibilityAddTraits(.isHeader)
            stepBody(stacked: stacked)
            if stacked { nav(stacked: true).padding(.top, 20) } else { Spacer(minLength: 24); nav(stacked: false) }
        }
        .frame(maxWidth: stacked ? .infinity : 520, alignment: .leading)
        .padding(.horizontal, stacked ? 24 : 40)
        // Mac: clear the window buttons (they sit 12 down over the panel).
        .padding(.top, stacked ? 18 : (touch ? 32 : 56))
        .padding(.bottom, stacked ? 12 : 32)
        .frame(maxWidth: .infinity, maxHeight: stacked ? nil : .infinity, alignment: .topLeading)
    }

    private var heading: String {
        switch current {
        case 0: return "Senapso is a place for processing your saves."
        case 1: return waiting != nil ? "Your library is in iCloud Drive" : hasFolder ? "Your saves live here" : "Where your saves live"
        case 2: return "Save from anywhere"
        case 3: return firstSaved ? "That’s your first save" : "Try it"
        default: return "That’s all"
        }
    }

    @ViewBuilder private func stepBody(stacked: Bool) -> some View {
        switch current {
        case 0:
            words("Pages, pictures, PDFs and notes sit side by side, so you see what they share.")
        case 1:
            folderStep(stacked: stacked)
        case 2:
            VStack(alignment: .leading, spacing: touch ? 8 : 10) {
                ForEach(Self.ways, id: \.self) { way in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Circle().fill(theme.textSecondary).frame(width: 5, height: 5).alignmentGuide(.firstTextBaseline) { $0[.bottom] + 4 }
                        Text(way).font(.karst(size: bodySize)).foregroundStyle(theme.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.top, 4)
        case 3:
            words(firstSaved ? "It’s in your folder as a file, and on the canvas with the rest."
                  : SenapsoLayout.isPhone ? "Share a page from Safari to Senapso, or copy a link and ask Siri to save what you copied. It becomes your first save."
                  : "Drag a picture, link or file from another app onto the Senapso card. It becomes your first save.")
        default:
            words("The steps tuck away so the canvas has the whole \(Self.windowWord). Find them again in the view menu.")
        }
    }

    /// The ways to save that exist today (Dec 15 2026): window drop (Mac, iPad), the share
    /// sheet, the Siri / Shortcuts phrase, and the + button's paste box.
    static var ways: [String] {
        var w: [String] = []
        if !SenapsoLayout.isPhone { w.append("Drop anything onto the Senapso card") }
        w.append("Share › Senapso, from any app")
        w.append("Copy, then say “Save what I copied to Senapso”")
        w.append("Paste links with the + button")
        return w
    }

    private static var windowWord: String { SenapsoLayout.isPhone ? "screen" : "window" }

    private func words(_ s: String) -> some View {
        Text(s)
            .font(.karst(size: bodySize))
            .foregroundStyle(theme.textSecondary)
            .lineSpacing(3)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Step 2: where saves live

    @ViewBuilder private func folderStep(stacked: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let waiting {
                words("Your other device keeps it in \(waiting.place). Let this \(Self.deviceName) open it too.")
                HStack(spacing: 8) {
                    Button("Allow access") { picking = true }.buttonStyle(OnboardingPill(kind: .filled, wide: true))
                    Button("Make a new one instead") { make() }.buttonStyle(OnboardingPill(kind: .outline, wide: true))
                }
                .padding(.top, 18)
            } else if hasFolder {
                words("Each save is a file you own, in \(sources.folders.count == 1 ? "this folder" : "these folders"). Add more any time.")
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(sources.folders) { f in
                        Label(f.name, systemImage: "folder")
                            .font(.karst(size: bodySize))
                            .foregroundStyle(theme.textPrimary)
                    }
                }
                .padding(.top, 14)
                Button("Add another folder") { picking = true }
                    .buttonStyle(OnboardingPill(kind: .outline))
                    .padding(.top, 14)
            } else if stacked {
                words("Each save is a file you own. Make a Senapso Library in iCloud Drive, or use your own folders.")
                // The two choices weigh the same (Arjun, Dec 15 2026): same style, same width.
                HStack(spacing: 8) {
                    Button("Make my library") { make() }.buttonStyle(OnboardingPill(kind: .outline, wide: true))
                    Button("Use my folders") { picking = true }.buttonStyle(OnboardingPill(kind: .outline, wide: true))
                }
                .padding(.top, 16)
            } else {
                words("Each save is a file you own. Pick where they go.")
                VStack(spacing: 10) {
                    choice("Make my Senapso Library in iCloud Drive", "Senapso makes it. All your devices share it.") { make() }
                    choice("Use folders I already have", "Add as many as you like.") { picking = true }
                }
                .padding(.top, 18)
            }
            if let message {
                Text(message)
                    .font(.karst(size: smallSize))
                    .foregroundStyle(theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 12)
            } else if !hasFolder, sources.unsavedCount > 0 {
                let n = sources.unsavedCount
                Text("\(n) save\(n == 1 ? " is" : "s are") waiting. They go in as soon as there’s a folder.")
                    .font(.karst(size: smallSize))
                    .foregroundStyle(theme.textSecondary)
                    .padding(.top, 12)
            }
        }
    }

    private func choice(_ title: String, _ line: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.karst(size: bodySize, weight: .medium)).foregroundStyle(theme.textPrimary)
                Text(line).font(.karst(size: smallSize)).foregroundStyle(theme.textSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(OnboardingChoiceStyle())
    }

    // MARK: Back, Skip, Next

    private func nav(stacked: Bool) -> some View {
        HStack(spacing: 8) {
            if current > 0 {
                Button("Back") { go(current - 1) }.buttonStyle(OnboardingPill(kind: .outline))
            }
            // Skip sits left of Next (Arjun, Dec 15 2026). With no folder yet it takes you to
            // step 2: Senapso needs one.
            if current < Onboarding.steps - 1, !(current == 1 && !hasFolder) {
                Button("Skip") { skip() }.buttonStyle(OnboardingPill(kind: .plain))
            }
            Spacer(minLength: 0)
            // iPhone, step 2 with no folder: the two choices are the way on.
            if !(stacked && current == 1 && !hasFolder) {
                Button(current == Onboarding.steps - 1 ? "Start" : "Next") { next() }
                    .buttonStyle(OnboardingPill(kind: .filled))
                    .modifier(OnboardingDefaultFocus(space: focusSpace))
                    .disabled(current == 1 && !hasFolder)
                    .keyboardShortcut(.defaultAction)
            }
        }
        #if os(macOS)
        .focusScope(focusSpace)
        #endif
    }

    private func go(_ s: Int) {
        withAnimation(.smooth(duration: 0.3)) { step = min(max(s, 0), Onboarding.steps - 1) }
    }

    private func next() {
        if current == Onboarding.steps - 1 { close() } else { go(current + 1) }
    }

    private func skip() {
        if hasFolder { close() } else { go(1) }
    }

    /// Start (or Skip once there's a folder): the panel slides away, the canvas takes the
    /// window, then the app replaces it.
    private func close() {
        withAnimation(.smooth(duration: 0.5)) { closing = true }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(650))
            step = 0
            active = false
        }
    }

    private static var deviceName: String {
        #if os(macOS)
        return "Mac"
        #else
        return UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        #endif
    }

    /// Adds the folder, then writes the saves made before it existed.
    @discardableResult
    private func finish(_ url: URL) -> Bool {
        let outcome = sources.add(url: url)
        switch outcome {
        case .added:
            message = nil
            FolderWriteObserver.shared.poke()
        case .duplicate(let name): message = "\(name) is already added."
        case .covered(let name): message = "Already covered by \(name)."
        case .covers(let name): message = "That folder holds \(name), which is already added."
        case .devRefused: message = FolderSources.devRefusedMessage
        case .failed: message = "Senapso couldn’t keep access to that folder. Pick it again with “Use folders I already have”."
        }
        if case .added = outcome { return true }
        return false
    }

    // MARK: - Making the folder

    #if os(macOS)
    /// iCloud Drive in the real home (the app's own home is its sandbox container).
    static var iCloudDrive: URL {
        var home = NSHomeDirectory()
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir { home = String(cString: dir) }
        return URL(fileURLWithPath: home).appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
    }

    /// Where the welcome makes the library: iCloud Drive, or ~/Documents for Senapso Dev.
    static var makeIn: URL {
        guard AppIdentity.isDev else { return iCloudDrive }
        return iCloudDrive.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Documents", isDirectory: true)
    }

    /// A save sheet already set to "Senapso Library" in iCloud Drive: one more click makes it.
    /// A folder of that name that already exists is used as it is, never replaced.
    private func make() {
        let panel = NSSavePanel()
        panel.title = "Make your Senapso Library"
        panel.message = "Senapso keeps every save here as a file."
        panel.prompt = "Create"
        panel.nameFieldLabel = "Name:"
        panel.nameFieldStringValue = Self.folderName
        panel.directoryURL = Self.makeIn
        panel.canCreateDirectories = true
        panel.isExtensionHidden = true
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                do {
                    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                } catch {
                    // Say why when Senapso can tell (HIG review row 12, Dec 15 2026).
                    let parent = url.deletingLastPathComponent()
                    if !FileManager.default.fileExists(atPath: parent.path), parent.path.hasPrefix(Self.iCloudDrive.path) {
                        message = "iCloud Drive isn’t on for this Mac. Turn it on in System Settings › Apple Account › iCloud, or pick another place."
                    } else if (error as NSError).code == NSFileWriteNoPermissionError {
                        message = "Senapso isn’t allowed to make a folder there. Pick another place."
                    } else {
                        message = "Couldn’t make the folder there: \(error.localizedDescription) Pick another place."
                    }
                    return
                }
                finish(url)
            }
        }
    }
    #else
    /// The Files sheet, exporting an empty "Senapso Library" folder: pick iCloud Drive (it
    /// opens there) and tap Move. If the folder Files returns can't be kept, the folder
    /// picker opens on it so one tap gives Senapso access.
    private func make() {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("first-run-\(UUID().uuidString)", isDirectory: true)
        let folder = staging.appendingPathComponent(Self.folderName, isDirectory: true)
        do { try fm.createDirectory(at: folder, withIntermediateDirectories: true) } catch {
            picking = true
            return
        }
        FolderExportPresenter.shared.present(folder) { url in
            try? fm.removeItem(at: staging)
            guard let url else { return }
            _ = url.startAccessingSecurityScopedResource()
            // Files couldn't hand over a folder Senapso can keep: pick it once in the folder picker.
            if !finish(url), sources.folders.isEmpty { message = nil; picking = true }
        }
    }
    #endif
}

#if !os(macOS)
/// Presents the Files export sheet from SwiftUI and hands back where the folder went.
@MainActor
final class FolderExportPresenter: NSObject, UIDocumentPickerDelegate {
    static let shared = FolderExportPresenter()
    private var done: ((URL?) -> Void)?

    func present(_ folder: URL, done: @escaping (URL?) -> Void) {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        guard var top = scene?.windows.first(where: \.isKeyWindow)?.rootViewController else { done(nil); return }
        while let next = top.presentedViewController { top = next }
        let picker = UIDocumentPickerViewController(forExporting: [folder], asCopy: false)
        picker.delegate = self
        self.done = done
        top.present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        done?(urls.first); done = nil
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        done?(nil); done = nil
    }
}
#endif

/// The panel's pills: the app's one pill size (36 on Mac, 44 on iPad and iPhone; Karst 14 / 17).
/// Filled = the accent with its own ink (Next, Start); outline = Back and the iPhone folder
/// choices; plain = Skip.
private struct OnboardingPill: ButtonStyle {
    enum Kind { case filled, outline, plain }
    @Environment(\.appTheme) private var theme
    @Environment(\.isEnabled) private var enabled
    let kind: Kind
    var wide = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.karst(size: SenapsoLayout.pillFontSize, weight: .medium))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .foregroundStyle(kind == .filled ? theme.accentContrast : kind == .plain ? theme.textSecondary : theme.textPrimary)
            .padding(.horizontal, SenapsoLayout.pillPadding)
            .frame(maxWidth: wide ? .infinity : nil, minHeight: SenapsoLayout.pillHeight)
            .background(kind == .filled ? theme.accentColor : .clear, in: Capsule())
            .overlay { if kind == .outline { Capsule().stroke(theme.border, lineWidth: 1) } }
            .contentShape(Capsule())
            .opacity(!enabled ? 0.4 : configuration.isPressed ? 0.75 : 1)
    }
}

/// Mac: keyboard focus starts on Next.
private struct OnboardingDefaultFocus: ViewModifier {
    let space: Namespace.ID
    func body(content: Content) -> some View {
        #if os(macOS)
        content.prefersDefaultFocus(in: space)
        #else
        content
        #endif
    }
}

/// The two folder choices on Mac and iPad: same box, same weight.
private struct OnboardingChoiceStyle: ButtonStyle {
    @Environment(\.appTheme) private var theme
    @State private var hover = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(hover || configuration.isPressed ? theme.surfaceRaised : .clear))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(theme.border, lineWidth: 1))
            .onHover { hover = $0 }
    }
}
