package com.fluxget.app

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Download
import androidx.compose.material.icons.filled.Public
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material3.Badge
import androidx.compose.material3.BadgedBox
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.core.content.ContextCompat
import com.fluxget.app.browser.BrowserController
import com.fluxget.app.ui.BrowserScreen
import com.fluxget.app.ui.DownloadsScreen
import com.fluxget.app.ui.SettingsScreen

class MainActivity : ComponentActivity() {
    companion object {
        const val EXTRA_TAB = "tab"
        const val TAB_BROWSER = 0
        const val TAB_DOWNLOADS = 1
    }

    private var tab by mutableIntStateOf(TAB_BROWSER)
    private lateinit var browser: BrowserController
    private val repo get() = (application as FluxApp).repository

    private val notificationPermission = registerForActivityResult(ActivityResultContracts.RequestPermission()) {}

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        browser = BrowserController(this, repo)
        Ads.init(this)
        askNotificationPermission()
        if (savedInstanceState == null) {
            if (!handle(intent)) browser.load(Prefs.homePage(this))
        } else {
            browser.webView.restoreState(savedInstanceState)
        }
        // Resume anything that was running when the process died.
        if (repo.hasActive) com.fluxget.app.download.DownloadService.ensureRunning(this)

        setContent { App() }
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        browser.webView.saveState(outState)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handle(intent)
    }

    override fun onDestroy() {
        browser.destroy()
        super.onDestroy()
    }

    /** Opens web links in the browser tab; shared text containing a URL is downloaded directly. */
    private fun handle(intent: Intent?): Boolean {
        intent ?: return false
        intent.getIntExtra(EXTRA_TAB, -1).takeIf { it >= 0 }?.let { tab = it; return true }
        when (intent.action) {
            Intent.ACTION_VIEW -> intent.dataString?.let { browser.load(it); tab = TAB_BROWSER; return true }
            Intent.ACTION_SEND -> {
                val text = intent.getStringExtra(Intent.EXTRA_TEXT) ?: return false
                val link = Regex("""https?://\S+""").find(text)?.value ?: return false
                repo.enqueue(link)
                tab = TAB_DOWNLOADS
                return true
            }
        }
        return false
    }

    private fun askNotificationPermission() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
            notificationPermission.launch(Manifest.permission.POST_NOTIFICATIONS)
        }
    }

    @Composable
    private fun App() {
        val dark = isSystemInDarkTheme()
        val brand = Color(0xFF6D28D9)
        val scheme = if (dark) darkColorScheme(primary = Color(0xFFB794F6)) else lightColorScheme(primary = brand)
        val items by repo.items.collectAsState()
        val active = items.count { it.isActive }
        MaterialTheme(colorScheme = scheme) {
            Scaffold(
                bottomBar = {
                    if (browser.fullscreenView == null) Column {
                        Ads.Banner()
                        NavigationBar {
                            NavigationBarItem(selected = tab == TAB_BROWSER, onClick = { tab = TAB_BROWSER },
                                icon = { Icon(Icons.Default.Public, null) }, label = { Text("Browser") })
                            NavigationBarItem(selected = tab == TAB_DOWNLOADS, onClick = { tab = TAB_DOWNLOADS },
                                icon = {
                                    BadgedBox(badge = { if (active > 0) Badge { Text("$active") } }) { Icon(Icons.Default.Download, null) }
                                }, label = { Text("Downloads") })
                            NavigationBarItem(selected = tab == 2, onClick = { tab = 2 },
                                icon = { Icon(Icons.Default.Settings, null) }, label = { Text("Settings") })
                        }
                    }
                },
            ) { padding ->
                val m = Modifier.fillMaxSize().padding(padding)
                when (tab) {
                    TAB_BROWSER -> BrowserScreen(browser, m)
                    TAB_DOWNLOADS -> DownloadsScreen(repo, m)
                    else -> SettingsScreen(m)
                }
            }
        }
    }
}
