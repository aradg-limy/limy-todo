#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/env.sh
identity="${SIGN_IDENTITY:-Limy Todo Local}"
swift build -c release --sdk "$sdk"
bin="$(swift build -c release --sdk "$sdk" --show-bin-path)"
app=dist/Todobar.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp app/Info.plist "$app/Contents/Info.plist"
cp "$bin/Todobar" "$app/Contents/MacOS/Todobar"
codesign --force --sign "$identity" "$app"
codesign --verify --strict "$app"
echo "Built $app"
