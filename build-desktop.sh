#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
swift build -c release --product ring-desktop-demo "$@"
binary_dir=$(swift build -c release --show-bin-path "$@")
app="artifacts/OpenWalnut Voice Ring Native.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 755 "$binary_dir/ring-desktop-demo" "$app/Contents/MacOS/ring-desktop-demo"
install -m 644 DesktopDemo-Info.plist "$app/Contents/Info.plist"
install -m 644 QuickJS-LICENSE "$app/Contents/Resources/QuickJS-LICENSE"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
