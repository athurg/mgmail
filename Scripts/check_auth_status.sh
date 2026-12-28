#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=$(mktemp -d)
trap 'rm -rf "$OUT"' EXIT
swiftc -module-cache-path "$OUT/cache" Scripts/AuthStatusCheck.swift \
    Sources/MgmailApp/Auth/AuthStatus.swift -o "$OUT/auth-status-check"
"$OUT/auth-status-check"
