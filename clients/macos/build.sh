#!/bin/zsh
# Builds "build/voxl.app". SIGN_IDENTITY picks a certificate; the default is an
# ad-hoc signature, which is fine for running it on this Mac.
set -euo pipefail
cd "${0:A:h}"

swift build -c release
bin="$(swift build -c release --show-bin-path)/Voxl"

app="build/voxl.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
# SwiftPM records the oldest macOS it runs on as the SDK too, and AppKit goes by that to
# pick a design: without the real one the app gets the look of macOS 15.
vtool -set-build-version macos 15.0 "$(xcrun --show-sdk-version)" -replace -output "$app/Contents/MacOS/Voxl" "$bin"
cp App/Packaging/Info.plist "$app/Contents/Info.plist"
swift App/Packaging/make-icon.swift build/AppIcon.iconset
iconutil -c icns build/AppIcon.iconset -o "$app/Contents/Resources/AppIcon.icns"
codesign --force --options runtime --entitlements App/Packaging/voxl.entitlements --sign "${SIGN_IDENTITY:--}" "$app"
echo "Built $PWD/$app"
