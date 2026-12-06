# ReyDL

A multi-connection download manager for iPhone and iPad, inspired by desktop accelerators. It comes with a Safari extension that hands download links to the app, or lets Safari download them itself.

## Features

- **Up to 64 parallel connections per file** (automatic mode uses one per MB; custom mode uses the count you set). Each file is split into byte ranges with HTTP `Range` requests. Every range writes to its own part file. The parts are joined in order once all of them finish.
- **Dynamic segmentation.** When a connection finishes early, it takes over half of the largest range still left, so all connections stay busy to the end.
- **Per-connection progress bars and speeds** while the download runs, plus overall speed and ETA.
- **Automatic retry** with exponential backoff. A dropped connection resumes from its last byte (up to 6 retries per range).
- **Pause and resume, including after the app is killed.** The range layout is saved in `state.json` next to the parts. On restart the same ranges are reused, and the part-file sizes on disk are trusted.
- **Fallbacks** for servers without `Range` support or without a `Content-Length` (single stream).
- **Filename resolution** from `Content-Disposition` (RFC 5987 `filename*=` first), then the URL, then the MIME type. Names are sanitized against path traversal, and existing files are never overwritten.
- **Safari extension** with two modes, switched from the toolbar popup:
  - *Send to ReyDL app*: download links are intercepted and opened as `reydl://add?url=…&referer=…`.
  - *Download in Safari*: no links are intercepted.
  - The popup also lists the media and file links found on the page, and can send the page URL itself.
  - With a hardware keyboard, hold ⌥ or ⌘ while clicking to use Safari's downloader for one link.
- **In-app browser** (Browser tab, WKWebView).
  - Finds media a page plays even with no download link: `<video>`/`<audio>` sources, every `fetch`/XHR response, and the Resource Timing list. Tap the ↓ count to see them and download one, some or all.
  - HLS streams (`.m3u8`) are listed once (not segment by segment). ReyDL picks the best variant, fetches segments in parallel, decrypts AES-128 and joins them into one `.ts`/`.mp4`. DRM streams (SAMPLE-AES, FairPlay) and DASH are not supported.
  - Attachments and file types WebKit cannot show are offered to ReyDL instead of opening.
  - Long-press a link: *Download with ReyDL*.
  - Downloads carry the page's cookies, referer and user agent, so logged-in links work.
- **Live Activity:** download progress, speed and time left on the Lock Screen and in the Dynamic Island (also while you use other apps).
- **Files tab.** Browse, preview (Quick Look), share and delete files.
  - *Organize into folders* moves files into Videos, Music, Images, Documents, Archives, Apps, Code and Other folders. You see the plan first and confirm it.
  - *Clean up storage* finds duplicates (same size and same content hash), unfinished part folders, empty folders and files not opened in 90 days. Nothing is deleted until you select items and confirm.

## What iOS does not allow (and what ReyDL does instead)

| Request | Limitation | ReyDL behavior |
|---|---|---|
| Clean unused *apps* | No public API lets an app list or delete other apps. | Points the user to Settings › General › iPhone Storage › Offload Unused Apps. Cleans `.ipa`/`.apk` installers and other files inside ReyDL. |
| Organize *all* folders in Files | An app can only change its own container (and folders the user picks). | Organizes `On My iPhone › ReyDL › Downloads`. |
| Every site / every file | DRM streams (Netflix and similar), login-only links that need Safari's HttpOnly cookies, and `blob:` URLs can't be fetched by another app. HLS/DASH (`.m3u8`/`.mpd`) are playlists, not files; the playlist itself is downloaded. | Use the extension's *Download in Safari* mode for those links. Any public HTTP(S) file works, with or without `Range` support. |
| Download while backgrounded | iOS background `URLSession` only supports whole-file download tasks, not many parallel range streams. | Keeps running for the background time iOS grants (`beginBackgroundTask`), then pauses cleanly. Downloads resume when the app is opened again. |
| More than 32 connections | Most servers throttle or ban beyond this; IDM uses the same cap. | 1–32, set in Settings. |

## Project layout

```
project.yml                     XcodeGen spec (app + Safari extension, iOS 17+, iPhone & iPad)
Packages/ReyDLCore/             Engine (Swift package, no UIKit — builds and tests on macOS and Linux)
  DownloadEngine.swift          multi-connection task, retries, work stealing, merge, persistence
  SegmentPlanner.swift          range planning
  FileNaming.swift              Content-Disposition / sanitizing / unique names
  FileOrganizer.swift           organize plan/apply + StorageCleaner scan/delete
  Handoff.swift                 reydl:// link parsing (http/https only)
App/Sources/                    SwiftUI app (Downloads, Files, Settings)
SafariExtension/                Web extension (MV3) + native handler
Tests/extension/                Node tests for the extension JS
scripts/range_server.py         local HTTP server with Range/drops/delays, used by engine tests
```

## Build

```sh
brew install xcodegen
xcodegen generate
open ReyDL.xcodeproj          # set your Team on both targets, then Run or Product › Archive
```

Unsigned IPA (for re-signing tools): `./scripts/build-unsigned-ipa.sh` → `build/ReyDL-unsigned.ipa`. CI also uploads it as an artifact.

## Tests

```sh
./scripts/test-core.sh                      # 24 engine/unit tests over real sockets on 127.0.0.1
./scripts/test-core.sh --sanitize=thread    # same under ThreadSanitizer
node --test Tests/extension/*.test.js       # 11 extension tests
```

The engine tests start `scripts/range_server.py` and check that downloads are byte-exact for:
- 64 connections, including checks for parallelism, per-connection progress, speed reporting and the join step
- dropped connections that resume
- servers with no `Range` support
- unknown length and empty files
- `Content-Disposition` names and name collisions
- HTTP errors
- pause/resume, resume after a simulated relaunch, and cancel cleanup
- work stealing

They also cover the organizer and cleaner, including that a scan never deletes anything and that delete never touches paths outside the root.

## Ads (iOS)

| App | Bundle ID | Ads |
|---|---|---|
| ReyDL | `com.rvmendillo.reydl` | Production AdMob app `ca-app-pub-2764496701411097~4717176338` |
| ReyDL Pro | `com.rvmendillo.reydl.pro` | None, and the Google Mobile Ads SDK isn't linked |

The free app has three ad placements:
- **Banner** (`…/8751469317`) under the downloads list.
- **Interstitial** (`…/2091012996`) after a download finishes, at most every 5 minutes, and only while the app is open.
- **Rewarded interstitial** (`…/7438387643`), opt-in from Settings, removes ads for 2 hours.

Notes:
- Ads load only after the UMP consent form allows them. "Privacy choices" appears in Settings when required.
- **Release** builds use the production units. **Debug** builds use Google's test units, so development traffic never touches your account. CI fails if test IDs end up in a Release build.
- Publish `app-ads.txt` (in the repo root) at the root of the developer website listed on your App Store page.
- Link the app to its App Store listing in AdMob once it's live. AdMob shows "Requires review" until then.

## App Store review notes

- `NSAllowsArbitraryLoads` is set because users download from arbitrary hosts, including plain-HTTP mirrors. Explain this in the review notes.
- The app downloads only URLs the user supplies. Reviewers may still ask about content rights (guideline 5.2.3), so avoid marketing it for video-site ripping.
- `ITSAppUsesNonExemptEncryption = false`: the app uses only Apple's TLS.

---

# FluxGet (Android)

FluxGet is the Android edition, published under its own brand. It has the same engine design as ReyDL, plus a built-in browser that grabs files from any page.

| Build | Application ID | Ads |
|---|---|---|
| `free` | `com.rvmendillo.fluxget` | AdMob adaptive banner, shown only after UMP consent |
| `pro` | `com.rvmendillo.fluxget.pro` | None. The ads SDK isn't in the APK, and CI checks this |

## Features
- **Up to 64 connections per file.**
  - *Automatic* mode (the default) uses one connection per MB, so a 10 MB file gets 10 connections and only files of 64 MB or more get all 64.
  - *Custom* mode lets you set 1 to 64 connections.
  - A connection that finishes early takes over half of the largest remaining range.
- **Browser.**
  - FluxGet can be set as the system browser for web links, and you can share a link to it from any app.
  - It watches every request a page makes, scans `<video>`/`<audio>` sources, and reads the browser's resource-timing list. This finds media a player loads even when the page shows no download link.
  - The **Grab** button lists everything found, with repeated player requests merged. You pick files and download them.
  - Long-press a link or image to download it with FluxGet.
  - Downloads use the page's cookies, user agent and referer, so files behind a login still work.
- **HLS (`.m3u8`).** FluxGet picks the best variant, downloads segments in parallel, decrypts AES-128 when needed, and joins them into one `.ts` (or `.mp4` for fMP4 streams). DRM-protected streams (SAMPLE-AES, Widevine) and DASH (`.mpd`) are refused with a message.
- **Background downloads.** A foreground service keeps downloads running outside the app. Each download has a notification with progress, speed, time left, active connections and Pause/Cancel buttons, plus a "Pause all" summary. A "complete" notification opens the file.
- **Resume without corruption.**
  - Each part file is fsync'd every 4 MB or 1 s. Only that synced length is recorded, written atomically to `state.json`.
  - On resume every part is cut back to its synced length, so torn writes from a crash or kill are thrown away.
  - The server's ETag/Last-Modified and size are stored, and requests send `If-Range`. If the file changed on the server, the old parts are discarded instead of being mixed with new bytes.
  - If the process is killed, unfinished downloads are queued again on the next start.
- Finished files go to `Download/FluxGet`, through MediaStore on Android 10 and later.

## Android limits
- **Background time:** on Android 15+, a `dataSync` foreground service may run about 6 hours a day. When that runs out, FluxGet pauses cleanly and the downloads can be resumed.
- **`blob:` and `data:` links** exist only inside the page and can't be fetched by another downloader. The browser says so when you try.

## Build & test
```sh
cd android
./gradlew :engine:test                                    # engine tests against scripts/range_server.py
./gradlew :app:assembleFreeDebug :app:assembleProDebug    # installable debug APKs
./gradlew :app:bundleFreeRelease :app:bundleProRelease    # Play Store bundles (set up signing first)
```
- **Release signing:** create `android/keystore.properties` with `storeFile`, `storePassword`, `keyAlias` and `keyPassword`, or set the `FLUXGET_KEYSTORE*` environment variables.
- **AdMob IDs:** replace Google's test IDs in `app/build.gradle.kts` (`admobAppId`, `BANNER_AD_UNIT`) before publishing the free build.
- **Emulator tests:** the CI job `android-device` runs `connectedFreeDebugAndroidTest` against a local server. It covers the foreground service, the progress notification, publishing, byte-exact SHA-256 checks, pause/resume, and the browser finding a video that has no download link.
