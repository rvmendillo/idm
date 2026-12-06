package com.fluxget.app

import android.app.NotificationManager
import android.net.Uri
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.fluxget.app.browser.BrowserController
import com.fluxget.app.download.Item
import com.fluxget.engine.MediaKind
import com.fluxget.engine.State
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Rule
import org.junit.Test
import androidx.test.rule.GrantPermissionRule
import org.junit.runner.RunWith
import java.security.MessageDigest

/**
 * Runs on an emulator against scripts/range_server.py on the host (reachable as 10.0.2.2).
 * CI passes: serverPort, bigSha256 (SHA-256 of big.bin).
 */
@RunWith(AndroidJUnit4::class)
class DeviceTest {
    // Users grant this from the first-launch prompt; CI has nobody to tap "Allow".
    @get:Rule val notifications: GrantPermissionRule =
        if (android.os.Build.VERSION.SDK_INT >= 33) GrantPermissionRule.grant(android.Manifest.permission.POST_NOTIFICATIONS)
        else GrantPermissionRule.grant()

    private val instr = InstrumentationRegistry.getInstrumentation()
    private val app = instr.targetContext.applicationContext as FluxApp
    private val repo = app.repository
    private val args = InstrumentationRegistry.getArguments()
    private val port = args.getString("serverPort")
    private fun url(p: String) = "http://10.0.2.2:$port$p"

    private fun waitFor(timeoutMs: Long, what: String, cond: () -> Boolean) {
        val end = System.currentTimeMillis() + timeoutMs
        while (!cond()) {
            assertTrue("timed out waiting for $what", System.currentTimeMillis() < end)
            Thread.sleep(100)
        }
    }

    private fun item(id: String): Item = repo.find(id)!!

    private fun sha256(uri: String): String {
        val md = MessageDigest.getInstance("SHA-256")
        app.contentResolver.openInputStream(Uri.parse(uri))!!.use { input ->
            val buf = ByteArray(1 shl 16)
            while (true) { val n = input.read(buf); if (n < 0) break; md.update(buf, 0, n) }
        }
        return md.digest().joinToString("") { "%02x".format(it) }
    }

    @Test
    fun downloadRunsInForegroundServiceShowsNotificationAndPublishes() {
        assumeTrue(port != null)
        val id = repo.enqueue(url("/big.bin?delay=4"))
        waitFor(30_000, "downloading") { item(id).state == State.DOWNLOADING && item(id).received > 0 }

        // Progress is in the notification shade while running.
        val nm = app.getSystemService(NotificationManager::class.java)
        waitFor(10_000, "progress notification") {
            nm.activeNotifications.any { it.id == id.hashCode() && it.notification.extras.getInt("android.progressMax") == 1000 }
        }
        assertTrue("multi-connection", item(id).segments.size > 1)

        waitFor(180_000, "completed") { item(id).state == State.COMPLETED && item(id).publishedUri != null }
        assertEquals(args.getString("bigSha256"), sha256(item(id).publishedUri!!))
    }

    @Test
    fun pauseAndResumeKeepsFileIntact() {
        assumeTrue(port != null)
        val id = repo.enqueue(url("/big.bin?delay=8"))
        waitFor(30_000, "some progress") { item(id).received > 2_000_000 }
        repo.pause(id)
        waitFor(10_000, "paused") { item(id).state == State.PAUSED }
        val before = item(id).received
        Thread.sleep(1500)
        assertEquals("no bytes while paused", before, item(id).received)
        repo.resume(id)
        waitFor(180_000, "completed") { item(id).state == State.COMPLETED && item(id).publishedUri != null }
        assertEquals(args.getString("bigSha256"), sha256(item(id).publishedUri!!))
    }

    @Test
    fun browserFindsVideoThatHasNoDownloadLink() {
        assumeTrue(port != null)
        lateinit var browser: BrowserController
        instr.runOnMainSync {
            browser = BrowserController(app, repo)
            browser.webView.loadUrl(url("/player.html"))
        }
        // The page has a <video> with no link, and a script player that fetches an HLS playlist.
        waitFor(30_000, "grabbed media") {
            val g = browser.grabs.all()
            g.any { it.kind == MediaKind.VIDEO && it.url.endsWith("/clip.mp4") } && g.any { it.kind == MediaKind.HLS }
        }
        val g = browser.grabs.all()
        assertTrue("HLS segments are not listed one by one: $g", g.none { it.url.endsWith(".ts") })
        instr.runOnMainSync { browser.destroy() }
    }
}
