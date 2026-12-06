import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CommonCrypto)
import CommonCrypto
#endif

/// Common surface of `DownloadTask` (files) and `HLSDownload` (streams) for the app's queue.
public protocol DownloadJob: AnyObject, Sendable {
    var id: UUID { get }
    var current: DownloadSnapshot { get }
    var onUpdate: (@Sendable (DownloadSnapshot) -> Void)? { get set }
    func start()
    func pause()
    func cancel()
    @discardableResult func run() async throws -> URL
}

extension DownloadTask: DownloadJob {}

public enum StreamError: LocalizedError, Equatable {
    case notAPlaylist, noVariants, noSegments, drm(String), truncated, decryptionUnavailable

    public var errorDescription: String? {
        switch self {
        case .notAPlaylist: return "Not an HLS playlist"
        case .noVariants: return "No variants in master playlist"
        case .noSegments: return "Playlist has no segments"
        case .drm(let m): return "Encrypted with \(m) (DRM): cannot be downloaded"
        case .truncated: return "Truncated response"
        case .decryptionUnavailable: return "AES-128 decryption is unavailable on this platform"
        }
    }
}

public enum M3U8 {
    public struct Key: Equatable, Sendable { public let uri: URL; public let iv: [UInt8]? }
    public struct Segment: Equatable, Sendable { public let url: URL; public let key: Key?; public let sequence: UInt64 }
    public struct Media: Equatable, Sendable { public let segments: [Segment]; public let initURL: URL? }

    public static func isMaster(_ text: String) -> Bool {
        text.split(whereSeparator: \.isNewline).contains { $0.hasPrefix("#EXT-X-STREAM-INF") }
    }

    /// Highest-bandwidth variant, resolved against `base`.
    public static func bestVariant(_ text: String, base: URL) throws -> URL {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        var best: (bw: Int64, uri: String)?
        for (i, l) in lines.enumerated() where l.hasPrefix("#EXT-X-STREAM-INF") {
            let bw = Int64(attributes(String(l.drop(while: { $0 != ":" }).dropFirst()))["BANDWIDTH"] ?? "") ?? 0
            guard let uri = lines[(i + 1)...].first(where: { !$0.isEmpty && !$0.hasPrefix("#") }) else { continue }
            if best == nil || bw > best!.bw { best = (bw, uri) }
        }
        guard let best, let url = URL(string: best.uri, relativeTo: base)?.absoluteURL else { throw StreamError.noVariants }
        return url
    }

    public static func media(_ text: String, base: URL) throws -> Media {
        guard text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U") else { throw StreamError.notAPlaylist }
        var seq: UInt64 = 0
        var key: Key?
        var initURL: URL?
        var out: [Segment] = []
        var pending = false
        for raw in text.split(whereSeparator: \.isNewline) {
            let l = raw.trimmingCharacters(in: .whitespaces)
            let value = String(l.drop(while: { $0 != ":" }).dropFirst())
            if l.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                seq = UInt64(value.trimmingCharacters(in: .whitespaces)) ?? 0
            } else if l.hasPrefix("#EXT-X-KEY:") {
                let a = attributes(value)
                let method = a["METHOD"] ?? "NONE"
                if method == "NONE" { key = nil; continue }
                guard method == "AES-128" else { throw StreamError.drm(method) }
                guard let u = a["URI"].flatMap({ URL(string: $0, relativeTo: base)?.absoluteURL }) else { throw StreamError.notAPlaylist }
                key = Key(uri: u, iv: a["IV"].map(hex))
            } else if l.hasPrefix("#EXT-X-MAP:") {
                initURL = attributes(value)["URI"].flatMap { URL(string: $0, relativeTo: base)?.absoluteURL }
            } else if l.hasPrefix("#EXTINF") {
                pending = true
            } else if !l.isEmpty, !l.hasPrefix("#"), pending, let u = URL(string: l, relativeTo: base)?.absoluteURL {
                out.append(Segment(url: u, key: key, sequence: seq))
                seq += 1
                pending = false
            }
        }
        guard !out.isEmpty else { throw StreamError.noSegments }
        return Media(segments: out, initURL: initURL)
    }

    public static func attributes(_ s: String) -> [String: String] {
        var result: [String: String] = [:]
        var i = s.startIndex
        while i < s.endIndex {
            guard let eq = s[i...].firstIndex(of: "=") else { break }
            let name = s[i..<eq].trimmingCharacters(in: CharacterSet(charactersIn: ", "))
            var j = s.index(after: eq)
            var value: Substring
            if j < s.endIndex, s[j] == "\"" {
                let start = s.index(after: j)
                let close = s[start...].firstIndex(of: "\"") ?? s.endIndex
                value = s[start..<close]
                j = close < s.endIndex ? s.index(after: close) : close
            } else {
                let comma = s[j...].firstIndex(of: ",") ?? s.endIndex
                value = s[j..<comma]
                j = comma
            }
            result[name] = String(value)
            i = j < s.endIndex ? s.index(after: j) : j
        }
        return result
    }

    static func hex(_ s: String) -> [UInt8] {
        var h = s.hasPrefix("0x") || s.hasPrefix("0X") ? String(s.dropFirst(2)) : s
        h = String(repeating: "0", count: max(0, 32 - h.count)) + h
        let chars = Array(h.suffix(32))
        return (0..<16).map { UInt8(String(chars[$0 * 2...$0 * 2 + 1]), radix: 16) ?? 0 }
    }

    /// IV for a segment without an explicit IV: its media sequence number, big-endian, 16 bytes.
    public static func sequenceIV(_ seq: UInt64) -> [UInt8] {
        (0..<16).map { i in i < 8 ? 0 : UInt8(truncatingIfNeeded: seq >> (8 * UInt64(15 - i))) }
    }

    public static func decryptAES128(_ data: Data, key: Data, iv: [UInt8]) throws -> Data {
        #if canImport(CommonCrypto)
        var out = Data(count: data.count + kCCBlockSizeAES128)
        var moved = 0
        let outCount = out.count
        let status = out.withUnsafeMutableBytes { o in
            data.withUnsafeBytes { d in
                key.withUnsafeBytes { k in
                    iv.withUnsafeBytes { v in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                k.baseAddress, key.count, v.baseAddress, d.baseAddress, data.count,
                                o.baseAddress, outCount, &moved)
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw StreamError.truncated }
        out.count = moved
        return out
        #else
        throw StreamError.decryptionUnavailable
        #endif
    }
}

/// HLS (`.m3u8`) download: picks the best variant, fetches segments in parallel, then joins them
/// (decrypting AES-128 when needed) into one `.ts` (or `.mp4` for fMP4). Each segment is written
/// to a temp file and renamed only when complete, so resume never reuses a partial segment.
public final class HLSDownload: @unchecked Sendable, DownloadJob {
    public let id: UUID
    public var onUpdate: (@Sendable (DownloadSnapshot) -> Void)?
    private let url: URL
    private let directory: URL
    private let suggestedName: String?
    private let headers: [String: String]
    private let threads: Int
    private let session: URLSession
    private let workDirectory: URL
    private let progressInterval: TimeInterval

    private let lock = NSLock()
    private var snapshot: DownloadSnapshot
    private var meter = SpeedMeter()
    private var worker: Task<Void, Never>?
    private var stopReason: DownloadState?
    private var completion: [CheckedContinuation<URL, Error>] = []
    private var lastEmit: TimeInterval = 0

    public init(id: UUID = UUID(), url: URL, directory: URL, suggestedName: String? = nil,
                headers: [String: String] = [:], threads: Int = 16,
                configuration: URLSessionConfiguration = DownloadTask.defaultConfiguration(),
                progressInterval: TimeInterval = 0.2) {
        self.id = id
        self.url = url
        self.directory = directory
        self.suggestedName = suggestedName
        self.headers = headers
        self.threads = min(max(1, threads), SegmentPlanner.maxConnections)
        self.session = URLSession(configuration: configuration)
        self.progressInterval = progressInterval
        self.workDirectory = directory.appendingPathComponent(".reydl-parts/\(id.uuidString)", isDirectory: true)
        self.snapshot = DownloadSnapshot(id: id, url: url, fileName: suggestedName ?? "video.ts", state: .queued,
                                         totalBytes: nil, receivedBytes: 0, bytesPerSecond: 0, segments: [],
                                         supportsRanges: true, destination: nil, errorMessage: nil)
    }

    public var current: DownloadSnapshot { lock.locked { snapshot } }

    @discardableResult
    public func run() async throws -> URL {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<URL, Error>) in
            lock.locked { completion.append(c) }
            start()
        }
    }

    public func start() {
        let go: Bool = lock.locked {
            guard worker == nil, ![.completed, .cancelled].contains(snapshot.state) else { return false }
            stopReason = nil
            snapshot.state = .probing
            snapshot.errorMessage = nil
            worker = Task { [weak self] in await self?.work() }
            return true
        }
        if go { emit(force: true) }
    }

    public func pause() { halt(.paused) }

    public func cancel() {
        halt(.cancelled)
        let conts: [CheckedContinuation<URL, Error>] = lock.locked {
            snapshot.state = .cancelled
            snapshot.bytesPerSecond = 0
            defer { completion.removeAll() }
            return completion
        }
        try? FileManager.default.removeItem(at: workDirectory)
        emit(force: true)
        conts.forEach { $0.resume(throwing: CancellationError()) }
    }

    private func halt(_ reason: DownloadState) {
        let w: Task<Void, Never>? = lock.locked {
            guard worker != nil else { return nil }
            stopReason = reason
            return worker
        }
        w?.cancel()
    }

    private func set(_ s: DownloadState) {
        lock.locked { snapshot.state = s; if s != .downloading { snapshot.bytesPerSecond = 0 } }
        emit(force: true)
    }

    private func emit(force: Bool) {
        let now = Date().timeIntervalSince1970
        let snap: DownloadSnapshot? = lock.locked {
            if !force && now - lastEmit < progressInterval { return nil }
            lastEmit = now
            if snapshot.state == .downloading { snapshot.bytesPerSecond = meter.bytesPerSecond(now: now) }
            return snapshot
        }
        if let snap { onUpdate?(snap) }
    }

    private func fetch(_ target: URL) async throws -> Data {
        var req = URLRequest(url: target)
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let (data, response) = try await load(req)
        if let http = response as? HTTPURLResponse {
            guard (200...299).contains(http.statusCode) else { throw DownloadError.httpStatus(http.statusCode) }
            if let len = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init), len != Int64(data.count) {
                throw StreamError.truncated
            }
        }
        return data
    }

    /// Completion-handler task wrapped for async use: cancels the HTTP request when the Swift task
    /// is cancelled, and behaves the same on Apple platforms and Linux.
    private func load(_ req: URLRequest) async throws -> (Data, URLResponse) {
        let box = TaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<(Data, URLResponse), Error>) in
                let t = session.dataTask(with: req) { data, response, error in
                    if let error { c.resume(throwing: error) }
                    else if let data, let response { c.resume(returning: (data, response)) }
                    else { c.resume(throwing: URLError(.badServerResponse)) }
                }
                box.set(t)
                t.resume()
            }
        } onCancel: { box.cancel() }
    }

    private func segmentFile(_ i: Int) -> URL { workDirectory.appendingPathComponent("seg-\(i)") }

    private func fetchSegment(_ i: Int, _ target: URL) async throws {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            do {
                let data = try await fetch(target)
                let tmp = workDirectory.appendingPathComponent("seg-\(i).tmp")
                try data.write(to: tmp)
                if let h = try? FileHandle(forWritingTo: tmp) { try? h.synchronize(); try? h.close() }
                try? FileManager.default.removeItem(at: segmentFile(i))
                try FileManager.default.moveItem(at: tmp, to: segmentFile(i))
                let now = Date().timeIntervalSince1970
                lock.locked {
                    snapshot.receivedBytes += Int64(data.count)
                    doneCount += 1
                    meter.record(bytes: Int64(data.count), at: now)
                    if doneCount > 0 { snapshot.totalBytes = snapshot.receivedBytes / Int64(doneCount) * Int64(segmentCount) }
                }
                emit(force: false)
                return
            } catch {
                if Task.isCancelled { throw CancellationError() }
                if case DownloadError.httpStatus(let c) = error, (400...499).contains(c), c != 408, c != 429 { throw error }
                attempt += 1
                if attempt > DownloadTask.maxRetriesPerSegment { throw error }
                try await Task.sleep(nanoseconds: UInt64(min(8.0, 0.25 * pow(2, Double(attempt - 1))) * 1e9))
            }
        }
    }

    private var doneCount = 0
    private var segmentCount = 0

    private func work() async {
        do {
            let dest = try await download()
            let conts: [CheckedContinuation<URL, Error>] = lock.locked {
                worker = nil
                snapshot.state = .completed
                snapshot.destination = dest
                snapshot.fileName = dest.lastPathComponent
                snapshot.totalBytes = snapshot.receivedBytes
                defer { completion.removeAll() }
                return completion
            }
            emit(force: true)
            conts.forEach { $0.resume(returning: dest) }
        } catch {
            let (reason, conts): (DownloadState?, [CheckedContinuation<URL, Error>]) = lock.locked {
                worker = nil
                let r = stopReason
                if r == .paused { snapshot.state = .paused; snapshot.bytesPerSecond = 0; return (r, []) }
                if r == .cancelled { return (r, []) }
                snapshot.state = .failed
                snapshot.bytesPerSecond = 0
                snapshot.errorMessage = error.localizedDescription
                defer { completion.removeAll() }
                return (r, completion)
            }
            // In-flight segment writes may land after cancel() cleaned up; clean again now that all stopped.
            if reason == .cancelled { try? FileManager.default.removeItem(at: workDirectory) }
            if reason != .cancelled { emit(force: true) }
            conts.forEach { $0.resume(throwing: error) }
        }
    }

    private func download() async throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        var playlistURL = url
        var text = String(decoding: try await fetch(playlistURL), as: UTF8.self)
        if M3U8.isMaster(text) {
            playlistURL = try M3U8.bestVariant(text, base: playlistURL)
            text = String(decoding: try await fetch(playlistURL), as: UTF8.self)
        }
        let media = try M3U8.media(text, base: playlistURL)
        let ext = media.initURL != nil || media.segments[0].url.pathExtension.lowercased() == "m4s" ? "mp4" : "ts"
        var name = suggestedName.flatMap(FileNaming.sanitize)
            ?? (url.deletingPathExtension().lastPathComponent.isEmpty ? "video" : url.deletingPathExtension().lastPathComponent)
        if (name as NSString).pathExtension.isEmpty { name += ".\(ext)" }

        var pending: [Int] = []
        var have: Int64 = 0
        var done = 0
        for i in media.segments.indices {
            if let size = (try? fm.attributesOfItem(atPath: segmentFile(i).path))?[.size] as? NSNumber {
                have += size.int64Value; done += 1
            } else { pending.append(i) }
        }
        lock.locked {
            segmentCount = media.segments.count
            doneCount = done
            snapshot.fileName = name
            snapshot.receivedBytes = have
            snapshot.totalBytes = done > 0 ? have / Int64(done) * Int64(segmentCount) : nil
            snapshot.state = .downloading
        }
        emit(force: true)

        try await withThrowingTaskGroup(of: Void.self) { group in
            var next = 0
            for _ in 0..<min(threads, pending.count) {
                let i = pending[next]; next += 1
                group.addTask { try await self.fetchSegment(i, media.segments[i].url) }
            }
            while try await group.next() != nil {
                if next < pending.count {
                    let i = pending[next]; next += 1
                    group.addTask { try await self.fetchSegment(i, media.segments[i].url) }
                }
            }
        }
        try Task.checkCancellation()

        set(.merging)
        let dest = FileNaming.uniqueURL(for: name, in: directory)
        fm.createFile(atPath: dest.path, contents: nil)
        guard let out = FileHandle(forWritingAtPath: dest.path) else { throw CocoaError(.fileWriteUnknown) }
        do {
            if let initURL = media.initURL { out.write(try await fetch(initURL)) }
            var keys: [URL: Data] = [:]
            for (i, seg) in media.segments.enumerated() {
                try Task.checkCancellation()
                let data = try Data(contentsOf: segmentFile(i))
                if let k = seg.key {
                    if keys[k.uri] == nil { keys[k.uri] = try await fetch(k.uri) }
                    out.write(try M3U8.decryptAES128(data, key: keys[k.uri]!, iv: k.iv ?? M3U8.sequenceIV(seg.sequence)))
                } else {
                    out.write(data)
                }
            }
            try out.synchronize()
            try out.close()
        } catch {
            try? out.close()
            try? fm.removeItem(at: dest)
            throw error
        }
        try? fm.removeItem(at: workDirectory)
        return dest
    }
}

private final class TaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionTask?
    private var cancelled = false
    func set(_ t: URLSessionTask) { let c: Bool = lock.locked { task = t; return cancelled }; if c { t.cancel() } }
    func cancel() { let t: URLSessionTask? = lock.locked { cancelled = true; return task }; t?.cancel() }
}
