package com.fluxget.engine

import org.junit.AfterClass
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.BeforeClass
import org.junit.Test
import java.io.File
import java.io.RandomAccessFile
import java.nio.file.Files
import java.util.Collections
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import javax.crypto.Cipher
import javax.crypto.spec.IvParameterSpec
import javax.crypto.spec.SecretKeySpec
import kotlin.concurrent.thread

class EngineTest {
    companion object {
        lateinit var root: File
        lateinit var proc: Process
        var port = 0

        @BeforeClass @JvmStatic fun start() {
            root = Files.createTempDirectory("fluxget-srv").toFile()
            val script = System.getProperty("fluxget.server") ?: "../../scripts/range_server.py"
            proc = ProcessBuilder("python3", "-I", script, root.path, "0").redirectErrorStream(false).start()
            port = proc.inputStream.bufferedReader().readLine().trim().toInt()
        }

        @AfterClass @JvmStatic fun stop() { proc.destroy() }

        fun data(n: Int, seed: Long = 42): ByteArray {
            var s = seed
            return ByteArray(n) { s = s * 6364136223846793005L + 1442695040888963407L; (s ushr 33).toByte() }
        }
    }

    private fun put(name: String, bytes: ByteArray) = File(root, name).writeBytes(bytes)
    private fun url(p: String) = "http://127.0.0.1:$port$p"
    private fun tmp() = Files.createTempDirectory("fluxget-out").toFile()
    private fun maxConcurrent(): Int =
        java.net.URL(url("/_stats")).readText().substringAfter(":").substringBefore("}").trim().toInt()

    private fun job(path: String, dir: File = tmp(), connections: Int = 64, minSeg: Long = Planner.CUSTOM_MIN_SEGMENT,
                    id: String = UUID.randomUUID().toString(), name: String? = null, log: MutableList<Snapshot>? = null) =
        HttpDownload(id, DownloadSpec(url(path), dir, name, connections = connections, minSegment = minSeg),
            listener = { s -> log?.add(s) }, progressIntervalMs = 10)

    // ------------------------------------------------------------------ planner

    @Test fun plannerCoversEverythingAndCapsAt64() {
        for (total in longArrayOf(1, 2, 999, 1_000_003, 10_000_019, 4_294_967_311)) for (n in intArrayOf(1, 7, 32, 64, 500)) {
            val p = Planner.plan(total, n, 1)
            assertEquals(0L, p.first().first)
            assertEquals(total - 1, p.last().second)
            assertEquals(total, p.sumOf { it.second - it.first + 1 })
            p.zipWithNext().forEach { (a, b) -> assertEquals(a.second + 1, b.first) }
            assertTrue(p.size <= 64)
        }
    }

    @Test fun autoUsesOnlyConnectionsAsNeeded() {
        assertEquals(1, Planner.plan(500_000, 64).size)
        assertEquals(10, Planner.plan(10L shl 20, 64).size)
        assertEquals(64, Planner.plan(64L shl 20, 64).size)
        assertEquals(64, Planner.plan(8L shl 30, 64).size)
        assertEquals(8, Planner.plan(8L shl 30, 8).size, "custom count is honoured")
    }

    private fun assertEquals(expected: Int, actual: Int, msg: String) = org.junit.Assert.assertEquals(msg, expected.toLong(), actual.toLong())

    // ------------------------------------------------------------------ downloads

    @Test fun sixtyFourConnectionsByteExact() {
        val bytes = data(20_000_017)
        put("big.bin", bytes)
        maxConcurrent()
        val log = Collections.synchronizedList(ArrayList<Snapshot>())
        val d = job("/big.bin?delay=10", log = log)
        val out = d.run()
        assertArrayEquals(bytes, out.readBytes())
        assertEquals("big.bin", out.name)
        assertTrue("used ${d.snapshot().segments.size} segments", d.snapshot().segments.size >= 64)
        val peak = maxConcurrent()
        // Peak overlap depends on the machine (a 4-core CI runner reaches ~30); 64 ranges are asserted above.
        assertTrue("parallel connections: $peak", peak >= 16)
        assertTrue(log.any { it.state == State.MERGING })
        assertTrue("per-connection progress", log.any { s -> s.segments.size > 1 && s.segments.any { it.received > 0 && !it.isComplete } })
        assertTrue("speed", log.any { s -> s.bytesPerSecond > 0 && s.segments.any { it.bytesPerSecond > 0 } })
        assertFalse(File(out.parentFile, ".fluxget-parts/${d.id}").exists())
    }

    @Test fun autoModeSmallFileUsesFewConnections() {
        put("small.bin", data(3_000_000))
        val d = job("/small.bin", minSeg = Planner.AUTO_MIN_SEGMENT)
        d.run()
        assertTrue(d.snapshot().segments.size <= 3)
    }

    @Test fun droppedConnectionsResume() {
        val bytes = data(3_000_000, 7)
        put("flaky.bin", bytes)
        val d = job("/flaky.bin?drop=100000&dropcount=6", connections = 4)
        assertArrayEquals(bytes, d.run().readBytes())
        assertTrue(d.snapshot().segments.sumOf { it.retries } > 0)
    }

    @Test fun noRangeServerSingleStream() {
        val bytes = data(700_000, 3)
        put("norange.bin", bytes)
        val d = job("/norange.bin?norange=1")
        assertArrayEquals(bytes, d.run().readBytes())
        assertEquals(1, d.snapshot().segments.size)
        assertFalse(d.snapshot().supportsRanges)
    }

    @Test fun unknownLength() {
        val bytes = data(300_000, 9)
        put("stream.bin", bytes)
        val d = job("/stream.bin?nolength=1", name = "s.bin")
        val out = d.run()
        assertArrayEquals(bytes, out.readBytes())
        assertEquals(300_000L, d.snapshot().totalBytes)
    }

    @Test fun emptyFile() {
        put("empty.txt", ByteArray(0))
        assertEquals(0L, job("/empty.txt?norange=1").run().length())
    }

    @Test fun contentDispositionAndNoOverwrite() {
        val dir = tmp()
        File(dir, "named.zip").writeBytes(byteArrayOf(1))
        put("dl", data(1000))
        assertEquals("named (1).zip", job("/dl?cd=named.zip", dir).run().name)
        assertEquals(1L, File(dir, "named.zip").length())
    }

    @Test fun httpErrorsFail() {
        try { job("/x?status=410").run(); fail() } catch (e: HttpStatusException) { assertEquals(410, e.code) }
        try { job("/missing").run(); fail() } catch (e: HttpStatusException) { assertEquals(404, e.code) }
    }

    @Test fun rejectsNonHttp() {
        try {
            HttpDownload("x", DownloadSpec("file:///etc/passwd", tmp())).run(); fail()
        } catch (e: IllegalArgumentException) { assertTrue(e.message!!.contains("scheme")) }
    }

    @Test fun workStealing() {
        val bytes = data(8_000_000, 5)
        put("steal.bin", bytes)
        val d = job("/steal.bin?delay=2&drop=300000&dropcount=1", connections = 2)
        assertArrayEquals(bytes, d.run().readBytes())
        assertTrue(d.snapshot().segments.size > 2)
    }

    private fun runUntil(d: HttpDownload, bytes: Long): Thread {
        val started = CountDownLatch(1)
        val t = thread {
            try { d.run() } catch (_: PausedException) {} catch (_: CancelledException) {}
        }
        while (d.snapshot().receivedBytes < bytes) { Thread.sleep(5); assertTrue("download stalled", t.isAlive || d.snapshot().receivedBytes >= bytes) }
        started.countDown()
        return t
    }

    @Test fun pauseAndResumeSameObject() {
        val bytes = data(6_000_000, 11)
        put("pause.bin", bytes)
        val d = job("/pause.bin?delay=10", connections = 8)
        val t = runUntil(d, 500_000)
        d.pause(); t.join(10_000)
        assertEquals(State.PAUSED, d.snapshot().state)
        assertTrue(d.snapshot().receivedBytes < bytes.size)
        assertArrayEquals(bytes, d.run().readBytes())
    }

    /** Simulates a crash: bytes past the fsync'd length are garbage. Resume must cut them off. */
    @Test fun resumeAfterCrashNeverKeepsUncommittedBytes() {
        val bytes = data(6_000_000, 13)
        put("crash.bin", bytes)
        val dir = tmp()
        val id = UUID.randomUUID().toString()
        val first = job("/crash.bin?delay=10", dir, connections = 6, id = id)
        val t = runUntil(first, 1_500_000)
        first.pause(); t.join(10_000)
        val parts = File(dir, ".fluxget-parts/$id")
        val partFiles = parts.listFiles { f -> f.name.startsWith("part-") }!!
        assertTrue(partFiles.isNotEmpty())
        partFiles.forEach { f -> RandomAccessFile(f, "rw").use { it.seek(it.length()); it.write(ByteArray(70_000) { 0x5A }) } }

        val log = Collections.synchronizedList(ArrayList<Snapshot>())
        val second = job("/crash.bin?delay=10", dir, connections = 64, id = id, log = log) // new object, other count
        val out = second.run()
        assertArrayEquals(bytes, out.readBytes())
        val firstDl = log.first { it.state == State.DOWNLOADING }
        assertTrue("resumed from ${firstDl.receivedBytes}", firstDl.receivedBytes >= 1_000_000)
    }

    @Test fun serverFileChangedRestartsInsteadOfMixing() {
        val old = data(4_000_000, 21)
        put("changing.bin", old)
        val dir = tmp()
        val id = UUID.randomUUID().toString()
        val first = job("/changing.bin?delay=10", dir, connections = 4, id = id)
        val t = runUntil(first, 800_000)
        first.pause(); t.join(10_000)
        Thread.sleep(1100) // Last-Modified has 1 s resolution
        val new = data(4_000_000, 22)
        put("changing.bin", new)
        val out = job("/changing.bin", dir, connections = 4, id = id).run()
        assertArrayEquals(new, out.readBytes())
    }

    @Test fun cancelDeletesParts() {
        put("c.bin", data(5_000_000))
        val dir = tmp()
        val d = job("/c.bin?delay=10", dir)
        val t = runUntil(d, 1)
        d.cancel(); t.join(10_000)
        assertEquals(State.CANCELLED, d.snapshot().state)
        assertFalse(File(dir, ".fluxget-parts/${d.id}").exists())
    }

    // ------------------------------------------------------------------ HLS

    private fun makeHls(prefix: String, segs: List<ByteArray>, key: ByteArray? = null) {
        val sb = StringBuilder("#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:4\n#EXT-X-MEDIA-SEQUENCE:5\n")
        if (key != null) { File(root, "$prefix-key.bin").writeBytes(key); sb.append("#EXT-X-KEY:METHOD=AES-128,URI=\"$prefix-key.bin\"\n") }
        segs.forEachIndexed { i, s ->
            val body = if (key == null) s else Cipher.getInstance("AES/CBC/PKCS5Padding").run {
                init(Cipher.ENCRYPT_MODE, SecretKeySpec(key, "AES"), IvParameterSpec(M3u8.sequenceIv(5L + i))); doFinal(s)
            }
            File(root, "$prefix-$i.ts").writeBytes(body)
            sb.append("#EXTINF:4.0,\n$prefix-$i.ts\n")
        }
        sb.append("#EXT-X-ENDLIST\n")
        File(root, "$prefix-media.m3u8").writeText(sb.toString())
        File(root, "$prefix-master.m3u8").writeText(
            "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=100000\nlow.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=900000,RESOLUTION=1280x720\n$prefix-media.m3u8\n")
    }

    @Test fun hlsMasterPicksBestVariantAndJoins() {
        val segs = (0 until 20).map { data(50_000 + it, 100L + it) }
        makeHls("plain", segs)
        val out = HlsDownload("h1", url("/plain-master.m3u8"), tmp(), "clip", threads = 8).run()
        assertArrayEquals(segs.reduce { a, b -> a + b }, out.readBytes())
        assertEquals("clip.ts", out.name)
    }

    @Test fun hlsAes128Decrypts() {
        val segs = (0 until 6).map { data(40_000 + it, 200L + it) }
        makeHls("enc", segs, key = data(16, 999))
        val out = HlsDownload("h2", url("/enc-media.m3u8"), tmp(), null, threads = 4).run()
        assertArrayEquals(segs.reduce { a, b -> a + b }, out.readBytes())
    }

    @Test fun hlsDrmIsRejected() {
        File(root, "drm.m3u8").writeText("#EXTM3U\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"skd://x\"\n#EXTINF:4,\na.ts\n")
        try { HlsDownload("h3", url("/drm.m3u8"), tmp(), null).run(); fail() } catch (e: UnsupportedStreamException) {}
    }

    // ------------------------------------------------------------------ sniffer / names / json

    @Test fun snifferFindsHiddenMedia() {
        assertEquals(MediaKind.VIDEO, Sniffer.kindOf("https://cdn.x/v/clip.mp4?token=1"))
        assertEquals(MediaKind.HLS, Sniffer.kindOf("https://cdn.x/master.m3u8"))
        assertEquals(MediaKind.HLS, Sniffer.kindOf("https://cdn.x/playlist", "application/vnd.apple.mpegurl"))
        assertEquals(MediaKind.DASH, Sniffer.kindOf("https://cdn.x/manifest.mpd"))
        assertEquals(MediaKind.VIDEO, Sniffer.kindOf("https://r1.googlevideo.com/videoplayback?mime=video%2Fmp4&range=0-100"))
        assertEquals(MediaKind.AUDIO, Sniffer.kindOf("https://r1.googlevideo.com/videoplayback?mime=audio%2Fwebm"))
        assertEquals(MediaKind.VIDEO, Sniffer.kindOf("https://x/stream", "video/webm"))
        assertEquals(MediaKind.APP, Sniffer.kindOf("https://x/app.apk"))
        assertNull(Sniffer.kindOf("https://x/app.js"))
        assertNull(Sniffer.kindOf("https://x/index.html"))
        assertNull(Sniffer.kindOf("blob:https://x/123"))
        assertNull(Sniffer.kindOf("data:video/mp4;base64,AAAA"))
    }

    @Test fun grabListDedupsPlayerRequestsAndHidesSegments() {
        val g = GrabList()
        assertTrue(g.offer("https://r.googlevideo.com/videoplayback?id=1&mime=video%2Fmp4&range=0-1000&rn=1", null, "https://page"))
        assertFalse(g.offer("https://r.googlevideo.com/videoplayback?id=1&mime=video%2Fmp4&range=1001-2000&rn=2", null, "https://page"))
        assertTrue(g.offer("https://cdn/a/master.m3u8", null, null))
        assertFalse(g.offer("https://cdn/a/seg-1.ts", null, null))
        assertFalse(g.offer("https://x/tiny.png", "image/png", null, sizeHint = 900))
        assertTrue(g.offer("https://x/photo.jpg", "image/jpeg", null, sizeHint = 900_000))
        assertEquals(3, g.size())
    }

    @Test fun fileNames() {
        assertEquals("résumé.pdf", FileNames.fromContentDisposition("attachment; filename*=UTF-8''r%C3%A9sum%C3%A9.pdf; filename=\"x.pdf\""))
        assertEquals("_.._etc_passwd", FileNames.fromContentDisposition("attachment; filename=\"../../etc/passwd\""))
        assertEquals("movie one.mp4", FileNames.resolve(null, null, "https://ex.com/f/movie%20one.mp4?x=1", null))
        assertEquals("get.mp4", FileNames.resolve(null, null, "https://ex.com/get", "video/mp4"))
        assertEquals("ex.com.pdf", FileNames.resolve(null, null, "https://ex.com/", "application/pdf"))
        assertEquals("a+b.zip", FileNames.resolve(null, null, "https://ex.com/a+b.zip", null))
    }

    @Test fun jsonRoundTrip() {
        val s = "{\"url\":${Json.quote("https://a/\"q\"\\\n\u0001")},\"n\":-5,\"x\":null,\"a\":[[1,2],[3]],\"b\":true}"
        val o = Json.parse(s) as Map<*, *>
        assertEquals("https://a/\"q\"\\\n\u0001", o["url"])
        assertEquals(-5L, o["n"])
        assertNull(o["x"])
        assertEquals(listOf(listOf(1L, 2L), listOf(3L)), o["a"])
    }

    @Test fun speedFormatting() {
        assertEquals("1.5 KB", Format.bytes(1536))
        assertEquals("2.0 MB/s", Format.speed(2.0 * 1024 * 1024))
        val m = SpeedMeter(2000); m.record(1000, 0); m.record(1000, 1000)
        assertEquals(2000.0, m.bytesPerSecond(1000), 0.1)
    }
}
