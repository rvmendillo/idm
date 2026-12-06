import ActivityKit
import Foundation

/// Live Activity shown on the Lock Screen and in the Dynamic Island while downloads run.
/// One activity summarizes every active download (iOS limits how many an app may start).
struct DownloadActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// Name of the download shown first (the most recently added active one).
        var title: String
        /// Number of downloads still running or queued.
        var active: Int
        var received: Int64
        var total: Int64?
        var bytesPerSecond: Double
        var etaSeconds: Double?
        /// "downloading", "joining", "paused" or "done".
        var phase: String

        var fraction: Double? {
            guard let total, total > 0 else { return nil }
            return min(1, Double(received) / Double(total))
        }
    }
}

enum ActivityFormat {
    static func bytes(_ b: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: b, countStyle: .file)
    }
    static func speed(_ bps: Double) -> String { bytes(Int64(bps)) + "/s" }
    static func eta(_ s: Double?) -> String? {
        guard let s, s.isFinite, s >= 0 else { return nil }
        let f = DateComponentsFormatter()
        f.allowedUnits = s >= 3600 ? [.hour, .minute] : [.minute, .second]
        f.unitsStyle = .abbreviated
        return f.string(from: s)
    }
}
