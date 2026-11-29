import Foundation

public enum FileCategory: String, CaseIterable, Codable, Sendable {
    case videos = "Videos", music = "Music", images = "Images", documents = "Documents"
    case archives = "Archives", apps = "Apps", code = "Code", other = "Other"

    public static func of(fileName: String) -> FileCategory {
        let ext = (fileName as NSString).pathExtension.lowercased()
        for (category, exts) in table where exts.contains(ext) { return category }
        return .other
    }

    static let table: [(FileCategory, Set<String>)] = [
        (.videos, ["mp4", "m4v", "mov", "mkv", "avi", "webm", "flv", "wmv", "3gp", "ts", "m3u8", "mpg", "mpeg"]),
        (.music, ["mp3", "m4a", "aac", "wav", "flac", "ogg", "opus", "aiff", "alac", "wma", "m4b"]),
        (.images, ["jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "bmp", "tiff", "svg", "raw", "dng", "avif"]),
        (.documents, ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "rtf", "csv", "tsv", "md",
                      "pages", "numbers", "key", "epub", "mobi", "odt", "ods", "json", "xml", "html"]),
        (.archives, ["zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz", "zst", "iso", "img", "dmg"]),
        (.apps, ["ipa", "apk", "exe", "msi", "pkg", "deb", "appimage"]),
        (.code, ["swift", "js", "ts", "py", "c", "cpp", "h", "java", "kt", "go", "rs", "rb", "sh"]),
    ]
}

public struct PlannedMove: Equatable, Sendable {
    public let source: URL
    public let destination: URL
}

/// Plans and applies "sort files into category folders". Planning never touches disk,
/// so the UI can show the plan and ask for confirmation first.
public struct FileOrganizer {
    public let root: URL
    let fm: FileManager

    public init(root: URL, fileManager: FileManager = .default) {
        self.root = root
        self.fm = fileManager
    }

    /// Top-level files in `root` (not folders, not hidden) mapped to `root/<Category>/<name>`.
    public func plan() throws -> [PlannedMove] {
        let items = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey],
                                               options: [.skipsHiddenFiles])
        var reserved = Set<String>()
        var moves: [PlannedMove] = []
        for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir { continue }
            let folder = root.appendingPathComponent(FileCategory.of(fileName: item.lastPathComponent).rawValue,
                                                     isDirectory: true)
            var dest = FileNaming.uniqueURL(for: item.lastPathComponent, in: folder, fileManager: fm)
            var n = 1
            while reserved.contains(dest.path) {
                let ext = item.pathExtension
                let stem = item.deletingPathExtension().lastPathComponent
                dest = folder.appendingPathComponent(ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)")
                n += 1
            }
            reserved.insert(dest.path)
            moves.append(PlannedMove(source: item, destination: dest))
        }
        return moves
    }

    /// Applies moves; returns the ones that succeeded. Never overwrites.
    @discardableResult
    public func apply(_ moves: [PlannedMove]) -> [PlannedMove] {
        var done: [PlannedMove] = []
        for move in moves where fm.fileExists(atPath: move.source.path) && !fm.fileExists(atPath: move.destination.path) {
            do {
                try fm.createDirectory(at: move.destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: move.source, to: move.destination)
                done.append(move)
            } catch { continue }
        }
        return done
    }
}

public struct CleanupCandidate: Equatable, Sendable, Identifiable {
    public enum Reason: String, Sendable { case duplicate = "Duplicate", leftoverParts = "Unfinished download parts",
                                                emptyFolder = "Empty folder", stale = "Not opened recently" }
    public var id: String { url.path }
    public let url: URL
    public let bytes: Int64
    public let reason: Reason
}

/// Finds reclaimable storage inside the app's own container. iOS does not allow an app to
/// inspect or delete other installed apps, so "unused apps" cleanup is limited to `.ipa`/`.apk`
/// installers and other files the user downloaded. Scanning never deletes; `delete` must be
/// called explicitly after the user confirms.
public struct StorageCleaner {
    public let root: URL
    let fm: FileManager

    public init(root: URL, fileManager: FileManager = .default) {
        self.root = root
        self.fm = fileManager
    }

    public func scan(staleAfterDays: Int = 90, now: Date = Date(), activeDownloadIDs: Set<UUID> = []) -> [CleanupCandidate] {
        var result: [CleanupCandidate] = []
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentAccessDateKey, .contentModificationDateKey]

        // Leftover part folders from cancelled/crashed downloads.
        let parts = root.appendingPathComponent(".reydl-parts", isDirectory: true)
        if let dirs = try? fm.contentsOfDirectory(at: parts, includingPropertiesForKeys: nil) {
            for dir in dirs {
                if let id = UUID(uuidString: dir.lastPathComponent), activeDownloadIDs.contains(id) { continue }
                result.append(CleanupCandidate(url: dir, bytes: size(of: dir), reason: .leftoverParts))
            }
        }

        guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else {
            return result
        }
        var bySignature: [String: [URL]] = [:]
        var dirs: [URL] = []
        let staleCutoff = now.addingTimeInterval(-Double(staleAfterDays) * 86400)
        for case let url as URL in walker {
            let values = try? url.resourceValues(forKeys: Set(keys))
            if values?.isDirectory == true { dirs.append(url); continue }
            let bytes = Int64(values?.fileSize ?? 0)
            bySignature["\(bytes)", default: []].append(url)
            let used = values?.contentAccessDate ?? values?.contentModificationDate ?? now
            if used < staleCutoff {
                result.append(CleanupCandidate(url: url, bytes: bytes, reason: .stale))
            }
        }

        // Duplicates: same size, then same content. Keep the oldest path (sorted) as original.
        for (_, urls) in bySignature where urls.count > 1 {
            var byHash: [String: [URL]] = [:]
            for url in urls { if let h = contentHash(url) { byHash[h, default: []].append(url) } }
            for (_, same) in byHash where same.count > 1 {
                for dup in same.sorted(by: { $0.path < $1.path }).dropFirst()
                where !result.contains(where: { $0.url == dup }) {
                    result.append(CleanupCandidate(url: dup, bytes: size(of: dup), reason: .duplicate))
                }
            }
        }

        for dir in dirs.sorted(by: { $0.path.count > $1.path.count }) {
            if let items = try? fm.contentsOfDirectory(atPath: dir.path), items.isEmpty {
                result.append(CleanupCandidate(url: dir, bytes: 0, reason: .emptyFolder))
            }
        }
        return result
    }

    /// Deletes only the confirmed candidates that are still inside `root`.
    @discardableResult
    public func delete(_ confirmed: [CleanupCandidate]) -> Int64 {
        var freed: Int64 = 0
        let rootPath = root.standardizedFileURL.path + "/"
        for c in confirmed where c.url.standardizedFileURL.path.hasPrefix(rootPath) {
            if (try? fm.removeItem(at: c.url)) != nil { freed += c.bytes }
        }
        return freed
    }

    func size(of url: URL) -> Int64 {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            return ((try? fm.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
        }
        var total: Int64 = 0
        if let e = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let f as URL in e { total += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        }
        return total
    }

    /// FNV-1a over the whole file, streamed in 1 MB chunks.
    func contentHash(_ url: URL) -> String? {
        guard let h = FileHandle(forReadingAtPath: url.path) else { return nil }
        defer { h.closeFile() }
        var hash: UInt64 = 0xcbf29ce484222325
        while true {
            let chunk = h.readData(ofLength: 1 << 20)
            if chunk.isEmpty { break }
            for b in chunk { hash = (hash ^ UInt64(b)) &* 0x100000001b3 }
        }
        return String(hash, radix: 16)
    }
}
