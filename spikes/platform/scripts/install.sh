#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
label=local.limytodo.spike
name="Todo Platform Test.app"
target="$HOME/Applications/$name"
plist="$HOME/Library/LaunchAgents/$label.plist"
domain="gui/$(id -u)"
SIGN_IDENTITY="${SIGN_IDENTITY:-Limy Todo Local}" ./scripts/build.sh
launchctl bootout "$domain/$label" 2>/dev/null || true
mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents"
rm -rf "$target"
ditto "dist/$name" "$target"
cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key><array><string>$target/Contents/MacOS/Spike</string></array>
  <key>AssociatedBundleIdentifiers</key><string>$label</string>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ProcessType</key><string>Interactive</string>
</dict>
</plist>
PLIST
plutil -lint "$plist"
for attempt in 1 2 3 4 5; do
  launchctl bootstrap "$domain" "$plist" && break
  [ "$attempt" = 5 ] && exit 1
  sleep 1
done
echo "Installed $target"
