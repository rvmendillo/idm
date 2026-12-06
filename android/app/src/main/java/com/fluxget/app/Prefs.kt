package com.fluxget.app

import android.content.Context
import com.fluxget.engine.Planner

object Prefs {
    private fun p(c: Context) = c.getSharedPreferences("settings", Context.MODE_PRIVATE)

    /** Auto: up to 64 connections, but only one per MB of file. */
    fun autoConnections(c: Context) = p(c).getBoolean("auto", true)
    fun setAutoConnections(c: Context, v: Boolean) = p(c).edit().putBoolean("auto", v).apply()

    fun connections(c: Context) = p(c).getInt("connections", 16).coerceIn(1, Planner.MAX_CONNECTIONS)
    fun setConnections(c: Context, v: Int) = p(c).edit().putInt("connections", v.coerceIn(1, Planner.MAX_CONNECTIONS)).apply()

    fun maxSimultaneous(c: Context) = p(c).getInt("simultaneous", 3).coerceIn(1, 10)
    fun setMaxSimultaneous(c: Context, v: Int) = p(c).edit().putInt("simultaneous", v.coerceIn(1, 10)).apply()

    /** Intercept page downloads into FluxGet (true) or let the user pick per link. */
    fun interceptDownloads(c: Context) = p(c).getBoolean("intercept", true)
    fun setInterceptDownloads(c: Context, v: Boolean) = p(c).edit().putBoolean("intercept", v).apply()

    fun homePage(c: Context) = p(c).getString("home", "https://www.google.com")!!
}
