package com.fluxget.app.ui

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Slider
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import com.fluxget.app.BuildConfig
import com.fluxget.app.Prefs
import com.fluxget.engine.Planner
import kotlin.math.roundToInt

@Composable
fun SettingsScreen(modifier: Modifier) {
    val c = LocalContext.current
    var auto by remember { mutableStateOf(Prefs.autoConnections(c)) }
    var connections by remember { mutableFloatStateOf(Prefs.connections(c).toFloat()) }
    var simultaneous by remember { mutableFloatStateOf(Prefs.maxSimultaneous(c).toFloat()) }

    Column(modifier.verticalScroll(rememberScrollState()).padding(16.dp)) {
        Text("Settings", style = MaterialTheme.typography.headlineSmall)

        Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.padding(top = 16.dp)) {
            Column(Modifier.weight(1f)) {
                Text("Automatic connections", style = MaterialTheme.typography.titleMedium)
                Text("Up to ${Planner.MAX_CONNECTIONS}, one per MB of file, so small files don't open connections they don't need.",
                    style = MaterialTheme.typography.bodySmall)
            }
            Switch(checked = auto, onCheckedChange = { auto = it; Prefs.setAutoConnections(c, it) })
        }
        if (!auto) {
            Text("Connections per download: ${connections.roundToInt()}", modifier = Modifier.padding(top = 12.dp))
            Slider(value = connections, onValueChange = { connections = it },
                onValueChangeFinished = { Prefs.setConnections(c, connections.roundToInt()) },
                valueRange = 1f..Planner.MAX_CONNECTIONS.toFloat(), steps = Planner.MAX_CONNECTIONS - 2)
            Text("Some servers limit connections per user. Lower this if a site returns errors.", style = MaterialTheme.typography.bodySmall)
        }
        HorizontalDivider(Modifier.padding(vertical = 16.dp))
        Text("Simultaneous downloads: ${simultaneous.roundToInt()}")
        Slider(value = simultaneous, onValueChange = { simultaneous = it },
            onValueChangeFinished = { Prefs.setMaxSimultaneous(c, simultaneous.roundToInt()) }, valueRange = 1f..10f, steps = 8)
        HorizontalDivider(Modifier.padding(vertical = 16.dp))
        Text("Files are saved to Download/FluxGet.", style = MaterialTheme.typography.bodyMedium)
        Text("Downloads keep running in the background and show progress in the notification shade. " +
            "Interrupted downloads resume from the last saved point.", style = MaterialTheme.typography.bodySmall,
            modifier = Modifier.padding(top = 4.dp))
        if (BuildConfig.HAS_ADS) com.fluxget.app.Ads.RewardSection()
        Text("Version ${BuildConfig.VERSION_NAME}" + if (BuildConfig.HAS_ADS) " (free, ad-supported)" else "",
            style = MaterialTheme.typography.labelSmall, modifier = Modifier.padding(top = 24.dp))
    }
}
