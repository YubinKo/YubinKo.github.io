#!/bin/bash
# Finder에서 더블클릭하면 실행됩니다.
cd "$(dirname "$0")" && swift build -c release && nohup .build/release/ClaudeUsage >/dev/null 2>&1 &
sleep 1; osascript -e 'tell application "Terminal" to close front window' >/dev/null 2>&1
