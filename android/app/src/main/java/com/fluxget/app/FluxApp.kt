package com.fluxget.app

import android.app.Application
import com.fluxget.app.download.DownloadRepository
import com.fluxget.app.download.DownloadService

class FluxApp : Application() {
    lateinit var repository: DownloadRepository
        private set

    override fun onCreate() {
        super.onCreate()
        DownloadService.createChannels(this)
        repository = DownloadRepository(this)
    }
}
