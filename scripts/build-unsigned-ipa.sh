#!/usr/bin/env bash
# Builds an unsigned Release IPA (for sideloading tools that re-sign, e.g. AltStore/Sideloadly).
# App Store builds: open ReyDL.xcodeproj, set your team, Product › Archive.
set -euo pipefail
cd "$(dirname "$0")/.."
command -v xcodegen >/dev/null && xcodegen generate
rm -rf build && mkdir -p build
xcodebuild -project ReyDL.xcodeproj -scheme ReyDL -configuration Release -sdk iphoneos \
  -destination 'generic/platform=iOS' -derivedDataPath build/dd \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" build | tail -20
test "${PIPESTATUS[0]}" -eq 0
mkdir -p build/Payload
cp -R build/dd/Build/Products/Release-iphoneos/ReyDL.app build/Payload/
(cd build && zip -qry ReyDL-unsigned.ipa Payload)
echo "build/ReyDL-unsigned.ipa"
