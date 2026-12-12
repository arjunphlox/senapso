import SwiftUI
import PhotosUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Local profile storage

/// Name, designation and photo for the preferences header. Kept on this device and in
/// the library folder's senapso.json (`profile`, shared with the web app; the folder wins
/// when it has one).
@Observable
@MainActor
final class UserProfileStore {
    static let shared = UserProfileStore()

    enum Keys {
        static let name = "profile.name"
        static let designation = "profile.designation"
        /// When each field last changed on this device (or arrived from the web), epoch ms.
        static let nameClock = "profile.clock.name"
        static let designationClock = "profile.clock.designation"
        static let avatarClock = "profile.clock.avatar"
        /// The web's `/img/...` path for the photo on disk, so it's neither re-uploaded
        /// nor re-downloaded.
        static let avatarRemotePath = "profile.avatarRemotePath"
        static let clocksSeeded = "profile.clocksSeeded"
    }

    /// Set while applying web values, so they don't count as local edits.
    private var applyingRemote = false
    /// Set while applying the folder's values, so they aren't written back to it.
    private var applyingFolder = false

    var name: String {
        didSet { saveText(name, key: Keys.name, clockKey: Keys.nameClock, changed: name != oldValue) }
    }

    var designation: String {
        didSet { saveText(designation, key: Keys.designation, clockKey: Keys.designationClock, changed: designation != oldValue) }
    }

    /// Bumped when avatar bytes change so views refresh.
    private(set) var avatarRevision = 0

    private init() {
        let d = UserDefaults.standard
        name = d.string(forKey: Keys.name) ?? ""
        designation = d.string(forKey: Keys.designation) ?? ""
        // A profile set up before syncing existed beats one the web saved before it had
        // clocks (clock 0), so this device's values go up on the first sync.
        if !d.bool(forKey: Keys.clocksSeeded) {
            if !name.isEmpty, d.object(forKey: Keys.nameClock) == nil { d.set(1, forKey: Keys.nameClock) }
            if !designation.isEmpty, d.object(forKey: Keys.designationClock) == nil { d.set(1, forKey: Keys.designationClock) }
            if hasAvatar, d.object(forKey: Keys.avatarClock) == nil { d.set(1, forKey: Keys.avatarClock) }
            d.set(true, forKey: Keys.clocksSeeded)
        }
    }

    private func saveText(_ value: String, key: String, clockKey: String, changed: Bool) {
        UserDefaults.standard.set(value, forKey: key)
        if changed, !applyingFolder { writeToFolder() }
        guard changed, !applyingRemote else { return }
        UserDefaults.standard.set(Self.nowMs, forKey: clockKey)
    }

    nonisolated static var nowMs: Int { Int((Date.now.timeIntervalSince1970 * 1000).rounded()) }

    // MARK: Sync state

    var nameClock: Int { UserDefaults.standard.integer(forKey: Keys.nameClock) }
    var designationClock: Int { UserDefaults.standard.integer(forKey: Keys.designationClock) }
    var avatarClock: Int { UserDefaults.standard.integer(forKey: Keys.avatarClock) }

    var avatarRemotePath: String? {
        get { UserDefaults.standard.string(forKey: Keys.avatarRemotePath) }
        set { UserDefaults.standard.set(newValue, forKey: Keys.avatarRemotePath) }
    }

    /// A newer value from the web: shown here without counting as a local edit.
    func applyRemote(name newName: String? = nil, designation newDesignation: String? = nil, nameClock: Int? = nil, designationClock: Int? = nil) {
        applyingRemote = true
        defer { applyingRemote = false }
        if let newName, let nameClock {
            name = newName
            UserDefaults.standard.set(nameClock, forKey: Keys.nameClock)
        }
        if let newDesignation, let designationClock {
            designation = newDesignation
            UserDefaults.standard.set(designationClock, forKey: Keys.designationClock)
        }
    }

    /// A newer photo from the web (`data` nil: the web removed it).
    func applyRemoteAvatar(_ data: Data?, path: String?, clock: Int) {
        if let data {
            try? data.write(to: Self.avatarFileURL, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: Self.avatarFileURL)
        }
        avatarRemotePath = path
        UserDefaults.standard.set(clock, forKey: Keys.avatarClock)
        avatarRevision &+= 1
        writeToFolder(photo: true)
    }

    private func avatarEdited() {
        writeToFolder(photo: true)
        avatarRemotePath = nil
        UserDefaults.standard.set(Self.nowMs, forKey: Keys.avatarClock)
        avatarRevision &+= 1
    }

    static var avatarFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("Senapso", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("avatar.jpg")
    }

    var hasAvatar: Bool {
        FileManager.default.fileExists(atPath: Self.avatarFileURL.path)
    }

    func avatarImage() -> Image? {
        guard hasAvatar,
              let data = try? Data(contentsOf: Self.avatarFileURL),
              let platform = PlatformImage(data: data) else { return nil }
        return platform.swiftUIImage
    }

    func saveAvatar(_ data: Data) throws {
        try data.write(to: Self.avatarFileURL, options: .atomic)
        avatarEdited()
    }

    func clearAvatar() {
        try? FileManager.default.removeItem(at: Self.avatarFileURL)
        avatarEdited()
    }

    func loadAvatar(from item: PhotosPickerItem?) async {
        guard let item,
              let data = try? await item.loadTransferable(type: Data.self) else { return }
        try? saveAvatar(data)
    }
}

// MARK: - The profile in the library folder (folder web app, step 3, Dec 3 2026)

extension UserProfileStore {
    /// Takes the folder's profile (senapso.json `profile`) when it has one; when it has
    /// none yet, writes this device's profile into it (once, for a profile made before).
    /// Called on launch and whenever Senapso reads its folders again.
    func syncWithFolder() {
        guard let root = FolderSources.shared.profileRoot else { return }
        let scoped = root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }
        let info = Self.readInfo(root)
        guard let p = info["profile"] as? [String: Any] else {
            // No profile in the folder yet: a photo already copied there (pictures-check
            // --extras) is taken first, then this device's profile goes in.
            if !hasAvatar, let found = Self.photoFile(root), let data = try? Data(contentsOf: root.appendingPathComponent(found)) {
                applyingFolder = true
                try? data.write(to: Self.avatarFileURL, options: .atomic)
                avatarRevision &+= 1
                applyingFolder = false
            }
            if !name.isEmpty || !designation.isEmpty || hasAvatar { writeToFolder(photo: true) }
            return
        }
        applyingFolder = true
        defer { applyingFolder = false }
        if let n = p["name"] as? String, n != name { name = n }
        if let d = p["designation"] as? String, d != designation { designation = d }
        if let photo = p["photo"] as? String, !photo.isEmpty, !photo.contains(".."),
           let data = try? Data(contentsOf: root.appendingPathComponent(photo)),
           data != (try? Data(contentsOf: Self.avatarFileURL)) {
            try? data.write(to: Self.avatarFileURL, options: .atomic)
            avatarRevision &+= 1
        }
    }

    /// Writes the profile into the folder's senapso.json (other keys kept); `photo`: also
    /// copies the photo to `profile.<ext>` (or drops it when there is none).
    func writeToFolder(photo: Bool = false) {
        guard !applyingFolder, let root = FolderSources.shared.profileRoot else { return }
        let scoped = root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }
        var info = Self.readInfo(root)
        var p = info["profile"] as? [String: Any] ?? [:]
        p["name"] = name
        p["designation"] = designation
        if photo {
            if let data = try? Data(contentsOf: Self.avatarFileURL) {
                let file = "profile.\(Self.photoExt(data))"
                // Through FolderFiles: coordinated, and never over a file iCloud hasn't downloaded.
                _ = try? FolderFiles.write(data, to: root.appendingPathComponent(file))
                p["photo"] = file
            } else {
                p["photo"] = nil
            }
        }
        info["profile"] = p
        guard let out = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return }
        _ = try? FolderFiles.write(out + Data("\n".utf8), to: root.appendingPathComponent("senapso.json"))
    }

    private static func readInfo(_ root: URL) -> [String: Any] {
        guard let data = try? Data(contentsOf: root.appendingPathComponent("senapso.json")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return obj
    }

    /// A profile photo already in the folder root, if any.
    private static func photoFile(_ root: URL) -> String? {
        ["webp", "jpg", "jpeg", "png", "heic", "gif", "avif"].map { "profile.\($0)" }
            .first { FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path) }
    }

    /// The file ending for a photo's bytes (the web app does the same from the file type).
    nonisolated static func photoExt(_ data: Data) -> String {
        let b = [UInt8](data.prefix(12))
        if b.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "png" }
        if b.starts(with: [0x47, 0x49, 0x46]) { return "gif" }
        if b.count >= 12, b[0...3] == [0x52, 0x49, 0x46, 0x46], b[8...11] == [0x57, 0x45, 0x42, 0x50] { return "webp" }
        if b.count >= 12, b[4...7] == [0x66, 0x74, 0x79, 0x70] {
            let brand = String(decoding: b[8...11], as: UTF8.self)
            return brand.hasPrefix("avi") ? "avif" : "heic"
        }
        return "jpg"
    }
}

extension FolderSources {
    /// The folder that holds the profile: the new-saves folder, else the first one that
    /// can be written (folders.js profileFolder).
    var profileRoot: URL? {
        let id = savesFolderID.flatMap { isWritable($0) ? $0 : nil } ?? folders.first(where: { isWritable($0.id) })?.id
        return id.flatMap { roots[$0] }
    }
}

// MARK: - Cross-platform image bridge

#if os(macOS)
private typealias PlatformImage = NSImage
#else
private typealias PlatformImage = UIImage
#endif

private extension PlatformImage {
    var swiftUIImage: Image {
        #if os(macOS)
        Image(nsImage: self)
        #else
        Image(uiImage: self)
        #endif
    }
}
