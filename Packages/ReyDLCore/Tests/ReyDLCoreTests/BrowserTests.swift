import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import ReyDLCore

final class SnifferTests: XCTestCase {
    func testKinds() {
        func k(_ s: String, _ mime: String? = nil) -> MediaKind? { Sniffer.kind(of: URL(string: s)!, mime: mime) }
        XCTAssertEqual(k("https://a.com/v/clip.MP4?x=1"), .video)
        XCTAssertEqual(k("https://a.com/master.m3u8"), .hls)
        XCTAssertEqual(k("https://a.com/stream", "application/vnd.apple.mpegurl"), .hls)
        XCTAssertEqual(k("https://a.com/x", "video/mp4; codecs=avc1"), .video)
        XCTAssertNil(k("https://a.com/seg.ts", "video/mp2t"))
        XCTAssertEqual(k("https://r1.googlevideo.com/videoplayback?mime=audio%2Fwebm"), .audio)
        XCTAssertEqual(k("https://a.com/doc.pdf"), .document)
        XCTAssertEqual(k("https://a.com/app.ipa"), .app)
        XCTAssertNil(k("https://a.com/index.html"))
        XCTAssertNil(k("blob:https://a.com/123"))
        XCTAssertNil(k("data:video/mp4;base64,AAAA"))
    }

    func testCanonicalDropsVolatileParams() {
        let a = Sniffer.canonical(URL(string: "https://a.com/v.mp4?id=7&range=0-100&rn=3#t")!)
        XCTAssertEqual(a.absoluteString, "https://a.com/v.mp4?id=7")
        XCTAssertEqual(Sniffer.canonical(URL(string: "https://a.com/v.mp4?range=1")!).absoluteString, "https://a.com/v.mp4")
    }

    func testGrabListDedupesAndHidesStreamPieces() {
        let g = GrabList()
        XCTAssertTrue(g.offer(URL(string: "https://a.com/v.mp4?range=0-1")!))
        XCTAssertFalse(g.offer(URL(string: "https://a.com/v.mp4?range=2-3")!))
        XCTAssertTrue(g.offer(URL(string: "https://a.com/p.m3u8")!))
        XCTAssertFalse(g.offer(URL(string: "https://a.com/seg1.ts")!))
        XCTAssertFalse(g.offer(URL(string: "https://a.com/icon.png")!, sizeHint: 900))
        XCTAssertTrue(g.offer(URL(string: "https://a.com/photo.jpg")!, sizeHint: 900_000))
        XCTAssertFalse(g.offer(URL(string: "https://a.com/page")!))
        XCTAssertEqual(g.all.map(\.kind), [.video, .hls, .image])
        XCTAssertEqual(g.all.first?.name, "v.mp4")
        g.clear()
        XCTAssertEqual(g.count, 0)
    }
}

final class M3U8Tests: XCTestCase {
    let base = URL(string: "https://cdn.example.com/a/master.m3u8")!

    func testBestVariant() throws {
        let text = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360,CODECS="avc1.4d401e,mp4a.40.2"
        low/index.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=1920x1080
        https://other.example.com/hi.m3u8
        #EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=9000000,BANDWIDTH=2000000
        mid.m3u8
        """
        XCTAssertTrue(M3U8.isMaster(text))
        XCTAssertEqual(try M3U8.bestVariant(text, base: base).absoluteString, "https://other.example.com/hi.m3u8")
    }

    func testMediaWithKeysAndSequence() throws {
        let text = """
        #EXTM3U
        #EXT-X-MEDIA-SEQUENCE:10
        #EXT-X-MAP:URI="init.mp4"
        #EXTINF:4,
        s0.m4s
        #EXT-X-KEY:METHOD=AES-128,URI="../k.bin",IV=0x0102
        #EXTINF:4,
        s1.m4s
        #EXT-X-KEY:METHOD=NONE
        #EXTINF:4,
        /abs/s2.m4s
        #EXT-X-ENDLIST
        """
        let m = try M3U8.media(text, base: base)
        XCTAssertEqual(m.initURL?.absoluteString, "https://cdn.example.com/a/init.mp4")
        XCTAssertEqual(m.segments.map(\.sequence), [10, 11, 12])
        XCTAssertNil(m.segments[0].key)
        XCTAssertEqual(m.segments[1].key?.uri.absoluteString, "https://cdn.example.com/k.bin")
        XCTAssertEqual(m.segments[1].key?.iv, [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 2])
        XCTAssertNil(m.segments[2].key)
        XCTAssertEqual(m.segments[2].url.absoluteString, "https://cdn.example.com/abs/s2.m4s")
    }

    func testRejectsDRMAndGarbage() {
        XCTAssertThrowsError(try M3U8.media("#EXTM3U\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"skd://x\"\n#EXTINF:4,\na.ts", base: base)) {
            XCTAssertEqual($0 as? StreamError, .drm("SAMPLE-AES"))
        }
        XCTAssertThrowsError(try M3U8.media("<html>", base: base))
        XCTAssertThrowsError(try M3U8.media("#EXTM3U\n#EXT-X-ENDLIST", base: base))
    }

    func testSequenceIV() {
        XCTAssertEqual(M3U8.sequenceIV(0x0102), [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 2])
    }
}

final class HLSDownloadTests: XCTestCase {
    private func makeStream(_ prefix: String, segments: Int, size: Int) -> Data {
        var whole = Data()
        var playlist = "#EXTM3U\n#EXT-X-TARGETDURATION:4\n"
        for i in 0..<segments {
            let d = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ i &* 7) })
            TestServer.shared.put("\(prefix)-\(i).ts", d)
            whole.append(d)
            playlist += "#EXTINF:4.0,\n\(prefix)-\(i).ts?delay=1\n"
        }
        playlist += "#EXT-X-ENDLIST\n"
        TestServer.shared.put("\(prefix).m3u8", Data(playlist.utf8))
        TestServer.shared.put("\(prefix)-master.m3u8", Data("""
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=100
        nothing.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=900000
        \(prefix).m3u8
        """.utf8))
        return whole
    }

    func testDownloadsBestVariantAndJoinsInOrder() async throws {
        let whole = makeStream("hlsa", segments: 40, size: 70_000)
        let dir = tempDir()
        let job = HLSDownload(url: TestServer.shared.url("/hlsa-master.m3u8"), directory: dir, threads: 8,
                              configuration: testConfiguration())
        let out = try await job.run()
        XCTAssertEqual(out.lastPathComponent, "hlsa-master.ts")
        XCTAssertEqual(try Data(contentsOf: out), whole)
        XCTAssertEqual(job.current.state, .completed)
        XCTAssertEqual(job.current.receivedBytes, Int64(whole.count))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent(".reydl-parts").appendingPathComponent(job.id.uuidString).path))
    }

    func testPauseResumeKeepsFinishedSegments() async throws {
        let whole = makeStream("hlsb", segments: 60, size: 50_000)
        let dir = tempDir()
        let job = HLSDownload(url: TestServer.shared.url("/hlsb.m3u8"), directory: dir, suggestedName: "My Show",
                              threads: 4, configuration: testConfiguration())
        let result = Task { try await job.run() }
        while job.current.receivedBytes < 500_000 { try await Task.sleep(nanoseconds: 20_000_000) }
        job.pause()
        while job.current.state != .paused { try await Task.sleep(nanoseconds: 20_000_000) }
        let parts = dir.appendingPathComponent(".reydl-parts/\(job.id.uuidString)")
        let kept = try FileManager.default.contentsOfDirectory(atPath: parts.path).filter { !$0.hasSuffix(".tmp") }
        XCTAssertGreaterThan(kept.count, 0)
        XCTAssertLessThan(kept.count, 60)
        for f in kept { XCTAssertEqual(try Data(contentsOf: parts.appendingPathComponent(f)).count, 50_000) }
        job.start()
        let out = try await result.value
        XCTAssertEqual(out.lastPathComponent, "My Show.ts")
        XCTAssertEqual(try Data(contentsOf: out), whole)
    }

    func testMissingSegmentFails() async throws {
        TestServer.shared.put("hlsc.m3u8", Data("#EXTM3U\n#EXTINF:4,\nmissing-seg.ts\n#EXT-X-ENDLIST\n".utf8))
        let job = HLSDownload(url: TestServer.shared.url("/hlsc.m3u8"), directory: tempDir(), configuration: testConfiguration())
        do { _ = try await job.run(); XCTFail("should fail") } catch {
            XCTAssertEqual(error as? DownloadError, .httpStatus(404))
        }
        XCTAssertEqual(job.current.state, .failed)
    }

    func testCancelRemovesParts() async throws {
        _ = makeStream("hlsd", segments: 30, size: 50_000)
        let dir = tempDir()
        let job = HLSDownload(url: TestServer.shared.url("/hlsd.m3u8"), directory: dir, threads: 2, configuration: testConfiguration())
        let result = Task { try await job.run() }
        while job.current.receivedBytes == 0 { try await Task.sleep(nanoseconds: 20_000_000) }
        job.cancel()
        do { _ = try await result.value; XCTFail("should be cancelled") } catch { XCTAssertTrue(error is CancellationError) }
        let parts = dir.appendingPathComponent(".reydl-parts/\(job.id.uuidString)").path
        for _ in 0..<100 where FileManager.default.fileExists(atPath: parts) { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent(".reydl-parts/\(job.id.uuidString)").path))
        XCTAssertEqual(job.current.state, .cancelled)
    }
}
