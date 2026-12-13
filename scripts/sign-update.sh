#!/bin/bash
# Signs update files for MacRufus' update check: the raw 256-byte RSA-2048 PKCS#1 v1.5 SHA-256 signature that Rufus'
# ValidateOpensslSignature() (pki.c) expects, verified afterwards against the public key derived from the same
# private key.
#
# - A version file (update/macrufus_mac_<flavour>.ver) gets <file>.sig next to it.
# - A release DMG (build/MacRufus-<version>-<n>-<flavour>.dmg) gets update/<file name>.sig in the repository, where the
#   update dialog fetches it (RufusUpdateCheck.downloadSignatureURL): the release page carries the DMGs only.
#   `-o <dir>` writes the DMG signatures to <dir> instead (test servers, docs/TESTING.md).
#
# Usage: scripts/sign-update.sh [-o <dir>] <file>...
# The private key is read from $MACRUFUS_SIGNING_KEY, or ~/.config/macrufus/update-signing-key.pem.
# It must stay outside the repository; its public half is RufusUpdateCheck.modulus (Sources/RufusCore/Update.swift).
set -euo pipefail

KEY="${MACRUFUS_SIGNING_KEY:-$HOME/.config/macrufus/update-signing-key.pem}"
DMG_SIGS="$(cd "$(dirname "$0")/.." && pwd)/update"
if [[ "${1:-}" == "-o" ]]; then
  [[ -d "${2:-}" ]] || { echo "error: -o needs an existing directory" >&2; exit 2; }
  DMG_SIGS=$2; shift 2
fi
[[ $# -ge 1 ]] || { echo "usage: $0 [-o <dir>] <file>..." >&2; exit 2; }
[[ -r "$KEY" ]] || { echo "error: signing key not found (set MACRUFUS_SIGNING_KEY)" >&2; exit 1; }

PUB=$(mktemp)
trap 'rm -f "$PUB"' EXIT
openssl pkey -in "$KEY" -pubout -out "$PUB" 2>/dev/null

for f in "$@"; do
  [[ -f "$f" ]] || { echo "error: $f not found" >&2; exit 1; }
  if [[ "$f" == *.dmg ]]; then sig=$DMG_SIGS/$(basename "$f").sig; else sig=$f.sig; fi
  openssl dgst -sha256 -sign "$KEY" -out "$sig" "$f"
  size=$(wc -c < "$sig" | tr -d ' ')
  [[ "$size" == 256 ]] || { echo "error: $sig is $size bytes, expected 256 (RSA-2048 key?)" >&2; rm -f "$sig"; exit 1; }
  openssl dgst -sha256 -verify "$PUB" -signature "$sig" "$f" >/dev/null
  echo "Signed $f -> $sig"
done
