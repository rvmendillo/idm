#!/usr/bin/env bash
# Builds unsigned Release IPAs for ReyDL (ads) and ReyDL Pro (ad-free), for tools that re-sign
# (AltStore/Sideloadly). App Store builds: open ReyDL.xcodeproj, set your team, Product › Archive.
set -euo pipefail
cd "$(dirname "$0")/.."
command -v xcodegen >/dev/null && xcodegen generate
rm -rf build && mkdir -p build
for SCHEME in ReyDL ReyDLPro; do
  xcodebuild -project ReyDL.xcodeproj -scheme "$SCHEME" -configuration Release -sdk iphoneos \
    -destination 'generic/platform=iOS' -derivedDataPath build/dd \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" build | tail -20
  test "${PIPESTATUS[0]}" -eq 0
  rm -rf build/Payload && mkdir -p build/Payload
  cp -R "build/dd/Build/Products/Release-iphoneos/$SCHEME.app" build/Payload/
  (cd build && zip -qry "$SCHEME-unsigned.ipa" Payload)
  echo "build/$SCHEME-unsigned.ipa"
done
