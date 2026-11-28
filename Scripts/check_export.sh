#!/bin/bash
# 跑一遍长截图导出规划逻辑的自检。
#
# 和 check_search.sh 同一个路数：MailExportLayout.swift 只依赖 Foundation/CoreGraphics，
# 单独拿 swiftc 编出来跑就行。
set -euo pipefail

cd "$(dirname "$0")/.."
OUT=$(mktemp -d)
trap 'rm -rf "$OUT"' EXIT

swiftc -O \
    Scripts/MailExportCheck.swift \
    Sources/MgmailApp/UI/MailExportLayout.swift \
    -o "$OUT/export-check"

"$OUT/export-check"
