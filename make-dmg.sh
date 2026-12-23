#!/bin/zsh
# Builds build/dist/Camera-<version>.dmg for sharing: Apple Silicon and Intel, no personal signing identity.
set -euo pipefail
cd "${0:A:h}"
swift build -c release --arch arm64 --arch x86_64
BIN=$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)
VERSION=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Resources/Info.plist)
DIST=build/dist
STAGE=$DIST/stage
rm -rf "$DIST"
mkdir -p "$STAGE/Camera.app/Contents/MacOS" "$STAGE/Camera.app/Contents/Resources"
cp "$BIN/Camera" "$STAGE/Camera.app/Contents/MacOS/"
cp Resources/Info.plist "$STAGE/Camera.app/Contents/"
cp Resources/AppIcon.icns "$STAGE/Camera.app/Contents/Resources/"
strip -S "$STAGE/Camera.app/Contents/MacOS/Camera"
codesign --force --options runtime --entitlements Resources/Camera.entitlements --sign - "$STAGE/Camera.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -volname Camera -srcfolder "$STAGE" -format UDZO "$DIST/Camera-$VERSION.dmg"
rm -rf "$STAGE"
echo "Built $PWD/$DIST/Camera-$VERSION.dmg"
