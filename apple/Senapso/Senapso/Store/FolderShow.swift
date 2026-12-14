import Foundation

/// The one rule for what Senapso shows (folder-only plan step 1, Dec 2 2026). Twin of the
/// web's src/lib/folder-show.js; FolderShowTests checks both give the same answers for
/// test/fixtures/folder-show.json (`node scripts/make-folder-show-fixtures.mjs`).
///
/// An item shows when a readable Senapso file for it sits in one of the added folders.
/// The count is the number of cards shown, nothing else. A Senapso file that can't be read
/// (broken header, not downloaded yet, can't be opened) shows as a plain card with its
/// file name and a short note, so nothing is dropped without a trace. Items the library
/// copy holds with no file don't show; Settings › Folders lists them.
nonisolated enum FolderShow {
    enum Kind: Equatable, Sendable {
        case item(String)
        case entity(String)
        case broken(String)
    }

    /// Why a Senapso file shows as a plain card: the note under its file name.
    static let notes: [String: String] = [
        "no-header": "No Senapso header at the top",
        "no-id": "The header has no id",
        "bad-header": "The header can’t be read",
        "bad-id": "The id isn’t a Senapso id",
        "not-downloaded": "Not downloaded yet",
        "unreadable": "Can’t be opened",
    ]

    /// iCloud Drive names a clash copy "name 2.md" / "1 2.jpg" (a space and a number before
    /// the extension). Returns the plain name ("name.md") for such a path, else nil. Web twin:
    /// `plainName` in folders.js (same cases in both tests). A copy only counts as one when
    /// its plain file holds the same id.
    static func plainName(_ path: String) -> String? {
        let slash = path.lastIndex(of: "/").map { path.index(after: $0) } ?? path.startIndex
        let name = path[slash...]
        var stem = Substring(name), ext = ""
        if let dot = name.lastIndex(of: "."), dot != name.startIndex {
            let e = name[name.index(after: dot)...]
            if !e.isEmpty, e.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) {
                stem = name[..<dot]; ext = "." + e
            }
        }
        guard let space = stem.lastIndex(of: " ") else { return nil }
        let digits = stem[stem.index(after: space)...]
        let base = stem[..<space]
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }),
              let last = base.last, !last.isWhitespace else { return nil }
        return String(path[..<slash]) + base + ext
    }

    /// Senapso keeps its items in an items/ folder: a file there is Senapso's, even when broken.
    static func inItems(_ path: String) -> Bool { path.hasPrefix("items/") || path.contains("/items/") }
    /// People and places files: details items point to. A saved studio, person or foundry
    /// there keeps its item id and is still an item (folder v2 moved them out of items/).
    static func isEntityPath(_ path: String) -> Bool { path.hasPrefix("people/") || path.hasPrefix("places/") }
    static func isItemID(_ id: String) -> Bool { id == id.lowercased() && UUID(uuidString: id) != nil }

    /// What one .md file is, from its path in the folder and the start of its text (4 KB).
    /// `head` nil: the file couldn't be opened. `notDownloaded`: iCloud hasn't brought it here.
    /// nil: a file of the person's own, not a Senapso file (never a card).
    static func fileKind(_ path: String, head: String?, notDownloaded: Bool = false) -> Kind? {
        let name = (path as NSString).lastPathComponent
        guard name.lowercased().hasSuffix(".md"), !name.hasPrefix(".") else { return nil }
        let ours = inItems(path)
        if notDownloaded { return ours ? .broken("not-downloaded") : nil }
        guard var text = head else { return ours ? .broken("unreadable") : nil }
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        guard text.hasPrefix("---\n") || text.hasPrefix("---\r\n") else { return ours ? .broken("no-header") : nil }
        var raw: String?
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).dropFirst() {
            let l = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if l == "---" { break }
            if l.hasPrefix("id:") { raw = String(l.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines); break }
        }
        guard let raw, !raw.isEmpty else {
            if isEntityPath(path) { return nil }
            return ours ? .broken("no-id") : nil
        }
        var id = raw
        if raw.hasPrefix("\"") {
            guard let data = raw.data(using: .utf8), let s = try? JSONDecoder().decode(String.self, from: data) else {
                return ours ? .broken("bad-header") : nil
            }
            id = s
        }
        id = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if id.hasPrefix("person-") || id.hasPrefix("place-") { return .entity(id) }
        if isItemID(id) { return .item(id) }
        if isEntityPath(path) { return .entity(id) }
        return ours ? .broken("bad-id") : nil
    }

    struct Folder: Sendable { var id: String; var addedAt: Double }
    struct BrokenFile: Codable, Equatable, Sendable { var reason: String; var modified: Double }
    struct ShownItem: Equatable, Sendable { var id: String; var folderID: String; var path: String; var have: Bool }
    struct ShownBroken: Equatable, Sendable { var folderID: String; var path: String; var reason: String; var note: String; var modified: Double }
    struct Shown: Equatable, Sendable {
        var items: [ShownItem] = []
        var broken: [ShownBroken] = []
        var missing: [String] = []
        var count: Int { items.count + broken.count }
    }

    /// The cards Senapso shows for the added folders.
    /// `files`: folder id → path → item id; `broken`: folder id → path → why it can't be read;
    /// `have`: item ids the library copy on this device holds.
    static func shown(_ folders: [Folder], files: [String: [String: String]], broken: [String: [String: BrokenFile]] = [:],
                      have: Set<String> = []) -> Shown {
        let haveSet = Set(have.map { $0.lowercased() })
        let ordered = folders.sorted { $0.addedAt != $1.addedAt ? $0.addedAt < $1.addedAt : $0.id < $1.id }
        var out = Shown()
        var seen = Set<String>()
        for f in ordered {
            let list = files[f.id] ?? [:]
            for path in list.keys.sorted() {
                let id = list[path]!.lowercased()
                guard isItemID(id), !seen.contains(id) else { continue }
                seen.insert(id)
                out.items.append(ShownItem(id: id, folderID: f.id, path: path, have: haveSet.contains(id)))
            }
            let bad = broken[f.id] ?? [:]
            for path in bad.keys.sorted() {
                // A file already known by its last read (iCloud is downloading a newer copy)
                // is its item's card: not a second, plain one (iPhone, Dec 14 2026: 432
                // files counted twice and shown as plain cards in the last 7 days).
                if list[path] != nil { continue }
                let b = bad[path]!
                let reason = notes[b.reason] != nil ? b.reason : "unreadable"
                out.broken.append(ShownBroken(folderID: f.id, path: path, reason: reason, note: notes[reason]!, modified: b.modified))
            }
        }
        out.missing = haveSet.filter { isItemID($0) && !seen.contains($0) }.sorted()
        return out
    }

    /// The plain card's title: the file name without .md.
    static func plainTitle(_ path: String) -> String {
        var name = (path as NSString).lastPathComponent
        if name.lowercased().hasSuffix(".md") { name = String(name.dropLast(3)) }
        return name.isEmpty ? "Untitled" : name
    }
}
