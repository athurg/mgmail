#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source Scripts/app_bundle.sh
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
swift build
binary="$(swift build --show-bin-path)/$EXECUTABLE"
for flavor in release dev; do
    set_flavor "$flavor"
    app="$out/$APP_NAME.app"
    mkdir -p "$app/Contents/MacOS"
    cp "$binary" "$app/Contents/MacOS/$APP_NAME"
    copy_ai_resources "$app"
    write_info_plist "$app" 0.0.1 1
done
swiftc -parse-as-library Scripts/AIIntegrationCheck.swift Sources/MgmailApp/App/AppFlavor.swift \
    Sources/MgmailApp/Agent/AIIntegration.swift -o "$out/check"
"$out/check" "$out"
