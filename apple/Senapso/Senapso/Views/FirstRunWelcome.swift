import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// First run (TestFlight readiness, Dec 3 2026): no folder added yet. A folder is required,
/// so the whole window is the welcome (Arjun: full screen on the accent, nothing else to
/// tap while there are no items) that makes "Senapso Library" in iCloud Drive with Apple's
/// own sheet, filled in (two taps). Anything saved before the folder exists (share sheet,
/// Shortcuts) is owed a file (`FolderSources.pendingWrites`), written right after.
/// On a second device, when the shared list already names a folder, the card offers
/// "Allow access" to it instead.
struct FirstRunWelcome: View {
    @Environment(\.appTheme) private var theme
    @State private var sources = FolderSources.shared
    @State private var picking = false
    @State private var message: String?

    /// Senapso Dev makes its own test library on the device, never the real one (Dec 6 2026).
    static let folderName = AppIdentity.isDev ? "Senapso Dev Library" : "Senapso Library"

    private var waiting: FolderSources.SharedFolder? { sources.sharedAwaitingAccess.first }
    private var buttonHeight: CGFloat { SenapsoLayout.isPhone ? 44 : 36 }

    /// Option B on Scratch picks (Arjun, Dec 3 2026), on the accent: the whole window is the
    /// theme's accent, with one centred column (the dotted Senapso wordmark, the heading, the words,
    /// the two buttons) in the accent's own ink, as the Cover's Senapso card draws it.
    var body: some View {
        // No ScrollView: its soft top edge drew a lighter strip under the window buttons.
        // The column is short enough for every window and phone.
        // Color.clear takes the window's size without asking for more (a bare flexible frame
        // let the Mac window grow to the screen's height).
        Color.clear.overlay {
            welcome
                .frame(maxWidth: 400)
                .padding(.horizontal, 24)
        }
        .background(theme.accentColor.ignoresSafeArea())
        #if os(macOS)
        // The app's own window chrome: no title bar, the window buttons over the accent.
        .ignoresSafeArea(edges: .top)
        .background(MacWindowConfigurator())
        .onAppear { WindowChromeController.shared.calendarChrome = true }
        #endif
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            guard case .success(let url) = result else { return }
            finish(url)
        }
        #if os(macOS)
        .fileDialogDefaultDirectory(waiting.map { Self.iCloudDrive.appendingPathComponent(String($0.place.dropFirst("iCloud Drive/".count))) } ?? Self.makeIn)
        #endif
    }

    private var ink: Color { theme.accentContrast }
    private var buttonWidth: CGFloat { SenapsoLayout.isPhone ? 300 : 280 }
    private var wordmarkWidth: CGFloat { SenapsoLayout.isPhone ? 220 : 260 }

    private var welcome: some View {
        VStack(spacing: 0) {
            // The dotted wordmark, as on the Senapso card (Arjun, Dec 14 2026). About as wide
            // as the old 64pt Karst title (Claude assumed the width).
            SenapsoWordmark()
                .fill(ink)
                .frame(width: wordmarkWidth, height: wordmarkWidth * SenapsoWordmark.aspect)
                .padding(.bottom, 24)
                .accessibilityElement()
                .accessibilityLabel("Senapso")
                .accessibilityAddTraits(.isHeader)
            // No "Welcome to Senapso" heading: the wordmark already says where you are
            // (Arjun, Dec 14 2026). The line under it leads with the action.
            if waiting != nil {
                Text("Your library is in iCloud Drive")
                    .font(.karst(size: SenapsoLayout.isPhone ? 24 : 26, weight: .medium))
                    .foregroundStyle(ink)
                    .padding(.bottom, 10)
            }
            Text(waiting.map { "Your other device keeps it in \($0.place). Let this \(Self.deviceName) open it too." }
                 ?? "Make one folder for everything you save. Each save stays there as a file you own, in iCloud Drive, so your Mac, iPad and iPhone share it.")
                .font(.karst(size: SenapsoLayout.isPhone ? 17 : 15))
                .foregroundStyle(ink.opacity(0.75))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 24)

            Group {
                Button(waiting == nil ? "Make “\(Self.folderName)”" : "Allow access") {
                    if waiting == nil { make() } else { picking = true }
                }
                .buttonStyle(WelcomeButtonStyle(height: buttonHeight, filled: true))

                Button(waiting == nil ? "Use a folder I already have…" : "Make a new one instead") {
                    if waiting == nil { picking = true } else { make() }
                }
                .buttonStyle(WelcomeButtonStyle(height: buttonHeight, filled: false))
                .padding(.top, 8)
            }
            .frame(maxWidth: buttonWidth)

            if let message {
                Text(message)
                    .font(.karst(.callout))
                    .foregroundStyle(ink.opacity(0.75))
                    .multilineTextAlignment(.center)
                    .padding(.top, 14)
            } else if sources.unsavedCount > 0 {
                let n = sources.unsavedCount
                Text("\(n) save\(n == 1 ? " is" : "s are") waiting. They go in as soon as the folder is made.")
                    .font(.karst(.callout))
                    .foregroundStyle(ink.opacity(0.75))
                    .multilineTextAlignment(.center)
                    .padding(.top, 14)
            }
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
        case .failed: message = "Senapso couldn’t keep access to that folder. Pick it again with “Use a folder I already have…”."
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

private struct WelcomeButtonStyle: ButtonStyle {
    @Environment(\.appTheme) private var theme
    let height: CGFloat
    let filled: Bool

    func makeBody(configuration: Configuration) -> some View {
        let ink = theme.accentContrast
        configuration.label
            .font(.karst(size: SenapsoLayout.isPhone ? 17 : 14, weight: .medium))
            .foregroundStyle(filled ? theme.accentColor : ink)
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, minHeight: height)
            .background(filled ? ink : .clear, in: Capsule())
            .overlay { if !filled { Capsule().stroke(ink.opacity(0.35), lineWidth: 1) } }
            .contentShape(Capsule())
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}
