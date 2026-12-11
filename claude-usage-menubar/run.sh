#!/bin/bash
# 더블클릭 또는 `bash ClaudeUsage.command` 한 번이면 끝.
# 빌드 실패 시 Command Line Tools를 재설치하고 다시 빌드한 뒤 실행합니다.
cd "$(dirname "$0")"

build() { swift build -c release 2>&1 | tail -5; [ -x .build/release/ClaudeUsage ]; }

if ! build; then
  echo "빌드 실패 → Command Line Tools 재설치 (sudo 비밀번호 필요)"
  sudo rm -rf /Library/Developer/CommandLineTools
  touch /tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress
  label=$(softwareupdate -l 2>/dev/null | grep -E '^\s*\* Label: Command Line Tools' | sed 's/^.*Label: //' | sort -V | tail -1)
  if [ -n "$label" ]; then
    sudo softwareupdate -i "$label" --verbose
  else
    xcode-select --install; echo "설치 팝업이 끝나면 Enter"; read -r
  fi
  rm -f /tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress
  sudo xcode-select --switch /Library/Developer/CommandLineTools
  build || { echo "그래도 실패했습니다. 위 에러를 Claude에게 보내 주세요."; exit 1; }
fi

pkill ClaudeUsage 2>/dev/null
nohup .build/release/ClaudeUsage >/dev/null 2>&1 &
echo "실행됨: 메뉴 막대의 'Claude' 를 확인하세요."
