package com.fluxget.app.ui

import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import android.widget.Toast
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.OpenInNew
import androidx.compose.material.icons.filled.Pause
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.FloatingActionButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.fluxget.app.download.DownloadRepository
import com.fluxget.app.download.Item
import com.fluxget.app.download.Publisher
import com.fluxget.app.download.formatEta
import com.fluxget.engine.Format
import com.fluxget.engine.State

@Composable
fun DownloadsScreen(repo: DownloadRepository, modifier: Modifier) {
    val items by repo.items.collectAsState()
    var adding by remember { mutableStateOf(false) }
    var confirmRemove by remember { mutableStateOf<Item?>(null) }

    Box(modifier) {
        if (items.isEmpty()) {
            Text("No downloads yet.\nBrowse to a page and tap Grab, or tap + to paste a link.",
                modifier = Modifier.align(Alignment.Center).padding(32.dp), style = MaterialTheme.typography.bodyLarge)
        } else {
            LazyColumn(Modifier.fillMaxSize(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                item {
                    Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                        Text("Downloads", style = MaterialTheme.typography.headlineSmall, modifier = Modifier.weight(1f))
                        TextButton(onClick = repo::clearFinished) { Text("Clear finished") }
                    }
                }
                items(items, key = { it.id }) { item -> DownloadCard(item, repo, onRemove = { confirmRemove = item }) }
                item { Box(Modifier.padding(40.dp)) }
            }
        }
        FloatingActionButton(onClick = { adding = true }, modifier = Modifier.align(Alignment.BottomEnd).padding(16.dp)) {
            Icon(Icons.Default.Add, "Add download")
        }
    }

    if (adding) AddDialog(onDismiss = { adding = false }) { urls -> urls.forEach { repo.enqueue(it) }; adding = false }

    confirmRemove?.let { item ->
        AlertDialog(
            onDismissRequest = { confirmRemove = null },
            title = { Text("Remove download?") },
            text = { Text(if (item.state == State.COMPLETED) "${item.name} stays in Download/FluxGet." else "Downloaded parts of ${item.name} will be deleted.") },
            confirmButton = { Button(onClick = { repo.remove(item.id); confirmRemove = null }) { Text("Remove") } },
            dismissButton = { TextButton(onClick = { confirmRemove = null }) { Text("Cancel") } },
        )
    }
}

@Composable
private fun DownloadCard(item: Item, repo: DownloadRepository, onRemove: () -> Unit) {
    val context = LocalContext.current
    var expanded by remember { mutableStateOf(false) }
    Card(Modifier.fillMaxWidth().padding(horizontal = 12.dp).clickable { expanded = !expanded }) {
        Column(Modifier.padding(12.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Column(Modifier.weight(1f)) {
                    Text(item.name, style = MaterialTheme.typography.titleSmall, maxLines = 2, overflow = TextOverflow.Ellipsis)
                    Text(status(item), style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
                when (item.state) {
                    State.DOWNLOADING, State.PROBING, State.QUEUED ->
                        IconButton(onClick = { repo.pause(item.id) }) { Icon(Icons.Default.Pause, "Pause") }
                    State.PAUSED, State.FAILED ->
                        IconButton(onClick = { repo.resume(item.id) }) { Icon(Icons.Default.PlayArrow, "Resume") }
                    State.COMPLETED -> IconButton(onClick = {
                        val uri = item.publishedUri ?: return@IconButton
                        try {
                            context.startActivity(Intent(Intent.ACTION_VIEW).setDataAndType(Uri.parse(uri), Publisher.mimeOf(item.name))
                                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION))
                        } catch (_: ActivityNotFoundException) {
                            Toast.makeText(context, "No app can open this file type", Toast.LENGTH_SHORT).show()
                        }
                    }) { Icon(Icons.Default.OpenInNew, "Open") }
                    else -> {}
                }
                if (item.isActive || item.state == State.PAUSED) {
                    IconButton(onClick = { repo.cancel(item.id) }) { Icon(Icons.Default.Close, "Cancel") }
                } else {
                    IconButton(onClick = onRemove) { Icon(Icons.Default.Delete, "Remove") }
                }
            }
            val f = item.fraction
            if (item.state != State.COMPLETED && item.state != State.CANCELLED) {
                if (f != null) LinearProgressIndicator(progress = { f.toFloat() }, modifier = Modifier.fillMaxWidth().padding(top = 6.dp))
                else if (item.isActive) LinearProgressIndicator(modifier = Modifier.fillMaxWidth().padding(top = 6.dp))
            }
            item.error?.takeIf { item.state == State.FAILED }?.let {
                Text(it, color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall)
            }
            // Per-connection bars, shown until the parts are joined.
            if (expanded && item.segments.size > 1 && item.state != State.COMPLETED) {
                Text("${item.segments.count { !it.isComplete }} of ${item.segments.size} connections active",
                    style = MaterialTheme.typography.labelSmall, modifier = Modifier.padding(top = 8.dp))
                item.segments.sortedBy { it.start }.take(64).forEach { s ->
                    Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.padding(top = 2.dp)) {
                        Text("#${s.id + 1}", style = MaterialTheme.typography.labelSmall, fontFamily = FontFamily.Monospace,
                            modifier = Modifier.width(36.dp))
                        LinearProgressIndicator(progress = { s.fraction.toFloat() }, modifier = Modifier.weight(1f),
                            color = if (s.isComplete) Color(0xFF16A34A) else MaterialTheme.colorScheme.primary)
                        Text(if (s.isComplete) "done" else Format.speed(s.bytesPerSecond), style = MaterialTheme.typography.labelSmall,
                            fontFamily = FontFamily.Monospace, modifier = Modifier.width(84.dp).padding(start = 6.dp))
                    }
                }
            }
        }
    }
}

private fun status(i: Item): String {
    val got = Format.bytes(i.received)
    val of = i.total?.let { " of ${Format.bytes(it)}" } ?: ""
    return when (i.state) {
        State.QUEUED -> "Queued"
        State.PROBING -> "Connecting…"
        State.DOWNLOADING -> "$got$of · ${Format.speed(i.speed)}" + (i.eta?.let { " · ${formatEta(it)} left" } ?: "")
        State.PAUSED -> "Paused · $got$of"
        State.MERGING -> "Joining ${i.segments.size} parts…"
        State.COMPLETED -> "Done · ${i.total?.let(Format::bytes) ?: got}"
        State.FAILED -> "Failed · $got$of"
        State.CANCELLED -> "Cancelled"
    }
}

@Composable
private fun AddDialog(onDismiss: () -> Unit, onAdd: (List<String>) -> Unit) {
    var text by remember { mutableStateOf("") }
    val urls = text.lines().map { it.trim() }.filter { it.startsWith("http://") || it.startsWith("https://") }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Add downloads") },
        text = { OutlinedTextField(value = text, onValueChange = { text = it }, label = { Text("Links, one per line") }, minLines = 3) },
        confirmButton = { Button(enabled = urls.isNotEmpty(), onClick = { onAdd(urls) }) { Text("Download ${urls.size}") } },
        dismissButton = { TextButton(onClick = onDismiss) { Text("Cancel") } },
    )
}
