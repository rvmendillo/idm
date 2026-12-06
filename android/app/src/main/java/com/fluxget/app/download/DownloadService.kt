package com.fluxget.app.download

import android.annotation.SuppressLint
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import com.fluxget.app.FluxApp
import com.fluxget.app.MainActivity
import com.fluxget.app.R
import com.fluxget.engine.Format
import com.fluxget.engine.State
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

/**
 * Foreground service that keeps downloads running while the app is in the background or closed,
 * and shows each download's progress, speed and pause/cancel buttons in the notification shade.
 */
class DownloadService : Service() {
    companion object {
        const val CHANNEL_PROGRESS = "progress"
        const val CHANNEL_DONE = "done"
        private const val SUMMARY_ID = 1
        private const val GROUP = "fluxget.downloads"
        const val ACTION_PAUSE = "com.fluxget.PAUSE"
        const val ACTION_RESUME = "com.fluxget.RESUME"
        const val ACTION_CANCEL = "com.fluxget.CANCEL"
        const val ACTION_PAUSE_ALL = "com.fluxget.PAUSE_ALL"
        const val EXTRA_ID = "id"

        fun createChannels(context: Context) {
            val nm = context.getSystemService(NotificationManager::class.java)
            nm.createNotificationChannel(NotificationChannel(CHANNEL_PROGRESS, context.getString(R.string.channel_progress),
                NotificationManager.IMPORTANCE_LOW).apply { setShowBadge(false) })
            nm.createNotificationChannel(NotificationChannel(CHANNEL_DONE, context.getString(R.string.channel_done),
                NotificationManager.IMPORTANCE_DEFAULT))
        }

        /** Starts the service if anything is queued. Safe to call from anywhere. */
        fun ensureRunning(context: Context) {
            try {
                ContextCompat.startForegroundService(context, Intent(context, DownloadService::class.java))
            } catch (_: IllegalStateException) {
                // Android 12+ refuses FGS starts from the background; the queue keeps its state and
                // resumes when the app is next opened.
            }
        }
    }

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private var loop: Job? = null
    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null
    private val shown = HashSet<String>()
    private val notifiedDone = HashSet<String>()

    private val repo get() = (application as FluxApp).repository

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // Must call startForeground promptly after startForegroundService.
        startForegroundCompat(summary())
        val id = intent?.getStringExtra(EXTRA_ID)
        when (intent?.action) {
            ACTION_PAUSE -> id?.let(repo::pause)
            ACTION_RESUME -> id?.let(repo::resume)
            ACTION_CANCEL -> id?.let(repo::cancel)
            ACTION_PAUSE_ALL -> repo.pauseAll()
        }
        repo.pump()
        acquireLocks()
        if (loop?.isActive != true) loop = scope.launch { updateLoop() }
        return START_STICKY
    }

    /** Android 15+: dataSync services have a daily time limit. Pause cleanly; parts stay resumable. */
    override fun onTimeout(startId: Int, fgsType: Int) {
        repo.pauseAll()
        stopEverything()
    }

    override fun onDestroy() {
        scope.cancel()
        releaseLocks()
        super.onDestroy()
    }

    private suspend fun updateLoop() {
        var idleTicks = 0
        while (scope.isActive) {
            val nm = NotificationManagerCompat.from(this)
            val items = repo.items.value
            val visible = items.filter { it.isActive || it.state == State.PAUSED && it.id in shown }
            for (item in visible) {
                notifySafe(nm, item.id.hashCode(), itemNotification(item))
                shown.add(item.id)
            }
            for (item in items) {
                if (item.id in shown && !item.isActive && item.state != State.PAUSED) {
                    nm.cancel(item.id.hashCode())
                    shown.remove(item.id)
                    if (item.state == State.COMPLETED && notifiedDone.add(item.id)) notifySafe(nm, item.id.hashCode() + 7, doneNotification(item))
                    if (item.state == State.FAILED && notifiedDone.add(item.id)) notifySafe(nm, item.id.hashCode() + 7, failedNotification(item))
                }
            }
            if (items.none { it.isActive }) {
                if (++idleTicks >= 2) { stopEverything(); return }
            } else {
                idleTicks = 0
                notifySafe(nm, SUMMARY_ID, summary())
            }
            delay(1000)
        }
    }

    private fun stopEverything() {
        releaseLocks()
        // Keep paused notifications (with Resume buttons) after the service stops.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) stopForeground(STOP_FOREGROUND_REMOVE) else @Suppress("DEPRECATION") stopForeground(true)
        stopSelf()
    }

    // ------------------------------------------------------------------ notifications

    private fun contentIntent(): PendingIntent = PendingIntent.getActivity(this, 0,
        Intent(this, MainActivity::class.java).putExtra(MainActivity.EXTRA_TAB, MainActivity.TAB_DOWNLOADS)
            .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)

    private fun action(action: String, id: String?): PendingIntent = PendingIntent.getService(this,
        (action + id).hashCode(), Intent(this, DownloadService::class.java).setAction(action).putExtra(EXTRA_ID, id),
        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)

    private fun summary(): Notification {
        val active = repo.items.value.filter { it.isActive }
        val speed = active.sumOf { it.speed }
        return NotificationCompat.Builder(this, CHANNEL_PROGRESS)
            .setSmallIcon(R.drawable.ic_stat_download)
            .setContentTitle(if (active.isEmpty()) "FluxGet" else "${active.size} downloading · ${Format.speed(speed)}")
            .setContentIntent(contentIntent())
            .setGroup(GROUP).setGroupSummary(true)
            .setOngoing(true).setOnlyAlertOnce(true).setSilent(true)
            .addAction(0, "Pause all", action(ACTION_PAUSE_ALL, null))
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            .build()
    }

    private fun itemNotification(item: Item): Notification {
        val b = NotificationCompat.Builder(this, CHANNEL_PROGRESS)
            .setSmallIcon(R.drawable.ic_stat_download)
            .setContentTitle(item.name)
            .setContentIntent(contentIntent())
            .setGroup(GROUP)
            .setOnlyAlertOnce(true).setSilent(true)
            .setOngoing(item.isActive)
        val got = Format.bytes(item.received)
        val of = item.total?.let { " of ${Format.bytes(it)}" } ?: ""
        when (item.state) {
            State.PAUSED -> {
                b.setContentText("Paused · $got$of")
                b.addAction(0, "Resume", action(ACTION_RESUME, item.id))
                b.addAction(0, "Cancel", action(ACTION_CANCEL, item.id))
                item.fraction?.let { b.setProgress(1000, (it * 1000).toInt(), false) }
            }
            State.MERGING -> b.setContentText("Joining ${item.segments.size} parts…").setProgress(0, 0, true)
            State.QUEUED -> b.setContentText("Queued").setProgress(0, 0, true)
            State.PROBING -> b.setContentText("Connecting…").setProgress(0, 0, true)
            else -> {
                val active = item.segments.count { !it.isComplete }
                val eta = item.eta?.let { " · ${formatEta(it)} left" } ?: ""
                b.setContentText("$got$of · ${Format.speed(item.speed)}$eta")
                b.setSubText("$active connections")
                val f = item.fraction
                if (f != null) b.setProgress(1000, (f * 1000).toInt(), false) else b.setProgress(0, 0, true)
                b.addAction(0, "Pause", action(ACTION_PAUSE, item.id))
                b.addAction(0, "Cancel", action(ACTION_CANCEL, item.id))
            }
        }
        return b.build()
    }

    private fun doneNotification(item: Item): Notification {
        val open = item.publishedUri?.let { uri ->
            PendingIntent.getActivity(this, item.id.hashCode(),
                Intent(Intent.ACTION_VIEW).setDataAndType(Uri.parse(uri), Publisher.mimeOf(item.name))
                    .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK),
                PendingIntent.FLAG_IMMUTABLE)
        }
        return NotificationCompat.Builder(this, CHANNEL_DONE)
            .setSmallIcon(R.drawable.ic_stat_download)
            .setContentTitle(item.name)
            .setContentText("Download complete · ${item.total?.let(Format::bytes) ?: ""}")
            .setContentIntent(open ?: contentIntent())
            .setAutoCancel(true)
            .build()
    }

    private fun failedNotification(item: Item) = NotificationCompat.Builder(this, CHANNEL_DONE)
        .setSmallIcon(R.drawable.ic_stat_download)
        .setContentTitle(item.name)
        .setContentText("Failed: ${item.error ?: "unknown error"}")
        .setContentIntent(contentIntent())
        .addAction(0, "Retry", action(ACTION_RESUME, item.id))
        .setAutoCancel(true)
        .build()

    @SuppressLint("MissingPermission")
    private fun notifySafe(nm: NotificationManagerCompat, id: Int, n: Notification) {
        if (nm.areNotificationsEnabled()) runCatching { nm.notify(id, n) }
    }

    private fun startForegroundCompat(n: Notification) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(SUMMARY_ID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        } else {
            startForeground(SUMMARY_ID, n)
        }
    }

    private fun acquireLocks() {
        if (wakeLock == null) {
            wakeLock = getSystemService(PowerManager::class.java)
                .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "FluxGet:downloads").apply { setReferenceCounted(false); acquire(6 * 60 * 60 * 1000L) }
        }
        if (wifiLock == null) {
            @Suppress("DEPRECATION")
            val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) WifiManager.WIFI_MODE_FULL_LOW_LATENCY
                else WifiManager.WIFI_MODE_FULL_HIGH_PERF
            wifiLock = applicationContext.getSystemService(WifiManager::class.java)
                .createWifiLock(mode, "FluxGet:downloads").apply { setReferenceCounted(false); acquire() }
        }
    }

    private fun releaseLocks() {
        wakeLock?.takeIf { it.isHeld }?.release(); wakeLock = null
        wifiLock?.takeIf { it.isHeld }?.release(); wifiLock = null
    }
}

fun formatEta(seconds: Double): String {
    val s = seconds.toLong()
    return when {
        s >= 3600 -> "${s / 3600}h ${(s % 3600) / 60}m"
        s >= 60 -> "${s / 60}m ${s % 60}s"
        else -> "${s}s"
    }
}
