import SwiftUI
import UniformTypeIdentifiers

/// Changes not saved to a folder file yet (plan step 2, Dec 2 2026: on Dec 1 the Mac
/// failed ~5,500 writes and said nothing). Shows in the bottom bar only while some are
/// owed; tap for the reason and one fix. Same size as the other bar pills. Web twin:
/// `#unsaved-btn` in app.js.
struct UnsavedPill: View {
    var compactPhone = false
    @Environment(\.appTheme) private var theme
    @State private var sources = FolderSources.shared
    @State private var open = false
    @State private var picking = false

    private var count: Int { sources.folders.isEmpty ? 0 : sources.unsavedCount }
    private var changes: String { count == 1 ? "1 change" : "\(count) changes" }

    private func unreachable(_ id: UUID) -> Bool {
        if case .unreachable? = sources.status[id] { return true }
        return false
    }

    /// The folder to pick again: one macOS refuses or Senapso can't reach.
    private var blocked: FolderSources.Folder? {
        sources.folders.first { sources.writeRefused.contains($0.id) || unreachable($0.id) }
    }

    /// Where the changes should have gone: the blocked folder, else where new saves go.
    private var place: String {
        if blocked == nil, sources.folders.count > 1 { return "your folders" }
        guard let f = blocked ?? sources.folders.first(where: { $0.id == sources.savesFolderID }) else { return "your folder" }
        return f.displayPath.isEmpty ? f.name : f.displayPath
    }

    private var reason: String {
        if let f = blocked {
            return unreachable(f.id)
                ? "Senapso can’t reach \(f.name). It may have moved. Pick the folder again and Senapso saves them."
                : "\(f.name) doesn’t let Senapso write to it right now. Pick the folder again to give Senapso access, and Senapso saves them."
        }
        return "\(sources.lastWriteError ?? "Saving to the folder failed.") Senapso tries again every 20 seconds."
    }

    var body: some View {
        if count > 0 {
            let height = SenapsoLayout.controlBarHeight(compactPhone: compactPhone)
            let symbol = SenapsoLayout.controlBarSymbolSize(compactPhone: compactPhone)
            Button { open.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: symbol - 2, weight: .medium))
                        .foregroundStyle(Color.orange)
                    Text(compactPhone ? "\(count) not saved" : "\(changes) not saved")
                        .font(.karst(size: 14))
                        .lineLimit(1)
                        .fixedSize()
                }
                .foregroundStyle(theme.textPrimary)
                .padding(.horizontal, 14)
                .frame(minHeight: height, maxHeight: height)
                .background(theme.surfaceRaised.opacity(SenapsoLayout.controlBarGlassFillOpacity), in: Capsule())
                .overlay(Capsule().stroke(open ? theme.accentColor : theme.border, lineWidth: 1))
                .glassEffect(.regular.interactive(), in: .capsule)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("\(changes) not saved to \(place)")
            .accessibilityLabel("\(changes) not saved to \(place)")
            .popover(isPresented: $open, arrowEdge: SenapsoLayout.bottomBarPopoverEdge) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("\(changes) not saved to \(place)")
                        .font(.karst(size: 15))
                        .foregroundStyle(theme.textPrimary)
                    Text(reason)
                        .font(.karst(.caption))
                        .foregroundStyle(theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(blocked == nil ? "Try again" : "Pick the folder again") {
                        if blocked == nil {
                            FolderWriteObserver.shared.poke()
                            open = false
                        } else {
                            open = false
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { picking = true }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(theme.accentColor)
                }
                .padding(16)
                .frame(width: 320, alignment: .leading)
                .environment(\.appTheme, theme)
                .preferredColorScheme(theme.colorScheme)
                .presentationCompactAdaptation(.popover)
            }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
                guard case .success(let url) = result, let f = blocked else { return }
                _ = sources.replace(f.id, with: url)
                FolderWriteObserver.shared.poke()
            }
        }
    }
}

/// Files iCloud is still downloading into the added folders (HIG Loading › Showing progress;
/// HIG review row 11, Dec 15 2026). Before this, the count showed only in Settings › Folders
/// and saves simply arrived late. Same size and look as the not-saved pill, next to it in the
/// bottom bar; hidden while changes aren't saved (that pill matters more) and when nothing
/// is downloading. No picture placeholders: cards still appear only when their picture is ready.
struct DownloadingPill: View {
    var compactPhone = false
    @Environment(\.appTheme) private var theme
    @State private var sources = FolderSources.shared
    @State private var open = false

    private var count: Int { sources.downloading.values.reduce(0, +) }
    private var files: String { count == 1 ? "1 file" : "\(count.formatted()) files" }

    var body: some View {
        if count > 0, sources.unsavedCount == 0 {
            let height = SenapsoLayout.controlBarHeight(compactPhone: compactPhone)
            let symbol = SenapsoLayout.controlBarSymbolSize(compactPhone: compactPhone)
            Button { open.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "icloud.and.arrow.down")
                        .font(.system(size: symbol - 2, weight: .medium))
                        .foregroundStyle(theme.textSecondary)
                    Text(compactPhone ? count.formatted() : "Getting \(files) from iCloud")
                        .font(.karst(size: 14))
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize()
                        .contentTransition(.numericText())
                }
                .foregroundStyle(theme.textPrimary)
                .padding(.horizontal, 14)
                .frame(minHeight: height, maxHeight: height)
                .background(theme.surfaceRaised.opacity(SenapsoLayout.controlBarGlassFillOpacity), in: Capsule())
                .overlay(Capsule().stroke(open ? theme.accentColor : theme.border, lineWidth: 1))
                .glassEffect(.regular.interactive(), in: .capsule)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .animation(.default, value: count)
            .help("Getting \(files) from iCloud")
            .accessibilityLabel("Getting \(files) from iCloud")
            .popover(isPresented: $open, arrowEdge: SenapsoLayout.bottomBarPopoverEdge) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Getting \(files) from iCloud")
                        .font(.karst(size: 15))
                        .foregroundStyle(theme.textPrimary)
                    Text("Their saves appear on the canvas as each one arrives. You can keep using Senapso while this runs.")
                        .font(.karst(.caption))
                        .foregroundStyle(theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(16)
                .frame(width: 320, alignment: .leading)
                .environment(\.appTheme, theme)
                .preferredColorScheme(theme.colorScheme)
                .presentationCompactAdaptation(.popover)
            }
        }
    }
}
