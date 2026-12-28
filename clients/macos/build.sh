#!/bin/zsh
# Builds "build/voxl Desktop.app". SIGN_IDENTITY picks a certificate; the default is an
# ad-hoc signature, which is fine for running it on this Mac.
set -euo pipefail
cd "${0:A:h}"

swift build -c release
bin="$(swift build -c release --show-bin-path)/Voxl"

app="build/voxl Desktop.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin" "$app/Contents/MacOS/Voxl"
cp App/Packaging/Info.plist "$app/Contents/Info.plist"
swift App/Packaging/make-icon.swift build/AppIcon.iconset
iconutil -c icns build/AppIcon.iconset -o "$app/Contents/Resources/AppIcon.icns"
codesign --force --options runtime --sign "${SIGN_IDENTITY:--}" "$app"
echo "Built $PWD/$app"
