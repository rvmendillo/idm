package com.fluxget.app.browser

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Bitmap
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.view.View
import android.webkit.CookieManager
import android.webkit.URLUtil
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.fluxget.app.download.DownloadRepository
import com.fluxget.app.download.Kind
import com.fluxget.engine.GrabList
import com.fluxget.engine.Grabbed
import com.fluxget.engine.Json
import com.fluxget.engine.MediaKind

/**
 * Owns the single WebView and everything FluxGet watches on a page:
 * - every network request the page makes (shouldInterceptRequest), including a player's media
 *   requests that have no visible link;
 * - a periodic scan of <video>/<audio> sources, download links and the Resource Timing list,
 *   which also reveals HLS playlists fetched by script players;
 * - Content-Disposition downloads (DownloadListener).
 * All of these feed [grabs]; downloads are handed to [DownloadRepository] with the page's cookies,
 * user agent and referer so that sites requiring them still work.
 */
class BrowserController(private val context: Context, private val repo: DownloadRepository) {
    val grabs = GrabList()
    var grabCount by mutableIntStateOf(0); private set
    var url by mutableStateOf(""); private set
    var title by mutableStateOf(""); private set
    var progress by mutableIntStateOf(100); private set
    var canGoBack by mutableStateOf(false); private set
    var canGoForward by mutableStateOf(false); private set
    var fullscreenView by mutableStateOf<View?>(null); private set
    /** Request Desktop Website: desktop Chrome user agent and wide layout until turned off. */
    var desktop by mutableStateOf(false); private set
    private var mobileUserAgent: String? = null

    fun setDesktopMode(on: Boolean) {
        if (mobileUserAgent == null) mobileUserAgent = webView.settings.userAgentString
        desktop = on
        webView.settings.userAgentString = if (on) desktopUserAgent(mobileUserAgent!!) else mobileUserAgent
        webView.settings.loadWithOverviewMode = true
        webView.settings.useWideViewPort = true
        webView.reload()
    }

    private fun desktopUserAgent(mobile: String): String {
        val chrome = Regex("""Chrome/[\d.]+""").find(mobile)?.value ?: "Chrome/131.0.0.0"
        return "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) $chrome Safari/537.36"
    }
    var longPress by mutableStateOf<LongPress?>(null)
    var message by mutableStateOf<String?>(null)

    data class LongPress(val url: String, val isImage: Boolean)

    @Volatile private var pageUrl: String? = null
    private var fullscreenCallback: WebChromeClient.CustomViewCallback? = null
    private val main = Handler(Looper.getMainLooper())
    private val scanner = object : Runnable {
        override fun run() { scan(); main.postDelayed(this, 2500) }
    }

    @SuppressLint("SetJavaScriptEnabled")
    val webView: WebView = WebView(context).apply {
        settings.javaScriptEnabled = true
        settings.domStorageEnabled = true
        settings.mediaPlaybackRequiresUserGesture = true
        settings.loadWithOverviewMode = true
        settings.useWideViewPort = true
        settings.builtInZoomControls = true
        settings.displayZoomControls = false
        settings.mixedContentMode = WebSettings.MIXED_CONTENT_COMPATIBILITY_MODE
        CookieManager.getInstance().setAcceptCookie(true)
        CookieManager.getInstance().setAcceptThirdPartyCookies(this, true)

        webViewClient = object : WebViewClient() {
            override fun onPageStarted(view: WebView, u: String, favicon: Bitmap?) {
                pageUrl = u
                this@BrowserController.url = u
                grabs.clear(); grabCount = 0
                refreshNav()
            }

            override fun onPageFinished(view: WebView, u: String) {
                this@BrowserController.url = u; this@BrowserController.title = view.title.orEmpty(); refreshNav(); scan()
                CookieManager.getInstance().flush()
            }

            override fun doUpdateVisitedHistory(view: WebView, u: String, isReload: Boolean) {
                pageUrl = u; this@BrowserController.url = u; refreshNav()
            }

            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
                val scheme = request.url.scheme?.lowercase()
                if (scheme == "http" || scheme == "https") return false
                // intent:, market:, mailto: … hand to the system.
                runCatching {
                    context.startActivity(android.content.Intent(android.content.Intent.ACTION_VIEW, request.url)
                        .addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK))
                }
                return true
            }

            override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse? {
                if (!request.isForMainFrame) offer(request.url.toString(), null)
                return null // never alter the page's own loading
            }
        }

        webChromeClient = object : WebChromeClient() {
            override fun onProgressChanged(view: WebView, p: Int) { this@BrowserController.progress = p }
            override fun onReceivedTitle(view: WebView, t: String?) { this@BrowserController.title = t.orEmpty() }
            override fun onShowCustomView(view: View, callback: CustomViewCallback) {
                fullscreenView = view; fullscreenCallback = callback
            }
            override fun onHideCustomView() { exitFullscreen() }
        }

        setDownloadListener { dlUrl, userAgent, contentDisposition, mimetype, _ ->
            val scheme = Uri.parse(dlUrl).scheme?.lowercase()
            if (scheme != "http" && scheme != "https") {
                message = "This file is generated inside the page ($scheme:) and can't be fetched separately."
                return@setDownloadListener
            }
            val name = URLUtil.guessFileName(dlUrl, contentDisposition, mimetype)
            repo.enqueue(dlUrl, name, headersFor(dlUrl, userAgent), DownloadRepository.guessKind(dlUrl))
            message = "Downloading $name"
        }

        setOnLongClickListener {
            val hit = hitTestResult
            val target = hit.extra
            when (hit.type) {
                WebView.HitTestResult.SRC_ANCHOR_TYPE -> target?.let { longPress = LongPress(it, false) }
                WebView.HitTestResult.IMAGE_TYPE, WebView.HitTestResult.SRC_IMAGE_ANCHOR_TYPE ->
                    target?.let { longPress = LongPress(it, true) }
            }
            longPress != null
        }
    }

    init { main.post(scanner) }

    fun destroy() { main.removeCallbacks(scanner); webView.destroy() }

    fun load(input: String) {
        val text = input.trim()
        if (text.isEmpty()) return
        val target = when {
            text.startsWith("http://") || text.startsWith("https://") -> text
            !text.contains(' ') && text.contains('.') -> "https://$text"
            else -> "https://www.google.com/search?q=" + Uri.encode(text)
        }
        webView.loadUrl(target)
    }

    fun back() = webView.goBack()
    fun forward() = webView.goForward()
    fun reload() = webView.reload()

    fun exitFullscreen() {
        fullscreenCallback?.onCustomViewHidden()
        fullscreenView = null; fullscreenCallback = null
    }

    private fun refreshNav() { canGoBack = webView.canGoBack(); canGoForward = webView.canGoForward() }

    private fun offer(u: String, mime: String?) {
        if (grabs.offer(u, mime, pageUrl)) main.post { grabCount = grabs.size() }
    }

    fun headersFor(target: String, userAgent: String? = webView.settings.userAgentString): Map<String, String> {
        val h = LinkedHashMap<String, String>()
        userAgent?.let { h["User-Agent"] = it }
        CookieManager.getInstance().getCookie(target)?.let { h["Cookie"] = it }
        pageUrl?.let { h["Referer"] = it }
        return h
    }

    /** Download one grabbed item. Returns an error message for streams that can't be saved. */
    fun download(g: Grabbed): String? {
        if (g.kind == MediaKind.DASH) return "DASH (.mpd) streams aren't supported yet. Try another quality or source."
        repo.enqueue(g.url, g.name, headersFor(g.url), if (g.kind == MediaKind.HLS) Kind.HLS else Kind.FILE)
        return null
    }

    fun downloadLink(u: String) {
        repo.enqueue(u, URLUtil.guessFileName(u, null, null), headersFor(u), DownloadRepository.guessKind(u))
        message = "Download started"
    }

    /** Finds media the page plays or links to, including ones without a download link. */
    private fun scan() {
        if (pageUrl == null) return
        webView.evaluateJavascript(SCAN_JS) { result ->
            val list = runCatching {
                // evaluateJavascript returns the JSON-encoded string value.
                Json.parse(Json.parse(result) as String) as List<*>
            }.getOrNull() ?: return@evaluateJavascript
            for (u in list) if (u is String) offer(u, null)
        }
    }

    companion object {
        private val SCAN_JS = """
            (function(){
              var out = [];
              function add(u){ if (u && /^https?:/i.test(u) && out.length < 500) out.push(u); }
              document.querySelectorAll('video,audio,source,track').forEach(function(e){ add(e.currentSrc); add(e.src); });
              document.querySelectorAll('a[href]').forEach(function(a){ add(a.href); });
              try { performance.getEntriesByType('resource').forEach(function(r){ add(r.name); }); } catch(e) {}
              return JSON.stringify(out);
            })();
        """.trimIndent()
    }
}
