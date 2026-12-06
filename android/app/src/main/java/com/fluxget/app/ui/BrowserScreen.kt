package com.fluxget.app.ui

import android.content.ClipData
import android.content.ClipboardManager
import android.view.ViewGroup
import android.widget.FrameLayout
import android.widget.Toast
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.ArrowForward
import androidx.compose.material.icons.filled.Archive
import androidx.compose.material.icons.filled.Audiotrack
import androidx.compose.material.icons.filled.Description
import androidx.compose.material.icons.filled.Download
import androidx.compose.material.icons.filled.Image
import androidx.compose.material.icons.filled.InsertDriveFile
import androidx.compose.material.icons.filled.Movie
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material.icons.filled.Computer
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material.icons.filled.Stream
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.Checkbox
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExtendedFloatingActionButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.ListItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import com.fluxget.app.browser.BrowserController
import com.fluxget.engine.Grabbed
import com.fluxget.engine.MediaKind

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun BrowserScreen(b: BrowserController, modifier: Modifier) {
    val context = LocalContext.current
    var address by remember { mutableStateOf("") }
    var editing by remember { mutableStateOf(false) }
    var showGrabs by remember { mutableStateOf(false) }

    LaunchedEffect(b.url) { if (!editing) address = b.url }
    LaunchedEffect(b.message) {
        b.message?.let { Toast.makeText(context, it, Toast.LENGTH_SHORT).show(); b.message = null }
    }
    BackHandler(enabled = b.fullscreenView != null) { b.exitFullscreen() }
    BackHandler(enabled = b.fullscreenView == null && b.canGoBack) { b.back() }

    Box(modifier) {
        Column(Modifier.fillMaxSize()) {
            Row(Modifier.fillMaxWidth().padding(horizontal = 4.dp), verticalAlignment = Alignment.CenterVertically) {
                IconButton(onClick = b::back, enabled = b.canGoBack) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "Back") }
                IconButton(onClick = b::forward, enabled = b.canGoForward) { Icon(Icons.AutoMirrored.Filled.ArrowForward, "Forward") }
                OutlinedTextField(
                    value = address,
                    onValueChange = { address = it; editing = true },
                    singleLine = true,
                    placeholder = { Text("Search or enter address") },
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri, imeAction = ImeAction.Go),
                    keyboardActions = KeyboardActions(onGo = { editing = false; b.load(address); b.webView.requestFocus() }),
                    modifier = Modifier.weight(1f).padding(vertical = 4.dp),
                )
                var menu by remember { mutableStateOf(false) }
                Box {
                    IconButton(onClick = { menu = true }) { Icon(Icons.Default.MoreVert, "Page options") }
                    DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                        DropdownMenuItem(text = { Text("Reload") }, leadingIcon = { Icon(Icons.Default.Refresh, null) },
                            onClick = { menu = false; b.reload() })
                        DropdownMenuItem(
                            text = { Text("Desktop site") },
                            leadingIcon = { Icon(Icons.Default.Computer, null) },
                            trailingIcon = { Checkbox(checked = b.desktop, onCheckedChange = null) },
                            onClick = { menu = false; b.setDesktopMode(!b.desktop) })
                    }
                }
            }
            if (b.progress < 100) LinearProgressIndicator(progress = { b.progress / 100f }, modifier = Modifier.fillMaxWidth())
            AndroidView(
                factory = { b.webView.also { (it.parent as? ViewGroup)?.removeView(it) } },
                modifier = Modifier.weight(1f).fillMaxWidth(),
            )
        }
        // Fullscreen video sits on top; the WebView stays attached underneath so playback continues.
        b.fullscreenView?.let { v ->
            AndroidView(
                factory = { FrameLayout(it).apply { setBackgroundColor(android.graphics.Color.BLACK); (v.parent as? ViewGroup)?.removeView(v); addView(v) } },
                modifier = Modifier.fillMaxSize(),
            )
        }
        if (b.grabCount > 0 && b.fullscreenView == null) {
            ExtendedFloatingActionButton(
                onClick = { showGrabs = true },
                icon = { Icon(Icons.Default.Download, null) },
                text = { Text("Grab ${b.grabCount}") },
                modifier = Modifier.align(Alignment.BottomEnd).padding(16.dp),
            )
        }
    }

    if (showGrabs) {
        val list = remember(b.grabCount) { b.grabs.all() }
        val selected = remember { mutableStateListOf<String>() }
        ModalBottomSheet(onDismissRequest = { showGrabs = false }) {
            Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp), verticalAlignment = Alignment.CenterVertically) {
                Text("Files on this page", style = MaterialTheme.typography.titleMedium, modifier = Modifier.weight(1f))
                TextButton(onClick = {
                    if (selected.size == list.size) selected.clear() else { selected.clear(); selected.addAll(list.map { it.url }) }
                }) { Text(if (selected.size == list.size) "None" else "All") }
            }
            LazyColumn(Modifier.weight(1f, fill = false)) {
                items(list, key = { it.url }) { g ->
                    ListItem(
                        leadingContent = { Icon(iconFor(g.kind), null) },
                        headlineContent = { Text(g.name, maxLines = 1, overflow = TextOverflow.Ellipsis) },
                        supportingContent = { Text(label(g) + " · " + g.url, maxLines = 1, overflow = TextOverflow.Ellipsis) },
                        trailingContent = {
                            Checkbox(checked = g.url in selected, onCheckedChange = { on -> if (on) selected.add(g.url) else selected.remove(g.url) })
                        },
                    )
                }
            }
            Row(Modifier.fillMaxWidth().padding(16.dp)) {
                Spacer(Modifier.weight(1f))
                Button(enabled = selected.isNotEmpty(), onClick = {
                    val errors = list.filter { it.url in selected }.mapNotNull { b.download(it) }.distinct()
                    Toast.makeText(context, errors.firstOrNull() ?: "Started ${selected.size} downloads", Toast.LENGTH_LONG).show()
                    showGrabs = false
                }) { Text("Download ${selected.size}") }
            }
        }
    }

    b.longPress?.let { lp ->
        AlertDialog(
            onDismissRequest = { b.longPress = null },
            title = { Text(if (lp.isImage) "Image" else "Link", maxLines = 1) },
            text = { Text(lp.url, maxLines = 4, overflow = TextOverflow.Ellipsis) },
            confirmButton = { Button(onClick = { b.downloadLink(lp.url); b.longPress = null }) { Text("Download with FluxGet") } },
            dismissButton = {
                Row {
                    TextButton(onClick = {
                        context.getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newPlainText("link", lp.url))
                        b.longPress = null
                    }) { Text("Copy") }
                    Spacer(Modifier.width(4.dp))
                    TextButton(onClick = { b.load(lp.url); b.longPress = null }) { Text("Open") }
                }
            },
        )
    }
}

private fun iconFor(k: MediaKind) = when (k) {
    MediaKind.VIDEO -> Icons.Default.Movie
    MediaKind.HLS, MediaKind.DASH -> Icons.Default.Stream
    MediaKind.AUDIO -> Icons.Default.Audiotrack
    MediaKind.IMAGE -> Icons.Default.Image
    MediaKind.DOCUMENT -> Icons.Default.Description
    MediaKind.ARCHIVE, MediaKind.APP -> Icons.Default.Archive
    MediaKind.OTHER -> Icons.Default.InsertDriveFile
}

private fun label(g: Grabbed) = when (g.kind) {
    MediaKind.HLS -> "Stream (HLS)"
    MediaKind.DASH -> "Stream (DASH, not supported)"
    else -> g.kind.name.lowercase().replaceFirstChar { it.uppercase() }
}
