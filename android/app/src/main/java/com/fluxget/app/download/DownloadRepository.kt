package com.fluxget.app.download

import android.content.Context
import com.fluxget.app.Prefs
import com.fluxget.engine.CancelledException
import com.fluxget.engine.DownloadJob
import com.fluxget.engine.DownloadSpec
import com.fluxget.engine.HlsDownload
import com.fluxget.engine.HttpDownload
import com.fluxget.engine.Json
import com.fluxget.engine.PausedException
import com.fluxget.engine.Planner
import com.fluxget.engine.Segment
import com.fluxget.engine.Snapshot
import com.fluxget.engine.State
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.io.File
import java.util.UUID
import java.util.concurrent.Executors

enum class Kind { FILE, HLS }

data class Item(
    val id: String,
    val url: String,
    val kind: Kind,
    val name: String,
    val headers: Map<String, String>,
    val state: State,
    val total: Long?,
    val received: Long,
    val speed: Double = 0.0,
    val eta: Double? = null,
    val segments: List<Segment> = emptyList(),
    /** content:// or file:// URI of the published file once complete. */
    val publishedUri: String? = null,
    val error: String? = null,
    val createdAt: Long = System.currentTimeMillis(),
) {
    val fraction: Double? get() = total?.takeIf { it > 0 }?.let { (received.toDouble() / it).coerceAtMost(1.0) }
    val isActive: Boolean get() = state in setOf(State.QUEUED, State.PROBING, State.DOWNLOADING, State.MERGING)
}

/**
 * Owns the download queue. Jobs run on background threads; the foreground [DownloadService]
 * keeps the process alive while anything is active, so downloads continue outside the app.
 */
class DownloadRepository(private val context: Context) {
    private val _items = MutableStateFlow<List<Item>>(emptyList())
    val items: StateFlow<List<Item>> = _items.asStateFlow()

    private val jobs = HashMap<String, DownloadJob>()
    private val pool = Executors.newCachedThreadPool { r -> Thread(r, "fluxget-queue").apply { isDaemon = true } }
    private val store = File(context.filesDir, "downloads.json")
    private val lock = Any()

    /** Engine working directory (app-specific; parts survive app restarts). */
    val workDirectory: File = File(context.getExternalFilesDir(null) ?: context.filesDir, "downloads").apply { mkdirs() }

    init {
        load()
    }

    val hasActive: Boolean get() = _items.value.any { it.isActive }

    fun enqueue(url: String, name: String? = null, headers: Map<String, String> = emptyMap(), kind: Kind = guessKind(url)): String {
        val id = UUID.randomUUID().toString()
        val item = Item(id, url, kind, name ?: url.substringBefore('?').substringAfterLast('/').ifEmpty { "download" },
            headers, State.QUEUED, null, 0)
        update { listOf(item) + it }
        pump()
        DownloadService.ensureRunning(context)
        return id
    }

    fun pause(id: String) {
        val job = synchronized(lock) { jobs[id] }
        if (job != null) job.pause() else setState(id, State.PAUSED)
    }

    fun resume(id: String) {
        val item = find(id) ?: return
        if (item.state == State.PAUSED || item.state == State.FAILED) {
            replace(id) { it.copy(state = State.QUEUED, error = null) }
            pump()
            DownloadService.ensureRunning(context)
        }
    }

    fun cancel(id: String) {
        val job = synchronized(lock) { jobs[id] }
        if (job != null) job.cancel() else {
            File(workDirectory, ".fluxget-parts/$id").deleteRecursively()
            setState(id, State.CANCELLED)
        }
    }

    fun remove(id: String) {
        cancel(id)
        update { list -> list.filterNot { it.id == id } }
    }

    fun clearFinished() = update { list -> list.filterNot { it.state in setOf(State.COMPLETED, State.CANCELLED, State.FAILED) } }

    fun pauseAll() = _items.value.filter { it.isActive }.forEach { pause(it.id) }

    // ------------------------------------------------------------------ scheduling

    @Synchronized
    fun pump() {
        val running = synchronized(lock) { jobs.size }
        var slots = Prefs.maxSimultaneous(context) - running
        for (item in _items.value.reversed()) {
            if (slots <= 0) break
            if (item.state != State.QUEUED || synchronized(lock) { jobs.containsKey(item.id) }) continue
            start(item)
            slots--
        }
    }

    private fun start(item: Item) {
        val auto = Prefs.autoConnections(context)
        val connections = if (auto) Planner.MAX_CONNECTIONS else Prefs.connections(context)
        val listener: (Snapshot) -> Unit = { snap -> onSnapshot(item.id, snap) }
        val job: DownloadJob = when (item.kind) {
            Kind.HLS -> HlsDownload(item.id, item.url, workDirectory, item.name.takeIf { it.contains('.') }, item.headers,
                threads = if (auto) 16 else connections, listener = listener)
            Kind.FILE -> HttpDownload(item.id, DownloadSpec(item.url, workDirectory,
                fileName = item.name.takeIf { it.isNotBlank() && it != "download" && item.url.substringBefore('?').substringAfterLast('/') != it },
                headers = item.headers, connections = connections,
                minSegment = if (auto) Planner.AUTO_MIN_SEGMENT else Planner.CUSTOM_MIN_SEGMENT), listener = listener)
        }
        synchronized(lock) { jobs[item.id] = job }
        replace(item.id) { it.copy(state = State.PROBING, error = null) }
        pool.execute {
            try {
                val file = job.run()
                val uri = Publisher.publish(context, file)
                replace(item.id) { it.copy(state = State.COMPLETED, publishedUri = uri, name = file.name, speed = 0.0, segments = emptyList()) }
            } catch (_: PausedException) {
                replace(item.id) { it.copy(state = State.PAUSED, speed = 0.0) }
            } catch (_: CancelledException) {
                replace(item.id) { it.copy(state = State.CANCELLED, speed = 0.0, segments = emptyList()) }
            } catch (t: Throwable) {
                replace(item.id) { it.copy(state = State.FAILED, error = t.message ?: t.javaClass.simpleName, speed = 0.0) }
            } finally {
                synchronized(lock) { jobs.remove(item.id) }
                save()
                pump()
            }
        }
    }

    private fun onSnapshot(id: String, s: Snapshot) {
        replace(id, persist = s.state != State.DOWNLOADING) {
            it.copy(
                name = s.fileName, state = if (it.state == State.COMPLETED) it.state else s.state,
                total = s.totalBytes, received = s.receivedBytes, speed = s.bytesPerSecond,
                eta = s.etaSeconds, segments = s.segments, error = s.error,
            )
        }
    }

    // ------------------------------------------------------------------ state

    fun find(id: String) = _items.value.firstOrNull { it.id == id }

    private fun setState(id: String, state: State) = replace(id) { it.copy(state = state, speed = 0.0) }

    private fun replace(id: String, persist: Boolean = true, f: (Item) -> Item) {
        synchronized(lock) { _items.value = _items.value.map { if (it.id == id) f(it) else it } }
        if (persist) save()
    }

    private fun update(f: (List<Item>) -> List<Item>) {
        synchronized(lock) { _items.value = f(_items.value) }
        save()
    }

    private fun save() {
        val list = _items.value
        val json = list.joinToString(",", "[", "]") { i ->
            "{\"id\":${Json.quote(i.id)},\"url\":${Json.quote(i.url)},\"kind\":${Json.quote(i.kind.name)}," +
                "\"name\":${Json.quote(i.name)},\"state\":${Json.quote(i.state.name)},\"total\":${i.total ?: -1}," +
                "\"received\":${i.received},\"uri\":${i.publishedUri?.let(Json::quote) ?: "null"}," +
                "\"error\":${i.error?.let(Json::quote) ?: "null"},\"created\":${i.createdAt}," +
                "\"headers\":{" + i.headers.entries.joinToString(",") { (k, v) -> "${Json.quote(k)}:${Json.quote(v)}" } + "}}"
        }
        synchronized(store) {
            val tmp = File(store.path + ".tmp")
            tmp.writeText(json)
            if (!tmp.renameTo(store)) { store.delete(); tmp.renameTo(store) }
        }
    }

    private fun load() {
        val parsed = runCatching { Json.parse(store.readText()) as List<*> }.getOrNull() ?: return
        _items.value = parsed.mapNotNull { raw ->
            runCatching {
                val o = raw as Map<*, *>
                var state = State.valueOf(o["state"] as String)
                // Process was killed mid-download: queue it again; the engine resumes from fsync'd parts.
                if (state in setOf(State.PROBING, State.DOWNLOADING, State.MERGING)) state = State.QUEUED
                Item(
                    id = o["id"] as String, url = o["url"] as String, kind = Kind.valueOf(o["kind"] as String),
                    name = o["name"] as String, state = state,
                    total = (o["total"] as Number).toLong().takeIf { it >= 0 }, received = (o["received"] as Number).toLong(),
                    headers = (o["headers"] as Map<*, *>).entries.associate { (k, v) -> k as String to v as String },
                    publishedUri = o["uri"] as String?, error = o["error"] as String?, createdAt = (o["created"] as Number).toLong(),
                )
            }.getOrNull()
        }
    }

    companion object {
        fun guessKind(url: String): Kind =
            if (url.substringBefore('?').lowercase().endsWith(".m3u8")) Kind.HLS else Kind.FILE
    }
}
