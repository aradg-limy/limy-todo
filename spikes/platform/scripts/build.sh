#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
identity="${SIGN_IDENTITY:--}"
sdk=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
[ -d "$sdk" ] || { echo "Missing SDK: $sdk" >&2; exit 1; }
swift build -c release --sdk "$sdk"
bin="$(swift build -c release --sdk "$sdk" --show-bin-path)"
app="dist/Todo Platform Test.app"
mkdir -p "$app/Contents/MacOS"
cp Info.plist "$app/Contents/Info.plist"
cp "$bin/Spike" "$app/Contents/MacOS/Spike"
codesign --force --sign "$identity" "$app"
codesign --verify --strict --verbose=2 "$app"
echo "Built $app"
