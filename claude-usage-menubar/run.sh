#!/bin/bash
# 빌드 후 실행 (터미널용)
cd "$(dirname "$0")" && swift build -c release && exec .build/release/ClaudeUsage
