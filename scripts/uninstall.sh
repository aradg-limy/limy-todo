#!/bin/bash
set -euo pipefail
domain="gui/$(id -u)"
for label in local.todobar.app local.todobar.postgres; do
  launchctl bootout "$domain/$label" 2>/dev/null || true
  rm -f "$HOME/Library/LaunchAgents/$label.plist"
done
pkill -U "$(id -u)" -f "^$HOME/Applications/Todobar.app/Contents/MacOS/Todobar" 2>/dev/null || true
rm -rf "$HOME/Applications/Todobar.app"
echo "Removed the app. Your todos are still in $HOME/Library/Application Support/Todobar"
