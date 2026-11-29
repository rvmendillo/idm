import QuickLook
import ReyDLCore
import SwiftUI

/// Browses the app's Documents folder (also visible in the Files app under "On My iPhone › ReyDL"),
/// sorts files into category folders, and cleans up reclaimable storage. Every destructive or
/// file-moving action asks for confirmation first.
struct FilesView: View {
    @EnvironmentObject private var manager: DownloadManager
    @State private var directory: URL?
    @State private var showingOrganize = false
    @State private var showingCleanup = false

    private var root: URL { manager.downloadsDirectory }

    var body: some View {
        NavigationStack {
            FolderList(directory: directory ?? root)
                .navigationTitle("Files")
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button { showingOrganize = true } label: { Label("Organize into folders", systemImage: "folder.badge.gearshape") }
                            Button { showingCleanup = true } label: { Label("Clean up storage", systemImage: "trash.circle") }
                        } label: { Image(systemName: "ellipsis.circle") }
                    }
                }
                .sheet(isPresented: $showingOrganize) { OrganizeSheet(root: root) }
                .sheet(isPresented: $showingCleanup) { CleanupSheet(root: root, activeIDs: manager.activeTaskIDs) }
        }
    }
}

struct FolderList: View {
    let directory: URL
    @State private var entries: [URL] = []
    @State private var preview: URL?
    @State private var pendingDelete: URL?

    var body: some View {
        List {
            if entries.isEmpty {
                Text("This folder is empty.").foregroundStyle(.secondary)
            }
            ForEach(entries, id: \.self) { url in
                if Self.isDirectory(url) {
                    NavigationLink {
                        FolderList(directory: url).navigationTitle(url.lastPathComponent)
                    } label: {
                        Label(url.lastPathComponent, systemImage: "folder.fill")
                    }
                } else {
                    Button { preview = url } label: {
                        HStack {
                            Label(url.lastPathComponent, systemImage: FileIcon.symbol(for: url.lastPathComponent))
                            Spacer()
                            Text(ByteFormat.string(Self.size(url))).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .swipeActions {
                        Button(role: .destructive) { pendingDelete = url } label: { Label("Delete", systemImage: "trash") }
                        ShareLink(item: url) { Label("Share", systemImage: "square.and.arrow.up") }
                    }
                }
            }
        }
        .refreshable { reload() }
        .onAppear(perform: reload)
        .quickLookPreview($preview)
        .confirmationDialog("Delete \(pendingDelete?.lastPathComponent ?? "")?",
                            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                            titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                if let url = pendingDelete { try? FileManager.default.removeItem(at: url) }
                pendingDelete = nil
                reload()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This cannot be undone.")
        }
    }

    private func reload() {
        let items = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey],
                                                                 options: [.skipsHiddenFiles])) ?? []
        entries = items.sorted { a, b in
            let da = Self.isDirectory(a), db = Self.isDirectory(b)
            if da != db { return da }
            return a.lastPathComponent.localizedStandardCompare(b.lastPathComponent) == .orderedAscending
        }
    }

    static func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
    }

    static func size(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }
}

struct OrganizeSheet: View {
    let root: URL
    @Environment(\.dismiss) private var dismiss
    @State private var plan: [PlannedMove] = []
    @State private var confirming = false
    @State private var result: String?

    var body: some View {
        NavigationStack {
            List {
                if let result {
                    Text(result)
                } else if plan.isEmpty {
                    Text("Everything is already organized.").foregroundStyle(.secondary)
                } else {
                    Section("\(plan.count) files will be moved") {
                        ForEach(plan, id: \.source) { move in
                            VStack(alignment: .leading) {
                                Text(move.source.lastPathComponent)
                                Text("→ \(move.destination.deletingLastPathComponent().lastPathComponent)/\(move.destination.lastPathComponent)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Organize")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Organize") { confirming = true }.disabled(plan.isEmpty || result != nil)
                }
            }
            .confirmationDialog("Move \(plan.count) files into category folders?", isPresented: $confirming,
                                titleVisibility: .visible) {
                Button("Move files") {
                    let done = FileOrganizer(root: root).apply(plan)
                    result = "Moved \(done.count) of \(plan.count) files."
                }
                Button("Cancel", role: .cancel) {}
            }
            .onAppear { plan = (try? FileOrganizer(root: root).plan()) ?? [] }
        }
    }
}

struct CleanupSheet: View {
    let root: URL
    let activeIDs: Set<UUID>
    @Environment(\.dismiss) private var dismiss
    @State private var candidates: [CleanupCandidate] = []
    @State private var selected: Set<String> = []
    @State private var scanning = true
    @State private var confirming = false
    @State private var freed: Int64?

    private var selectedItems: [CleanupCandidate] { candidates.filter { selected.contains($0.id) } }
    private var selectedBytes: Int64 { selectedItems.reduce(0) { $0 + $1.bytes } }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("iOS doesn't let apps see or remove other installed apps. To offload unused apps, use Settings › General › iPhone Storage › Offload Unused Apps. This screen cleans files inside ReyDL, including old .ipa/.apk installers.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let freed {
                    Text("Freed \(ByteFormat.string(freed)).")
                } else if scanning {
                    ProgressView("Scanning…")
                } else if candidates.isEmpty {
                    Text("Nothing to clean up.").foregroundStyle(.secondary)
                } else {
                    ForEach(CleanupCandidate.Reason.allCasesOrdered, id: \.self) { reason in
                        let group = candidates.filter { $0.reason == reason }
                        if !group.isEmpty {
                            Section(reason.rawValue) {
                                ForEach(group) { c in
                                    Toggle(isOn: Binding(get: { selected.contains(c.id) },
                                                         set: { on in if on { selected.insert(c.id) } else { selected.remove(c.id) } })) {
                                        VStack(alignment: .leading) {
                                            Text(c.url.lastPathComponent).lineLimit(1)
                                            Text(ByteFormat.string(c.bytes)).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Clean up")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .destructiveAction) {
                    Button("Delete (\(selected.count))", role: .destructive) { confirming = true }
                        .disabled(selected.isEmpty || freed != nil)
                }
            }
            .confirmationDialog("Delete \(selected.count) items (\(ByteFormat.string(selectedBytes)))?",
                                isPresented: $confirming, titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    freed = StorageCleaner(root: root).delete(selectedItems)
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Deleted files cannot be recovered.")
            }
            .task {
                let root = root, ids = activeIDs
                let found = await Task.detached { StorageCleaner(root: root).scan(activeDownloadIDs: ids) }.value
                candidates = found
                // Nothing is pre-selected except leftover parts: the user opts in to every deletion.
                selected = Set(found.filter { $0.reason == .leftoverParts }.map(\.id))
                scanning = false
            }
        }
    }
}

extension CleanupCandidate.Reason {
    static let allCasesOrdered: [CleanupCandidate.Reason] = [.leftoverParts, .duplicate, .emptyFolder, .stale]
}
