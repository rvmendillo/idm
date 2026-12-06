import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import ReyDLCore

final class SegmentPlannerTests: XCTestCase {
    func testCoversWholeFileWithoutGapsOrOverlap() {
        for total: Int64 in [1, 2, 255, 1_000_000, 10_000_019, 4_294_967_311] {
            for n in [1, 2, 7, 16, 32, 64] {
                let plan = SegmentPlanner.plan(totalBytes: total, connections: n)
                XCTAssertEqual(plan.first?.start, 0)
                XCTAssertEqual(plan.last?.end, total - 1)
                XCTAssertEqual(plan.reduce(0) { $0 + $1.length }, total)
                for (a, b) in zip(plan, plan.dropFirst()) { XCTAssertEqual(a.end + 1, b.start) }
                XCTAssertLessThanOrEqual(plan.count, SegmentPlanner.maxConnections)
            }
        }
    }

    func testSmallFilesUseFewerConnections() {
        XCTAssertEqual(SegmentPlanner.plan(totalBytes: 100, connections: 32).count, 1)
        XCTAssertEqual(SegmentPlanner.plan(totalBytes: 1024 * 1024, connections: 32).count, 4)
        XCTAssertEqual(SegmentPlanner.plan(totalBytes: 1 << 30, connections: 32).count, 32)
        XCTAssertEqual(SegmentPlanner.plan(totalBytes: 1 << 30, connections: 64).count, 64)
        XCTAssertEqual(SegmentPlanner.plan(totalBytes: 1 << 30, connections: 500).count, 64, "hard cap")
    }

    func testAutoUsesOnlyConnectionsAsNeeded() {
        let auto = SegmentPlanner.autoMinimumSegmentSize
        XCTAssertEqual(SegmentPlanner.plan(totalBytes: 500_000, connections: 64, minimumSegmentSize: auto).count, 1)
        XCTAssertEqual(SegmentPlanner.plan(totalBytes: 10 << 20, connections: 64, minimumSegmentSize: auto).count, 10)
        XCTAssertEqual(SegmentPlanner.plan(totalBytes: 64 << 20, connections: 64, minimumSegmentSize: auto).count, 64)
        XCTAssertEqual(SegmentPlanner.plan(totalBytes: 4 << 30, connections: 64, minimumSegmentSize: auto).count, 64)
        XCTAssertTrue(SegmentPlanner.plan(totalBytes: 0, connections: 8).isEmpty)
    }

    func testRangeHeader() {
        XCTAssertEqual(ByteRange(start: 10, end: 19).headerValue, "bytes=10-19")
    }
}

final class NamingTests: XCTestCase {
    func testContentDisposition() {
        XCTAssertEqual(FileNaming.filename(fromContentDisposition: "attachment; filename=\"report.pdf\""), "report.pdf")
        XCTAssertEqual(FileNaming.filename(fromContentDisposition: "attachment; filename*=UTF-8''r%C3%A9sum%C3%A9.pdf; filename=\"x.pdf\""), "résumé.pdf")
        XCTAssertEqual(FileNaming.filename(fromContentDisposition: "attachment; filename=\"../../etc/passwd\""), "_.._etc_passwd")
        XCTAssertNil(FileNaming.filename(fromContentDisposition: "inline"))
    }

    func testResolveFallbacks() {
        let u = URL(string: "https://ex.com/files/movie%20one.mp4?x=1")!
        XCTAssertEqual(FileNaming.resolve(suggested: nil, contentDisposition: nil, url: u, mimeType: nil), "movie one.mp4")
        XCTAssertEqual(FileNaming.resolve(suggested: "a.zip", contentDisposition: "filename=b.zip", url: u, mimeType: nil), "a.zip")
        let bare = URL(string: "https://ex.com/")!
        XCTAssertEqual(FileNaming.resolve(suggested: nil, contentDisposition: nil, url: bare, mimeType: "application/pdf"), "ex.com.pdf")
        let noExt = URL(string: "https://ex.com/get")!
        XCTAssertEqual(FileNaming.resolve(suggested: nil, contentDisposition: nil, url: noExt, mimeType: "video/mp4"), "get.mp4")
    }

    func testUniqueURL() throws {
        let dir = tempDir()
        FileManager.default.createFile(atPath: dir.appendingPathComponent("a.txt").path, contents: Data())
        FileManager.default.createFile(atPath: dir.appendingPathComponent("a (1).txt").path, contents: Data())
        XCTAssertEqual(FileNaming.uniqueURL(for: "a.txt", in: dir).lastPathComponent, "a (2).txt")
        XCTAssertEqual(FileNaming.uniqueURL(for: "b", in: dir).lastPathComponent, "b")
    }
}

final class HandoffTests: XCTestCase {
    func testRoundTrip() {
        let target = URL(string: "https://cdn.example.com/a b/file.zip?token=x&y=1#frag")!
        let link = HandoffLink.make(url: target, name: "file.zip", referer: "https://example.com/page", source: "safari")
        let parsed = HandoffLink(link)
        XCTAssertEqual(parsed?.url, target)
        XCTAssertEqual(parsed?.name, "file.zip")
        XCTAssertEqual(parsed?.requestHeaders["Referer"], "https://example.com/page")
    }

    func testRejectsNonHTTP() {
        XCTAssertNil(HandoffLink(URL(string: "reydl://add?url=javascript%3Aalert(1)")!))
        XCTAssertNil(HandoffLink(URL(string: "reydl://add?url=file%3A%2F%2F%2Fetc%2Fpasswd")!))
        XCTAssertNil(HandoffLink(URL(string: "reydl://other?url=https%3A%2F%2Fa.com")!))
        XCTAssertNil(HandoffLink(URL(string: "https://add?url=https%3A%2F%2Fa.com")!))
        XCTAssertNil(HandoffLink(URL(string: "reydl://add")!))
    }
}

final class SpeedMeterTests: XCTestCase {
    func testWindow() {
        var m = SpeedMeter(window: 2)
        m.record(bytes: 1000, at: 0)
        m.record(bytes: 1000, at: 1)
        XCTAssertEqual(m.bytesPerSecond(now: 1), 2000, accuracy: 0.1)
        XCTAssertEqual(m.bytesPerSecond(now: 10), 0)
        XCTAssertEqual(ByteFormat.string(1536), "1.5 KB")
        XCTAssertEqual(ByteFormat.speed(2 * 1024 * 1024), "2.0 MB/s")
    }
}

final class DownloadEngineTests: XCTestCase {
    let server = TestServer.shared

    private func makeTask(_ path: String, connections: Int = 32, name: String? = nil, dir: URL = tempDir()) -> DownloadTask {
        let req = DownloadRequest(url: server.url(path), suggestedFileName: name,
                                  connections: connections, destinationDirectory: dir)
        return DownloadTask(request: req, configuration: testConfiguration(), progressInterval: 0.01)
    }

    private func download(_ path: String, connections: Int = 32, name: String? = nil, dir: URL = tempDir(),
                          onUpdate: (@Sendable (DownloadSnapshot) -> Void)? = nil) async throws -> (URL, DownloadTask) {
        let task = makeTask(path, connections: connections, name: name, dir: dir)
        task.onUpdate = onUpdate
        let url = try await task.run()
        return (url, task)
    }

    func testMultiConnectionDownloadIsByteExact() async throws {
        let data = randomData(9_000_017)
        server.put("big.bin", data)
        _ = server.maxConcurrent()
        let seen = SnapshotLog()
        let (url, task) = try await download("/big.bin?delay=5", connections: 64, onUpdate: { seen.add($0) })
        XCTAssertEqual(try Data(contentsOf: url), data)
        XCTAssertEqual(url.lastPathComponent, "big.bin")
        XCTAssertEqual(task.current.state, .completed)
        XCTAssertGreaterThanOrEqual(task.current.segments.count, 32)
        XCTAssertGreaterThanOrEqual(server.maxConcurrent(), 16, "expected many parallel connections")
        XCTAssertTrue(seen.states.contains(.merging), "parts must be joined after all connections finish")
        XCTAssertTrue(seen.sawPerSegmentProgress)
        XCTAssertTrue(seen.sawSpeed)
        let parts = url.deletingLastPathComponent().appendingPathComponent(".reydl-parts/\(task.id.uuidString)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: parts.path))
    }

    func testResumesDroppedConnections() async throws {
        let data = randomData(3_000_000, seed: 7)
        server.put("flaky.bin", data)
        let (url, task) = try await download("/flaky.bin?drop=100000&dropcount=5", connections: 4)
        XCTAssertEqual(try Data(contentsOf: url), data)
        XCTAssertGreaterThan(task.current.segments.map(\.retries).reduce(0, +), 0)
    }

    func testServerWithoutRangesFallsBackToSingleStream() async throws {
        let data = randomData(700_000, seed: 3)
        server.put("norange.bin", data)
        let (url, task) = try await download("/norange.bin?norange=1")
        XCTAssertEqual(try Data(contentsOf: url), data)
        XCTAssertEqual(task.current.segments.count, 1)
        XCTAssertFalse(task.current.supportsRanges)
    }

    func testUnknownLength() async throws {
        let data = randomData(300_000, seed: 9)
        server.put("stream.bin", data)
        let (url, task) = try await download("/stream.bin?nolength=1", name: "s.bin")
        XCTAssertEqual(try Data(contentsOf: url), data)
        XCTAssertEqual(url.lastPathComponent, "s.bin")
        XCTAssertEqual(task.current.totalBytes, 300_000)
    }

    func testContentDispositionAndCollision() async throws {
        let dir = tempDir()
        FileManager.default.createFile(atPath: dir.appendingPathComponent("named.zip").path, contents: Data([1]))
        server.put("dl", randomData(1000))
        let (url, _) = try await download("/dl?cd=named.zip", dir: dir)
        XCTAssertEqual(url.lastPathComponent, "named (1).zip")
    }

    func testEmptyFile() async throws {
        server.put("empty.txt", Data())
        let (url, _) = try await download("/empty.txt?norange=1")
        XCTAssertEqual(try Data(contentsOf: url).count, 0)
    }

    func testHTTPErrorFails() async {
        do {
            _ = try await download("/x?status=410")
            XCTFail("expected failure")
        } catch {
            XCTAssertEqual(error as? DownloadError, .httpStatus(410))
        }
    }

    func testMissingFileFails() async {
        do {
            _ = try await download("/does-not-exist")
            XCTFail("expected failure")
        } catch {
            XCTAssertEqual(error as? DownloadError, .httpStatus(404))
        }
    }

    func testRejectsNonHTTPScheme() async {
        let req = DownloadRequest(url: URL(string: "ftp://x/y")!, destinationDirectory: tempDir())
        do {
            _ = try await DownloadTask(request: req, configuration: testConfiguration()).run()
            XCTFail("expected failure")
        } catch {
            XCTAssertEqual(error as? DownloadError, .unsupportedScheme("ftp"))
        }
    }

    func testPauseAndResume() async throws {
        let data = randomData(6_000_000, seed: 11)
        server.put("pause.bin", data)
        let task = makeTask("/pause.bin?delay=10", connections: 8)
        let progressed = expectation(description: "progress")
        progressed.assertForOverFulfill = false
        task.onUpdate = { s in if s.receivedBytes > 500_000 { progressed.fulfill() } }
        let running = Task { try await task.run() }
        await fulfillment(of: [progressed], timeout: 30)
        task.pause()
        XCTAssertEqual(task.current.state, .paused)
        let before = task.current.receivedBytes
        XCTAssertGreaterThan(before, 0)
        XCTAssertLessThan(before, Int64(data.count))
        try await Task.sleep(nanoseconds: 300_000_000)
        task.onUpdate = nil
        task.start()
        let url = try await running.value
        XCTAssertEqual(try Data(contentsOf: url), data)
    }

    func testResumeAfterRelaunchReusesPartFiles() async throws {
        let data = randomData(6_000_000, seed: 13)
        server.put("relaunch.bin", data)
        let dir = tempDir()
        let id = UUID()
        let req = DownloadRequest(url: server.url("/relaunch.bin?delay=10"), connections: 6, destinationDirectory: dir)
        let first = DownloadTask(id: id, request: req, configuration: testConfiguration(), progressInterval: 0.01)
        let progressed = expectation(description: "progress")
        progressed.assertForOverFulfill = false
        first.onUpdate = { s in if s.receivedBytes > 1_500_000 { progressed.fulfill() } }
        let running = Task { try? await first.run() }
        await fulfillment(of: [progressed], timeout: 30)
        first.pause()
        first.onUpdate = nil
        _ = running // simulated app kill: the old task object is abandoned

        // "Relaunch": new task object, same id, different connection count. Must reuse the old layout.
        let req2 = DownloadRequest(url: server.url("/relaunch.bin?delay=10"), connections: 32, destinationDirectory: dir)
        let second = DownloadTask(id: id, request: req2, configuration: testConfiguration(), progressInterval: 0.01)
        let resumedFrom = SnapshotLog()
        second.onUpdate = { resumedFrom.add($0) }
        let url = try await second.run()
        XCTAssertEqual(try Data(contentsOf: url), data)
        XCTAssertGreaterThan(resumedFrom.firstDownloadingBytes ?? 0, 1_000_000, "should resume, not restart")
    }

    func testCancelRemovesParts() async throws {
        server.put("c.bin", randomData(5_000_000))
        let dir = tempDir()
        let task = makeTask("/c.bin?delay=10", dir: dir)
        let started = expectation(description: "started")
        started.assertForOverFulfill = false
        task.onUpdate = { s in if s.receivedBytes > 0 { started.fulfill() } }
        let running = Task { try await task.run() }
        await fulfillment(of: [started], timeout: 30)
        task.cancel()
        do { _ = try await running.value; XCTFail("expected cancel") } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent(".reydl-parts/\(task.id)").path))
        XCTAssertEqual(task.current.state, .cancelled)
    }

    func testWorkStealingKeepsAllConnectionsBusy() async throws {
        // One of two connections drops and backs off; the other finishes first and must take over half of what is left.
        let data = randomData(8_000_000, seed: 5)
        server.put("steal.bin", data)
        let (url, task) = try await download("/steal.bin?delay=2&drop=300000&dropcount=1", connections: 2)
        XCTAssertEqual(try Data(contentsOf: url), data)
        XCTAssertGreaterThan(task.current.segments.count, 2, "finished connections should have stolen work")
    }
}

final class SnapshotLog: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var states: [DownloadState] = []
    private(set) var sawPerSegmentProgress = false
    private(set) var sawSpeed = false
    private(set) var firstDownloadingBytes: Int64?
    func add(_ s: DownloadSnapshot) {
        lock.lock(); defer { lock.unlock() }
        if s.state == .downloading, firstDownloadingBytes == nil, !s.segments.isEmpty { firstDownloadingBytes = s.receivedBytes }
        states.append(s.state)
        if s.bytesPerSecond > 0 && s.segments.contains(where: { $0.bytesPerSecond > 0 }) { sawSpeed = true }
        if s.segments.count > 1 && s.segments.contains(where: { $0.received > 0 && !$0.isComplete }) {
            sawPerSegmentProgress = true
        }
    }
}

final class OrganizerTests: XCTestCase {
    func testPlanAndApply() throws {
        let dir = tempDir()
        for n in ["a.mp4", "b.pdf", "c.zip", "d.unknown", "e.ipa", "f.MP3"] {
            FileManager.default.createFile(atPath: dir.appendingPathComponent(n).path, contents: Data(n.utf8))
        }
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("Videos"), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dir.appendingPathComponent("Videos/a.mp4").path, contents: Data())
        let org = FileOrganizer(root: dir)
        let plan = try org.plan()
        XCTAssertEqual(plan.count, 6)
        // Planning must not move anything.
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("a.mp4").path))
        let done = org.apply(plan)
        XCTAssertEqual(done.count, 6)
        let fm = FileManager.default
        XCTAssertTrue(fm.fileExists(atPath: dir.appendingPathComponent("Videos/a (1).mp4").path))
        XCTAssertTrue(fm.fileExists(atPath: dir.appendingPathComponent("Documents/b.pdf").path))
        XCTAssertTrue(fm.fileExists(atPath: dir.appendingPathComponent("Archives/c.zip").path))
        XCTAssertTrue(fm.fileExists(atPath: dir.appendingPathComponent("Other/d.unknown").path))
        XCTAssertTrue(fm.fileExists(atPath: dir.appendingPathComponent("Apps/e.ipa").path))
        XCTAssertTrue(fm.fileExists(atPath: dir.appendingPathComponent("Music/f.MP3").path))
    }

    func testCleanerScanDoesNotDeleteAndDeleteIsScoped() throws {
        let dir = tempDir()
        let fm = FileManager.default
        let payload = randomData(5000)
        fm.createFile(atPath: dir.appendingPathComponent("one.bin").path, contents: payload)
        fm.createFile(atPath: dir.appendingPathComponent("two.bin").path, contents: payload)
        fm.createFile(atPath: dir.appendingPathComponent("unique.bin").path, contents: randomData(5000, seed: 1))
        try fm.createDirectory(at: dir.appendingPathComponent("Empty"), withIntermediateDirectories: true)
        try fm.createDirectory(at: dir.appendingPathComponent(".reydl-parts/\(UUID())"), withIntermediateDirectories: true)

        let cleaner = StorageCleaner(root: dir)
        let found = cleaner.scan()
        XCTAssertEqual(found.filter { $0.reason == .duplicate }.map(\.url.lastPathComponent), ["two.bin"])
        XCTAssertEqual(found.filter { $0.reason == .emptyFolder }.count, 1)
        XCTAssertEqual(found.filter { $0.reason == .leftoverParts }.count, 1)
        XCTAssertTrue(fm.fileExists(atPath: dir.appendingPathComponent("two.bin").path), "scan must not delete")

        let outside = CleanupCandidate(url: URL(fileURLWithPath: "/tmp/should-not-delete"), bytes: 0, reason: .stale)
        fm.createFile(atPath: outside.url.path, contents: Data())
        let freed = cleaner.delete(found + [outside])
        XCTAssertEqual(freed, 5000)
        XCTAssertFalse(fm.fileExists(atPath: dir.appendingPathComponent("two.bin").path))
        XCTAssertTrue(fm.fileExists(atPath: dir.appendingPathComponent("one.bin").path))
        XCTAssertTrue(fm.fileExists(atPath: outside.url.path), "must never delete outside root")
        try? fm.removeItem(at: outside.url)
    }
}

