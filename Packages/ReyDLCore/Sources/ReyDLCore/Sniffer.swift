import Foundation

public enum MediaKind: String, Codable, Sendable, CaseIterable {
    case video, audio, hls, dash, image, document, archive, app
}

public struct Grabbed: Identifiable, Hashable, Sendable {
    public var id: String { url.absoluteString }
    public let url: URL
    public let kind: MediaKind
    public let name: String
    public let referer: String?
    public let mime: String?
}

/// Decides which requests a page makes are files worth offering ("grab all"), including media
/// that a player fetches with no visible download link.
public enum Sniffer {
    static let video: Set<String> = ["mp4", "m4v", "webm", "mkv", "mov", "avi", "flv", "wmv", "3gp", "mpg", "mpeg"]
    static let audio: Set<String> = ["mp3", "m4a", "aac", "wav", "flac", "ogg", "oga", "opus", "weba", "m4b"]
    static let image: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "heic", "bmp", "tiff", "avif"]
    static let docs: Set<String> = ["pdf", "epub", "mobi", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "csv", "txt", "rtf", "odt", "pages", "numbers", "key"]
    static let archives: Set<String> = ["zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz", "iso", "img", "dmg"]
    static let apps: Set<String> = ["apk", "apks", "xapk", "ipa", "exe", "msi", "deb", "pkg"]
    /// Pieces of a stream: offered via their playlist, not one by one.
    static let streamPieces: Set<String> = ["ts", "m4s", "cmfv", "cmfa"]
    /// Query params players add per request; dropping them merges duplicates of one file.
    static let volatileParams: Set<String> = ["range", "rn", "rbuf", "bytestart", "byteend", "_", "cb", "t"]

    public static func kind(of url: URL, mime: String? = nil) -> MediaKind? {
        if let m = mime?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() {
            if m.contains("mpegurl") { return .hls }
            if m == "application/dash+xml" { return .dash }
            if m.hasPrefix("video/") && m != "video/mp2t" { return .video }
            if m.hasPrefix("audio/") { return .audio }
            if m == "application/pdf" || m == "application/epub+zip" { return .document }
            if ["application/zip", "application/x-7z-compressed", "application/vnd.rar"].contains(m) { return .archive }
            if m == "application/vnd.android.package-archive" || m == "application/octet-stream+ipa" { return .app }
        }
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        let path = url.path.lowercased()
        // Players such as googlevideo's "videoplayback" put the type in the query.
        if path.hasSuffix("/videoplayback") {
            return (url.query ?? "").lowercased().contains("mime=audio") ? .audio : .video
        }
        let ext = (path as NSString).pathExtension
        switch ext {
        case "m3u8": return .hls
        case "mpd": return .dash
        case _ where video.contains(ext): return .video
        case _ where audio.contains(ext): return .audio
        case _ where image.contains(ext): return .image
        case _ where docs.contains(ext): return .document
        case _ where archives.contains(ext): return .archive
        case _ where apps.contains(ext): return .app
        default: return nil
        }
    }

    public static func isStreamPiece(_ url: URL) -> Bool {
        streamPieces.contains((url.path.lowercased() as NSString).pathExtension)
    }

    /// Canonical form used to de-duplicate repeated player requests for the same file.
    public static func canonical(_ url: URL) -> URL {
        guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        c.fragment = nil
        let kept = c.queryItems?.filter { !volatileParams.contains($0.name.lowercased()) }
        c.queryItems = (kept?.isEmpty ?? true) ? nil : kept
        return c.url ?? url
    }
}

/// Thread-safe, de-duplicated list of what a page has loaded. Small images are skipped.
public final class GrabList: @unchecked Sendable {
    private let lock = NSLock()
    private var order: [String] = []
    private var items: [String: Grabbed] = [:]

    public init() {}

    @discardableResult
    public func offer(_ url: URL, mime: String? = nil, referer: String? = nil, sizeHint: Int64? = nil) -> Bool {
        lock.locked {
            if Sniffer.isStreamPiece(url), items.values.contains(where: { $0.kind == .hls }) { return false }
            guard let kind = Sniffer.kind(of: url, mime: mime) else { return false }
            if kind == .image, let s = sizeHint, s < 50_000 { return false }
            let canon = Sniffer.canonical(url)
            let key = canon.absoluteString
            guard items[key] == nil else { return false }
            let name = FileNaming.resolve(suggested: nil, contentDisposition: nil, url: canon, mimeType: mime)
            items[key] = Grabbed(url: canon, kind: kind, name: name, referer: referer, mime: mime)
            order.append(key)
            return true
        }
    }

    public var all: [Grabbed] { lock.locked { order.compactMap { items[$0] } } }
    public var count: Int { lock.locked { order.count } }
    public func clear() { lock.locked { order.removeAll(); items.removeAll() } }
}
