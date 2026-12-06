import ActivityKit
import SwiftUI
import WidgetKit

@main
struct ReyDLWidgets: WidgetBundle {
    var body: some Widget { DownloadLiveActivity() }
}

struct DownloadLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DownloadActivityAttributes.self) { context in
            LockScreenView(state: context.state)
                .padding()
                .activityBackgroundTint(Color(.systemBackground).opacity(0.85))
        } dynamicIsland: { context in
            let s = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: "arrow.down.circle.fill").font(.title2).foregroundStyle(.tint)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(s.fraction.map { "\(Int($0 * 100))%" } ?? "…").font(.title3.monospacedDigit())
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(s.title).font(.headline).lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        Bar(fraction: s.fraction)
                        Text(Detail.line(s)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
            } compactLeading: {
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(.tint)
            } compactTrailing: {
                if let f = s.fraction {
                    ProgressView(value: f).progressViewStyle(.circular).frame(width: 18, height: 18)
                } else {
                    Text(ActivityFormat.speed(s.bytesPerSecond)).font(.caption2.monospacedDigit())
                }
            } minimal: {
                if let f = s.fraction {
                    ProgressView(value: f).progressViewStyle(.circular)
                } else {
                    Image(systemName: "arrow.down")
                }
            }
        }
    }
}

private struct LockScreenView: View {
    let state: DownloadActivityAttributes.ContentState
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: state.phase == "done" ? "checkmark.circle.fill" : "arrow.down.circle.fill")
                    .foregroundStyle(.tint)
                Text(state.title).font(.headline).lineLimit(1)
                Spacer()
                if let f = state.fraction { Text("\(Int(f * 100))%").font(.headline.monospacedDigit()) }
            }
            Bar(fraction: state.phase == "done" ? 1 : state.fraction)
            Text(Detail.line(state)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
    }
}

private struct Bar: View {
    let fraction: Double?
    var body: some View {
        if let fraction { ProgressView(value: fraction).tint(.accentColor) } else { ProgressView().progressViewStyle(.linear) }
    }
}

enum Detail {
    static func line(_ s: DownloadActivityAttributes.ContentState) -> String {
        let more = s.active > 1 ? " · \(s.active) downloads" : ""
        switch s.phase {
        case "done": return "Done · \(ActivityFormat.bytes(s.received))"
        case "paused": return "Paused · \(ActivityFormat.bytes(s.received))\(more)"
        case "joining": return "Joining parts…\(more)"
        default:
            var t = "\(ActivityFormat.bytes(s.received))"
            if let total = s.total { t += " of \(ActivityFormat.bytes(total))" }
            t += " · \(ActivityFormat.speed(s.bytesPerSecond))"
            if let eta = ActivityFormat.eta(s.etaSeconds) { t += " · \(eta) left" }
            return t + more
        }
    }
}
