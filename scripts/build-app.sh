#!/bin/bash
# Builds build/MacRufus.app in one of its three flavours: universal (arm64 + x86_64, the default), arm64 only or
# x86_64 only. Release configuration, ad-hoc signed.
#
# Usage: scripts/build-app.sh [--flavour universal|arm64|x64] [--install | --test <version>]
#   --flavour F        universal (default), arm64 or x64; the app updates to the same flavour (MacRufusFlavour)
#   --install          also copy the app to /Applications
#   --test <version>   a test bundle for the update tests (docs/TESTING.md): debug configuration (with the debug
#                      hooks), the given version, bundle identifier io.github.leventehogger.macrufus.test. Never release it.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD

# The version lives in one place, Sources/RufusCore/Version.swift (scripts/version.sh). Info.plist gets "4.16.1"
# (CFBundleShortVersionString, what the update check compares) and "2445.1" (CFBundleVersion: the Rufus build);
# people read "4.16-1" (DISPLAY_VERSION).
VERSION=$(scripts/version.sh --machine)
BUILD=$(scripts/version.sh --build)
CONFIG=release
BUNDLE_ID=io.github.leventehogger.macrufus
TEST_KEY=
FLAVOUR=universal
INSTALL=
while [[ $# -gt 0 ]]; do
  case "$1" in
    --flavour) FLAVOUR=${2:-}; shift; [[ $# -eq 0 ]] || shift ;;
    --install) INSTALL=1; shift ;;
    --test)
      [[ "${2:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "usage: $0 --test <major.minor.build>" >&2; exit 2; }
      VERSION=$2 BUILD=$2 CONFIG=debug BUNDLE_ID=io.github.leventehogger.macrufus.test
      # Read by MacRufusVersion in debug builds only
      TEST_KEY="<key>MacRufusTestVersion</key><string>$VERSION</string>"
      shift 2 ;;
    *) echo "usage: $0 [--flavour universal|arm64|x64] [--install | --test <version>]" >&2; exit 2 ;;
  esac
done
DISPLAY_VERSION=${VERSION%.*}-${VERSION##*.}
case "$FLAVOUR" in
  universal) ARCHS=(arm64 x86_64) ;;
  arm64) ARCHS=(arm64) ;;
  x64) ARCHS=(x86_64) ;;
  *) echo "error: unknown flavour '$FLAVOUR' (universal, arm64 or x64)" >&2; exit 2 ;;
esac
# Deployment target of the Swift code (platforms in Package.swift)
MIN_MACOS=14.0

APP=build/MacRufus.app
RES=$APP/Contents/Resources

# One SwiftPM build per architecture, joined with lipo for the universal app. The binaries are copied out after each
# build: newer SwiftPM (Swift Build) links every architecture to the same products directory. The prefix map keeps
# the build directory out of the C objects' __FILE__ strings.
BINS=()
for a in "${ARCHS[@]}"; do
  FLAGS=(-c "$CONFIG" --arch "$a" -Xcc "-fmacro-prefix-map=$ROOT/=")
  swift build "${FLAGS[@]}"
  bin=$(swift build "${FLAGS[@]}" --show-bin-path)
  out=build/bin-$a
  rm -rf "$out"; mkdir -p "$out"
  cp "$bin/MacRufus" "$bin/macrufus-helper" "$out/"
  BINS+=("$out")
done

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$RES/licenses/wimlib"
# Shipped without symbols (half of each binary). The dSYMs of this build (with every slice) stay next to the app, to
# symbolicate crash reports of this release. The toolchain's rpaths go too: nothing loads from @rpath, and the root
# helper must not search other directories (the check below fails the build if a binary ever needs one).
DSYMS=build/MacRufus-$DISPLAY_VERSION-$FLAVOUR.dSYMs
rm -rf "$DSYMS"; mkdir -p "$DSYMS"
for f in MacRufus macrufus-helper; do
  exe=$APP/Contents/MacOS/$f
  if [[ ${#BINS[@]} == 1 ]]; then
    cp "${BINS[0]}/$f" "$exe"
  else
    inputs=(); for b in "${BINS[@]}"; do inputs+=("$b/$f"); done
    lipo -create "${inputs[@]}" -output "$exe"
  fi
  [[ "$(lipo -archs "$exe" | tr ' ' '\n' | sort | xargs)" == "$(printf '%s\n' "${ARCHS[@]}" | sort | xargs)" ]] ||
    { echo "error: $f has the architectures '$(lipo -archs "$exe")', expected '${ARCHS[*]}'" >&2; exit 1; }
  dsymutil "$exe" -o "$DSYMS/$f.dSYM"
  # The rpaths go first and the linker's ad-hoc signature last (signed again below): Xcode 16's strip and
  # install_name_tool both refuse a binary whose signature was removed (its __LINKEDIT keeps a gap)
  for a in "${ARCHS[@]}"; do
    otool -arch "$a" -l "$exe" | awk '$1 == "cmd" { rp = ($2 == "LC_RPATH") } rp && $1 == "path" { sub(/^ *path /, ""); sub(/ \(offset [0-9]+\)$/, ""); print }'
  done | sort -u | while IFS= read -r r; do install_name_tool -delete_rpath "$r" "$exe" 2>/dev/null; done
  strip "$exe"
  codesign --remove-signature "$exe"
  for a in "${ARCHS[@]}"; do
    if otool -arch "$a" -L "$exe" | grep -q '@rpath'; then echo "error: $f ($a) loads from @rpath" >&2; exit 1; fi
    if otool -arch "$a" -l "$exe" | grep -q 'LC_RPATH'; then echo "error: $f ($a) still has an rpath" >&2; exit 1; fi
  done
done
rm -rf "${BINS[@]}"
cp -R Resources/dbx Resources/freedos Resources/grub Resources/grub2 Resources/syslinux Resources/mbr Resources/md5 \
      Resources/icons Resources/loc Resources/uefi-ntfs.img Resources/setup_x64.exe Resources/setup_arm64.exe \
      Resources/autorun.ico "$RES/"

# Licence and notices
cp LICENSE THIRD_PARTY_NOTICES.md "$RES/"
cp Sources/CMsSys/COPYING "$RES/licenses/GPL-2.0.txt"
cp Sources/CNTFS3G/COPYING.LIB "$RES/licenses/LGPL-2.0.txt"

cp Sources/CWimlib/COPYING* "$RES/licenses/wimlib/"

# The app can only run where every slice of every binary can (the Swift and the vendored C code share the
# deployment target)
minos() { otool -arch "$2" -l "$1" | awk '/LC_BUILD_VERSION/ {b=1} b && $1 == "minos" {print $2; exit}'; }
MIN=$MIN_MACOS
for f in "$APP/Contents/MacOS/"*; do
  for a in "${ARCHS[@]}"; do
    m=$(minos "$f" "$a")
    if [[ -n "$m" && "$(printf '%s\n%s\n' "$MIN" "$m" | sort -V | tail -1)" != "$MIN" ]]; then MIN=$m; fi
  done
done
if [[ "$MIN" != "$MIN_MACOS" ]]; then
  echo "warning: the app requires macOS $MIN instead of $MIN_MACOS." >&2
fi

# Icon: the Rufus logo (public domain, Resources/icons/LICENSE-icons.txt)
ICONSET=build/AppIcon.iconset
rm -rf "$ICONSET"; mkdir -p "$ICONSET"
# Only the sizes the 512 px source has: no upscaled 512@2x (IconServices scales the 512 up the same way), and the
# source itself, not a resampled copy, for 512 and 256@2x.
for s in 16 32 128 256; do
  sips -z $s $s Resources/icon/rufus-512.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  d=$((s * 2)); [[ $d == 512 ]] || sips -z $d $d Resources/icon/rufus-512.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
cp Resources/icon/rufus-512.png "$ICONSET/icon_256x256@2x.png"
cp Resources/icon/rufus-512.png "$ICONSET/icon_512x512.png"
iconutil -c icns "$ICONSET" -o "$RES/AppIcon.icns"
rm -rf "$ICONSET"

# The macOS language of every rufus.loc locale (LanguageParityTests.bundleLocalizations checks the list). Open and
# save panels and other system UI then follow the macOS language, as Windows' common dialogs follow the Windows
# language in Rufus; MacRufus' own texts still come from rufus.loc. Serbian is Rufus' Latin one.
LOCALIZATIONS="en ar bg zh-Hans zh-Hant hr cs da nl fi fr de el he hu id it ja ko lv lt ms nb fa pl pt-BR pt-PT ro ru
  sr-Latn sk sl es sv th tr uk vi"
LOC_XML=$(for l in $LOCALIZATIONS; do printf '<string>%s</string>' "$l"; done)

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleName</key><string>MacRufus</string>
  <key>CFBundleDisplayName</key><string>MacRufus</string>
  <key>CFBundleExecutable</key><string>MacRufus</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD</string>$TEST_KEY
  <key>LSMinimumSystemVersion</key><string>$MIN</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSHumanReadableCopyright</key><string>Copyright © 2026 the MacRufus authors. Rufus © 2011-2026 Pete Batard. GPLv3.</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array>$LOC_XML</array>
  <key>CFBundleDocumentTypes</key><array><dict>
    <key>CFBundleTypeName</key><string>Disk or ISO image</string>
    <key>CFBundleTypeRole</key><string>Viewer</string>
    <key>LSHandlerRank</key><string>Alternate</string>
    <key>LSItemContentTypes</key><array><string>public.iso-image</string><string>public.disk-image</string><string>public.data</string></array>
  </dict></array>
</dict></plist>
PLIST

# Ad-hoc signature, inside out (no Developer ID: users approve the first launch, see README.md)
codesign --force -s - "$APP/Contents/MacOS/macrufus-helper"
codesign --force -s - "$APP"
codesign --verify --deep --strict "$APP"
echo "Built $APP ($FLAVOUR: $(lipo -archs "$APP/Contents/MacOS/MacRufus"), version $DISPLAY_VERSION, macOS $MIN or later${TEST_KEY:+, debug test bundle $BUNDLE_ID})"

if [[ -n "$INSTALL" ]]; then
  rm -rf /Applications/MacRufus.app
  cp -R "$APP" /Applications/
  echo "Installed /Applications/MacRufus.app"
fi
