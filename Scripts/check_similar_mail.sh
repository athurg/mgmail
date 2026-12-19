#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=$(mktemp -d)
trap 'rm -rf "$OUT"' EXIT
swiftc -O Scripts/SimilarMailCheck.swift Sources/MgmailApp/UI/SimilarMail.swift -o "$OUT/check"
"$OUT/check"
