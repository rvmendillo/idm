import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum DownloadState: String, Codable, Sendable, Equatable {
    case queued, probing, downloading, paused, merging, completed, failed, cancelled
}

/// Per-connection progress shown in the UI before the parts are joined.
public struct SegmentProgress: Identifiable, Codable, Sendable, Equatable {
    public let id: Int
    public var start: Int64
    public var end: Int64
    public var received: Int64
    public var bytesPerSecond: Double
    public var retries: Int

    public var length: Int64 { end - start + 1 }
    public var fraction: Double { length > 0 ? min(1, Double(received) / Double(length)) : 1 }
    public var isComplete: Bool { received >= length }
}

public struct DownloadSnapshot: Sendable, Equatable {
    public var id: UUID
    public var url: URL
    public var fileName: String
    public var state: DownloadState
    public var totalBytes: Int64?
    public var receivedBytes: Int64
    public var bytesPerSecond: Double
    public var segments: [SegmentProgress]
    public var supportsRanges: Bool
    public var destination: URL?
    public var errorMessage: String?

    public var fraction: Double? {
        guard let totalBytes, totalBytes > 0 else { return nil }
        return min(1, Double(receivedBytes) / Double(totalBytes))
    }

    public var etaSeconds: Double? {
        guard let totalBytes, bytesPerSecond > 1 else { return nil }
        return Double(max(0, totalBytes - receivedBytes)) / bytesPerSecond
    }
}

public struct DownloadRequest: Sendable {
    public var url: URL
    public var suggestedFileName: String?
    public var connections: Int
    public var headers: [String: String]
    public var destinationDirectory: URL
    public var minimumSegmentSize: Int64

    public init(url: URL, suggestedFileName: String? = nil, connections: Int = SegmentPlanner.maxConnections,
                headers: [String: String] = [:], destinationDirectory: URL,
                minimumSegmentSize: Int64 = SegmentPlanner.minimumSegmentSize) {
        self.minimumSegmentSize = minimumSegmentSize
        self.url = url
        self.suggestedFileName = suggestedFileName
        self.connections = connections
        self.headers = headers
        self.destinationDirectory = destinationDirectory
    }
}

public enum DownloadError: LocalizedError, Equatable {
    case unsupportedScheme(String)
    case httpStatus(Int)
    case sizeMismatch(expected: Int64, actual: Int64)
    case retriesExhausted(segment: Int, underlying: String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedScheme(let s): return "Unsupported URL scheme: \(s)"
        case .httpStatus(let code): return "Server returned HTTP \(code)"
        case .sizeMismatch(let e, let a): return "Size mismatch: expected \(e) bytes, got \(a)"
        case .retriesExhausted(let seg, let msg): return "Connection \(seg + 1) failed: \(msg)"
        }
    }
}

/// One multi-connection download. Each connection writes its own part file; parts are joined
/// in order once every connection finishes. Idle connections steal work from the slowest
/// remaining range (dynamic segmentation), so throughput stays high until the very end.
public final class DownloadTask: NSObject, @unchecked Sendable {
    public let id: UUID
    public let request: DownloadRequest
    public var onUpdate: (@Sendable (DownloadSnapshot) -> Void)?

    public static let maxRetriesPerSegment = 6
    public static let workStealingMinimum: Int64 = 512 * 1024

    private let lock = NSLock()
    private var snapshot: DownloadSnapshot
    private var meter = SpeedMeter()
    private var segmentMeters: [Int: SpeedMeter] = [:]
    private var session: URLSession!
    private var taskToSegment: [Int: Int] = [:]
    private var handles: [Int: FileHandle] = [:]
    private var finalURL: URL
    private var lastEmit: TimeInterval = 0
    private let workDirectory: URL
    private let configuration: URLSessionConfiguration
    private let clock: @Sendable () -> TimeInterval
    private let progressInterval: TimeInterval
    private var completion: [CheckedContinuation<URL, Error>] = []

    public init(id: UUID = UUID(), request: DownloadRequest,
                configuration: URLSessionConfiguration = DownloadTask.defaultConfiguration(),
                progressInterval: TimeInterval = 0.2,
                clock: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 }) {
        self.id = id
        self.progressInterval = progressInterval
        self.request = request
        self.configuration = configuration
        self.clock = clock
        self.finalURL = request.url
        self.workDirectory = request.destinationDirectory
            .appendingPathComponent(".reydl-parts", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
        self.snapshot = DownloadSnapshot(id: id, url: request.url,
                                         fileName: request.suggestedFileName ?? request.url.lastPathComponent,
                                         state: .queued, totalBytes: nil, receivedBytes: 0, bytesPerSecond: 0,
                                         segments: [], supportsRanges: false, destination: nil, errorMessage: nil)
        super.init()
    }

    public static func defaultConfiguration() -> URLSessionConfiguration {
        let c = URLSessionConfiguration.default
        c.httpMaximumConnectionsPerHost = SegmentPlanner.maxConnections
        c.timeoutIntervalForRequest = 60
        c.timeoutIntervalForResource = 7 * 24 * 3600
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.urlCache = nil
        c.httpShouldUsePipelining = true
        return c
    }

    public var current: DownloadSnapshot { lock.locked { snapshot } }

    // MARK: - Lifecycle

    /// Starts (or resumes) the download and returns the final file URL when joined.
    @discardableResult
    public func run() async throws -> URL {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
            lock.locked { completion.append(cont) }
            start()
        }
    }

    public func start() {
        let scheme = request.url.scheme?.lowercased() ?? ""
        guard scheme == "http" || scheme == "https" else {
            fail(DownloadError.unsupportedScheme(scheme))
            return
        }
        let resuming: Bool = lock.locked {
            if session == nil {
                session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
            }
            let resume = snapshot.state == .paused && !snapshot.segments.isEmpty
            snapshot.state = resume ? .downloading : .probing
            snapshot.errorMessage = nil
            return resume
        }
        emit(force: true)
        if resuming {
            lock.locked { for seg in snapshot.segments where !seg.isComplete { launchLocked(segment: seg.id) } }
        } else {
            probe()
        }
    }

    public func pause() {
        lock.locked {
            guard snapshot.state == .downloading || snapshot.state == .probing else { return }
            snapshot.state = .paused
            snapshot.bytesPerSecond = 0
            cancelAllTasksLocked()
            closeHandlesLocked()
        }
        emit(force: true)
    }

    public func cancel() {
        let conts: [CheckedContinuation<URL, Error>] = lock.locked {
            snapshot.state = .cancelled
            cancelAllTasksLocked()
            closeHandlesLocked()
            session?.invalidateAndCancel()
            session = nil
            defer { completion.removeAll() }
            return completion
        }
        try? FileManager.default.removeItem(at: workDirectory)
        emit(force: true)
        conts.forEach { $0.resume(throwing: CancellationError()) }
    }

    // MARK: - Probe

    private func probe() {
        var head = URLRequest(url: request.url)
        head.httpMethod = "GET"
        head.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        applyHeaders(&head)
        let task = session.dataTask(with: head)
        lock.locked { taskToSegment[task.taskIdentifier] = -1 }
        task.resume()
    }

/// Returns true when the probe connection itself becomes the (single) data stream.
    private func handleProbe(response: HTTPURLResponse, task probeTask: URLSessionDataTask) -> Bool {
        let status = response.statusCode
        guard (200..<300).contains(status) else {
            fail(DownloadError.httpStatus(status))
            return false
        }
        var total: Int64?
        var ranges = false
        if status == 206, let cr = response.value(forHTTPHeaderField: "Content-Range"),
           let slash = cr.lastIndex(of: "/"), let n = Int64(cr[cr.index(after: slash)...]) {
            total = n
            ranges = true
        } else if response.expectedContentLength > 0 {
            total = response.expectedContentLength
        }
        let name = FileNaming.resolve(suggested: request.suggestedFileName,
                                      contentDisposition: response.value(forHTTPHeaderField: "Content-Disposition"),
                                      url: response.url ?? request.url, mimeType: response.mimeType)
        do {
            try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: request.destinationDirectory, withIntermediateDirectories: true)
        } catch {
            fail(error)
            return false
        }
        let reuse: Bool = lock.locked {
            finalURL = response.url ?? request.url
            snapshot.fileName = name
            snapshot.totalBytes = total
            snapshot.supportsRanges = ranges
            snapshot.state = .downloading
            if let total, ranges, let saved = loadStateLocked(), saved.totalBytes == total,
               saved.url == finalURL.absoluteString {
                // Resuming after a relaunch: keep the exact ranges the part files were written for.
                snapshot.segments = saved.segments.map {
                    SegmentProgress(id: $0.id, start: $0.start, end: $0.end, received: 0, bytesPerSecond: 0, retries: 0)
                }
            } else if let total, ranges {
                let plan = SegmentPlanner.plan(totalBytes: total, connections: request.connections,
                                                  minimumSegmentSize: request.minimumSegmentSize)
                snapshot.segments = plan.enumerated().map {
                    SegmentProgress(id: $0.offset, start: $0.element.start, end: $0.element.end,
                                    received: 0, bytesPerSecond: 0, retries: 0)
                }
            } else {
                // Single stream: unknown size or no Range support.
                snapshot.segments = [SegmentProgress(id: 0, start: 0, end: max(0, (total ?? Int64.max / 2) - 1),
                                                     received: 0, bytesPerSecond: 0, retries: 0)]
            }
            if total == 0 {
                snapshot.segments = []
                return false
            }
            if !ranges {
                // Server ignored Range and is already sending the whole body: keep this connection.
                let path = partURL(0).path
                FileManager.default.createFile(atPath: path, contents: nil)
                guard let handle = FileHandle(forWritingAtPath: path) else { return false }
                handles[0] = handle
                taskToSegment[probeTask.taskIdentifier] = 0
                return true
            }
            saveStateLocked()
            for seg in snapshot.segments { launchLocked(segment: seg.id) }
            return false
        }
        emit(force: true)
        if total == 0 { finishIfDone() }
        return reuse
    }

    // MARK: - Persisted layout

    struct PersistedState: Codable {
        struct Range: Codable { let id: Int; let start: Int64; let end: Int64 }
        let url: String
        let totalBytes: Int64
        let segments: [Range]
    }

    private var stateURL: URL { workDirectory.appendingPathComponent("state.json") }

    private func saveStateLocked() {
        guard snapshot.supportsRanges, let total = snapshot.totalBytes else { return }
        let state = PersistedState(url: finalURL.absoluteString, totalBytes: total,
                                   segments: snapshot.segments.map { .init(id: $0.id, start: $0.start, end: $0.end) })
        if let data = try? JSONEncoder().encode(state) { try? data.write(to: stateURL, options: .atomic) }
    }

    private func loadStateLocked() -> PersistedState? {
        guard let data = try? Data(contentsOf: stateURL) else { return nil }
        return try? JSONDecoder().decode(PersistedState.self, from: data)
    }

    // MARK: - Segments

    private func partURL(_ id: Int) -> URL { workDirectory.appendingPathComponent("part-\(id)") }

    private func launchLocked(segment id: Int) {
        guard let idx = snapshot.segments.firstIndex(where: { $0.id == id }), let session else { return }
        let seg = snapshot.segments[idx]
        let path = partURL(id).path
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        // Trust on-disk size over bookkeeping (crash/kill safety).
        let onDisk = ((try? FileManager.default.attributesOfItem(atPath: path)[.size]) as? NSNumber)?.int64Value ?? 0
        snapshot.segments[idx].received = min(onDisk, seg.length)
        guard let handle = FileHandle(forWritingAtPath: path) else { return }
        handle.truncateFile(atOffset: UInt64(snapshot.segments[idx].received))
        handle.seekToEndOfFile()
        handles[id] = handle

        var req = URLRequest(url: finalURL)
        applyHeaders(&req)
        if snapshot.supportsRanges {
            req.setValue("bytes=\(seg.start + snapshot.segments[idx].received)-\(seg.end)", forHTTPHeaderField: "Range")
        } else if snapshot.segments[idx].received > 0 {
            // No ranges: restart from scratch.
            handle.truncateFile(atOffset: 0)
            snapshot.segments[idx].received = 0
        }
        snapshot.receivedBytes = snapshot.segments.reduce(0) { $0 + $1.received }
        let task = session.dataTask(with: req)
        taskToSegment[task.taskIdentifier] = id
        task.resume()
    }

    /// When a connection finishes, split the largest remaining range and give half to it.
    private func stealWorkLocked(for finished: Int) -> Bool {
        guard snapshot.supportsRanges, snapshot.state == .downloading else { return false }
        let active = snapshot.segments.filter { !$0.isComplete && $0.id != finished }
        guard let victim = active.max(by: { ($0.length - $0.received) < ($1.length - $1.received) }) else { return false }
        let remaining = victim.length - victim.received
        guard remaining >= 2 * Self.workStealingMinimum else { return false }
        let vIdx = snapshot.segments.firstIndex(where: { $0.id == victim.id })!
        let cut = victim.start + victim.received + remaining / 2
        snapshot.segments[vIdx].end = cut - 1
        let newID = (snapshot.segments.map(\.id).max() ?? 0) + 1
        snapshot.segments.append(SegmentProgress(id: newID, start: cut, end: victim.end, received: 0,
                                                  bytesPerSecond: 0, retries: 0))
        saveStateLocked()
        launchLocked(segment: newID)
        return true
    }

    private func applyHeaders(_ req: inout URLRequest) {
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding") // byte ranges must map to raw bytes
        for (k, v) in request.headers { req.setValue(v, forHTTPHeaderField: k) }
    }

    private func cancelAllTasksLocked() {
        session?.getAllTasksSafe { $0.forEach { $0.cancel() } }
        taskToSegment.removeAll()
    }

    private func closeHandlesLocked() {
        for (_, h) in handles { try? h.synchronizeFile(); h.closeFile() }
        handles.removeAll()
    }

    // MARK: - Completion

    private func finishIfDone() {
        let ready: Bool = lock.locked {
            guard snapshot.state == .downloading else { return false }
            guard snapshot.segments.allSatisfy({ $0.isComplete }), taskToSegment.isEmpty else { return false }
            snapshot.state = .merging
            snapshot.bytesPerSecond = 0
            closeHandlesLocked()
            return true
        }
        guard ready else { return }
        emit(force: true)
        DispatchQueue.global(qos: .userInitiated).async { self.merge() }
    }

    private func merge() {
        let (segments, name, total) = lock.locked { (snapshot.segments.sorted { $0.start < $1.start },
                                                       snapshot.fileName, snapshot.totalBytes) }
        let fm = FileManager.default
        let dest = FileNaming.uniqueURL(for: name, in: request.destinationDirectory)
        do {
            fm.createFile(atPath: dest.path, contents: nil)
            guard let out = FileHandle(forWritingAtPath: dest.path) else { throw CocoaError(.fileWriteUnknown) }
            defer { out.closeFile() }
            var written: Int64 = 0
            for seg in segments {
                guard let input = FileHandle(forReadingAtPath: partURL(seg.id).path) else {
                    throw CocoaError(.fileReadNoSuchFile)
                }
                defer { input.closeFile() }
                var left = seg.received
                while left > 0 {
                    let chunk = input.readData(ofLength: Int(min(left, 4 << 20)))
                    if chunk.isEmpty { break }
                    out.write(chunk)
                    left -= Int64(chunk.count)
                    written += Int64(chunk.count)
                }
            }
            out.synchronizeFile()
            if let total, written != total {
                try? fm.removeItem(at: dest)
                throw DownloadError.sizeMismatch(expected: total, actual: written)
            }
            try? fm.removeItem(at: workDirectory)
            let conts: [CheckedContinuation<URL, Error>] = lock.locked {
                snapshot.state = .completed
                snapshot.destination = dest
                snapshot.fileName = dest.lastPathComponent
                snapshot.receivedBytes = written
                if snapshot.totalBytes == nil { snapshot.totalBytes = written }
                session?.finishTasksAndInvalidate()
                session = nil
                defer { completion.removeAll() }
                return completion
            }
            emit(force: true)
            conts.forEach { $0.resume(returning: dest) }
        } catch {
            fail(error)
        }
    }

    private func fail(_ error: Error) {
        let conts: [CheckedContinuation<URL, Error>] = lock.locked {
            guard snapshot.state != .cancelled, snapshot.state != .failed else { return [] }
            snapshot.state = .failed
            snapshot.errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            snapshot.bytesPerSecond = 0
            cancelAllTasksLocked()
            closeHandlesLocked()
            defer { completion.removeAll() }
            return completion
        }
        emit(force: true)
        conts.forEach { $0.resume(throwing: error) }
    }

    private func emit(force: Bool = false) {
        let now = clock()
        let snap: DownloadSnapshot? = lock.locked {
            guard force || now - lastEmit >= progressInterval else { return nil }
            lastEmit = now
            snapshot.bytesPerSecond = snapshot.state == .downloading ? meter.bytesPerSecond(now: now) : 0
            for i in snapshot.segments.indices {
                let m = segmentMeters[snapshot.segments[i].id]
                snapshot.segments[i].bytesPerSecond = snapshot.segments[i].isComplete ? 0 : (m?.bytesPerSecond(now: now) ?? 0)
            }
            return snapshot
        }
        if let snap { onUpdate?(snap) }
    }
}

// MARK: - URLSessionDataDelegate

extension DownloadTask: URLSessionDataDelegate {
    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                           completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let segID = lock.locked { taskToSegment[dataTask.taskIdentifier] }
        guard let http = response as? HTTPURLResponse, let segID else {
            completionHandler(.cancel)
            return
        }
        if segID == -1 {
            let reuse = handleProbe(response: http, task: dataTask)
            if !reuse {
                // Forget the probe now: its completion callback may arrive late (or never, once cancelled),
                // and finishing must not wait for it.
                lock.locked { if taskToSegment[dataTask.taskIdentifier] == -1 { taskToSegment[dataTask.taskIdentifier] = nil } }
            }
            completionHandler(reuse ? .allow : .cancel)
            if !reuse { finishIfDone() }
            return
        }
        let ok: Bool = lock.locked {
            if snapshot.supportsRanges { return http.statusCode == 206 }
            return (200..<300).contains(http.statusCode)
        }
        if !ok {
            fail(DownloadError.httpStatus(http.statusCode))
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let now = clock()
        var reachedEnd = false
        lock.locked {
            guard snapshot.state == .downloading,
                  let segID = taskToSegment[dataTask.taskIdentifier],
                  let idx = snapshot.segments.firstIndex(where: { $0.id == segID }),
                  let handle = handles[segID] else { return }
            let seg = snapshot.segments[idx]
            let room = snapshot.supportsRanges || snapshot.totalBytes != nil ? seg.length - seg.received : Int64(data.count)
            let take = Int(min(Int64(data.count), max(0, room)))
            if take > 0 {
                handle.write(take == data.count ? data : data.prefix(take))
                snapshot.segments[idx].received += Int64(take)
                snapshot.receivedBytes += Int64(take)
                meter.record(bytes: Int64(take), at: now)
                segmentMeters[segID, default: SpeedMeter()].record(bytes: Int64(take), at: now)
            }
            if snapshot.totalBytes == nil {
                // Unknown length: keep extending the single segment.
                snapshot.segments[idx].end = snapshot.segments[idx].start + snapshot.segments[idx].received + Int64.max / 4
            }
            // Range was shortened by work stealing: stop this connection early.
            reachedEnd = snapshot.segments[idx].isComplete && snapshot.totalBytes != nil
        }
        if reachedEnd { dataTask.cancel() }
        emit()
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        var shouldFinish = false
        var failure: Error?
        lock.locked {
            guard let segID = taskToSegment.removeValue(forKey: task.taskIdentifier) else { return }
            guard segID != -1, snapshot.state == .downloading,
                  let idx = snapshot.segments.firstIndex(where: { $0.id == segID }) else { return }
            if snapshot.totalBytes == nil, error == nil {
                // Stream of unknown size finished cleanly.
                snapshot.segments[idx].end = snapshot.segments[idx].start + max(0, snapshot.segments[idx].received - 1)
                if snapshot.segments[idx].received == 0 { snapshot.segments = [] }
                snapshot.totalBytes = snapshot.receivedBytes
            }
            if snapshot.segments.indices.contains(idx), !snapshot.segments[idx].isComplete {
                // Dropped connection: resume this range where it stopped.
                snapshot.segments[idx].retries += 1
                if snapshot.segments[idx].retries > Self.maxRetriesPerSegment || !snapshot.supportsRanges && error == nil {
                    failure = DownloadError.retriesExhausted(segment: segID,
                                                             underlying: error?.localizedDescription ?? "connection closed early")
                    return
                }
                handles[segID]?.closeFile()
                handles[segID] = nil
                let delay = min(8.0, pow(2.0, Double(snapshot.segments[idx].retries - 1)) * 0.25)
                DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self else { return }
                    self.lock.locked {
                        guard self.snapshot.state == .downloading else { return }
                        self.launchLocked(segment: segID)
                    }
                }
                return
            }
            handles[segID]?.closeFile()
            handles[segID] = nil
            if !stealWorkLocked(for: segID) { shouldFinish = true }
        }
        if let failure { fail(failure); return }
        if shouldFinish { finishIfDone() }
        emit()
    }
}

extension URLSession {
    func getAllTasksSafe(_ body: @escaping ([URLSessionTask]) -> Void) {
        getAllTasks(completionHandler: body)
    }
}

extension NSLock {
    @discardableResult
    func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
