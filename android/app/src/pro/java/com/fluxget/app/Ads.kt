package com.fluxget.app

import android.app.Activity
import androidx.compose.runtime.Composable

/** Pro build: no ads and no ads SDK in the APK. */
object Ads {
    @Suppress("UNUSED_PARAMETER")
    fun init(activity: Activity) {}

    @Composable
    fun Banner() {}

    @Composable
    fun RewardSection() {}
}
