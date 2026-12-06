package com.fluxget.app.download

import android.content.ContentValues
import android.content.Context
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import com.fluxget.engine.FileNames
import java.io.File

/** Moves a finished file into the public Download/FluxGet folder so every file manager sees it. */
object Publisher {
    const val FOLDER = "FluxGet"

    fun mimeOf(name: String): String =
        MimeTypeMap.getSingleton().getMimeTypeFromExtension(name.substringAfterLast('.', "").lowercase())
            ?: "application/octet-stream"

    /** Returns a URI that can be opened with ACTION_VIEW. Falls back to the private copy on failure. */
    fun publish(context: Context, file: File): String = runCatching {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) publishMediaStore(context, file) else publishLegacy(context, file)
    }.getOrElse {
        FileProvider.getUriForFile(context, "${context.packageName}.files", file).toString()
    }

    @androidx.annotation.RequiresApi(Build.VERSION_CODES.Q)
    private fun publishMediaStore(context: Context, file: File): String {
        val resolver = context.contentResolver
        val values = ContentValues().apply {
            put(MediaStore.Downloads.DISPLAY_NAME, file.name)
            put(MediaStore.Downloads.MIME_TYPE, mimeOf(file.name))
            put(MediaStore.Downloads.RELATIVE_PATH, "${Environment.DIRECTORY_DOWNLOADS}/$FOLDER")
            put(MediaStore.Downloads.IS_PENDING, 1)
        }
        val uri: Uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
            ?: error("MediaStore insert failed")
        try {
            resolver.openOutputStream(uri)!!.use { out -> file.inputStream().use { it.copyTo(out, 1 shl 20) } }
            resolver.update(uri, ContentValues().apply { put(MediaStore.Downloads.IS_PENDING, 0) }, null, null)
        } catch (t: Throwable) {
            resolver.delete(uri, null, null)
            throw t
        }
        file.delete()
        return uri.toString()
    }

    @Suppress("DEPRECATION")
    private fun publishLegacy(context: Context, file: File): String {
        val dir = File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS), FOLDER).apply { mkdirs() }
        val dest = FileNames.unique(dir, file.name)
        if (!file.renameTo(dest)) { file.copyTo(dest); file.delete() }
        return FileProvider.getUriForFile(context, "${context.packageName}.files", dest).toString()
    }
}
