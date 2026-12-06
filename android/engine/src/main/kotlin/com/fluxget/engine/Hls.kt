package com.fluxget.engine

import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.util.Collections
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong
import javax.crypto.Cipher
import javax.crypto.spec.IvParameterSpec
import javax.crypto.spec.SecretKeySpec

/** Common surface of [HttpDownload] and [HlsDownload] for the app's queue. */
interface DownloadJob {
    val id: String
    fun run(): File
    fun pause()
    fun cancel()
    fun snapshot(): Snapshot
}

class UnsupportedStreamException(msg: String) : Exception(msg)

object M3u8 {
    data class Key(val method: String, val uri: String?, val iv: ByteArray?)
    data class Seg(val uri: String, val key: Key?, val sequence: Long)
    data class Media(val segments: List<Seg>, val initUri: String?)

    fun isMaster(text: String) = text.lines().any { it.startsWith("#EXT-X-STREAM-INF") }

    /** Highest-bandwidth variant URI, resolved against [base]. */
    fun bestVariant(text: String, base: String): String {
        val lines = text.lines().map { it.trim() }
        var best: Pair<Long, String>? = null
        for ((i, l) in lines.withIndex()) {
            if (!l.startsWith("#EXT-X-STREAM-INF")) continue
            val bw = Regex("""(?:^|[:,])BANDWIDTH=(\d+)""").find(l)?.groupValues?.get(1)?.toLong() ?: 0
            val uri = lines.drop(i + 1).firstOrNull { it.isNotEmpty() && !it.startsWith("#") } ?: continue
            if (best == null || bw > best.first) best = bw to uri
        }
        return resolve(base, best?.second ?: throw IOException("No variants in master playlist"))
    }

    fun media(text: String, base: String): Media {
        require(text.trimStart().startsWith("#EXTM3U")) { "Not an M3U8 playlist" }
        var seq = 0L
        var key: Key? = null
        var init: String? = null
        val out = ArrayList<Seg>()
        var pendingSegment = false
        for (raw in text.lines()) {
            val l = raw.trim()
            when {
                l.startsWith("#EXT-X-MEDIA-SEQUENCE:") -> seq = l.substringAfter(':').trim().toLong()
                l.startsWith("#EXT-X-KEY:") -> {
                    val a = attrs(l.substringAfter(':'))
                    val method = a["METHOD"] ?: "NONE"
                    if (method != "NONE" && method != "AES-128") {
                        throw UnsupportedStreamException("Encrypted with $method (DRM): cannot be downloaded")
                    }
                    key = if (method == "NONE") null else Key(method, a["URI"]?.let { resolve(base, it) },
                        a["IV"]?.let { hex(it) })
                }
                l.startsWith("#EXT-X-MAP:") -> init = attrs(l.substringAfter(':'))["URI"]?.let { resolve(base, it) }
                l.startsWith("#EXTINF") -> pendingSegment = true
                l.isNotEmpty() && !l.startsWith("#") && pendingSegment -> {
                    out.add(Seg(resolve(base, l), key, seq++))
                    pendingSegment = false
                }
            }
        }
        if (out.isEmpty()) throw IOException("Playlist has no segments")
        return Media(out, init)
    }

    fun attrs(s: String): Map<String, String> =
        Regex("""([A-Z0-9-]+)=("[^"]*"|[^,]*)""").findAll(s).associate { it.groupValues[1] to it.groupValues[2].trim('"') }

    fun resolve(base: String, ref: String): String = URL(URL(base), ref).toString()

    private fun hex(s: String): ByteArray {
        val h = s.removePrefix("0x").removePrefix("0X").padStart(32, '0')
        return ByteArray(16) { h.substring(it * 2, it * 2 + 2).toInt(16).toByte() }
    }

    /** IV for a segment without an explicit IV: its media sequence number, big-endian, 16 bytes. */
    fun sequenceIv(seq: Long) = ByteArray(16).also { for (i in 0 until 8) it[15 - i] = (seq ushr (8 * i)).toByte() }
}

/**
 * HLS (`.m3u8`) download: picks the best variant, fetches segments in parallel, then joins them
 * (decrypting AES-128 when needed) into one `.ts` (or `.mp4` for fMP4 streams). Each segment is
 * written to a temp file and renamed only when complete, so resume never reuses a partial segment.
 */
class HlsDownload(
    override val id: String,
    private val url: String,
    private val directory: File,
    private val fileName: String?,
    private val headers: Map<String, String> = emptyMap(),
    private val threads: Int = 16,
    private val listener: (Snapshot) -> Unit = {},
    private val progressIntervalMs: Long = 250,
) : DownloadJob {
    private val workDir = File(directory, ".fluxget-parts/$id")
    @Volatile private var state = State.QUEUED
    @Volatile private var stop: State? = null
    @Volatile private var total = 0
    private val done = Collections.synchronizedSet(HashSet<Int>())
    private val bytes = AtomicLong()
    private val meter = SpeedMeter()
    @Volatile private var name = fileName ?: "video.ts"
    @Volatile private var output: File? = null
    @Volatile private var error: String? = null
    @Volatile private var lastEmit = 0L
    private val conns = Collections.synchronizedSet(HashSet<HttpURLConnection>())

    override fun snapshot(): Snapshot {
        val n = total
        val got = bytes.get()
        val avg = if (done.isEmpty()) 0 else got / done.size
        val segs = (0 until n).map { i -> Segment(i, 0, 0, received = if (i in done) 1 else 0) }
        val bps = synchronized(meter) { meter.bytesPerSecond(System.currentTimeMillis()) }
        return Snapshot(id, url, name, state, if (n > 0 && avg > 0) avg * n else null, got,
            if (state == State.DOWNLOADING) bps else 0.0, segs, true, output, error)
    }

    override fun pause() = halt(State.PAUSED)
    override fun cancel() = halt(State.CANCELLED)

    private fun halt(s: State) {
        stop = s
        synchronized(conns) { conns.forEach { runCatching { it.disconnect() } } }
    }

    private fun check() { stop?.let { throw if (it == State.CANCELLED) CancelledException() else PausedException() } }

    private fun set(s: State) { state = s; emit(true) }

    private fun emit(force: Boolean) {
        val now = System.currentTimeMillis()
        if (!force && now - lastEmit < progressIntervalMs) return
        lastEmit = now
        listener(snapshot())
    }

    override fun run(): File {
        stop = null
        set(State.PROBING)
        try {
            workDir.mkdirs()
            var playlistUrl = url
            var text = fetch(playlistUrl).toString(Charsets.UTF_8)
            if (M3u8.isMaster(text)) {
                playlistUrl = M3u8.bestVariant(text, playlistUrl)
                text = fetch(playlistUrl).toString(Charsets.UTF_8)
            }
            val media = M3u8.media(text, playlistUrl)
            total = media.segments.size
            val ext = if (media.initUri != null || media.segments.first().uri.substringBefore('?').endsWith(".m4s")) "mp4" else "ts"
            name = FileNames.sanitize(fileName ?: "")
                ?: (url.substringBefore('?').substringAfterLast('/').substringBeforeLast('.').ifEmpty { "video" } + ".$ext")
            if (!name.contains('.')) name += ".$ext"
            media.segments.indices.forEach { i -> if (File(workDir, "seg-$i").exists()) { done.add(i); bytes.addAndGet(File(workDir, "seg-$i").length()) } }
            set(State.DOWNLOADING)

            val pool = Executors.newFixedThreadPool(threads.coerceIn(1, Planner.MAX_CONNECTIONS))
            val failure = Collections.synchronizedList(ArrayList<Throwable>())
            for ((i, seg) in media.segments.withIndex()) {
                if (i in done) continue
                pool.execute {
                    if (failure.isNotEmpty() || stop != null) return@execute
                    try { fetchSegment(i, seg.uri) } catch (t: Throwable) { if (stop == null) failure.add(t) }
                }
            }
            pool.shutdown()
            while (!pool.awaitTermination(200, TimeUnit.MILLISECONDS)) emit(false)
            check()
            failure.firstOrNull()?.let { throw it }

            set(State.MERGING)
            val dest = FileNames.unique(directory, name)
            val keys = HashMap<String, ByteArray>()
            FileOutputStream(dest).use { out ->
                media.initUri?.let { out.write(fetch(it)) }
                for ((i, seg) in media.segments.withIndex()) {
                    check()
                    val data = File(workDir, "seg-$i").readBytes()
                    val k = seg.key
                    if (k == null) out.write(data) else {
                        val key = keys.getOrPut(k.uri!!) { fetch(k.uri) }
                        val c = Cipher.getInstance("AES/CBC/PKCS5Padding")
                        c.init(Cipher.DECRYPT_MODE, SecretKeySpec(key, "AES"), IvParameterSpec(k.iv ?: M3u8.sequenceIv(seg.sequence)))
                        out.write(c.doFinal(data))
                    }
                }
                out.fd.sync()
            }
            workDir.deleteRecursively()
            output = dest
            name = dest.name
            set(State.COMPLETED)
            return dest
        } catch (e: Throwable) {
            when (stop) {
                State.CANCELLED -> { workDir.deleteRecursively(); set(State.CANCELLED); throw CancelledException() }
                State.PAUSED -> { set(State.PAUSED); throw PausedException() }
                else -> { error = e.message ?: e.javaClass.simpleName; set(State.FAILED); throw e }
            }
        }
    }

    private fun fetchSegment(i: Int, uri: String) {
        var attempt = 0
        while (true) {
            check()
            try {
                val data = fetch(uri)
                val tmp = File(workDir, "seg-$i.tmp")
                FileOutputStream(tmp).use { it.write(data); it.fd.sync() }
                if (!tmp.renameTo(File(workDir, "seg-$i"))) throw IOException("rename failed")
                done.add(i)
                bytes.addAndGet(data.size.toLong())
                synchronized(meter) { meter.record(data.size.toLong(), System.currentTimeMillis()) }
                emit(false)
                return
            } catch (e: Exception) {
                check()
                if (e is HttpStatusException && e.code in 400..499 && e.code != 408 && e.code != 429) throw e
                if (++attempt > HttpDownload.MAX_RETRIES) throw e
                Thread.sleep(minOf(8000L, 250L shl (attempt - 1)))
            }
        }
    }

    private fun fetch(target: String): ByteArray {
        var current = target
        repeat(10) {
            check()
            val c = URL(current).openConnection() as HttpURLConnection
            c.instanceFollowRedirects = false
            c.connectTimeout = 20_000; c.readTimeout = 30_000
            c.setRequestProperty("Accept-Encoding", "identity")
            headers.forEach { (k, v) -> c.setRequestProperty(k, v) }
            conns.add(c)
            try {
                val code = c.responseCode
                if (code in 300..399) { current = URL(URL(current), c.getHeaderField("Location") ?: throw HttpStatusException(code)).toString(); return@repeat }
                if (code !in 200..299) throw HttpStatusException(code)
                val buf = ByteArrayOutputStream()
                c.inputStream.use { it.copyTo(buf, 64 shl 10) }
                val expected = c.contentLengthLong
                if (expected >= 0 && buf.size().toLong() != expected) throw IOException("Truncated response")
                return buf.toByteArray()
            } finally {
                conns.remove(c); c.disconnect()
            }
        }
        throw IOException("Too many redirects")
    }
}
