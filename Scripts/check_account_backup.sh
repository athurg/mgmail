#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=$(mktemp -d)
trap 'rm -rf "$OUT"' EXIT
swiftc -O -parse-as-library \
    Scripts/AccountBackupCheck.swift \
    Sources/MgmailApp/Accounts/AccountBackup.swift \
    Sources/MgmailApp/App/SettingsStore.swift \
    Sources/MgmailApp/App/DevSeed.swift \
    Sources/MgmailApp/App/AppFlavor.swift \
    Sources/MgmailApp/Accounts/Profile.swift \
    Sources/MgmailApp/Auth/GoogleConfig.swift \
    Sources/MgmailApp/Update/UpdateManifest.swift \
    Sources/MgmailApp/Update/AppVersion.swift \
    -o "$OUT/account-backup-check"
"$OUT/account-backup-check"
