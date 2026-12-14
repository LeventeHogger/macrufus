#!/bin/bash
# Builds the app and packages it as build/MacRufus-<version>[_<flavour>].dmg, plus a .sha256 checksum file (for CI
# and local checks; the release page shows its own SHA-256 digest of each asset, so it is not published).
#
# Usage: scripts/make-dmg.sh [--flavour universal|arm64|x64 | --all] [--skip-build]
#   --flavour F   the flavour to build (scripts/build-app.sh), universal by default
#   --all         the three release DMGs: arm64, x64, then universal (so build/MacRufus.app is the universal app)
#   --skip-build  package the existing build/MacRufus.app, whatever its flavour
set -euo pipefail
cd "$(dirname "$0")/.."

FLAVOUR=universal
SKIP=
ALL=
while [[ $# -gt 0 ]]; do
  case "$1" in
    --flavour) FLAVOUR=${2:-}; shift; [[ $# -eq 0 ]] || shift ;;
    --all) ALL=1; shift ;;
    --skip-build) SKIP=1; shift ;;
    *) echo "usage: $0 [--flavour universal|arm64|x64 | --all] [--skip-build]" >&2; exit 2 ;;
  esac
done
if [[ -n "$ALL" ]]; then
  [[ -z "$SKIP" ]] || { echo "error: --all builds every flavour, --skip-build cannot be used with it" >&2; exit 2; }
  for f in arm64 x64 universal; do "$0" --flavour "$f"; done
  exit 0
fi

[[ -n "$SKIP" ]] || scripts/build-app.sh --flavour "$FLAVOUR"

APP=build/MacRufus.app
[[ -d "$APP" ]] || { echo "error: $APP not found" >&2; exit 1; }
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
# "4.16.1" in Info.plist is MacRufus 4.16-1 (MacRufusVersion.display)
VERSION=${VERSION%.*}-${VERSION##*.}
# The flavour of the app itself, as the app determines it at run time (MacRufusFlavour)
case "$(lipo -archs "$APP/Contents/MacOS/MacRufus" | tr ' ' '\n' | sort | xargs)" in
  "arm64 x86_64") FLAVOUR=universal; SUFFIX= ;;
  arm64) FLAVOUR=arm64; SUFFIX=_arm64 ;;
  x86_64) FLAVOUR=x64; SUFFIX=_x64 ;;
  *) echo "error: $APP has an unexpected architecture: $(lipo -archs "$APP/Contents/MacOS/MacRufus")" >&2; exit 1 ;;
esac
# The universal build has the plain name, so it comes first on the release page, which lists assets by name
# (MacRufusFlavour.dmgName)
DMG=build/MacRufus-$VERSION$SUFFIX.dmg
STAGE=build/dmg

rm -rf "$STAGE" "$DMG" "$DMG.sha256"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
cp LICENSE "$STAGE/LICENSE.txt"

# LZMA (macOS 10.15 or later): a fifth smaller than zlib-9, and still opens in a fraction of a second
hdiutil create -quiet -fs HFS+ -format ULMO \
  -volname "MacRufus $VERSION" -srcfolder "$STAGE" "$DMG"
rm -rf "$STAGE"
hdiutil verify -quiet "$DMG"

(cd build && shasum -a 256 "$(basename "$DMG")" > "$(basename "$DMG").sha256")
echo "Built $DMG"
cat "$DMG.sha256"
