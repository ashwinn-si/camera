#!/bin/zsh
# Builds build/Camera.app
set -euo pipefail
cd "${0:A:h}"
swift build -c release
APP=build/Camera.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/Camera "$APP/Contents/MacOS/"
cp Resources/Info.plist "$APP/Contents/"
if [[ ! -f Resources/AppIcon.icns || Resources/AppIcon.png -nt Resources/AppIcon.icns ]]; then
  SET=.build/AppIcon.iconset; mkdir -p "$SET"
  for s in 16 32 128 256 512; do
    sips -z $s $s Resources/AppIcon.png --out "$SET/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) Resources/AppIcon.png --out "$SET/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$SET" -o Resources/AppIcon.icns
fi
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
# A real signing identity keeps the camera permission across rebuilds; "-" (ad-hoc) is the fallback.
ID=$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')
codesign --force --options runtime --entitlements Resources/Camera.entitlements --sign "${ID:--}" "$APP"
echo "Built $PWD/$APP"
