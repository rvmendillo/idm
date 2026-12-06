package com.fluxget.app

import android.content.Intent
import android.graphics.Bitmap
import android.net.Uri
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import androidx.test.rule.GrantPermissionRule
import org.junit.Assume.assumeTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File

/** Captures store-style screenshots on the CI emulator (pulled as additional test output). */
@RunWith(AndroidJUnit4::class)
class ScreenshotTest {
    @get:Rule val notifications: GrantPermissionRule =
        if (android.os.Build.VERSION.SDK_INT >= 33) GrantPermissionRule.grant(android.Manifest.permission.POST_NOTIFICATIONS)
        else GrantPermissionRule.grant()

    private val instr = InstrumentationRegistry.getInstrumentation()
    private val args = InstrumentationRegistry.getArguments()
    private val port = args.getString("serverPort")
    private val app = instr.targetContext.applicationContext as FluxApp

    private fun shoot(name: String) {
        val dir = args.getString("additionalTestOutputDir")?.let(::File) ?: return
        dir.mkdirs()
        instr.waitForIdleSync()
        val bmp = instr.uiAutomation.takeScreenshot() ?: return
        File(dir, "$name.png").outputStream().use { bmp.compress(Bitmap.CompressFormat.PNG, 100, it) }
    }

    private fun open(intent: Intent) {
        intent.setClass(app, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        app.startActivity(intent)
    }

    @Test
    fun captureScreens() {
        assumeTrue(port != null)
        val base = "http://10.0.2.2:$port"
        app.repository.enqueue("$base/big.bin?delay=30")
        app.repository.enqueue("$base/clip.mp4")

        open(Intent(Intent.ACTION_VIEW, Uri.parse("$base/player.html")))
        Thread.sleep(6000)
        shoot("1-browser")

        open(Intent().putExtra(MainActivity.EXTRA_TAB, MainActivity.TAB_DOWNLOADS))
        Thread.sleep(3000)
        shoot("2-downloads")

        open(Intent().putExtra(MainActivity.EXTRA_TAB, 2))
        Thread.sleep(2000)
        shoot("3-settings")

        instr.uiAutomation.executeShellCommand("cmd statusbar expand-notifications").close()
        Thread.sleep(2000)
        shoot("4-notification")
        instr.uiAutomation.executeShellCommand("cmd statusbar collapse").close()
    }
}
