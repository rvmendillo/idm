# ReyDL

A multi-connection download manager for iPhone and iPad, inspired by desktop accelerators. It comes with a Safari extension that hands download links to the app, or lets Safari download them itself.

## Features

- **Up to 32 parallel connections per file.** Each file is split into byte ranges with HTTP `Range` requests. Every range writes to its own part file. The parts are joined in order once all of them finish.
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
- 32 connections, including checks for parallelism, per-connection progress, speed reporting and the join step
- dropped connections that resume
- servers with no `Range` support
- unknown length and empty files
- `Content-Disposition` names and name collisions
- HTTP errors
- pause/resume, resume after a simulated relaunch, and cancel cleanup
- work stealing

They also cover the organizer and cleaner, including that a scan never deletes anything and that delete never touches paths outside the root.

## App Store review notes

- `NSAllowsArbitraryLoads` is set because users download from arbitrary hosts, including plain-HTTP mirrors. Explain this in the review notes.
- The app downloads only URLs the user supplies. Reviewers may still ask about content rights (guideline 5.2.3), so avoid marketing it for video-site ripping.
- `ITSAppUsesNonExemptEncryption = false`: the app uses only Apple's TLS.
