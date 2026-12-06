#!/bin/bash
# 清理 2222 端口上"半死"的 sshd-session
#
# 背景：本地反向隧道 ssh -N -R 2222:127.0.0.1:22 因 cpolar 抖动断开时，客户端来不及发 FIN，
# 云端 sshd-session 仍占着 2222 监听 → 本地重连必报 remote port forwarding failed，
# 一直卡到旧会话自己超时（实测可达 30 分钟）。由本地守护在失败时调用本脚本踢掉。
#
# 2026-11-18 改：同时监听 IPv4/IPv6 时会各自留下一条记录，原来只 kill 一个 pid，
# 必须清掉全部占用者才能让本地 -R 抢到端口。
#
# 安全性：只匹配 ":2222 "（带空格，避免误匹配 :22），且只在本地 -R 刚刚失败时调用——
# 那一刻监听 2222 的会话绝不可能是本次连接（本次根本没建起来）。
#
# 用法：sb-tunnel-clear.sh          # 真删
#       sb-tunnel-clear.sh --dry    # 只打印
set -u
DRY=0
[ "${1:-}" = "--dry" ] && DRY=1

pids=$(ss -ltnp 2>/dev/null | grep ':2222 ' | grep -o 'pid=[0-9]*' | cut -d= -f2 | sort -u)

if [ -z "$pids" ]; then
  echo "$(date '+%F %T') 2222 free"
  exit 0
fi

self=$$
killed=""
for p in $pids; do
  # 别杀自己的父链（管理通道）
  ppid_of_p=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')
  if [ "$p" = "$self" ] || [ "$p" = "$ppid_of_p" ]; then
    echo "$(date '+%F %T') refuse: pid=$p is on our own chain"
    continue
  fi
  if [ "$DRY" = 1 ]; then
    echo "$(date '+%F %T') would kill pid=$p ($(ps -o cmd= -p "$p" 2>/dev/null | cut -c1-60))"
    continue
  fi
  kill "$p" 2>/dev/null
  killed="$killed $p"
done

if [ "$DRY" = 1 ]; then
  exit 0
fi

sleep 1
# 仍然占着就用 SIGKILL 补刀
left=$(ss -ltnp 2>/dev/null | grep ':2222 ' | grep -o 'pid=[0-9]*' | cut -d= -f2 | sort -u)
for p in $left; do
  kill -9 "$p" 2>/dev/null
  killed="$killed ${p}(KILL)"
done
sleep 1

if ss -ltn 2>/dev/null | grep -q ':2222 '; then
  echo "$(date '+%F %T') FAILED to free 2222 (tried:$killed)"
  exit 1
fi
echo "$(date '+%F %T') freed 2222 (killed:$killed)"
exit 0
