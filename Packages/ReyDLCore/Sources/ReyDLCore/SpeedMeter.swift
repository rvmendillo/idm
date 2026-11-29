import Foundation

/// Sliding-window throughput meter. Not thread-safe; guard with the owning lock/actor.
public struct SpeedMeter: Sendable {
    private var samples: [(time: TimeInterval, bytes: Int64)] = []
    public let window: TimeInterval

    public init(window: TimeInterval = 3) {
        self.window = window
    }

    public mutating func record(bytes: Int64, at time: TimeInterval) {
        samples.append((time, bytes))
        let cutoff = time - window
        if let firstKept = samples.firstIndex(where: { $0.time >= cutoff }), firstKept > 0 {
            samples.removeFirst(firstKept)
        }
    }

    /// Bytes per second over the window ending at `now`.
    public func bytesPerSecond(now: TimeInterval) -> Double {
        let cutoff = now - window
        let recent = samples.filter { $0.time >= cutoff }
        guard let first = recent.first else { return 0 }
        let total = recent.reduce(Int64(0)) { $0 + $1.bytes }
        let span = max(now - first.time, 0.25)
        return Double(total) / span
    }
}

public enum ByteFormat {
    public static func string(_ bytes: Int64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var value = Double(bytes)
        var unit = 0
        while value >= 1024, unit < units.count - 1 {
            value /= 1024
            unit += 1
        }
        return unit == 0 ? "\(bytes) B" : String(format: "%.1f %@", value, units[unit])
    }

    public static func speed(_ bytesPerSecond: Double) -> String {
        string(Int64(bytesPerSecond.rounded())) + "/s"
    }
}
