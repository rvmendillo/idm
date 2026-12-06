import Foundation

/// A contiguous, inclusive byte range `[start, end]` fetched by one connection.
public struct ByteRange: Equatable, Hashable, Codable, Sendable {
    public let start: Int64
    public let end: Int64

    public init(start: Int64, end: Int64) {
        precondition(start >= 0 && end >= start, "invalid range \(start)-\(end)")
        self.start = start
        self.end = end
    }

    public var length: Int64 { end - start + 1 }

    /// Value for the HTTP `Range` request header.
    public var headerValue: String { "bytes=\(start)-\(end)" }
}

public enum SegmentPlanner {
    /// Hard upper bound on parallel connections for a single download.
    /// Measured best on fast links with servers that allow it; "Auto" only uses as many as the size justifies.
    public static let maxConnections = 64

    /// In Auto mode each connection must have at least this much to fetch, so a 10 MB file uses
    /// 10 connections and only files of 64 MB or more use all 64.
    public static let autoMinimumSegmentSize: Int64 = 1024 * 1024

    /// Segments smaller than this are not worth a separate connection.
    public static let minimumSegmentSize: Int64 = 256 * 1024

    /// Splits `totalBytes` into at most `connections` near-equal ranges.
    ///
    /// - Returns: ranges covering `0..<totalBytes` exactly, in order, without gaps or overlap.
    ///   Empty when `totalBytes == 0`.
    public static func plan(totalBytes: Int64,
                            connections requested: Int,
                            minimumSegmentSize: Int64 = SegmentPlanner.minimumSegmentSize) -> [ByteRange] {
        guard totalBytes > 0 else { return [] }
        let clamped = max(1, min(requested, maxConnections))
        let bySize = max(1, Int(min(Int64(clamped), totalBytes / max(1, minimumSegmentSize))))
        let count = Int64(min(clamped, bySize))

        let base = totalBytes / count
        let remainder = totalBytes % count
        var ranges: [ByteRange] = []
        ranges.reserveCapacity(Int(count))
        var cursor: Int64 = 0
        for index in 0..<count {
            let size = base + (index < remainder ? 1 : 0)
            ranges.append(ByteRange(start: cursor, end: cursor + size - 1))
            cursor += size
        }
        return ranges
    }
}
