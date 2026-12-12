import Foundation

/// Folder access shared by the Senapso app (relay) and the Safari extension (direct).
/// Senapso web in Safari reads and writes the folders through these (Dec 3 2026).
/// Commands:
/// - "folders": the added folders' ids and names.
/// - "list": folders + item count + first few item paths (the test page).
/// - "tree": every file under a folder (or one of its sub-folders) as [path, size, modified ms,
///   not downloaded 0/1], plus every sub-folder. Dot-folders are left out except `.trash`.
///   Folders named in `skip` are listed as folders only (their files come on their own call).
/// - "read" (text), "image" (base64 bytes of any file), "readMany" (text of many files at once,
///   or only their first `max` bytes). A file iCloud hasn't downloaded yet is never waited on:
///   iCloud is asked for it and the answer says `notDownloaded`.
/// - "write" (text or base64), "remove", "move", "mkdir".
/// Paths are relative to a folder and may not leave it.
nonisolated enum SafariBridgeFiles {
    struct Root { let id: String; let name: String; let url: URL }

    static let imageTypes: [String: String] = [
        "jpg": "image/jpeg", "jpeg": "image/jpeg", "png": "image/png", "webp": "image/webp",
        "gif": "image/gif", "heic": "image/heic", "avif": "image/avif",
    ]

    static func answer(_ request: [String: Any], roots: (String?) -> [Root]) -> [String: Any] {
        let cmd = request["cmd"] as? String ?? ""
        let started = Date()
        var reply: [String: Any]
        switch cmd {
        case "list":
            reply = ["folders": roots(nil).map(list)]
        case "folders":
            reply = ["folders": roots(nil).map { ["id": $0.id, "name": $0.name] }]
        case "tree":
            guard let root = folderRoot(request, roots) else { reply = ["error": "Unknown folder"]; break }
            reply = tree(root, dir: request["dir"] as? String ?? "", skip: Set(request["skip"] as? [String] ?? []))
        case "readMany":
            guard let root = folderRoot(request, roots) else { reply = ["error": "Unknown folder"]; break }
            reply = readMany(root, paths: request["paths"] as? [String] ?? [], max: request["max"] as? Int)
        case "write", "remove", "move", "mkdir":
            guard let root = folderRoot(request, roots) else { reply = ["error": "Unknown folder"]; break }
            reply = change(cmd, root, request)
        case "read", "image":
            guard let folder = request["folder"] as? String, let root = roots(folder).first,
                  let rel = request["path"] as? String, let url = inside(root.url, rel) else {
                reply = ["error": "Unknown folder or path"]
                break
            }
            let scoped = root.url.startAccessingSecurityScopedResource()
            defer { if scoped { root.url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try readDownloading(url)
                if cmd == "read" {
                    reply = ["text": String(decoding: data, as: UTF8.self), "bytes": data.count]
                } else {
                    let type = imageTypes[url.pathExtension.lowercased()] ?? "application/octet-stream"
                    reply = ["type": type, "base64": data.base64EncodedString(), "bytes": data.count]
                }
            } catch {
                reply = ["error": error.localizedDescription]
            }
        default:
            reply = ["error": "Unknown command \(cmd)"]
        }
        reply["ms"] = Int(Date().timeIntervalSince(started) * 1000)
        return reply
    }

    static func folderRoot(_ request: [String: Any], _ roots: (String?) -> [Root]) -> Root? {
        guard let folder = request["folder"] as? String else { return nil }
        return roots(folder).first
    }

    static func ms(_ date: Date?) -> Int { Int(((date?.timeIntervalSince1970) ?? 0) * 1000) }

    /// Every file under `dir` (folder-relative), for the web page's folder reader.
    static func tree(_ root: Root, dir: String, skip: Set<String>) -> [String: Any] {
        let scoped = root.url.startAccessingSecurityScopedResource()
        defer { if scoped { root.url.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        guard let start = dir.isEmpty ? root.url.standardizedFileURL : inside(root.url, dir) else {
            return ["error": "Unknown folder or path"]
        }
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: start.path, isDirectory: &isDir), isDir.boolValue else {
            return ["error": dir.isEmpty ? "Not reachable. It may have moved." : "No such folder", "missing": true]
        }
        // Only the folder flag comes from the enumerator; size, time and "not downloaded" come
        // from one lstat per file. Asking iCloud for each file's download state took ~1 ms
        // a file (8 s for 8,000 files on the Mac, Dec 3 2026).
        let keys: [URLResourceKey] = [.isDirectoryKey]
        var files: [[Any]] = []
        var dirs: [String] = []
        var problem: String?
        let base = root.url.standardizedFileURL.path + "/"
        guard let walker = fm.enumerator(at: start, includingPropertiesForKeys: keys, options: [.skipsPackageDescendants],
                                         errorHandler: { _, e in problem = e.localizedDescription; return true }) else {
            return ["error": "Not reachable right now."]
        }
        for case let url as URL in walker {
            let full = url.standardizedFileURL.path
            guard full.hasPrefix(base) else { continue }
            var rel = String(full.dropFirst(base.count))
            let name = url.lastPathComponent
            let values = try? url.resourceValues(forKeys: Set(keys))
            if values?.isDirectory == true {
                let inTrash = rel == ".trash" || rel.hasPrefix(".trash/")
                if name.hasPrefix(".") && !(rel == ".trash") { walker.skipDescendants(); continue }
                dirs.append(rel)
                // .trash: only its day folders are listed; skipped folders come on their own call.
                if inTrash && rel != ".trash" { walker.skipDescendants() }
                if !inTrash && skip.contains(rel) { walker.skipDescendants() }
                continue
            }
            if rel.hasPrefix(".trash/") { continue }
            // An older iCloud stand-in (".name.icloud"): the real file isn't on this device yet.
            if name.hasPrefix(".") {
                guard name.hasSuffix(".icloud"), name.count > 8 else { continue }
                let real = String(name.dropFirst().dropLast(7))
                rel = (rel as NSString).deletingLastPathComponent
                rel = rel.isEmpty ? real : rel + "/" + real
                files.append([rel, -1, 0, 1])
                continue
            }
            guard let st = stat(full) else { continue }
            files.append([rel, st.size, st.mtimeMs, st.dataless ? 1 : 0])
        }
        var out: [String: Any] = ["files": files, "dirs": dirs]
        if let problem { out["problem"] = problem }
        return out
    }

    struct Stat { let size: Int; let mtimeMs: Int; let dataless: Bool }

    /// Size, time, and whether iCloud has left only a stand-in (no bytes on this device).
    static func stat(_ path: String) -> Stat? {
        var st = Darwin.stat()
        guard lstat(path, &st) == 0 else { return nil }
        let ms = Int(st.st_mtimespec.tv_sec) * 1000 + Int(st.st_mtimespec.tv_nsec) / 1_000_000
        // SF_DATALESS (sys/stat.h): the file's bytes are in iCloud, not on this device.
        return Stat(size: Int(st.st_size), mtimeMs: ms, dataless: st.st_flags & 0x40000000 != 0)
    }

    /// Is the file on this device? A file iCloud holds elsewhere is asked for, never waited on.
    static func onDevice(_ url: URL) -> Bool {
        let fm = FileManager.default
        guard let st = stat(url.path) else {
            let stand = url.deletingLastPathComponent().appendingPathComponent("." + url.lastPathComponent + ".icloud")
            if fm.fileExists(atPath: stand.path) { try? fm.startDownloadingUbiquitousItem(at: url) }
            return false
        }
        if st.dataless {
            try? fm.startDownloadingUbiquitousItem(at: url)
            return false
        }
        return true
    }

    /// Text of many files in one go (the first `max` bytes when given).
    static func readMany(_ root: Root, paths: [String], max: Int?) -> [String: Any] {
        let scoped = root.url.startAccessingSecurityScopedResource()
        defer { if scoped { root.url.stopAccessingSecurityScopedResource() } }
        var out: [String: Any] = [:]
        for rel in paths {
            guard let url = inside(root.url, rel) else { out[rel] = ["error": "Outside the folder"]; continue }
            guard onDevice(url) else {
                let stand = url.deletingLastPathComponent().appendingPathComponent("." + url.lastPathComponent + ".icloud")
                let known = FileManager.default.fileExists(atPath: url.path) || FileManager.default.fileExists(atPath: stand.path)
                out[rel] = known ? ["notDownloaded": true] : ["missing": true]
                continue
            }
            do {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                let data = try (max.map { try handle.read(upToCount: $0) } ?? handle.readToEnd()) ?? Data()
                let st = stat(url.path)
                out[rel] = ["text": String(decoding: data, as: UTF8.self), "size": st?.size ?? data.count,
                            "mtime": st?.mtimeMs ?? 0]
            } catch {
                out[rel] = ["error": error.localizedDescription]
            }
        }
        return ["files": out]
    }

    /// Writes, removals and moves asked for by Senapso web. Each answers the file's new
    /// size and time, or `denied` when this process may not write there (the Mac extension
    /// then asks the running app instead).
    static func change(_ cmd: String, _ root: Root, _ request: [String: Any]) -> [String: Any] {
        let scoped = root.url.startAccessingSecurityScopedResource()
        defer { if scoped { root.url.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        func fail(_ error: Error) -> [String: Any] {
            let ns = error as NSError
            let denied = ns.domain == NSCocoaErrorDomain && (ns.code == NSFileWriteNoPermissionError || ns.code == NSFileReadNoPermissionError)
                || ns.domain == NSPOSIXErrorDomain && (ns.code == Int(EPERM) || ns.code == Int(EACCES))
            return ["error": error.localizedDescription, "denied": denied]
        }
        guard let path = request["path"] as? String, let url = inside(root.url, path), url.path != root.url.standardizedFileURL.path else {
            return ["error": "Unknown folder or path"]
        }
        do {
            switch cmd {
            case "mkdir":
                try fm.createDirectory(at: url, withIntermediateDirectories: true)
                return ["ok": true]
            case "write":
                let data: Data
                if let text = request["text"] as? String { data = Data(text.utf8) }
                else if let b64 = request["base64"] as? String, let d = Data(base64Encoded: b64) { data = d }
                else { return ["error": "Nothing to write"] }
                // Never write over a file iCloud hasn't downloaded yet: iCloud would keep both
                // ("name 2.md"). Ask for it; Senapso web tries the write again later.
                if notDownloaded(url) {
                    try? fm.startDownloadingUbiquitousItem(at: url)
                    return ["error": "Waiting for iCloud to download \(url.lastPathComponent)", "waiting": true]
                }
                let dir = url.deletingLastPathComponent()
                if !fm.fileExists(atPath: dir.path) {
                    try coordinated(writing: dir) { try fm.createDirectory(at: $0, withIntermediateDirectories: true) }
                }
                try coordinated(writing: url, options: .forReplacing) { try data.write(to: $0, options: .atomic) }
                let v = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                return ["ok": true, "size": v?.fileSize ?? data.count, "mtime": ms(v?.contentModificationDate ?? Date())]
            case "remove":
                guard fm.fileExists(atPath: url.path) else { return ["error": "Not found", "missing": true] }
                var isDir: ObjCBool = false
                fm.fileExists(atPath: url.path, isDirectory: &isDir)
                if isDir.boolValue, request["recursive"] as? Bool != true,
                   let inside = try? fm.contentsOfDirectory(atPath: url.path), !inside.isEmpty {
                    return ["error": "Folder isn't empty"]
                }
                try coordinated(writing: url, options: .forDeleting) { try fm.removeItem(at: $0) }
                return ["ok": true]
            case "move":
                guard let to = request["to"] as? String, let dest = inside(root.url, to) else { return ["error": "Unknown folder or path"] }
                guard fm.fileExists(atPath: url.path) else { return ["error": "Not found", "missing": true] }
                try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                var coordError: NSError?
                var moveError: Error?
                NSFileCoordinator().coordinate(writingItemAt: url, options: .forMoving, writingItemAt: dest, options: .forReplacing,
                                               error: &coordError) { from, to in
                    do { try fm.moveItem(at: from, to: to) } catch { moveError = error }
                }
                if let coordError { throw coordError }
                if let moveError { throw moveError }
                return ["ok": true]
            default:
                return ["error": "Unknown command \(cmd)"]
            }
        } catch {
            return fail(error)
        }
    }

    /// In iCloud but not on this device yet (an iPhone/iPad ".name.icloud" stand-in, or a Mac
    /// file with only its name). Same rule as `FolderFiles.presence` in the app.
    static func notDownloaded(_ url: URL) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            let v = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
            return v?.isUbiquitousItem == true && v?.ubiquitousItemDownloadingStatus.map { $0 != .current } == true
        }
        return fm.fileExists(atPath: url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).icloud").path)
    }

    static func coordinated(writing url: URL, options: NSFileCoordinator.WritingOptions = [], _ body: (URL) throws -> Void) throws {
        var coordError: NSError?
        var bodyError: Error?
        NSFileCoordinator().coordinate(writingItemAt: url, options: options, error: &coordError) { target in
            do { try body(target) } catch { bodyError = error }
        }
        if let coordError { throw coordError }
        if let bodyError { throw bodyError }
    }

    static func list(_ root: Root) -> [String: Any] {
        let scoped = root.url.startAccessingSecurityScopedResource()
        defer { if scoped { root.url.stopAccessingSecurityScopedResource() } }
        var items: [String] = []
        var images: [String] = []
        var notDownloaded = 0
        var error: String?
        let fm = FileManager.default
        if !fm.isReadableFile(atPath: root.url.path) { error = "Folder not readable from here" }
        let keys: [URLResourceKey] = [.isRegularFileKey]
        if let walker = fm.enumerator(at: root.url, includingPropertiesForKeys: keys,
                                      options: [], errorHandler: { _, e in
                                          error = e.localizedDescription; return true }) {
            let base = root.url.standardizedFileURL.path + "/"
            for case let file as URL in walker {
                let path = file.standardizedFileURL.path
                guard path.hasPrefix(base) else { continue }
                var rel = String(path.dropFirst(base.count))
                if rel.hasPrefix(".") || rel.contains("/.") {
                    // iCloud keeps a file that isn't on this Mac as ".<name>.icloud".
                    let name = file.lastPathComponent
                    guard name.hasPrefix("."), name.hasSuffix(".icloud"), !rel.hasPrefix(".") else {
                        if file.hasDirectoryPath { walker.skipDescendants() }
                        continue
                    }
                    notDownloaded += 1
                    let real = String(name.dropFirst().dropLast(".icloud".count))
                    rel = (rel as NSString).deletingLastPathComponent + "/" + real
                    if imageTypes[(real as NSString).pathExtension.lowercased()] != nil, (images.count < 20 || rel.hasPrefix("media/") && images.count < 40) {
                        images.append(rel)
                    }
                    continue
                }
                let ext = file.pathExtension.lowercased()
                if ext == "md", rel.hasPrefix("items/") { items.append(rel) }
                else if imageTypes[ext] != nil, (images.count < 20 || rel.hasPrefix("media/") && images.count < 40) { images.append(rel) }
            }
        }
        items.sort(by: >)
        // Senapso's own pictures (media/) first, so the test reads one of those.
        images.sort { ($0.hasPrefix("media/") ? 0 : 1) < ($1.hasPrefix("media/") ? 0 : 1) }
        var out: [String: Any] = ["id": root.id, "name": root.name, "itemCount": items.count,
                                  "firstItems": Array(items.prefix(5)), "firstImages": Array(images.prefix(5)),
                                  "notDownloaded": notDownloaded]
        if let error { out["error"] = error }
        return out
    }

    /// Reads a file, asking iCloud to download it first if it isn't on this Mac (up to 20 s).
    static func readDownloading(_ url: URL) throws -> Data {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try fm.startDownloadingUbiquitousItem(at: url)
            let deadline = Date().addingTimeInterval(20)
            while !fm.fileExists(atPath: url.path), Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
        }
        var result: Result<Data, Error> = .failure(CocoaError(.fileReadUnknown))
        var coordError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordError) { u in
            result = Result { try Data(contentsOf: u) }
        }
        if let coordError { throw coordError }
        return try result.get()
    }

    /// The file URL for a relative path, or nil if it would leave the folder.
    static func inside(_ root: URL, _ rel: String) -> URL? {
        let base = root.standardizedFileURL.path + "/"
        let url = root.appendingPathComponent(rel).standardizedFileURL
        return url.path.hasPrefix(base) ? url : nil
    }
}
