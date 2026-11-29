// Intercepts download links in Safari and hands them to the ReyDL app when mode == "app".
// When mode == "safari" nothing is intercepted and Safari downloads normally.
(() => {
  'use strict';
  const D = globalThis.ReyDLDetect;
  if (!D) return;
  const ext = globalThis.browser || globalThis.chrome;

  let mode = D.DEFAULT_MODE;
  try {
    ext.storage.local.get('mode').then((v) => { mode = D.normalizeMode(v && v.mode); }).catch(() => {});
    ext.storage.onChanged.addListener((changes, area) => {
      if (area === 'local' && changes.mode) mode = D.normalizeMode(changes.mode.newValue);
    });
  } catch (_) { /* storage unavailable: keep default */ }

  function handoff(url, name) {
    window.location.assign(D.handoffURL(url, { name, referer: location.href, source: 'safari' }));
  }

  function tryCapture(anchor, event) {
    if (mode !== 'app' || !anchor) return false;
    // Let the user force Safari's downloader with a modifier key (hardware keyboards).
    if (event && (event.altKey || event.metaKey)) return false;
    const url = D.absoluteURL(anchor.href || anchor.getAttribute('href'), document.baseURI);
    if (!D.looksDownloadable(url, anchor.hasAttribute && anchor.hasAttribute('download'))) return false;
    handoff(url, anchor.getAttribute('download') || '');
    return true;
  }

  document.addEventListener('click', (event) => {
    if (event.defaultPrevented || event.button !== 0) return;
    const anchor = event.target && event.target.closest ? event.target.closest('a[href], area[href]') : null;
    if (tryCapture(anchor, event)) {
      event.preventDefault();
      event.stopImmediatePropagation();
    }
  }, true);

  // Answers the popup's request for media/download links on this page.
  ext.runtime.onMessage.addListener((msg, _sender, sendResponse) => {
    if (msg && msg.type === 'reydl:collect') {
      sendResponse({ links: D.collectMedia(document, document.baseURI), page: location.href });
    }
    return false;
  });
})();
