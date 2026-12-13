#!/bin/bash
# Builds the unit tests for x86_64 and runs them under Rosetta 2 (on an Intel Mac, natively).
#
# Usage: scripts/test-x86_64.sh
# `swift test --arch x86_64` builds them but cannot run them on Apple silicon: its test runner
# (swiftpm-testing-helper) runs as arm64 and cannot load an x86_64 bundle. Xcode's xctest is universal, runs XCTest
# and (with recent Xcode versions) Swift Testing tests, and exits non-zero when one fails. CI runs the x86_64 tests
# natively on an Intel runner instead.
set -euo pipefail
cd "$(dirname "$0")/.."

FLAGS=(--build-tests --arch x86_64)
swift build "${FLAGS[@]}"
BIN=$(swift build "${FLAGS[@]}" --show-bin-path)
shopt -s nullglob
bundles=("$BIN"/*.xctest)
[[ ${#bundles[@]} == 1 ]] || { echo "error: expected one test bundle in $BIN, found ${#bundles[@]}" >&2; exit 1; }
LOG=$(mktemp)
trap 'rm -f "$LOG"' EXIT
/usr/bin/arch -x86_64 "$(xcrun --find xctest)" "${bundles[0]}" 2>&1 | tee "$LOG"
# A runner that ran no Swift Testing tests passes too: require them
grep -qE 'Test run with [1-9][0-9]* tests? .*passed' "$LOG" || { echo "error: the Swift Testing tests did not run" >&2; exit 1; }
