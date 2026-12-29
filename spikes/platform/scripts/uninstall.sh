#!/bin/bash
set -euo pipefail
label=local.limytodo.spike
launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/$label.plist"
rm -rf "$HOME/Applications/Todo Platform Test.app"
rm -rf "$HOME/Library/Application Support/LimyTodoSpike"
security delete-generic-password -s "$label" >/dev/null 2>&1 || true
echo "Removed the platform test app"
