import ReyDLCore
import SwiftUI

struct DownloadsView: View {
    @EnvironmentObject private var manager: DownloadManager
    @State private var showingAdd = false
    @State private var pendingDelete: DownloadItem?

    var body: some View {
        NavigationStack {
            Group {
                if manager.items.isEmpty {
                    ContentUnavailableView("No downloads",
                                           systemImage: "arrow.down.circle",
                                           description: Text("Tap + to paste a link, or enable the ReyDL Safari extension."))
                } else {
                    List {
                        ForEach(manager.items) { item in
                            DownloadRow(item: item)
                                .swipeActions {
                                    Button(role: .destructive) { pendingDelete = item } label: {
                                        Label("Remove", systemImage: "trash")
                                    }
                                }
                        }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) { AdBanner() }
            .navigationTitle("Downloads")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showingAdd = true } label: { Image(systemName: "plus") }
                        .accessibilityLabel("Add download")
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button("Clear finished") { manager.clearFinished() }
                        .disabled(!manager.items.contains { !$0.isActive && $0.state != .paused })
                }
            }
            .sheet(isPresented: $showingAdd) { AddDownloadSheet() }
            .confirmationDialog("Remove \(pendingDelete?.fileName ?? "")?",
                                isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                                titleVisibility: .visible) {
                if let item = pendingDelete {
                    Button("Remove from list") { manager.remove(item.id, deleteFile: false) }
                    if item.destinationPath != nil {
                        Button("Remove and delete file", role: .destructive) { manager.remove(item.id, deleteFile: true) }
                    }
                }
                Button("Cancel", role: .cancel) {}
            }
        }
    }
}

struct DownloadRow: View {
    @EnvironmentObject private var manager: DownloadManager
    let item: DownloadItem
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: FileIcon.symbol(for: item.fileName))
                    .foregroundStyle(.tint)
                VStack(alignment: .leading) {
                    Text(item.fileName).font(.headline).lineLimit(2)
                    Text(statusLine).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
                Spacer()
                controls
            }
            if let fraction = item.fraction, item.state != .completed {
                ProgressView(value: fraction)
            } else if item.state == .probing || (item.state == .downloading && item.fraction == nil) {
                ProgressView().progressViewStyle(.linear)
            }
            if item.segments.count > 1, item.isActive || item.state == .paused {
                DisclosureGroup(isExpanded: $expanded) {
                    SegmentsView(segments: item.segments, merging: item.state == .merging)
                } label: {
                    Text("\(item.segments.filter { !$0.isComplete }.count) of \(item.segments.count) connections active")
                        .font(.caption)
                }
            }
            if let error = item.errorMessage {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private var controls: some View {
        switch item.state {
        case .downloading, .probing, .queued:
            Button { manager.pause(item.id) } label: { Image(systemName: "pause.circle.fill").font(.title2) }
                .buttonStyle(.borderless).accessibilityLabel("Pause")
        case .paused, .failed:
            Button { manager.resume(item.id) } label: { Image(systemName: "play.circle.fill").font(.title2) }
                .buttonStyle(.borderless).accessibilityLabel("Resume")
        case .completed:
            if let path = item.destinationPath {
                ShareLink(item: URL(fileURLWithPath: path)) { Image(systemName: "square.and.arrow.up").font(.title3) }
                    .buttonStyle(.borderless)
            }
        case .merging, .cancelled:
            EmptyView()
        }
    }

    private var statusLine: String {
        let got = ByteFormat.string(item.receivedBytes)
        let total = item.totalBytes.map(ByteFormat.string) ?? "?"
        switch item.state {
        case .queued: return "Queued"
        case .probing: return "Connecting…"
        case .downloading:
            var s = "\(got) of \(total) · \(ByteFormat.speed(item.bytesPerSecond))"
            if let eta = item.etaSeconds { s += " · \(Self.format(eta)) left" }
            return s
        case .paused: return "Paused · \(got) of \(total)"
        case .merging: return "Joining \(item.segments.count) parts…"
        case .completed: return "Done · \(total)"
        case .failed: return "Failed · \(got) of \(total)"
        case .cancelled: return "Cancelled"
        }
    }

    static func format(_ seconds: Double) -> String {
        let f = DateComponentsFormatter()
        f.allowedUnits = seconds >= 3600 ? [.hour, .minute] : [.minute, .second]
        f.unitsStyle = .abbreviated
        return f.string(from: seconds) ?? "–"
    }
}

/// Per-connection progress bars shown until the parts are joined.
struct SegmentsView: View {
    let segments: [SegmentProgress]
    let merging: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(segments.sorted { $0.start < $1.start }) { seg in
                HStack(spacing: 8) {
                    Text("#\(seg.id + 1)").font(.caption2.monospacedDigit()).frame(width: 30, alignment: .leading)
                    ProgressView(value: seg.fraction)
                        .tint(seg.isComplete ? .green : .accentColor)
                    Text(seg.isComplete ? "done" : ByteFormat.speed(seg.bytesPerSecond))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 78, alignment: .trailing)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Connection \(seg.id + 1), \(Int(seg.fraction * 100)) percent")
            }
            if merging { Text("Joining parts…").font(.caption2).foregroundStyle(.secondary) }
        }
        .padding(.top, 4)
    }
}

struct AddDownloadSheet: View {
    @EnvironmentObject private var manager: DownloadManager
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var name = ""

    private var parsedURLs: [URL] {
        text.split(whereSeparator: \.isNewline)
            .compactMap { URL(string: $0.trimmingCharacters(in: .whitespaces)) }
            .filter { ["http", "https"].contains($0.scheme?.lowercased() ?? "") && $0.host != nil }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Links (one per line)") {
                    TextField("https://…", text: $text, axis: .vertical)
                        .lineLimit(3...8)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    // PasteButton reads the clipboard without triggering the iOS paste-permission prompt.
                    PasteButton(payloadType: String.self) { strings in
                        if let first = strings.first { text = first }
                    }
                }
                if parsedURLs.count == 1 {
                    Section("File name (optional)") {
                        TextField("Automatic", text: $name).textInputAutocapitalization(.never)
                    }
                }
            }
            .navigationTitle("Add download")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Download") {
                        for url in parsedURLs {
                            manager.add(url: url, name: parsedURLs.count == 1 && !name.isEmpty ? name : nil)
                        }
                        dismiss()
                    }
                    .disabled(parsedURLs.isEmpty)
                }
            }
        }
    }
}

enum FileIcon {
    static func symbol(for name: String) -> String {
        switch FileCategory.of(fileName: name) {
        case .videos: return "film"
        case .music: return "music.note"
        case .images: return "photo"
        case .documents: return "doc.text"
        case .archives: return "archivebox"
        case .apps: return "app.badge"
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .other: return "doc"
        }
    }
}
