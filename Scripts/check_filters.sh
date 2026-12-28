#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=$(mktemp -d)
trap 'rm -rf "$OUT"' EXIT
swiftc -module-cache-path "$OUT/cache" Scripts/FilterCheck.swift \
    Sources/MgmailApp/Gmail/GmailFilter.swift -o "$OUT/filter-check"
"$OUT/filter-check"
