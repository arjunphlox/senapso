import ImageIO
import PhotosUI
import SwiftData
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// The calendar's detail view and its Details: the picture picked in the Details'
/// pictures (first in the panel, Arjun Nov 30 2026) shows in the detail view.
@MainActor @Observable final class DetailViewState {
    static let shared = DetailViewState()
    /// The save the detail view shows; nil while it's closed.
    var slug: String?
    /// The picture it shows when that isn't the cover.
    var id: PersistentIdentifier?
    var selection: Binding<PersistentIdentifier?> { Binding(get: { self.id }, set: { self.id = $0 }) }
    /// The detail view's toolbar and bottom bar hide after 4 s with no pointer movement
    /// or touch (Arjun, Nov 30 2026); moving or touching brings them back.
    var chromeHidden = false
    /// The full view is on (Senapso card or a save fills the window): every bar hides.
    var fullView = false
    @ObservationIgnored var lastActivity = Date()
    @ObservationIgnored private var idleLoop: Task<Void, Never>?
    static let idleDelay: TimeInterval = 4

    /// Pointer moved, a touch, a key or a scroll: show the chrome and restart the wait.
    func poke() {
        lastActivity = Date()
        if chromeHidden { withAnimation(.easeOut(duration: 0.2)) { chromeHidden = false } }
    }
    /// Runs while the detail view is open (slug set).
    func startIdle() {
        poke()
        guard idleLoop == nil else { return }
        idleLoop = Task { @MainActor [weak self] in
            while let self, self.slug != nil, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                if !self.chromeHidden, self.slug != nil, !Self.assistiveTechOn,
                   Date().timeIntervalSince(self.lastActivity) >= Self.idleDelay {
                    withAnimation(.easeOut(duration: 0.3)) { self.chromeHidden = true }
                }
            }
            self?.idleLoop = nil
        }
    }
    func stopIdle() { idleLoop?.cancel(); idleLoop = nil; chromeHidden = false }

    /// VoiceOver, Switch Control or full keyboard control is on: the bars never hide on a
    /// timer, because people using them need time to reach the controls (HIG Accessibility ›
    /// Minimize use of time-boxed interface elements; HIG review row 8, Dec 15 2026).
    static var assistiveTechOn: Bool {
        #if os(macOS)
        let ws = NSWorkspace.shared
        return ws.isVoiceOverEnabled || ws.isSwitchControlEnabled || NSApplication.shared.isFullKeyboardAccessEnabled
        #else
        return UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning
        #endif
    }
}

/// Cover image + horizontal thumbnail strip with PhotosPicker add control.
struct DetailImageStrip: View {
    @Bindable var item: Item
    var bleedsToTop: Bool = false
    /// The detail view's pictures (calendar, first in its Details): thumbnails, Add and
    /// Set as cover only; the picture they pick shows in the detail view through `selection`.
    var stripOnly = false
    var selection: Binding<PersistentIdentifier?>? = nil
    @Environment(\.appTheme) private var theme
    @Environment(\.modelContext) private var context

    @State private var previewImageID: PersistentIdentifier?
    @State private var pickerItem: PhotosPickerItem?
    @State private var isDropTargeted = false

    private static let placeholderHues: [Double] = [18, 80, 38, 140, 25, 45, 12, 100]

    private var images: [ItemImage] {
        (item.images ?? []).filter(\.hasRenderableCoverData)
    }

    private var displayedImage: ItemImage? {
        if let id = selection?.wrappedValue ?? previewImageID,
           let match = images.first(where: { $0.persistentModelID == id }) {
            return match
        }
        return item.coverImage
    }

    private var placeholderHue: Double {
        let idx = abs(item.slug.hashValue) % Self.placeholderHues.count
        return Self.placeholderHues[idx] / 360.0
    }

    var body: some View {
        VStack(spacing: bleedsToTop ? 8 : 8) {
            if !stripOnly { mainImage }
            if stripOnly {
                HStack(spacing: 8) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(images, id: \.persistentModelID) { image in thumbnailButton(for: image) }
                            addImageControl
                        }
                    }
                    if let displayed = displayedImage, !displayed.isPrimary, displayed.hasRenderableCoverData {
                        Button { setAsCover(displayed) } label: {
                            Label("Set as cover", systemImage: "scope")
                                .font(.karst(size: SenapsoLayout.pillFontSize)).foregroundStyle(theme.textPrimary)
                                .padding(.horizontal, SenapsoLayout.pillPadding).frame(height: SenapsoLayout.pillHeight)
                                .background(Capsule().fill(theme.surfaceRaised))
                                .overlay(Capsule().stroke(theme.border, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                }
            } else {
                thumbnailStrip
            }
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(theme.accentColor.opacity(0.85), lineWidth: 2)
            }
        }
        .onDrop(of: DropImportService.attachDropTypes, isTargeted: $isDropTargeted) { providers in
            DropImportService.attachToItem(item, from: providers, context: context)
        }
        .onChange(of: pickerItem) { _, new in
            guard let new else { return }
            Task { await loadPhoto(from: new) }
        }
    }

    // MARK: - Main image

    @ViewBuilder
    private var mainImage: some View {
        ZStack(alignment: .bottomTrailing) {
            if let displayed = displayedImage, displayed.hasRenderableCoverData {
                DecodedStoredImage(image: displayed, maxPixels: DecodedStoredImage<Color>.panelPixels) {
                    Color(hue: placeholderHue,
                          saturation: 0.4,
                          brightness: theme.mode == .dark ? 0.26 : 0.88)
                }
                    .frame(maxWidth: .infinity)
                    .frame(height: 220)
                    .clipped()
            } else {
                Color(hue: placeholderHue,
                      saturation: 0.4,
                      brightness: theme.mode == .dark ? 0.26 : 0.88)
                    .frame(height: 160)
            }

            if let displayed = displayedImage,
               !displayed.isPrimary,
               displayed.hasRenderableCoverData {
                Button {
                    setAsCover(displayed)
                } label: {
                    Label("Set as cover", systemImage: "scope")
                        .font(.karst(.caption2, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.black.opacity(0.55))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .padding(10)
            }
        }
    }

    // MARK: - Thumbnail strip

    private var thumbnailStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(images, id: \.persistentModelID) { image in
                    thumbnailButton(for: image)
                }
                addImageControl
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
        }
    }

    private func thumbnailButton(for image: ItemImage) -> some View {
        let isPreview = displayedImage?.persistentModelID == image.persistentModelID
        return Button {
            previewImageID = image.persistentModelID
            selection?.wrappedValue = image.persistentModelID
        } label: {
            ZStack(alignment: .bottomTrailing) {
                if image.hasRenderableCoverData {
                    DecodedStoredImage(image: image, maxPixels: DecodedStoredImage<Color>.thumbnailPixels) { theme.borderSubtle }
                        .frame(width: 52, height: 52)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                } else {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(theme.borderSubtle)
                        .frame(width: 52, height: 52)
                }

                if image.isPrimary {
                    Circle()
                        .fill(theme.accentColor)
                        .frame(width: 8, height: 8)
                        .padding(4)
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(isPreview ? theme.accentColor : theme.border, lineWidth: isPreview ? 2 : 1)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(image.isPrimary ? "Cover image" : "Image thumbnail")
    }

    private var addImageControl: some View {
        PhotosPicker(selection: $pickerItem, matching: .images) {
            VStack(spacing: 2) {
                Image(systemName: "plus")
                    .font(.system(size: 16, weight: .semibold))
                Text("Add")
                    .font(.karst(.caption2))
            }
            .foregroundStyle(theme.textSecondary)
            .frame(width: 52, height: 52)
            .background(theme.borderSubtle)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(theme.border, lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Add image")
    }

    // MARK: - Mutations

    private func setAsCover(_ image: ItemImage) {
        for img in item.images ?? [] {
            img.isPrimary = img.persistentModelID == image.persistentModelID
        }
        previewImageID = image.persistentModelID
        selection?.wrappedValue = nil   // the cover shows
        item.updatedAt = .now
        try? context.save()
    }

    private func addImage(data: Data) {
        let (w, h) = CaptureService.imageDimensions(data: data)
        let needsPrimary = item.coverImage?.hasRenderableCoverData != true
        let img = ItemImage(data: data, source: "manual", isPrimary: needsPrimary, width: w, height: h)
        context.insert(img)
        img.item = item
        if item.images == nil { item.images = [] }
        item.images?.append(img)
        previewImageID = img.persistentModelID
        selection?.wrappedValue = img.persistentModelID
        item.updatedAt = .now
        try? context.save()
    }

    private func loadPhoto(from pickerItem: PhotosPickerItem) async {
        defer {
            Task { @MainActor in self.pickerItem = nil }
        }
        guard let data = try? await pickerItem.loadTransferable(type: Data.self), !data.isEmpty else { return }
        await MainActor.run { addImage(data: data) }
    }

}
