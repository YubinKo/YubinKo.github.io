#!/bin/bash
# 더블클릭 또는 `bash ClaudeUsage.command` 한 번이면 빌드 후 실행합니다.
cd "$(dirname "$0")" || exit 1

# Swift 툴체인 자체가 없거나 고장났을 때만 Command Line Tools 설치를 안내합니다.
# (코드 컴파일 에러로 CLT를 지우는 일은 없습니다.)
if ! xcrun swift --version >/dev/null 2>&1; then
  echo "Swift(Command Line Tools)를 찾을 수 없습니다. 설치 창을 엽니다…"
  xcode-select --install 2>/dev/null
  echo "설치가 끝나면 이 스크립트를 다시 실행하세요."
  exit 1
fi

echo "빌드 중…"
swift build -c release 2>&1 | tail -30
if [ "${PIPESTATUS[0]}" -ne 0 ] || [ ! -x .build/release/ClaudeUsage ]; then
  echo "빌드 실패. 위 에러 메시지를 Claude에게 보내 주세요."
  echo "(Xcode 업데이트 직후라면: sudo xcode-select --reset 후 다시 시도)"
  exit 1
fi

pkill -x ClaudeUsage 2>/dev/null
nohup .build/release/ClaudeUsage >/dev/null 2>&1 &
echo "실행됨: 메뉴 막대의 '주 ..% · 월 ..%' 를 확인하세요."
echo "처음 실행 시 키체인 접근 확인 창이 뜨면 '항상 허용'을 누르세요 (Claude Code 로그인 정보로 공식 사용량을 읽습니다)."
