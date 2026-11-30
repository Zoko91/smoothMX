#!/bin/zsh
set -euo pipefail

echo "Stopping SmoothMX (restores mouse to native hardware mode)..."
osascript -e 'tell application "SmoothMX" to quit' 2>/dev/null || pkill -TERM -x SmoothMX 2>/dev/null || true
sleep 0.3

echo "Removing LaunchAgent (if installed)..."
rm -f "${HOME}/Library/LaunchAgents/com.smoothmx.app.plist"

echo "Removing /Applications/SmoothMX.app (if installed)..."
rm -rf "/Applications/SmoothMX.app"

echo "Removing saved preferences..."
defaults delete com.smoothmx.app 2>/dev/null || true

echo "SmoothMX completely removed. (You may also remove SmoothMX from System Settings > Privacy & Security > Accessibility.)"
