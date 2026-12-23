#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/orca-agent-notch-test.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "[1/3] Compiling release binary..."
swiftc -O main.swift -lsqlite3 -o "$TMP_DIR/OrcaAgentNotch"

echo "[2/3] Compiling & running automated test suite..."
swiftc -D TESTING main.swift tests/OrcaAgentNotchTests.swift -lsqlite3 -o "$TMP_DIR/OrcaAgentNotchTests"
"$TMP_DIR/OrcaAgentNotchTests"

echo "[3/3] Running --scan CLI smoke test..."
SCAN_OUT="$("$TMP_DIR/OrcaAgentNotch" --scan)"
echo "$SCAN_OUT"
grep -q "== process discovery ==" <<< "$SCAN_OUT"
grep -q "== sessions ==" <<< "$SCAN_OUT"

echo ""
echo "All checks passed."
