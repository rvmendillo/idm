import Foundation

/// Parses `reydl://add?url=<encoded>&name=<encoded>&referer=<encoded>&source=safari`
/// links sent by the Safari extension.
public struct HandoffLink: Equatable, Sendable {
    public static let scheme = "reydl"

    public let url: URL
    public let name: String?
    public let referer: String?
    public let source: String?

    public init?(_ link: URL) {
        guard link.scheme?.lowercased() == Self.scheme,
              link.host?.lowercased() == "add",
              let comps = URLComponents(url: link, resolvingAgainstBaseURL: false) else { return nil }
        func value(_ key: String) -> String? {
            comps.queryItems?.first(where: { $0.name == key })?.value.flatMap { $0.isEmpty ? nil : $0 }
        }
        guard let raw = value("url"), let target = URL(string: raw),
              let scheme = target.scheme?.lowercased(), scheme == "http" || scheme == "https",
              target.host != nil else { return nil }
        self.url = target
        self.name = value("name").flatMap(FileNaming.sanitize)
        self.referer = value("referer")
        self.source = value("source")
    }

    public static func make(url: URL, name: String? = nil, referer: String? = nil, source: String? = nil) -> URL {
        var c = URLComponents()
        c.scheme = scheme
        c.host = "add"
        c.queryItems = [URLQueryItem(name: "url", value: url.absoluteString)]
        if let name { c.queryItems?.append(URLQueryItem(name: "name", value: name)) }
        if let referer { c.queryItems?.append(URLQueryItem(name: "referer", value: referer)) }
        if let source { c.queryItems?.append(URLQueryItem(name: "source", value: source)) }
        return c.url!
    }

    /// Headers that make the request look like it came from the page (needed by many hosts).
    public var requestHeaders: [String: String] {
        var h: [String: String] = [:]
        if let referer { h["Referer"] = referer }
        return h
    }
}
