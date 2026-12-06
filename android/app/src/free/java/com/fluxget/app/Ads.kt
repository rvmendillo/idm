package com.fluxget.app

import android.app.Activity
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.viewinterop.AndroidView
import com.google.android.gms.ads.AdRequest
import com.google.android.gms.ads.AdSize
import com.google.android.gms.ads.AdView
import com.google.android.gms.ads.FullScreenContentCallback
import com.google.android.gms.ads.LoadAdError
import com.google.android.gms.ads.MobileAds
import com.google.android.gms.ads.rewardedinterstitial.RewardedInterstitialAd
import com.google.android.gms.ads.rewardedinterstitial.RewardedInterstitialAdLoadCallback
import android.content.Context
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.padding
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import java.text.DateFormat
import java.util.Date
import com.google.android.ump.ConsentRequestParameters
import com.google.android.ump.UserMessagingPlatform
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Free build: an adaptive banner above the bottom navigation (when a banner unit is configured) and an
 * opt-in rewarded interstitial in Settings that removes ads for 2 hours. Nothing loads before consent (UMP).
 */
object Ads {
    private val started = AtomicBoolean(false)
    private val ready = mutableStateOf(false)

    fun init(activity: Activity) {
        val consent = UserMessagingPlatform.getConsentInformation(activity)
        consent.requestConsentInfoUpdate(activity, ConsentRequestParameters.Builder().build(), {
            UserMessagingPlatform.loadAndShowConsentFormIfRequired(activity) { if (consent.canRequestAds()) start(activity) }
        }, { /* consent info unavailable: no ads rather than unconsented ads */ })
        if (consent.canRequestAds()) start(activity)
    }

    private fun start(activity: Activity) {
        if (!started.compareAndSet(false, true)) return
        MobileAds.initialize(activity) { ready.value = true; loadRewarded(activity) }
    }

    private const val AD_FREE_MS = 2 * 60 * 60 * 1000L
    private val adFreeUntil = mutableStateOf(0L)
    private val rewarded = mutableStateOf<RewardedInterstitialAd?>(null)

    private fun prefs(c: Context) = c.getSharedPreferences("ads", Context.MODE_PRIVATE)

    private fun loadRewarded(c: Context) {
        adFreeUntil.value = prefs(c).getLong("adFreeUntil", 0L)
        if (BuildConfig.REWARDED_INTERSTITIAL_AD_UNIT.isEmpty() || rewarded.value != null) return
        RewardedInterstitialAd.load(c.applicationContext, BuildConfig.REWARDED_INTERSTITIAL_AD_UNIT, AdRequest.Builder().build(),
            object : RewardedInterstitialAdLoadCallback() {
                override fun onAdLoaded(ad: RewardedInterstitialAd) { rewarded.value = ad }
                override fun onAdFailedToLoad(error: LoadAdError) { rewarded.value = null }
            })
    }

    /** Settings entry: the user chooses to watch an ad; ads are hidden for 2 hours once it is rewarded. */
    @Composable
    fun RewardSection() {
        val ctx = LocalContext.current
        val ad by rewarded
        val until by adFreeUntil
        Column(Modifier.padding(vertical = 8.dp)) {
            if (until > System.currentTimeMillis()) {
                Text("Ad-free until ${DateFormat.getTimeInstance(DateFormat.SHORT).format(Date(until))}",
                    style = MaterialTheme.typography.bodyMedium)
            }
            Button(enabled = ad != null && ctx is Activity, onClick = {
                val activity = ctx as Activity
                val shown = ad ?: return@Button
                rewarded.value = null
                shown.fullScreenContentCallback = object : FullScreenContentCallback() {
                    override fun onAdDismissedFullScreenContent() { loadRewarded(activity) }
                    override fun onAdFailedToShowFullScreenContent(e: com.google.android.gms.ads.AdError) { loadRewarded(activity) }
                }
                shown.show(activity) {
                    val t = System.currentTimeMillis() + AD_FREE_MS
                    prefs(activity).edit().putLong("adFreeUntil", t).apply()
                    adFreeUntil.value = t
                }
            }) { Text(if (ad != null) "Watch an ad: 2 hours ad-free" else "Loading ad…") }
        }
    }

    @Composable
    fun Banner() {
        val isReady by ready
        val until by adFreeUntil
        if (!isReady || BuildConfig.BANNER_AD_UNIT.isEmpty() || until > System.currentTimeMillis()) return
        AndroidView(
            modifier = Modifier.fillMaxWidth(),
            factory = { ctx ->
                AdView(ctx).apply {
                    val widthDp = (ctx.resources.displayMetrics.widthPixels / ctx.resources.displayMetrics.density).toInt()
                    setAdSize(AdSize.getCurrentOrientationAnchoredAdaptiveBannerAdSize(ctx, widthDp))
                    adUnitId = BuildConfig.BANNER_AD_UNIT
                    loadAd(AdRequest.Builder().build())
                }
            },
            onRelease = { it.destroy() },
        )
    }
}
