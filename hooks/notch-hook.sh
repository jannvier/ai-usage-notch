#!/bin/sh
# NotchIsland 알림 훅 — Claude Code · Codex · Antigravity의 훅에서 부른다
#   사용법: notch-hook.sh <도구> <이벤트>     (각 도구가 stdin으로 주는 JSON을 그대로 넘김)
#   예: notch-hook.sh claude Stop
# 하는 일: 작은 파일 하나를 NotchIsland가 보는 폴더에 떨구고 끝. 화면에는 아무것도 출력하지 않아서
#         도구의 동작(허락 결정 등)에는 끼어들지 않는다. NotchIsland를 한 번도 안 켰으면 아무것도 안 함.
dir="$HOME/Library/Application Support/NotchIsland/events"
if [ ! -d "$dir" ]; then cat >/dev/null 2>&1; exit 0; fi

# 이 훅이 어느 앱 안에서 실행됐는지 (Claude, Antigravity, Antigravity IDE, 터미널 …) 부모 프로세스를 거슬러 찾음
#   가장 바깥쪽 앱을 고른다 (Claude Code 프로그램 자체도 claude.app 안에 들어 있어서, 가장 안쪽을 고르면 틀림)
#   같이 확인: AI 도구가 이 도구를 부려서 돌린 건지. 두 가지 경우가 있다
#     - 다른 도구 밑에서 돎 (예: Codex가 일하다가 claude 명령을 실행)
#     - 같은 도구가 두 겹 (예: Antigravity가 일하다가 자기 명령줄 버전 agy를 또 실행)
#   그런 건 사용자가 시킨 작업이 아니라서 알림을 띄우지 않도록 "nested" 표시를 붙인다
app=$(ps -axo pid=,ppid=,comm= 2>/dev/null | awk -v p="$PPID" -v tool="$1" '
  { id = $1; pp[id] = $2; sub(/^[ \t]*[0-9]+[ \t]+[0-9]+[ \t]+/, ""); cm[id] = $0 }
  END {
    found = ""; nested = ""; same = 0
    for (i = 0; i < 40 && p > 1; i++) {
      k = index(cm[p], ".app/Contents/")
      if (k > 0) found = substr(cm[p], 1, k + 3)
      a = ""
      if (cm[p] ~ /(^|\/)codex$/) a = "codex"
      else if (cm[p] ~ /(^|\/)claude$/) a = "claude"
      else if (cm[p] ~ /(^|\/)agy$/) a = "antigravity"
      if (a != "" && a != tool) nested = "nested"
      if (a != "" && a == tool) same++
      p = pp[p]
    }
    if (same >= 2) nested = "nested"
    print found "\t" nested
  }')

tmp="$dir/.$$.tmp"
{ printf '%s\t%s\t%s\n' "$1" "$2" "$app"; head -c 200000; } > "$tmp" 2>/dev/null \
  && mv "$tmp" "$dir/$(date +%s)-$$.evt" 2>/dev/null
exit 0
