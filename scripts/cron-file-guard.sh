#!/bin/bash
# /etc/crontabs/root 守护（2026-12-13 新增）
#
# 背景：本次 crontab 全丢的直接原因是 —— crontab 命令写 /var/spool/cron/crontabs/root，
#   而 s6 重建容器时读 /etc/crontabs/root，两者路径与格式都不同，从不同步。
#   keepalive 只修 crontab 命令那一路，没人管 /etc/crontabs/root 这个文件本身。
# 做法：每次比对，不同就补。纯幂等，无副作用。
set -u
K=/workspace/KhadaJhin
SRC=$K/keep/crontabs/root
DST_ETC=/etc/crontabs/root
DST_CFG=/config/crontabs/root
LOG=$K/keep/logs/cron-file-guard.log
mkdir -p "$K/keep/logs" 2>/dev/null

[ -f "$SRC" ] || { echo "$(date "+%F %T") SRC 缺失，跳过" >> "$LOG"; exit 0; }

# 1) /etc/crontabs/root（s6 重建读取源）
mkdir -p /etc/crontabs 2>/dev/null
if ! cmp -s "$SRC" "$DST_ETC" 2>/dev/null; then
  install -m 600 -o root -g root "$SRC" "$DST_ETC" 2>>"$LOG" \
    && echo "$(date "+%F %T") fixed /etc/crontabs/root" >> "$LOG"
fi

# 2) /config/crontabs/root（另一处恢复源）
if [ -d /config/crontabs ]; then
  if ! cmp -s "$SRC" "$DST_CFG" 2>/dev/null; then
    install -m 600 -o root -g root "$SRC" "$DST_CFG" 2>>"$LOG" \
      && echo "$(date "+%F %T") fixed /config/crontabs/root" >> "$LOG"
  fi
fi

# 3) 行数红线：少于 50 行视为异常，重装并告警
N=$(crontab -l 2>/dev/null | wc -l)
if [ "$N" -lt 50 ]; then
  crontab "$SRC" 2>>"$LOG" && echo "$(date "+%F %T") crontab 行数异常($N)，已重装" >> "$LOG"
fi
