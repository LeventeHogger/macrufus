#!/bin/bash
# The update files of a release (docs/RELEASE.md), for the three DMGs that scripts/make-dmg.sh --all built:
#   - update/macrufus_mac_<flavour>.ver from CHANGELOG.md (scripts/release-files.py), and their signatures,
#   - update/<DMG name>.sig for each DMG; the signatures of earlier releases' DMGs are removed,
#   - the GitHub release notes, written to <notes file>.
# The release workflow (.github/workflows/release.yml) runs this with the signing key from its secret.
#
# Usage: scripts/release-files.sh <notes file>
# The private key is read as scripts/sign-update.sh reads it ($MACRUFUS_SIGNING_KEY).
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $# -eq 1 ]] || { echo "usage: $0 <notes file>" >&2; exit 2; }

V=$(scripts/version.sh)
DMGS=("build/MacRufus-$V.dmg" "build/MacRufus-${V}_arm64.dmg" "build/MacRufus-${V}_x64.dmg")
for d in "${DMGS[@]}"; do [[ -f "$d" ]] || { echo "error: $d not found (scripts/make-dmg.sh --all)" >&2; exit 1; }; done

scripts/release-files.py --notes "$1"
for s in update/MacRufus-*.dmg.sig; do
  [[ -e "$s" ]] || continue
  case "$(basename "$s")" in "MacRufus-$V.dmg.sig" | "MacRufus-${V}_arm64.dmg.sig" | "MacRufus-${V}_x64.dmg.sig") ;; *) rm "$s" ;; esac
done
scripts/sign-update.sh "${DMGS[@]}" update/macrufus_mac_universal.ver update/macrufus_mac_arm64.ver \
  update/macrufus_mac_x64.ver
