import ActivityKit
import Foundation

/// Mirrors download progress into a Live Activity (Lock Screen + Dynamic Island).
/// Updates are throttled to once a second; the activity ends a few seconds after the queue empties.
@MainActor
final class LiveProgress {
    private var activity: Activity<DownloadActivityAttributes>?
    private var lastUpdate = Date.distantPast
    private var lastState: DownloadActivityAttributes.ContentState?

    func update(_ items: [DownloadItem]) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let running = items.filter { $0.isActive }
        guard !running.isEmpty else {
            finish(items)
            return
        }
        let first = running.first { $0.state == .downloading || $0.state == .merging } ?? running[0]
        let totals = running.compactMap(\.totalBytes)
        let state = DownloadActivityAttributes.ContentState(
            title: first.fileName,
            active: running.count,
            received: running.reduce(0) { $0 + $1.receivedBytes },
            total: totals.count == running.count ? totals.reduce(0, +) : nil,
            bytesPerSecond: running.reduce(0) { $0 + $1.bytesPerSecond },
            etaSeconds: running.count == 1 ? first.etaSeconds : nil,
            phase: running.allSatisfy { $0.state == .merging } ? "joining" : "downloading")
        let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(60))
        if let activity {
            guard state != lastState, Date().timeIntervalSince(lastUpdate) >= 1 else { return }
            lastUpdate = Date()
            lastState = state
            Task { await activity.update(content) }
        } else {
            activity = try? Activity.request(attributes: DownloadActivityAttributes(), content: content, pushType: nil)
            lastUpdate = Date()
            lastState = state
        }
    }

    private func finish(_ items: [DownloadItem]) {
        guard let activity else { return }
        self.activity = nil
        lastState = nil
        let paused = items.contains { $0.state == .paused }
        let last = items.first { $0.state == .completed }
        let state = DownloadActivityAttributes.ContentState(
            title: paused ? "Downloads paused" : (last?.fileName ?? "Downloads finished"), active: 0,
            received: last?.receivedBytes ?? 0, total: last?.totalBytes, bytesPerSecond: 0, etaSeconds: nil,
            phase: paused ? "paused" : "done")
        Task {
            await activity.end(ActivityContent(state: state, staleDate: nil),
                               dismissalPolicy: .after(Date().addingTimeInterval(paused ? 3600 : 8)))
        }
    }

    /// Ends activities left over from a previous run (the app was killed mid-download).
    static func endStale() {
        for a in Activity<DownloadActivityAttributes>.activities {
            Task { await a.end(nil, dismissalPolicy: .immediate) }
        }
    }
}
