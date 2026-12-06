package com.fluxget.engine

import java.net.URI

enum class MediaKind { VIDEO, AUDIO, HLS, DASH, IMAGE, DOCUMENT, ARCHIVE, APP, OTHER }

data class Grabbed(val url: String, val kind: MediaKind, val name: String, val referer: String?, val mime: String? = null)

/**
 * Decides which requests a page makes are files worth offering ("grab all"), including media
 * that a player fetches with no visible download link.
 */
object Sniffer {
    private val video = setOf("mp4", "m4v", "webm", "mkv", "mov", "avi", "flv", "wmv", "3gp", "mpg", "mpeg")
    private val audio = setOf("mp3", "m4a", "aac", "wav", "flac", "ogg", "oga", "opus", "weba", "m4b")
    private val image = setOf("jpg", "jpeg", "png", "gif", "webp", "heic", "bmp", "tiff", "avif")
    private val docs = setOf("pdf", "epub", "mobi", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "csv", "txt", "rtf", "odt")
    private val archives = setOf("zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz", "iso", "img", "dmg")
    private val apps = setOf("apk", "apks", "xapk", "ipa", "exe", "msi", "deb")
    /** Pieces of a stream: offered via their playlist, not one by one. */
    private val streamPieces = setOf("ts", "m4s", "aac-seg", "cmfv", "cmfa")
    /** Query params players add per request; dropping them merges duplicates of one file. */
    private val volatileParams = setOf("range", "rn", "rbuf", "bytestart", "byteend", "_", "cb", "t")

    fun kindOf(url: String, mime: String? = null): MediaKind? {
        val m = mime?.substringBefore(';')?.trim()?.lowercase()
        when {
            m == null -> {}
            m.contains("mpegurl") -> return MediaKind.HLS
            m == "application/dash+xml" -> return MediaKind.DASH
            m.startsWith("video/") && m != "video/mp2t" -> return MediaKind.VIDEO
            m.startsWith("audio/") -> return MediaKind.AUDIO
            m == "application/pdf" || m == "application/epub+zip" -> return MediaKind.DOCUMENT
            m == "application/zip" || m == "application/x-7z-compressed" || m == "application/vnd.rar" -> return MediaKind.ARCHIVE
            m == "application/vnd.android.package-archive" -> return MediaKind.APP
        }
        val uri = runCatching { URI(url) }.getOrNull() ?: return null
        val scheme = uri.scheme?.lowercase()
        if (scheme != "http" && scheme != "https") return null
        val path = uri.rawPath.orEmpty().lowercase()
        val ext = path.substringAfterLast('/').substringAfterLast('.', "")
        // Players such as googlevideo's "videoplayback" put the type in the query.
        val query = uri.rawQuery.orEmpty().lowercase()
        if (path.endsWith("/videoplayback")) {
            return if (query.contains("mime=audio")) MediaKind.AUDIO else MediaKind.VIDEO
        }
        return when (ext) {
            "m3u8" -> MediaKind.HLS
            "mpd" -> MediaKind.DASH
            in video -> MediaKind.VIDEO
            in audio -> MediaKind.AUDIO
            in image -> MediaKind.IMAGE
            in docs -> MediaKind.DOCUMENT
            in archives -> MediaKind.ARCHIVE
            in apps -> MediaKind.APP
            else -> null
        }
    }

    fun isStreamPiece(url: String): Boolean {
        val path = runCatching { URI(url).rawPath }.getOrNull().orEmpty().lowercase()
        return path.substringAfterLast('.', "") in streamPieces
    }

    /** Canonical form used to de-duplicate repeated player requests for the same file. */
    fun canonical(url: String): String {
        val uri = runCatching { URI(url) }.getOrNull() ?: return url
        val q = uri.rawQuery?.split('&')?.filter { it.substringBefore('=').lowercase() !in volatileParams }?.joinToString("&")
        return URI(uri.scheme, uri.rawAuthority, uri.rawPath, null, null).toString().let { base ->
            if (q.isNullOrEmpty()) base else "$base?$q"
        }
    }
}

/** Thread-safe, de-duplicated list of what a page has loaded. Images are kept only when large-ish. */
class GrabList {
    private val items = LinkedHashMap<String, Grabbed>()

    @Synchronized
    fun offer(url: String, mime: String?, referer: String?, sizeHint: Long? = null): Boolean {
        if (Sniffer.isStreamPiece(url) && items.values.any { it.kind == MediaKind.HLS }) return false
        val kind = Sniffer.kindOf(url, mime) ?: return false
        if (kind == MediaKind.IMAGE && sizeHint != null && sizeHint < 50_000) return false
        val key = Sniffer.canonical(url)
        if (items.containsKey(key)) return false
        val name = FileNames.resolve(null, null, key, mime)
        items[key] = Grabbed(key, kind, name, referer, mime)
        return true
    }

    @Synchronized fun all(): List<Grabbed> = items.values.toList()
    @Synchronized fun clear() = items.clear()
    @Synchronized fun size() = items.size
}
