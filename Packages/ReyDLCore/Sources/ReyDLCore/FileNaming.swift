import Foundation

public enum FileNaming {
    /// Extracts a filename from a `Content-Disposition` header value.
    /// Prefers RFC 5987 `filename*=` over plain `filename=`.
    public static func filename(fromContentDisposition header: String?) -> String? {
        guard let header, !header.isEmpty else { return nil }
        let parts = header.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }

        for part in parts where part.lowercased().hasPrefix("filename*=") {
            var value = String(part.dropFirst("filename*=".count))
            value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            // charset'lang'percent-encoded
            let pieces = value.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
            let encoded = pieces.count == 3 ? String(pieces[2]) : value
            if let decoded = encoded.removingPercentEncoding, let clean = sanitize(decoded) {
                return clean
            }
        }
        for part in parts where part.lowercased().hasPrefix("filename=") {
            var value = String(part.dropFirst("filename=".count))
            value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            if let clean = sanitize(value) { return clean }
        }
        return nil
    }

    /// Picks the best filename from (in order) an explicit name, Content-Disposition, URL path.
    public static func resolve(suggested: String?, contentDisposition: String?, url: URL, mimeType: String?) -> String {
        if let suggested, let clean = sanitize(suggested) { return clean }
        if let fromHeader = filename(fromContentDisposition: contentDisposition) { return fromHeader }
        let last = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
        if last != "/", let clean = sanitize(last) {
            if !clean.contains("."), let ext = extensionFor(mimeType: mimeType) { return clean + "." + ext }
            return clean
        }
        let base = url.host ?? "download"
        if let ext = extensionFor(mimeType: mimeType) { return base + "." + ext }
        return base
    }

    /// Removes path separators and control characters; returns nil if nothing usable is left.
    public static func sanitize(_ raw: String) -> String? {
        let forbidden = CharacterSet(charactersIn: "/\\:\0").union(.controlCharacters)
        let scalars = raw.unicodeScalars.map { forbidden.contains($0) ? "_" : Character($0) }
        var name = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        while name.hasPrefix(".") { name.removeFirst() }
        if name.utf8.count > 240 {
            let ext = (name as NSString).pathExtension
            let stem = String((name as NSString).deletingPathExtension.prefix(200))
            name = ext.isEmpty ? stem : stem + "." + ext
        }
        return name.isEmpty ? nil : name
    }

    /// Returns a URL in `directory` that does not exist yet, appending " (n)" when needed.
    public static func uniqueURL(for name: String, in directory: URL, fileManager: FileManager = .default) -> URL {
        var candidate = directory.appendingPathComponent(name)
        guard fileManager.fileExists(atPath: candidate.path) else { return candidate }
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        var index = 1
        repeat {
            let next = ext.isEmpty ? "\(stem) (\(index))" : "\(stem) (\(index)).\(ext)"
            candidate = directory.appendingPathComponent(next)
            index += 1
        } while fileManager.fileExists(atPath: candidate.path)
        return candidate
    }

    static func extensionFor(mimeType: String?) -> String? {
        guard let mime = mimeType?.lowercased().split(separator: ";").first.map(String.init) else { return nil }
        let table: [String: String] = [
            "application/pdf": "pdf", "application/zip": "zip", "application/json": "json",
            "application/x-7z-compressed": "7z", "application/vnd.rar": "rar", "application/gzip": "gz",
            "application/vnd.android.package-archive": "apk", "application/epub+zip": "epub",
            "video/mp4": "mp4", "video/quicktime": "mov", "video/webm": "webm", "video/x-matroska": "mkv",
            "audio/mpeg": "mp3", "audio/mp4": "m4a", "audio/aac": "aac", "audio/flac": "flac", "audio/wav": "wav",
            "image/jpeg": "jpg", "image/png": "png", "image/gif": "gif", "image/webp": "webp", "image/heic": "heic",
            "text/plain": "txt", "text/csv": "csv", "text/html": "html",
        ]
        return table[mime]
    }
}
