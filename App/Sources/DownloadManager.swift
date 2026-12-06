import Foundation
import ReyDLCore
import SwiftUI
import UIKit

/// One row in the downloads list. Persisted so the list survives relaunches.
struct DownloadItem: Identifiable, Codable, Equatable {
    let id: UUID
    var url: URL
    var fileName: String
    var state: DownloadState
    var totalBytes: Int64?
    var receivedBytes: Int64
    var destinationPath: String?
    var errorMessage: String?
    var createdAt: Date
    var headers: [String: String]
    /// HLS stream (`.m3u8`) instead of a single file. Optional so older saved lists still decode.
    var isStream: Bool?

    // Live-only values (not persisted).
    var bytesPerSecond: Double = 0
    var segments: [SegmentProgress] = []
    var etaSeconds: Double?

    enum CodingKeys: String, CodingKey {
        case id, url, fileName, state, totalBytes, receivedBytes, destinationPath, errorMessage, createdAt, headers, isStream
    }

    var fraction: Double? {
        guard let totalBytes, totalBytes > 0 else { return nil }
        return min(1, Double(receivedBytes) / Double(totalBytes))
    }

    var isActive: Bool { [.queued, .probing, .downloading, .merging].contains(state) }
}

@MainActor
final class DownloadManager: ObservableObject {
    @Published private(set) var items: [DownloadItem] = [] {
        didSet { liveProgress.update(items) }
    }
    private let liveProgress = LiveProgress()
    // Same keys as SettingsView's @AppStorage.
    var connections: Int {
        let v = UserDefaults.standard.integer(forKey: "connections")
        return v == 0 ? SegmentPlanner.maxConnections : min(max(1, v), SegmentPlanner.maxConnections)
    }
    /// Auto (default): up to 64 connections, but only one per MB of file. Custom: exactly the chosen count.
    var autoConnections: Bool { UserDefaults.standard.object(forKey: "autoConnections") as? Bool ?? true }
    var maxSimultaneous: Int {
        let v = UserDefaults.standard.integer(forKey: "maxSimultaneous")
        return v == 0 ? 3 : v
    }

    let downloadsDirectory: URL
    private var tasks: [UUID: any DownloadJob] = [:]
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private let store: URL

    init(fileManager: FileManager = .default) {
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        downloadsDirectory = docs.appendingPathComponent("Downloads", isDirectory: true)
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? fileManager.createDirectory(at: support, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: downloadsDirectory, withIntermediateDirectories: true)
        store = support.appendingPathComponent("downloads.json")
        LiveProgress.endStale()
        load()
    }

    var activeTaskIDs: Set<UUID> { Set(tasks.keys) }

    // MARK: - Public API

    /// Plays the pre-download interstitial (free build), then queues the download.
    func add(url: URL, name: String? = nil, headers: [String: String] = [:], stream: Bool? = nil) {
        Task {
            await AdsManager.shared.beforeDownload()
            enqueue(url: url, name: name, headers: headers, stream: stream)
        }
    }

    private func enqueue(url: URL, name: String?, headers: [String: String], stream: Bool?) {
        let isStream = stream ?? (Sniffer.kind(of: url) == .hls)
        let item = DownloadItem(id: UUID(), url: url, fileName: name ?? url.lastPathComponent, state: .queued,
                                totalBytes: nil, receivedBytes: 0, destinationPath: nil, errorMessage: nil,
                                createdAt: Date(), headers: headers, isStream: isStream ? true : nil)
        items.insert(item, at: 0)
        save()
        pump()
    }

    func handle(openURL url: URL) {
        if let link = HandoffLink(url) {
            add(url: link.url, name: link.name, headers: link.requestHeaders)
        }
    }

    func pause(_ id: UUID) {
        tasks[id]?.pause()
        update(id) { $0.state = .paused; $0.bytesPerSecond = 0 }
        pump()
    }

    func resume(_ id: UUID) {
        guard let idx = index(id) else { return }
        if let task = tasks[id] {
            task.start()
        } else {
            items[idx].state = .queued
            items[idx].errorMessage = nil
            pump()
        }
    }

    func cancel(_ id: UUID) {
        tasks[id]?.cancel()
        tasks[id] = nil
        update(id) { $0.state = .cancelled; $0.bytesPerSecond = 0; $0.segments = [] }
        pump()
    }

    func remove(_ id: UUID, deleteFile: Bool) {
        cancel(id)
        if deleteFile, let path = items.first(where: { $0.id == id })?.destinationPath {
            try? FileManager.default.removeItem(atPath: path)
        }
        items.removeAll { $0.id == id }
        save()
    }

    func clearFinished() {
        items.removeAll { [.completed, .cancelled, .failed].contains($0.state) }
        save()
    }

    // MARK: - Scheduling

    private func pump() {
        let running = tasks.values.filter { [.probing, .downloading, .merging].contains($0.current.state) }.count
        var slots = max(1, maxSimultaneous) - running
        for item in items.reversed() where item.state == .queued && slots > 0 {
            start(item)
            slots -= 1
        }
        updateBackgroundAssertion()
    }

    private func start(_ item: DownloadItem) {
        let job: any DownloadJob
        if item.isStream == true {
            job = HLSDownload(id: item.id, url: item.url, directory: downloadsDirectory,
                              suggestedName: item.fileName == item.url.lastPathComponent ? nil : item.fileName,
                              headers: item.headers, threads: autoConnections ? 16 : connections)
        } else {
        let request = DownloadRequest(url: item.url, suggestedFileName: item.fileName == item.url.lastPathComponent ? nil : item.fileName,
                                      connections: autoConnections ? SegmentPlanner.maxConnections : connections,
                                      headers: item.headers, destinationDirectory: downloadsDirectory,
                                      minimumSegmentSize: autoConnections ? SegmentPlanner.autoMinimumSegmentSize
                                                                          : SegmentPlanner.minimumSegmentSize)
        // Reusing the item id keeps part files across relaunches, so interrupted downloads resume.
        job = DownloadTask(id: item.id, request: request)
        }
        let task = job
        tasks[item.id] = task
        task.onUpdate = { [weak self] snap in
            Task { @MainActor in self?.apply(snap) }
        }
        Task {
            _ = try? await task.run()
        }
    }

    private func apply(_ snap: DownloadSnapshot) {
        guard let idx = index(snap.id) else { return }
        let old = items[idx].state
        items[idx].state = snap.state
        items[idx].fileName = snap.fileName
        items[idx].totalBytes = snap.totalBytes
        items[idx].receivedBytes = snap.receivedBytes
        items[idx].bytesPerSecond = snap.bytesPerSecond
        items[idx].segments = snap.segments
        items[idx].etaSeconds = snap.etaSeconds
        items[idx].errorMessage = snap.errorMessage
        items[idx].destinationPath = snap.destination?.path
        if old != snap.state {
            if snap.state == .completed { AdsManager.shared.downloadCompleted() }
            if [.completed, .failed, .cancelled].contains(snap.state) {
                tasks[snap.id] = nil
                pump()
            }
            save()
        }
    }

    /// Keeps transfers alive for the few minutes iOS allows after the app is backgrounded.
    private func updateBackgroundAssertion() {
        let busy = items.contains { $0.isActive }
        if busy, backgroundTask == .invalid {
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "ReyDL downloads") { [weak self] in
                Task { @MainActor in self?.expireBackground() }
            }
        } else if !busy, backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    private func expireBackground() {
        // Out of background time: pause cleanly so part files are flushed and resumable.
        for (id, task) in tasks where task.current.state == .downloading {
            task.pause()
            update(id) { $0.state = .paused }
        }
        save()
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    // MARK: - Persistence

    private func index(_ id: UUID) -> Int? { items.firstIndex { $0.id == id } }

    private func update(_ id: UUID, _ body: (inout DownloadItem) -> Void) {
        guard let idx = index(id) else { return }
        body(&items[idx])
        save()
    }

    private func load() {
        guard let data = try? Data(contentsOf: store),
              let saved = try? JSONDecoder().decode([DownloadItem].self, from: data) else { return }
        // Anything that was mid-flight when the app died becomes paused (resumable from part files).
        items = saved.map { item in
            var i = item
            if i.isActive { i.state = .paused }
            return i
        }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(items) else { return }
        try? data.write(to: store, options: .atomic)
    }
}
