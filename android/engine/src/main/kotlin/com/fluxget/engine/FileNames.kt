package com.fluxget.engine

import java.io.File
import java.net.URI
import java.net.URLDecoder

object FileNames {
    fun fromContentDisposition(header: String?): String? {
        if (header.isNullOrBlank()) return null
        val parts = header.split(';').map { it.trim() }
        parts.firstOrNull { it.lowercase().startsWith("filename*=") }?.let { p ->
            val v = p.substringAfter('=').trim('"')
            val encoded = v.split('\'', limit = 3).let { if (it.size == 3) it[2] else v }
            runCatching { URLDecoder.decode(encoded.replace("+", "%2B"), "UTF-8") }.getOrNull()
                ?.let(::sanitize)?.let { return it }
        }
        parts.firstOrNull { it.lowercase().startsWith("filename=") }?.let { p ->
            sanitize(p.substringAfter('=').trim().trim('"'))?.let { return it }
        }
        return null
    }

    fun resolve(suggested: String?, contentDisposition: String?, url: String, mimeType: String?): String {
        suggested?.let(::sanitize)?.let { return it }
        fromContentDisposition(contentDisposition)?.let { return it }
        val path = runCatching { URI(url).rawPath }.getOrNull().orEmpty()
        val last = runCatching { URLDecoder.decode(path.substringAfterLast('/').replace("+", "%2B"), "UTF-8") }.getOrNull()
        val ext = extensionFor(mimeType)
        last?.let(::sanitize)?.let { name ->
            return if (!name.contains('.') && ext != null) "$name.$ext" else name
        }
        val host = runCatching { URI(url).host }.getOrNull() ?: "download"
        return if (ext != null) "$host.$ext" else host
    }

    fun sanitize(raw: String): String? {
        var name = raw.map { c -> if (c in "/\\:*?\"<>|" || c.code < 32) '_' else c }.joinToString("").trim()
        name = name.trimStart('.')
        if (name.toByteArray().size > 200) {
            val ext = name.substringAfterLast('.', "")
            val stem = name.removeSuffix(".$ext").take(150)
            name = if (ext.isEmpty() || ext.length > 10) stem else "$stem.$ext"
        }
        return name.ifEmpty { null }
    }

    fun unique(dir: File, name: String): File {
        var f = File(dir, name)
        if (!f.exists()) return f
        val dot = name.lastIndexOf('.')
        val stem = if (dot > 0) name.substring(0, dot) else name
        val ext = if (dot > 0) name.substring(dot) else ""
        var i = 1
        while (f.exists()) { f = File(dir, "$stem ($i)$ext"); i++ }
        return f
    }

    fun extensionFor(mime: String?): String? = when (mime?.substringBefore(';')?.trim()?.lowercase()) {
        "application/pdf" -> "pdf"; "application/zip" -> "zip"; "application/json" -> "json"
        "application/vnd.android.package-archive" -> "apk"; "application/x-7z-compressed" -> "7z"
        "application/vnd.rar" -> "rar"; "application/gzip" -> "gz"; "application/epub+zip" -> "epub"
        "video/mp4" -> "mp4"; "video/webm" -> "webm"; "video/x-matroska" -> "mkv"; "video/quicktime" -> "mov"
        "video/mp2t" -> "ts"; "audio/mpeg" -> "mp3"; "audio/mp4" -> "m4a"; "audio/aac" -> "aac"
        "audio/ogg" -> "ogg"; "audio/flac" -> "flac"; "audio/wav" -> "wav"
        "image/jpeg" -> "jpg"; "image/png" -> "png"; "image/gif" -> "gif"; "image/webp" -> "webp"
        "text/plain" -> "txt"; "text/csv" -> "csv"
        else -> null
    }
}
