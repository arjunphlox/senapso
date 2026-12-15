import SwiftUI
import SwiftData
import UniformTypeIdentifiers
import PhotosUI

/// Settings, one page (Arjun, Dec 3 2026): you, Folders, Appearance, then the version.
/// Opens from your picture in the bottom bar. The Folders pill left the top bar for here;
/// the web account, Sync, About and grid-columns sections are gone (Senapso web retires).
struct UserPreferencesContent: View {
    @AppStorage(ThemeAppearancePreference.storageKey) private var rawMode: String = ThemeAppearancePreference.defaultMode
    @AppStorage("theme.accent") private var rawAccent: String = AccentColor.senapso.rawValue

    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var systemScheme

    private var resolvedMode: ColorMode {
        ThemeAppearancePreference.resolvedColorMode(rawMode: rawMode, systemScheme: systemScheme)
    }

    private var version: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.0"
    }

    var body: some View {
        Form {
            Section {
                ProfileHeaderRow()
            }

            FolderSourcesSection()

            Section {
                Picker("Mode", selection: $rawMode) {
                    Text("System").tag(ThemeAppearancePreference.system)
                    Text("Light").tag(ColorMode.light.rawValue)
                    Text("Dark").tag(ColorMode.dark.rawValue)
                }
                .pickerStyle(.segmented)

                AccentColorPickerRow(
                    rawAccent: $rawAccent,
                    mode: resolvedMode
                )
            } header: {
                Text("Appearance")
            } footer: {
                Text("Senapso \(version)")
                    .font(.karst(.caption))
                    .foregroundStyle(theme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.top, 8)
            }
        }
    }
}

// MARK: - Folders

/// The folders Senapso reads and writes (folder engine plan 4b). One row per folder: name,
/// items and place, a "New saves" tag, and one ⋯ menu for the rest (Arjun, Dec 3 2026).
struct FolderSourcesSection: View {
    @Environment(\.appTheme) private var theme
    @State private var sources = FolderSources.shared
    @State private var picking = false
    /// nil = adding a folder, else the folder being picked again.
    @State private var replacing: UUID?
    @State private var message: String?
    /// A folder just picked to add: asked once what to read from it (part 3).
    @State private var pendingAdd: URL?
    /// Sum up a folder (Dec 6 2026): each folder's three lines for this visit, and the one
    /// being summed up now.
    @State private var sumUps: [UUID: String] = [:]
    @State private var summing: UUID?
    private static let otherFiles = "Markdown, text, CSV, bookmark and link files"
    private static let tidy = "Senapso may tidy this folder and add Markdown files and folders to it. Nothing already in it is lost or removed."

    #if os(macOS)
    private static let revealLabel = "Show in Finder"
    #else
    private static let revealLabel = "Show in Files"
    #endif

    var body: some View {
        Section("Folders") {
            ForEach(sources.folders) { folder in
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(folder.name)
                            .font(.karst(.body))
                            .foregroundStyle(theme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(detail(folder))
                            .font(.karst(.caption))
                            .foregroundStyle(theme.textSecondary)
                            .lineLimit(2)
                        if let warning = warning(folder) {
                            Text(warning)
                                .font(.karst(.caption))
                                .foregroundStyle(Color.orange)
                        }
                        if summing == folder.id || sumUps[folder.id] != nil {
                            Text(summing == folder.id ? "Summing up…" : sumUps[folder.id] ?? "")
                                .font(.karst(.callout))
                                .foregroundStyle(summing == folder.id ? theme.textSecondary : theme.textPrimary)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                                .padding(.top, 4)
                        }
                    }
                    Spacer(minLength: 8)
                    if sources.savesFolderID == folder.id {
                        Text("New saves")
                            .font(.karst(size: 11))
                            .foregroundStyle(theme.accentColor)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 1)
                            .overlay(Capsule().stroke(theme.accentColor.opacity(0.45), lineWidth: 1))
                            .fixedSize()
                    }
                    folderMenu(folder)
                }
            }
            // Added on another Mac, iPad or iPhone: this device needs access once.
            ForEach(sources.sharedAwaitingAccess) { shared in
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(shared.name)
                            .font(.karst(.body))
                            .foregroundStyle(theme.textPrimary)
                        Text("Added on another device · \(shared.place)")
                            .font(.karst(.caption))
                            .foregroundStyle(theme.textSecondary)
                    }
                    Spacer(minLength: 8)
                    Button("Allow access") { replacing = nil; picking = true }
                        .buttonStyle(.borderless)
                        .foregroundStyle(theme.accentColor)
                }
            }
            Button("Add folder…") { replacing = nil; picking = true }
                .buttonStyle(.borderless)
                .foregroundStyle(theme.accentColor)
            if let message {
                Text(message).font(.karst(.caption)).foregroundStyle(theme.textSecondary)
            }
            if sources.folders.isEmpty {
                Text(FolderSources.showsOnlyFolders
                     ? "Senapso shows only the items in the folders you add here, such as iCloud Drive/Senapso."
                     : "Add the folders your Senapso items live in, such as iCloud Drive/Senapso.")
                    .font(.karst(.caption))
                    .foregroundStyle(theme.textSecondary)
            }
            if FolderSources.showsOnlyFolders, !sources.folders.isEmpty { FolderMissingRows() }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            guard case .success(let url) = result else { return }
            if let id = replacing { show(sources.replace(id, with: url)); return }
            if let clash = sources.check(url: url) { show(clash); return }
            pendingAdd = url
        }
        .confirmationDialog(
            "What should Senapso read from \(pendingAdd?.lastPathComponent ?? "this folder")?",
            isPresented: Binding(get: { pendingAdd != nil }, set: { if !$0 { pendingAdd = nil } }),
            titleVisibility: .visible
        ) {
            Button("Senapso items only") { addPending(ingest: false) }
            Button("Also its other files") { addPending(ingest: true) }
            Button("Cancel", role: .cancel) { pendingAdd = nil }
        } message: {
            Text("Other files are its \(Self.otherFiles): each web address in them becomes an item, saved as a Markdown file in this folder. \(Self.tidy)")
        }
    }

    /// Everything else a folder can do. "Pick again" covers the old Replace and Allow writing.
    private func folderMenu(_ folder: FolderSources.Folder) -> some View {
        Menu {
            Button(Self.revealLabel) { sources.revealFolder(folder.id) }
                .disabled(sources.roots[folder.id] == nil)
            Button(sumUps[folder.id] == nil ? "Sum up" : "Sum up again") { sumUp(folder.id) }
                .disabled(summing != nil || sources.modelContainer == nil || folder.count == 0)
            if sumUps[folder.id] != nil {
                Button("Hide sum-up") { sumUps[folder.id] = nil }
            }
            if sources.folders.count > 1, sources.savesFolderID != folder.id {
                Button("Use for new saves") { sources.setSavesFolder(folder.id) }
            }
            Button(folder.ingest == true ? "Only read Senapso items" : "Also read other files") {
                let on = folder.ingest != true
                sources.setIngest(folder.id, on)
                message = on ? "Reading its other files: their links become items." : "Senapso items only. Items already made stay."
            }
            Button("Pick again…") { replacing = folder.id; picking = true }
            Divider()
            Button("Remove from Senapso", role: .destructive) {
                sources.remove(folder.id)
                message = "Folder removed. Its files are untouched."
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(theme.textSecondary)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("More for \(folder.name)")
    }

    /// Three lines on the folder's saves: main kinds and subjects, colours, the odd one out.
    /// Counted by rules, worded by Apple's on-device model where this device has it.
    private func sumUp(_ id: UUID) {
        guard summing == nil, let container = sources.modelContainer else { return }
        let ids = Set(sources.lookup.compactMap { key, places in places.contains { $0.folderID == id } ? key : nil })
        let useModel = SetSumUpRunner.modelReady
        summing = id
        Task {
            let text = await SetSumUpRunner.run(container: container, slugs: nil, ids: ids, useModel: useModel)
            sumUps[id] = text
            summing = nil
        }
    }

    /// One line when the folder needs you; the fix is "Pick again" in the ⋯ menu.
    private func warning(_ folder: FolderSources.Folder) -> String? {
        if sources.writeRefused.contains(folder.id) { return "Senapso can’t write here. Use ⋯ › Pick again." }
        if folder.writable != true { return "Read only. Use ⋯ › Pick again to let Senapso save here." }
        return nil
    }

    private func addPending(ingest: Bool) {
        guard let url = pendingAdd else { return }
        pendingAdd = nil
        show(sources.add(url: url, ingest: ingest))
    }

    private func show(_ outcome: FolderSources.AddResult) {
        switch outcome {
        case .added: message = nil
        case .duplicate(let name): message = "\(name) is already added."
        case .covered(let name): message = "Already covered by \(name)."
        case .covers(let name): message = "That folder holds \(name), which is already added."
        case .devRefused: message = FolderSources.devRefusedMessage
        case .failed: message = "Senapso couldn’t keep access to that folder. Add it again."
        }
    }

    private func detail(_ folder: FolderSources.Folder) -> String {
        switch sources.status[folder.id] ?? .ready {
        case .reading: return "Reading…"
        case .unreachable(let why): return why
        case .ready:
            let items = "\(folder.count.formatted()) item\(folder.count == 1 ? "" : "s")"
            if let n = sources.downloading[folder.id] {
                return items + " · downloading \(n.formatted()) file\(n == 1 ? "" : "s") from iCloud"
            }
            let place = folder.displayPath.isEmpty ? "" : " · \(folder.displayPath)"
            return items + place
        }
    }
}

/// The check (grid part 1): items saved in Senapso that none of the folders holds. They
/// don't show in the grid; they can be written back into the new-saves folder.
private struct FolderMissingRows: View {
    @Environment(\.appTheme) private var theme
    @Environment(\.modelContext) private var context
    @State private var sources = FolderSources.shared
    @State private var missing: [Item] = []
    @State private var showList = false
    @State private var note: String?

    var body: some View {
        Group {
            if !missing.isEmpty {
                let n = missing.count
                Text("\(n.formatted()) item\(n == 1 ? " is" : "s are") saved in Senapso but not in any of these folders, so \(n == 1 ? "it doesn’t" : "they don’t") show.")
                    .font(.karst(.caption))
                    .foregroundStyle(theme.textSecondary)
                HStack(spacing: 16) {
                    Button(showList ? "Hide the list" : "Show them") { showList.toggle() }
                    if let saves = sources.savesFolderID, sources.isWritable(saves),
                       let name = sources.folders.first(where: { $0.id == saves })?.name {
                        Button("Add them to \(name)") {
                            let wrote = sources.putBack(missing)
                            note = wrote > 0 ? "Added \(wrote.formatted()) item\(wrote == 1 ? "" : "s") to the folder" : "Couldn’t write to \(name). Use ⋯ › Pick again to give Senapso access."
                            refresh()
                        }
                    }
                }
                .buttonStyle(.borderless)
                .foregroundStyle(theme.accentColor)
                if showList {
                    ForEach(missing.prefix(200)) { item in
                        Text(item.title.isEmpty ? (item.sourceURL ?? item.slug) : item.title)
                            .font(.karst(.caption))
                            .foregroundStyle(theme.textSecondary)
                    }
                    if n > 200 { Text("and \((n - 200).formatted()) more").font(.karst(.caption)).foregroundStyle(theme.textSecondary) }
                }
            }
            if let note { Text(note).font(.karst(.caption)).foregroundStyle(theme.textSecondary) }
        }
        .onAppear(perform: refresh)
        .onChange(of: sources.held) { _, _ in refresh() }
    }

    private func refresh() {
        // Folders still being read would list items that are only waiting.
        if sources.status.values.contains(.reading) { missing = []; return }
        let held = sources.held
        let all = (try? context.fetch(FetchDescriptor<Item>(sortBy: [SortDescriptor(\.addedAt, order: .reverse)]))) ?? []
        missing = all.filter { !held.contains($0.id.uuidString.lowercased()) }
    }
}


// MARK: - Profile header

private struct ProfileHeaderRow: View {
    @Environment(\.appTheme) private var theme
    @Environment(UserProfileStore.self) private var profile

    @State private var pickerItem: PhotosPickerItem?

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            ProfileAvatarPicker(
                pickerItem: $pickerItem,
                revision: profile.avatarRevision
            )
            // Name only (Dec 3 2026): no account, and the designation showed nowhere else.
            InlineEditableProfileField(
                value: Binding(
                    get: { profile.name },
                    set: { profile.name = $0 }
                ),
                placeholder: "Your name",
                font: .karst(.title3),
                color: theme.textPrimary
            )
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 4)
        .onChange(of: pickerItem) { _, item in
            Task { await profile.loadAvatar(from: item) }
        }
    }
}

private struct ProfileAvatarPicker: View {
    @Binding var pickerItem: PhotosPickerItem?
    var revision: Int

    @Environment(\.appTheme) private var theme
    @Environment(UserProfileStore.self) private var profile
    @State private var isHovered = false

    private let size: CGFloat = 48

    var body: some View {
        PhotosPicker(selection: $pickerItem, matching: .images) {
            ZStack {
                avatarContent
                overlayAffordance
            }
            .frame(width: size, height: size)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Profile picture")
        #if os(macOS)
        .onHover { isHovered = $0 }
        #endif
        .id(revision)
    }

    @ViewBuilder
    private var avatarContent: some View {
        if let image = profile.avatarImage() {
            image
                .resizable()
                .scaledToFill()
                .frame(width: size, height: size)
                .clipShape(Circle())
        } else {
            Circle()
                .fill(theme.backgroundSubtle)
                .overlay {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(theme.textSecondary.opacity(0.55))
                }
                .overlay {
                    Circle()
                        .stroke(theme.border, lineWidth: 1)
                }
        }
    }

    @ViewBuilder
    private var overlayAffordance: some View {
        #if os(macOS)
        if isHovered {
            Circle()
                .fill(.black.opacity(0.38))
                .overlay {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(.white)
                }
        }
        #else
        Circle()
            .strokeBorder(theme.background, lineWidth: 2)
            .background(alignment: .bottomTrailing) {
                Image(systemName: "plus.circle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(theme.accentColor)
                    .background(Circle().fill(theme.background))
                    .offset(x: 3, y: 3)
            }
            .frame(width: size, height: size)
            .allowsHitTesting(false)
        #endif
    }
}

// MARK: - Inline editable field

private struct InlineEditableProfileField: View {
    @Binding var value: String
    let placeholder: String
    let font: Font
    let color: Color

    @Environment(\.appTheme) private var theme
    @FocusState private var isFocused: Bool
    @State private var isEditing = false
    @State private var draft = ""

    var body: some View {
        HStack(spacing: 8) {
            if isEditing {
                TextField(placeholder, text: $draft)
                    .font(font)
                    .foregroundStyle(color)
                    .textFieldStyle(.plain)
                    .focused($isFocused)
                    .onSubmit { confirmEdit() }
                Button(action: confirmEdit) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(theme.accentColor)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Confirm")
            } else {
                Text(displayText)
                    .font(font)
                    .foregroundStyle(value.isEmpty ? color.opacity(0.55) : color)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture { beginEdit() }
            }
        }
    }

    private var displayText: String {
        value.isEmpty ? placeholder : value
    }

    private func beginEdit() {
        draft = value
        isEditing = true
        isFocused = true
    }

    private func confirmEdit() {
        value = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        isEditing = false
        isFocused = false
    }
}

// MARK: - Accent picker

struct AccentColorPickerRow: View {
    @Binding var rawAccent: String
    let mode: ColorMode

    @Environment(\.appTheme) private var theme

    private var choices: [AccentColor] {
        AccentColor.choices(for: mode)
    }

    var body: some View {
        HStack {
            Text("Accent")
            Spacer()
            HStack(spacing: 14) {
                ForEach(choices, id: \.rawValue) { accent in
                    Button {
                        rawAccent = accent.rawValue
                    } label: {
                        ZStack {
                            Circle()
                                .fill(accent.swatchColor(for: mode))
                                .frame(width: 22, height: 22)
                            if rawAccent == accent.rawValue {
                                Circle()
                                    .strokeBorder(theme.textPrimary, lineWidth: 2)
                                    .frame(width: 28, height: 28)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(accent.displayName)
                }
            }
        }
    }
}

#Preview("User Preferences — dark") {
    UserPreferencesContent()
        .environment(\.appTheme, AppTheme(mode: .dark, accent: .amber))
        .environment(UserProfileStore.shared)
        .preferredColorScheme(.dark)
        .padding()
}

#Preview("User Preferences — light") {
    UserPreferencesContent()
        .environment(\.appTheme, AppTheme(mode: .light, accent: .iris))
        .environment(UserProfileStore.shared)
        .preferredColorScheme(.light)
        .padding()
}
