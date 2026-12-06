import ReyDLCore
import SwiftUI
import WebKit

/// Finds media a page plays even when it has no download link: watches <video>/<audio>/<source>,
/// every fetch/XHR the page makes, and the Resource Timing list (covers players inside iframes too).
private let sniffScript = """
(function () {
  if (window.__reydl) return; window.__reydl = true;
  var seen = {};
  function post(u, mime) {
    try {
      if (!u || typeof u !== 'string') return;
      var abs = new URL(u, location.href).href;
      if (!/^https?:/i.test(abs) || seen[abs]) return;
      seen[abs] = 1;
      window.webkit.messageHandlers.reydl.postMessage({ url: abs, mime: mime || null, referer: location.href });
    } catch (e) {}
  }
  function scan() {
    document.querySelectorAll('video,audio,source,track,a[download],embed,object').forEach(function (el) {
      post(el.currentSrc || el.src || el.href || el.data, el.type || null);
    });
    try { performance.getEntriesByType('resource').forEach(function (e) { post(e.name); }); } catch (e) {}
  }
  var f = window.fetch;
  if (f) window.fetch = function (input) {
    var u = typeof input === 'string' ? input : (input && input.url);
    var p = f.apply(this, arguments);
    p.then(function (r) { post(r.url || u, r.headers.get('content-type')); }).catch(function () {});
    return p;
  };
  var open = XMLHttpRequest.prototype.open;
  XMLHttpRequest.prototype.open = function (m, u) {
    this.addEventListener('load', function () { post(this.responseURL || u, this.getResponseHeader('content-type')); });
    return open.apply(this, arguments);
  };
  document.addEventListener('play', function (e) { post(e.target.currentSrc || e.target.src); }, true);
  new MutationObserver(scan).observe(document.documentElement, { childList: true, subtree: true, attributes: true, attributeFilter: ['src'] });
  setInterval(scan, 2000);
  scan();
})();
"""

@MainActor
final class BrowserModel: NSObject, ObservableObject {
    @Published var address = ""
    @Published var title = ""
    @Published var progress: Double = 0
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var grabbed: [Grabbed] = []
    /// A link the page tried to download (attachment or a type WebKit cannot show).
    @Published var offer: Offer?
    /// Request Desktop Website: desktop user agent and layout for every page until turned off.
    @Published var desktop = UserDefaults.standard.bool(forKey: "browserDesktop")

    struct Offer: Identifiable { let id = UUID(); let url: URL; let name: String?; let referer: String? }

    let webView: WKWebView
    private let grabs = GrabList()
    private var observers: [NSKeyValueObservation] = []
    weak var manager: DownloadManager?

    override init() {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        let script = WKUserScript(source: sniffScript, injectionTime: .atDocumentStart, forMainFrameOnly: false)
        config.userContentController.addUserScript(script)
        webView = WKWebView(frame: .zero, configuration: config)
        super.init()
        config.userContentController.add(WeakHandler(self), name: "reydl")
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        observers = [
            webView.observe(\.estimatedProgress) { [weak self] w, _ in Task { @MainActor in self?.progress = w.estimatedProgress } },
            webView.observe(\.url) { [weak self] w, _ in Task { @MainActor in self?.urlChanged(w.url) } },
            webView.observe(\.title) { [weak self] w, _ in Task { @MainActor in self?.title = w.title ?? "" } },
            webView.observe(\.canGoBack) { [weak self] w, _ in Task { @MainActor in self?.canGoBack = w.canGoBack } },
            webView.observe(\.canGoForward) { [weak self] w, _ in Task { @MainActor in self?.canGoForward = w.canGoForward } },
        ]
    }

    /// Text typed in the address bar: a URL, a bare domain, or a search.
    static func target(for text: String) -> URL? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        if let u = URL(string: t), let s = u.scheme?.lowercased(), ["http", "https"].contains(s), u.host != nil { return u }
        if !t.contains(" "), t.contains("."), let u = URL(string: "https://" + t), u.host != nil { return u }
        var c = URLComponents(string: "https://duckduckgo.com/")!
        c.queryItems = [URLQueryItem(name: "q", value: t)]
        return c.url
    }

    func toggleDesktop() {
        desktop.toggle()
        UserDefaults.standard.set(desktop, forKey: "browserDesktop")
        // reloadFromOrigin re-runs the navigation policy, so the new content mode applies.
        if webView.url != nil { webView.reloadFromOrigin() }
    }

    func go(_ text: String) {
        guard let url = Self.target(for: text) else { return }
        webView.load(URLRequest(url: url))
    }

    private var pageKey: String?

    private func urlChanged(_ url: URL?) {
        address = url?.absoluteString ?? ""
        // New page (not just a hash change): start a fresh grab list.
        var c = url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        c?.fragment = nil
        let key = c?.url?.absoluteString
        if key != pageKey { pageKey = key; grabs.clear(); grabbed = [] }
    }

    fileprivate func received(url: String, mime: String?, referer: String?) {
        guard let u = URL(string: url) else { return }
        if grabs.offer(u, mime: mime, referer: referer) { grabbed = grabs.all }
    }

    /// Headers so the server sees the same session the page has: cookies, referer and user agent.
    func headers(for url: URL, referer: String?) async -> [String: String] {
        var h: [String: String] = [:]
        let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        let matching = cookies.filter { c in
            guard let host = url.host?.lowercased() else { return false }
            let d = c.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            let domainOK = host == d || host.hasSuffix("." + d)
            let pathOK = url.path.isEmpty || url.path.hasPrefix(c.path)
            return domainOK && pathOK && (!c.isSecure || url.scheme == "https")
        }
        if !matching.isEmpty { h["Cookie"] = matching.map { "\($0.name)=\($0.value)" }.joined(separator: "; ") }
        if let r = referer ?? webView.url?.absoluteString { h["Referer"] = r }
        if let ua = try? await webView.evaluateJavaScript("navigator.userAgent") as? String { h["User-Agent"] = ua }
        return h
    }

    func download(_ url: URL, name: String? = nil, referer: String? = nil, kind: MediaKind? = nil) {
        Task {
            let h = await headers(for: url, referer: referer)
            manager?.add(url: url, name: name, headers: h, stream: (kind ?? Sniffer.kind(of: url)) == .hls)
        }
    }
}

/// Avoids the retain cycle WKUserContentController creates with its message handlers.
private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var model: BrowserModel?
    init(_ model: BrowserModel) { self.model = model }
    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let url = body["url"] as? String else { return }
        let mime = body["mime"] as? String
        let referer = body["referer"] as? String
        Task { @MainActor in self.model?.received(url: url, mime: mime, referer: referer) }
    }
}

extension BrowserModel: WKNavigationDelegate, WKUIDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 preferences: WKWebpagePreferences) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
        preferences.preferredContentMode = desktop ? .desktop : .mobile
        return (await policy(for: navigationAction, in: webView), preferences)
    }

    private func policy(for navigationAction: WKNavigationAction, in webView: WKWebView) async -> WKNavigationActionPolicy {
        if navigationAction.shouldPerformDownload, let url = navigationAction.request.url {
            offer = Offer(url: url, name: nil, referer: webView.url?.absoluteString)
            return .cancel
        }
        if let url = navigationAction.request.url, let s = url.scheme?.lowercased(),
           !["http", "https", "about", "blob", "data", "javascript"].contains(s) {
            await UIApplication.shared.open(url)
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        let response = navigationResponse.response
        let http = response as? HTTPURLResponse
        let disposition = http?.value(forHTTPHeaderField: "Content-Disposition")
        let attachment = disposition?.lowercased().hasPrefix("attachment") == true
        if let url = response.url, attachment || !navigationResponse.canShowMIMEType,
           let s = url.scheme?.lowercased(), s == "http" || s == "https" {
            let name = FileNaming.resolve(suggested: response.suggestedFilename, contentDisposition: disposition,
                                          url: url, mimeType: response.mimeType)
            offer = Offer(url: url, name: name, referer: webView.url?.absoluteString)
            received(url: url.absoluteString, mime: response.mimeType, referer: webView.url?.absoluteString)
            return .cancel
        }
        if let url = response.url { received(url: url.absoluteString, mime: response.mimeType, referer: nil) }
        return .allow
    }

    /// Links with target=_blank open in the same tab.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil { webView.load(navigationAction.request) }
        return nil
    }

    func webView(_ webView: WKWebView, contextMenuConfigurationFor elementInfo: WKContextMenuElementInfo) async -> UIContextMenuConfiguration? {
        guard let url = elementInfo.linkURL, let s = url.scheme?.lowercased(), s == "http" || s == "https" else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { suggested in
            let dl = UIAction(title: "Download with ReyDL", image: UIImage(systemName: "arrow.down.circle")) { [weak self] _ in
                Task { @MainActor in self?.download(url, referer: webView.url?.absoluteString) }
            }
            return UIMenu(children: [dl] + suggested)
        }
    }
}

struct WebViewHost: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct BrowserView: View {
    @EnvironmentObject private var manager: DownloadManager
    @StateObject private var model = BrowserModel()
    @State private var typed = ""
    @State private var showGrabs = false
    @FocusState private var editing: Bool
    @AppStorage("browserHome") private var home = "https://duckduckgo.com"

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                TextField("Search or enter address", text: $typed)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.webSearch)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .focused($editing)
                    .onSubmit { model.go(typed) }
                if editing {
                    Button("Cancel") { editing = false; typed = model.address }
                } else {
                    Menu {
                        Button { model.webView.reload() } label: { Label("Reload", systemImage: "arrow.clockwise") }
                        Button { model.toggleDesktop() } label: {
                            model.desktop ? Label("Request Mobile Website", systemImage: "iphone")
                                          : Label("Request Desktop Website", systemImage: "desktopcomputer")
                        }
                    } label: { Image(systemName: "ellipsis.circle") }
                    .accessibilityLabel("Page options")
                }
            }
            .padding(.horizontal).padding(.vertical, 6)
            if model.progress > 0 && model.progress < 1 {
                ProgressView(value: model.progress).progressViewStyle(.linear)
            }
            WebViewHost(webView: model.webView)
            HStack {
                Button { model.webView.goBack() } label: { Image(systemName: "chevron.backward") }
                    .disabled(!model.canGoBack).accessibilityLabel("Back")
                Spacer()
                Button { model.webView.goForward() } label: { Image(systemName: "chevron.forward") }
                    .disabled(!model.canGoForward).accessibilityLabel("Forward")
                Spacer()
                Button { model.go(home) } label: { Image(systemName: "house") }.accessibilityLabel("Home")
                Spacer()
                Button { showGrabs = true } label: {
                    Label("\(model.grabbed.count)", systemImage: "arrow.down.circle")
                        .labelStyle(.titleAndIcon)
                }
                .disabled(model.grabbed.isEmpty)
                .accessibilityLabel("\(model.grabbed.count) files found on this page")
            }
            .font(.title3)
            .padding(.horizontal, 24).padding(.vertical, 8)
            .background(.bar)
            AdBanner()
        }
        .onAppear {
            model.manager = manager
            if model.webView.url == nil { model.go(home) }
        }
        .onChange(of: model.address) { _, new in if !editing { typed = new } }
        .sheet(isPresented: $showGrabs) { GrabSheet(model: model) }
        .confirmationDialog("Download \(model.offer?.name ?? model.offer?.url.lastPathComponent ?? "file")?",
                            isPresented: Binding(get: { model.offer != nil }, set: { if !$0 { model.offer = nil } }),
                            titleVisibility: .visible) {
            if let o = model.offer {
                Button("Download with ReyDL") { model.download(o.url, name: o.name, referer: o.referer) }
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}

struct GrabSheet: View {
    @ObservedObject var model: BrowserModel
    @Environment(\.dismiss) private var dismiss
    @State private var picked: Set<String> = []

    var body: some View {
        NavigationStack {
            List(model.grabbed, selection: $picked) { g in
                HStack {
                    Image(systemName: Self.icon(g.kind)).foregroundStyle(.tint).frame(width: 28)
                    VStack(alignment: .leading) {
                        Text(g.name).lineLimit(2)
                        Text("\(g.kind == .hls ? "Stream (HLS)" : g.kind.rawValue.capitalized) · \(g.url.host ?? "")")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if g.kind == .dash {
                        Text("DASH unsupported").font(.caption2).foregroundStyle(.secondary)
                    } else {
                        Button { model.download(g.url, referer: g.referer, kind: g.kind) } label: {
                            Image(systemName: "arrow.down.circle.fill").font(.title2)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Download \(g.name)")
                    }
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Found on page")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(picked.isEmpty ? "Download all" : "Download \(picked.count)") {
                        let chosen = model.grabbed.filter { (picked.isEmpty || picked.contains($0.id)) && $0.kind != .dash }
                        for g in chosen { model.download(g.url, referer: g.referer, kind: g.kind) }
                        dismiss()
                    }
                    .disabled(model.grabbed.allSatisfy { $0.kind == .dash })
                }
            }
        }
    }

    static func icon(_ k: MediaKind) -> String {
        switch k {
        case .video, .hls, .dash: return "film"
        case .audio: return "music.note"
        case .image: return "photo"
        case .document: return "doc.text"
        case .archive: return "archivebox"
        case .app: return "app.badge"
        }
    }
}
