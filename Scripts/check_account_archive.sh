#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=$(mktemp -d)
trap 'rm -rf "$OUT"' EXIT
swiftc -parse-as-library Scripts/AccountArchiveCheck.swift Sources/MgmailApp/Auth/AccountArchive.swift -o "$OUT/check"
"$OUT/check"
