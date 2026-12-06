#!/usr/bin/env bash
# Creates files for the Android emulator tests and prints the SHA-256 of big.bin.
# Usage: android-device-fixtures.sh <dir>
set -euo pipefail
DIR="$1"; mkdir -p "$DIR"
head -c 16777259 /dev/urandom > "$DIR/big.bin"
head -c 300000 /dev/urandom > "$DIR/clip.mp4"
head -c 50000 /dev/urandom > "$DIR/seg0.ts"
printf '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4.0,\nseg0.ts\n#EXT-X-ENDLIST\n' > "$DIR/movie.m3u8"
cat > "$DIR/player.html" <<'HTML'
<!doctype html><html><head><meta name="viewport" content="width=device-width"></head><body>
<h1>Player</h1>
<!-- No download link anywhere on this page. -->
<video src="clip.mp4" muted preload="auto" width="320"></video>
<script>
  fetch('movie.m3u8').then(function (r) { return r.text(); }).then(function () { return fetch('seg0.ts'); });
</script>
</body></html>
HTML
sha256sum "$DIR/big.bin" | cut -d' ' -f1
