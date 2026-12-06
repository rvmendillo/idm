package com.fluxget.engine

import java.io.File

enum class State { QUEUED, PROBING, DOWNLOADING, PAUSED, MERGING, COMPLETED, FAILED, CANCELLED }

/** One connection's range. [received] bytes of it are on disk (and fsync'd up to [committed]). */
data class Segment(
    val id: Int,
    val start: Long,
    var end: Long,
    var received: Long = 0,
    var committed: Long = 0,
    var retries: Int = 0,
    var bytesPerSecond: Double = 0.0,
) {
    val length: Long get() = end - start + 1
    val isComplete: Boolean get() = received >= length
    val fraction: Double get() = if (length <= 0) 1.0 else (received.toDouble() / length).coerceAtMost(1.0)
}

data class Snapshot(
    val id: String,
    val url: String,
    val fileName: String,
    val state: State,
    val totalBytes: Long?,
    val receivedBytes: Long,
    val bytesPerSecond: Double,
    val segments: List<Segment>,
    val supportsRanges: Boolean,
    val output: File?,
    val error: String?,
) {
    val fraction: Double? get() = totalBytes?.takeIf { it > 0 }?.let { (receivedBytes.toDouble() / it).coerceAtMost(1.0) }
    val etaSeconds: Double? get() = if (totalBytes == null || bytesPerSecond < 1) null
        else (totalBytes - receivedBytes).coerceAtLeast(0) / bytesPerSecond
}

data class DownloadSpec(
    val url: String,
    val directory: File,
    val fileName: String? = null,
    val headers: Map<String, String> = emptyMap(),
    /** Upper bound on parallel connections (1..[Planner.MAX_CONNECTIONS]). */
    val connections: Int = Planner.MAX_CONNECTIONS,
    /** Smallest range worth its own connection. [Planner.AUTO_MIN_SEGMENT] = "use only as many as needed". */
    val minSegment: Long = Planner.AUTO_MIN_SEGMENT,
)

class HttpStatusException(val code: Int) : Exception("Server returned HTTP $code")
class SizeMismatchException(expected: Long, actual: Long) : Exception("Size mismatch: expected $expected bytes, got $actual")

object Planner {
    const val MAX_CONNECTIONS = 64
    /** Auto mode: one connection per MB, so only files of 64 MB or more use all 64. */
    const val AUTO_MIN_SEGMENT = 1L shl 20
    /** Custom mode: a chosen connection count is honoured down to 256 KB ranges. */
    const val CUSTOM_MIN_SEGMENT = 256L shl 10

    fun plan(total: Long, connections: Int, minSegment: Long = AUTO_MIN_SEGMENT): List<Pair<Long, Long>> {
        if (total <= 0) return emptyList()
        val clamped = connections.coerceIn(1, MAX_CONNECTIONS)
        val bySize = (total / minSegment.coerceAtLeast(1)).coerceIn(1, clamped.toLong()).toInt()
        val count = minOf(clamped, bySize)
        val base = total / count
        val extra = total % count
        var cursor = 0L
        return (0 until count).map { i ->
            val size = base + if (i < extra) 1 else 0
            val r = cursor to cursor + size - 1
            cursor += size
            r
        }
    }
}

object Format {
    fun bytes(n: Long): String {
        val units = arrayOf("B", "KB", "MB", "GB", "TB")
        var v = n.toDouble()
        var u = 0
        while (v >= 1024 && u < units.size - 1) { v /= 1024; u++ }
        return if (u == 0) "$n B" else String.format(java.util.Locale.US, "%.1f %s", v, units[u])
    }

    fun speed(bps: Double): String = bytes(bps.toLong()) + "/s"
}

/** Sliding-window speed meter. Not thread-safe: callers synchronize. */
class SpeedMeter(private val windowMs: Long = 3000) {
    private val samples = ArrayDeque<Pair<Long, Long>>()

    fun record(bytes: Long, nowMs: Long) {
        samples.addLast(nowMs to bytes)
        while (samples.isNotEmpty() && samples.first().first < nowMs - windowMs) samples.removeFirst()
    }

    fun bytesPerSecond(nowMs: Long): Double {
        val recent = samples.filter { it.first >= nowMs - windowMs }
        if (recent.isEmpty()) return 0.0
        val span = maxOf(nowMs - recent.first().first, 250L)
        return recent.sumOf { it.second } * 1000.0 / span
    }
}
