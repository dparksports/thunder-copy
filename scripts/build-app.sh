#!/bin/bash
# Builds ThunderCopy.app into dist/ from the Command Line Tools alone: no Xcode, no project.
#
#   scripts/build-app.sh                 release build, version from the latest tag
#   scripts/build-app.sh v2026.12.26     a specific version
#   BUILD=debug scripts/build-app.sh     keeps the test hooks (see Sources/ThunderCopyApp/Debug.swift)
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${1:-$(git describe --tags --always 2>/dev/null || echo dev)}"
BUILD="${BUILD:-release}"
ARCHS="${ARCHS:-$(uname -m)}"          # pass ARCHS="arm64 x86_64" for a universal binary
SIGN="${SIGN:--}"                       # ad-hoc by default; a Developer ID name for notarization
APP="dist/ThunderCopy.app"

echo "building $BUILD for $ARCHS"
ARGS=()
for arch in $ARCHS; do ARGS+=(--arch "$arch"); done
swift build -c "$BUILD" "${ARGS[@]}" --product ThunderCopyApp
BIN="$(swift build -c "$BUILD" "${ARGS[@]}" --show-bin-path --product ThunderCopyApp | tail -1)/ThunderCopyApp"
test -x "$BIN" || { echo "no binary at $BIN"; exit 1; }

if [ ! -f scripts/AppIcon.icns ] || [ "${REBUILD_ICON:-0}" = 1 ]; then
    swift scripts/make-icon.swift scripts/AppIcon.icns
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/ThunderCopy"
cp scripts/AppIcon.icns "$APP/Contents/Resources/"
BUILD_NUMBER="$(git rev-list --count HEAD 2>/dev/null || echo 0)"
sed -e "s/__VERSION__/${VERSION#v}/" -e "s/__BUILD__/$BUILD_NUMBER/" scripts/Info.plist > "$APP/Contents/Info.plist"
codesign --force --sign "$SIGN" --options runtime --timestamp=none "$APP"
codesign --verify --strict "$APP"

ZIP="dist/ThunderCopy-${VERSION#v}-macos-$(echo "$ARCHS" | tr ' ' '+').zip"
rm -f "$ZIP" "$ZIP.sha256"
ditto -c -k --keepParent "$APP" "$ZIP"
shasum -a 256 "$ZIP" | sed "s| .*/| |" > "$ZIP.sha256"

DMG="dist/ThunderCopy-${VERSION#v}-macos-$(echo "$ARCHS" | tr ' ' '+').dmg"
DMG_STAGE="$(mktemp -d "${TMPDIR:-/tmp}/thundercopy-dmg.XXXXXX")"
trap 'rm -rf "$DMG_STAGE"' EXIT
cp -R "$APP" "$DMG_STAGE/"
ln -s /Applications "$DMG_STAGE/Applications"
rm -f "$DMG" "$DMG.sha256"
hdiutil create -volname "ThunderCopy" -srcfolder "$DMG_STAGE" -ov -format UDZO "$DMG" >/dev/null
shasum -a 256 "$DMG" | sed "s| .*/| |" > "$DMG.sha256"

echo "built $APP, $DMG, and $ZIP"
