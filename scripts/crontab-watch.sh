#!/usr/bin/env bash
# 监控 crontab 是否被外部改动（其它 agent / 手工操作）
SNAP=/opt/ops/private/crontab.expected
LOG=/var/log/crontab-watch.log
TS=$(date '+%F %T')
cur=$(crontab -l 2>/dev/null)
[ -f "$SNAP" ] || { printf '%s\n' "$cur" > "$SNAP"; echo "$TS INIT 建立基线" >> "$LOG"; exit 0; }
if ! diff -q <(printf '%s\n' "$cur") "$SNAP" >/dev/null 2>&1; then
  echo "$TS CHANGED crontab 与基线不一致" >> "$LOG"
  diff <(printf '%s\n' "$cur") "$SNAP" >> "$LOG" 2>&1
  printf '%s\n' "$cur" > "$SNAP"
fi
exit 0
