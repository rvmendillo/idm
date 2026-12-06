package com.fluxget.engine

import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.io.InputStream
import java.io.RandomAccessFile
import java.net.HttpURLConnection
import java.net.URI
import java.net.URL
import java.util.Collections
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

class PausedException : Exception("Paused")
class CancelledException : Exception("Cancelled")

/**
 * Multi-connection HTTP download.
 *
 * - Every connection writes its own part file; parts are joined in order at the end.
 * - A connection that finishes early takes over half of the largest remaining range.
 * - Corruption safety: each part is fsync'd periodically and the synced length ("committed") is
 *   written atomically to `state.json`. On resume every part is truncated back to its committed
 *   length, so a crash or kill can never leave unsynced or torn bytes inside the file. The server's
 *   ETag/Last-Modified and size are stored too: if the file changed on the server, old parts are
 *   discarded instead of being mixed with new bytes.
 */
class HttpDownload(
    override val id: String,
    val spec: DownloadSpec,
    private val listener: (Snapshot) -> Unit = {},
    private val progressIntervalMs: Long = 250,
    private val clock: () -> Long = System::currentTimeMillis,
) : DownloadJob {
    companion object {
        const val MAX_RETRIES = 8
        const val STEAL_MIN = 512L shl 10
        const val COMMIT_EVERY_BYTES = 4L shl 20
        const val COMMIT_EVERY_MS = 1000L
        private const val BUFFER = 128 shl 10
        private const val USER_AGENT = "Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0 Mobile Safari/537.36"
    }

    private val lock = Object()
    val workDir = File(spec.directory, ".fluxget-parts/$id")
    private val stateFile = File(workDir, "state.json")

    private var state = State.QUEUED
    private var segments = mutableListOf<Segment>()
    private var total: Long? = null
    private var ranges = false
    private var fileName = spec.fileName ?: spec.url.substringAfterLast('/').substringBefore('?')
    private var finalUrl = spec.url
    private var validator: String? = null
    private var output: File? = null
    private var error: String? = null
    private val meter = SpeedMeter()
    private val segMeters = HashMap<Int, SpeedMeter>()
    private var lastEmit = 0L
    private var lastStateSave = 0L
    private val open = Collections.synchronizedSet(HashSet<HttpURLConnection>())
    @Volatile private var stopReason: State? = null
    /** Set when one connection fails for good: the others stop instead of retrying. */
    @Volatile private var aborted = false

    override fun snapshot(): Snapshot = synchronized(lock) { snapshotLocked(clock()) }

    private fun snapshotLocked(now: Long) = Snapshot(
        id, spec.url, fileName, state, total, segments.sumOf { it.received },
        if (state == State.DOWNLOADING) meter.bytesPerSecond(now) else 0.0,
        segments.map { s -> s.copy(bytesPerSecond = if (s.isComplete) 0.0 else segMeters[s.id]?.bytesPerSecond(now) ?: 0.0) },
        ranges, output, error,
    )

    /** Stops transfers, syncs parts and keeps them for [run] to resume later. */
    override fun pause() = stop(State.PAUSED)

    /** Stops transfers and deletes the parts. */
    override fun cancel() = stop(State.CANCELLED)

    private fun stop(reason: State) {
        stopReason = reason
        synchronized(open) { open.forEach { runCatching { it.disconnect() } } }
    }

    /** Blocking. Returns the joined file, or throws [PausedException], [CancelledException] or the failure. */
    override fun run(): File {
        stopReason = null
        aborted = false
        setState(State.PROBING)
        try {
            val scheme = runCatching { URI(spec.url).scheme?.lowercase() }.getOrNull()
            require(scheme == "http" || scheme == "https") { "Unsupported URL scheme: $scheme" }
            workDir.mkdirs()
            spec.directory.mkdirs()
            val reused = probeAndPlan()
            setState(State.DOWNLOADING)
            transfer(reused)
            checkStopped()
            return merge()
        } catch (e: Throwable) {
            val reason = stopReason
            when {
                reason == State.CANCELLED -> { workDir.deleteRecursively(); setState(State.CANCELLED); throw CancelledException() }
                reason == State.PAUSED -> { synchronized(lock) { saveStateLocked(force = true) }; setState(State.PAUSED); throw PausedException() }
                else -> {
                    synchronized(lock) { error = e.message ?: e.javaClass.simpleName; saveStateLocked(force = true) }
                    setState(State.FAILED)
                    throw e
                }
            }
        }
    }

    private fun checkStopped() {
        stopReason?.let { throw if (it == State.CANCELLED) CancelledException() else PausedException() }
        if (aborted) throw AbortedException()
    }

    private class AbortedException : IOException("Aborted after another connection failed")

    // ---------------------------------------------------------------- probe

    /** Returns a connection already streaming the body when the server ignores Range. */
    private fun probeAndPlan(): HttpURLConnection? {
        val conn = connect(spec.url, "bytes=0-0", ifRange = null)
        val code = conn.responseCode
        if (code !in 200..299) { conn.disconnect(); throw HttpStatusException(code) }
        val newValidator = conn.getHeaderField("ETag") ?: conn.getHeaderField("Last-Modified")
        var newTotal: Long? = null
        var newRanges = false
        val cr = conn.getHeaderField("Content-Range")
        if (code == 206 && cr != null) {
            newTotal = cr.substringAfterLast('/').trim().toLongOrNull()
            newRanges = newTotal != null
        } else if (conn.contentLengthLong >= 0) {
            newTotal = conn.contentLengthLong
        }
        val name = FileNames.resolve(spec.fileName, conn.getHeaderField("Content-Disposition"),
            conn.url.toString(), conn.contentType)

        synchronized(lock) {
            finalUrl = conn.url.toString()
            fileName = name
            total = newTotal
            ranges = newRanges
            validator = newValidator
            val saved = loadState()
            if (newRanges && saved != null && saved.total == newTotal && saved.validator == newValidator &&
                saved.url == spec.url) {
                // Resume: restore the exact layout and cut every part back to its fsync'd length.
                segments = saved.segments.map { s ->
                    val part = partFile(s.id)
                    val keep = minOf(s.committed, part.takeIf { it.exists() }?.length() ?: 0L, s.end - s.start + 1)
                    if (part.exists()) RandomAccessFile(part, "rw").use { it.setLength(keep) }
                    Segment(s.id, s.start, s.end, received = keep, committed = keep)
                }.toMutableList()
            } else {
                // Fresh start, or the server's file changed: never mix old bytes with new ones.
                workDir.listFiles()?.forEach { it.delete() }
                segments = when {
                    newTotal == 0L -> mutableListOf()
                    newRanges -> Planner.plan(newTotal!!, spec.connections, spec.minSegment)
                        .mapIndexed { i, (s, e) -> Segment(i, s, e) }.toMutableList()
                    else -> mutableListOf(Segment(0, 0, (newTotal ?: (Long.MAX_VALUE / 4)) - 1))
                }
            }
            saveStateLocked(force = true)
        }
        if (newRanges || newTotal == 0L) { conn.disconnect(); return null }
        return conn // single stream: keep reading this response
    }

    private fun connect(url: String, range: String?, ifRange: String?): HttpURLConnection {
        var current = url
        repeat(10) {
            checkStopped()
            val c = URL(current).openConnection() as HttpURLConnection
            c.instanceFollowRedirects = false
            c.connectTimeout = 20_000
            c.readTimeout = 30_000
            c.setRequestProperty("User-Agent", USER_AGENT)
            c.setRequestProperty("Accept-Encoding", "identity") // ranges must map to raw bytes
            spec.headers.forEach { (k, v) -> c.setRequestProperty(k, v) }
            if (range != null) c.setRequestProperty("Range", range)
            if (ifRange != null) c.setRequestProperty("If-Range", ifRange)
            open.add(c)
            val code = try { c.responseCode } catch (e: IOException) { open.remove(c); throw e }
            if (code in 300..399 && code != 304) {
                val loc = c.getHeaderField("Location")
                open.remove(c); c.disconnect()
                if (loc == null) throw HttpStatusException(code)
                current = URL(URL(current), loc).toString() // also follows http <-> https
                return@repeat
            }
            return c
        }
        throw IOException("Too many redirects")
    }

    // ---------------------------------------------------------------- transfer

    private fun transfer(singleStream: HttpURLConnection?) {
        val work = synchronized(lock) { segments.filter { !it.isComplete }.map { it.id } }
        if (work.isEmpty()) { singleStream?.disconnect(); return }
        val pool = Executors.newFixedThreadPool(work.size) { r -> Thread(r, "fluxget-$id").apply { isDaemon = true } }
        val failures = Collections.synchronizedList(ArrayList<Throwable>())
        work.forEachIndexed { i, segId ->
            pool.execute {
                try {
                    var next: Int? = segId
                    var stream = if (i == 0) singleStream else null
                    while (next != null && failures.isEmpty()) {
                        fetchSegment(next, stream)
                        stream = null
                        next = synchronized(lock) { stealLocked(next!!) }
                    }
                } catch (t: Throwable) {
                    if (t !is AbortedException) failures.add(t)
                    if (stopReason == null && !aborted) {
                        aborted = true // siblings stop instead of retrying
                        synchronized(open) { open.forEach { runCatching { it.disconnect() } } }
                    }
                }
            }
        }
        pool.shutdown()
        while (!pool.awaitTermination(200, TimeUnit.MILLISECONDS)) emit(false)
        synchronized(lock) { saveStateLocked(force = true) }
        stopReason?.let { checkStopped() }
        failures.firstOrNull()?.let { throw it }
        if (aborted) throw IOException("Download aborted")
    }

    private fun fetchSegment(segId: Int, initial: HttpURLConnection?) {
        var conn = initial
        while (true) {
            checkStopped()
            val seg = synchronized(lock) { segments.first { it.id == segId } }
            if (synchronized(lock) { seg.isComplete }) { conn?.disconnect(); return }
            try {
                if (conn == null) {
                    val from = synchronized(lock) { seg.start + seg.received }
                    if (ranges) {
                        conn = connect(finalUrl, "bytes=$from-${synchronized(lock) { seg.end }}", validator)
                        if (conn.responseCode == 200) throw IOException("Server file changed (If-Range mismatch)").also { conn.disconnect() }
                        if (conn.responseCode != 206) throw HttpStatusException(conn.responseCode)
                    } else {
                        // No range support: the only way to resume is to restart this stream.
                        synchronized(lock) { seg.received = 0; seg.committed = 0 }
                        conn = connect(finalUrl, null, null)
                        if (conn.responseCode !in 200..299) throw HttpStatusException(conn.responseCode)
                    }
                }
                stream(seg, conn)
                conn.disconnect(); open.remove(conn); conn = null
                synchronized(lock) {
                    if (total == null) { // unknown length finished at EOF
                        seg.end = seg.start + seg.received - 1
                        total = seg.received
                        if (seg.received == 0L) segments.clear()
                    }
                    if (!seg.isComplete && segments.isNotEmpty()) throw IOException("Connection closed early")
                }
                return
            } catch (e: Exception) {
                conn?.let { open.remove(it); it.disconnect() }
                conn = null
                checkStopped()
                if (e is HttpStatusException && e.code in 400..499 && e.code != 408 && e.code != 429) throw e
                val attempt = synchronized(lock) { ++seg.retries }
                if (attempt > MAX_RETRIES || (e.message?.contains("If-Range") == true)) throw e
                Thread.sleep(minOf(8000L, 250L shl (attempt - 1)))
            }
        }
    }

    private fun stream(seg: Segment, conn: HttpURLConnection) {
        val part = partFile(seg.id)
        val received = synchronized(lock) { seg.received }
        RandomAccessFile(part, "rw").use { it.setLength(received) } // drop anything not accounted for
        FileOutputStream(part, true).use { out ->
            val input: InputStream = conn.inputStream
            val buf = ByteArray(BUFFER)
            var sinceCommit = 0L
            var lastCommit = clock()
            while (true) {
                if (stopReason != null || aborted) { out.fd.sync(); synchronized(lock) { seg.committed = seg.received; saveStateLocked(true) }; return }
                val n = input.read(buf)
                if (n < 0) break
                val now = clock()
                val done = synchronized(lock) {
                    val room = if (total == null) n.toLong() else seg.length - seg.received
                    val take = minOf(n.toLong(), room).toInt()
                    if (take > 0) {
                        out.write(buf, 0, take)
                        seg.received += take
                        meter.record(take.toLong(), now)
                        segMeters.getOrPut(seg.id) { SpeedMeter() }.record(take.toLong(), now)
                        sinceCommit += take
                    }
                    if (total == null) seg.end = seg.start + seg.received + Long.MAX_VALUE / 8
                    total != null && seg.isComplete // range shrunk by work stealing, or finished
                }
                if (sinceCommit >= COMMIT_EVERY_BYTES || now - lastCommit >= COMMIT_EVERY_MS || done) {
                    out.fd.sync()
                    synchronized(lock) { seg.committed = seg.received; saveStateLocked(false) }
                    sinceCommit = 0; lastCommit = now
                }
                emit(false)
                if (done) break
            }
            out.fd.sync()
            synchronized(lock) { seg.committed = seg.received; saveStateLocked(false) }
        }
    }

    /** Called when [finished] completes: split the largest remaining range and return the new segment id. */
    private fun stealLocked(finished: Int): Int? {
        if (!ranges || stopReason != null) return null
        val victim = segments.filter { !it.isComplete && it.id != finished }
            .maxByOrNull { it.length - it.received } ?: return null
        val remaining = victim.length - victim.received
        if (remaining < 2 * STEAL_MIN) return null
        val cut = victim.start + victim.received + remaining / 2
        val newSeg = Segment((segments.maxOf { it.id }) + 1, cut, victim.end)
        victim.end = cut - 1
        segments.add(newSeg)
        saveStateLocked(force = true)
        return newSeg.id
    }

    // ---------------------------------------------------------------- merge

    private fun merge(): File {
        setState(State.MERGING)
        val (parts, name, expected) = synchronized(lock) { Triple(segments.sortedBy { it.start }.toList(), fileName, total) }
        val dest = FileNames.unique(spec.directory, name)
        var written = 0L
        FileOutputStream(dest).channel.use { out ->
            for (s in parts) {
                RandomAccessFile(partFile(s.id), "r").channel.use { input ->
                    var pos = 0L
                    while (pos < s.received) pos += input.transferTo(pos, s.received - pos, out)
                    written += s.received
                }
            }
            out.force(true)
        }
        if (expected != null && written != expected) { dest.delete(); throw SizeMismatchException(expected, written) }
        workDir.deleteRecursively()
        synchronized(lock) { output = dest; fileName = dest.name; if (total == null) total = written }
        setState(State.COMPLETED)
        return dest
    }

    // ---------------------------------------------------------------- state

    private fun partFile(id: Int) = File(workDir, "part-$id")

    private fun setState(s: State) {
        synchronized(lock) { state = s }
        emit(true)
    }

    private fun emit(force: Boolean) {
        val now = clock()
        val snap = synchronized(lock) {
            if (!force && now - lastEmit < progressIntervalMs) return
            lastEmit = now
            snapshotLocked(now)
        }
        listener(snap)
    }

    private data class Saved(val url: String, val total: Long?, val validator: String?, val segments: List<Segment>)

    private fun saveStateLocked(force: Boolean) {
        val now = clock()
        if (!force && now - lastStateSave < COMMIT_EVERY_MS) return
        lastStateSave = now
        if (!workDir.exists()) return
        val json = buildString {
            append("{\"url\":").append(Json.quote(spec.url))
            append(",\"total\":").append(total ?: -1)
            append(",\"validator\":").append(validator?.let(Json::quote) ?: "null")
            append(",\"segments\":[")
            segments.forEachIndexed { i, s ->
                if (i > 0) append(',')
                append("[${s.id},${s.start},${s.end},${s.committed}]")
            }
            append("]}")
        }
        val tmp = File(workDir, "state.json.tmp")
        FileOutputStream(tmp).use { it.write(json.toByteArray()); it.fd.sync() }
        if (!tmp.renameTo(stateFile)) { stateFile.delete(); tmp.renameTo(stateFile) }
    }

    private fun loadState(): Saved? = runCatching {
        val o = Json.parse(stateFile.readText()) as Map<*, *>
        val segs = (o["segments"] as List<*>).map { row ->
            val r = (row as List<*>).map { (it as Number).toLong() }
            Segment(r[0].toInt(), r[1], r[2], committed = r[3])
        }
        Saved(o["url"] as String, (o["total"] as Number).toLong().takeIf { it >= 0 }, o["validator"] as String?, segs)
    }.getOrNull()
}
