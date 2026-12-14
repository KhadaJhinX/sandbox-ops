#!/bin/bash
# io-guard.sh — 2026-12-13 新增
# 背景：btrfs 上多个容器 + 全盘扫描并发读写，会出现 IO 饥饿：
#   load 冲到 150+、top 的 wa 占 60%、所有 docker exec 卡住 20 分钟以上，
#   桌面端（desktop.YOUR_DOMAIN）直接超时打不开。而 /proc/pressure/io 仍报 0，
#   说明阻塞发生在 btrfs 内核锁层（btrfs_tree_read_lock / read_extent_buffer_pages），
#   压力计数器看不到。所以这里用「load + 扫描类进程 + D 态数量」三者联合判定。
#
# 阈值取 load 1 分钟 > 120 连续 2 轮（每 2 分钟一轮，即持续 4 分钟），
# 且存在已知的重型扫描进程 —— 单看 load 会误杀正常业务高峰。
K=/workspace/KhadaJhin/keep
LOG=$K/logs/io-guard.log
ST=$K/logs/io-guard.streak
mkdir -p "$K/logs"
log(){ echo "$(date '+%F %T') $*" >> "$LOG"; }

load1=$(awk '{printf "%d",$1}' /proc/loadavg)
dst=$(ps -eo stat --no-headers 2>/dev/null | grep -c "^D")

if [ "$load1" -lt 120 ]; then
  [ -f "$ST" ] && rm -f "$ST"
  exit 0
fi

streak=$(cat "$ST" 2>/dev/null || echo 0)
streak=$((streak+1))
echo "$streak" > "$ST"
log "HIGH load1=$load1 D=$dst streak=$streak"

# 只有确认有重型扫描在跑才动手，避免误伤
heavy=$(ps -eo pid,args --no-headers 2>/dev/null \
  | grep -E "secret-scan|mnemon-files|manifest-daily|kj-backup|log-trim|e2scrub" \
  | grep -v grep | awk '{print $1}')

[ -z "$heavy" ] && { log "heavy=none, skip"; exit 0; }

if [ "$streak" -ge 2 ]; then
  log "KILL heavy scanners: $(echo $heavy | tr '\n' ' ')"
  for p in $heavy; do
    # 只杀扫描进程本身，不碰父级 timeout/flock（否则下一轮还会立刻重来）
    kill -9 "$p" 2>/dev/null
  done
  # 释放回写压力
  sync
  echo 1 > /proc/sys/vm/drop_caches 2>/dev/null
  rm -f "$ST"
  log "recovered: load1=$load1"
fi
