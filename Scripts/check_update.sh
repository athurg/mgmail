#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=$(mktemp -d)
trap 'rm -rf "$OUT"' EXIT
swiftc -parse-as-library Scripts/UpdateCheck.swift \
    Sources/MgmailApp/Update/{AppVersion,UpdateInstaller,UpdateManifest,UpdatePolicy}.swift \
    -o "$OUT/check"
"$OUT/check" "$OUT" "$@"
