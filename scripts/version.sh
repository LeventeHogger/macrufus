#!/bin/bash
# Prints MacRufus' version, read from Sources/RufusCore/Version.swift (RufusBaseVersion and MacRufusVersion.revision;
# docs/RELEASE.md#versions).
#
# Usage: scripts/version.sh [--display | --machine | --build | --base]
#   --display  4.16-1     (default) as people read it: tags, releases, DMG names
#   --machine  4.16.1     CFBundleShortVersionString and the `version` of the update files
#   --build    2445.1     CFBundleVersion: the Rufus build, then the revision
#   --base     4.16.2445  the Rufus release MacRufus ports
set -euo pipefail
SRC="$(cd "$(dirname "$0")/.." && pwd)/Sources/RufusCore/Version.swift"

BASE=$(sed -n 's/^ *public static let string = "\([0-9]*\.[0-9]*\.[0-9]*\)".*/\1/p' "$SRC")
REVISION=$(sed -n 's/^ *static let revision = \([0-9]*\)$/\1/p' "$SRC")
[[ "$BASE" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$REVISION" =~ ^[1-9][0-9]*$ ]] || {
  echo "error: cannot read the version from $SRC" >&2; exit 1; }

case "${1:---display}" in
  --display) echo "${BASE%.*}-$REVISION" ;;
  --machine) echo "${BASE%.*}.$REVISION" ;;
  --build) echo "${BASE##*.}.$REVISION" ;;
  --base) echo "$BASE" ;;
  *) echo "usage: $0 [--display | --machine | --build | --base]" >&2; exit 2 ;;
esac
