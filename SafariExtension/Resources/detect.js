// Shared link-detection logic. Loaded as a content script before content.js and
// required directly by the Node tests in Tests/extension.
(function (root) {
  'use strict';

  const FILE_EXT = /\.(7z|zip|rar|tar|gz|tgz|bz2|xz|zst|bin|dmg|pkg|ipa|apk|exe|msi|deb|rpm|appimage|iso|img|torrent|pdf|epub|mobi|azw3|cbz|cbr|mp3|m4a|m4b|aac|wav|flac|ogg|opus|aiff|mp4|m4v|mkv|mov|avi|webm|flv|wmv|3gp|ts|m3u8|mpd|jpg|jpeg|png|gif|webp|heic|tiff|raw|dng|psd|ai|svg|csv|tsv|json|xml|txt|rtf|docx?|xlsx?|pptx?|odt|ods|odp|pages|numbers|key|sketch|fig|blend|obj|fbx|stl|glb|gltf|ttf|otf|woff2?)(?:$|[?#])/i;
  const PATH_HINT = /(?:^|[\/_.-])(download|downloads|attachment|attachments|export|getfile|get_file|dl)(?:$|[\/_.?-])/i;
  const QUERY_HINT = /[?&](?:download|dl|attachment|export|response-content-disposition)=/i;

  function absoluteURL(value, base) {
    try { return new URL(value, base).href; } catch (_) { return null; }
  }

  function isHTTP(url) {
    return typeof url === 'string' && /^https?:\/\//i.test(url);
  }

  // `hasDownloadAttr` is true for <a download>. Page navigations (plain .html links) never match.
  function looksDownloadable(url, hasDownloadAttr) {
    if (!isHTTP(url)) return false;
    if (hasDownloadAttr) return true;
    let parsed;
    try { parsed = new URL(url); } catch (_) { return false; }
    const pathAndQuery = parsed.pathname + parsed.search;
    if (/\.(html?|php|aspx?|jsp)$/i.test(parsed.pathname) && !QUERY_HINT.test(parsed.search)) return false;
    return FILE_EXT.test(parsed.pathname) || QUERY_HINT.test(pathAndQuery) || PATH_HINT.test(parsed.pathname);
  }

  function handoffURL(url, opts) {
    const o = opts || {};
    let target = 'reydl://add?url=' + encodeURIComponent(url);
    if (o.name) target += '&name=' + encodeURIComponent(o.name);
    if (o.referer && isHTTP(o.referer)) target += '&referer=' + encodeURIComponent(o.referer);
    target += '&source=' + encodeURIComponent(o.source || 'safari');
    return target;
  }

  // Modes stored in browser.storage.local under "mode":
  //   "app"    – intercept download links and hand them to the ReyDL app
  //   "safari" – do nothing; Safari's own downloader handles everything
  const DEFAULT_MODE = 'app';
  function normalizeMode(value) {
    return value === 'safari' ? 'safari' : DEFAULT_MODE;
  }

  // Collects direct media URLs (video/audio/source tags) for the popup's "media on this page" list.
  function collectMedia(doc, base) {
    const out = new Set();
    doc.querySelectorAll('video[src], audio[src], source[src], video source[src], audio source[src]').forEach((el) => {
      const u = absoluteURL(el.getAttribute('src'), base);
      if (isHTTP(u)) out.add(u);
    });
    doc.querySelectorAll('a[href]').forEach((a) => {
      const u = absoluteURL(a.getAttribute('href'), base);
      if (u && looksDownloadable(u, a.hasAttribute('download'))) out.add(u);
    });
    return Array.from(out).slice(0, 200);
  }

  const api = { looksDownloadable, handoffURL, absoluteURL, isHTTP, normalizeMode, collectMedia, DEFAULT_MODE };
  if (typeof module !== 'undefined' && module.exports) module.exports = api;
  else root.ReyDLDetect = api;
})(typeof globalThis !== 'undefined' ? globalThis : this);
