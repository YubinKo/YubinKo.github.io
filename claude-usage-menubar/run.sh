#!/bin/bash
# 컴파일 후 백그라운드 실행
set -e
cd "$(dirname "$0")"
swiftc -O ClaudeUsage.swift -o ClaudeUsage
nohup ./ClaudeUsage >/dev/null 2>&1 &
echo "메뉴 막대에 'Claude …' 가 나타납니다. (종료: 메뉴의 종료 또는 pkill ClaudeUsage)"
