#!/bin/bash
# chromium-guard.sh —— 浏览器实例看门狗 v3（2026-11-29）
#
# 背景：11-28 整机负载 228，根因是 72 个 chromium 进程（十几次 playwright/puppeteer
# 调用 launch 后没 close），把 3 核吃满。原有护栏只在 /usr/local/bin/chromium-nosandbox
# （--renderer-process-limit=4 / --js-flags=--max-old-space-size=512），只管单实例的
# 渲染进程数，没有"同时存在几个浏览器"的上限，也没有孤儿回收。
#
# 历次修正：
#   v1 ps etimes 判孤儿 —— 本容器 /proc/uptime 与 starttime 不同源，算出 4112522976s
#      这种天文数字，把守卫自己的循环都当孤儿杀了（14:13 自杀）。
#   v2 改为"cmdline 含 chromium"判主体 + ppid==1 判孤儿 —— 仍会误伤 cmdline 里
#      只是提到 chromium 的普通 shell（14:50 实测把测试脚本杀了）。
#   v3 认**可执行文件**而不是命令行文本：/proc/PID/exe 的 basename 必须是
#      chromium / chrome / chromium-browser / headless_shell，才当作浏览器主体。
#      命令行里有 chromium 字样的 shell、grep、编辑器一律不碰。
#
# 策略：
#   a. 孤儿回收：ppid==1（父进程已死，被 reparent 给 supervisor）的浏览器主体 -> TERM，5s 不退再 KILL。
#   b. 实例上限：浏览器主体数 > MAX_BROWSERS(默认 3) -> 从最老开始杀到剩 3。
#
# 用法：chromium-guard.sh [--dry-run]
# 日志：/opt/dsh/logs/chromium-guard.log（只记动作）

set -u
DRY=""
[ "${1:-}" = "--dry-run" ] && DRY="--dry-run"
MAX_BROWSERS="${MAX_BROWSERS:-3}"   # 同时存活的浏览器实例上限

LOG=/opt/dsh/logs/chromium-guard.log
mkdir -p "$(dirname "$LOG")" 2>/dev/null
say(){ echo "$(date '+%F %T') $*" >> "$LOG"; }

kill_pid(){
  local pid=$1 why=$2
  if [ -n "$DRY" ]; then echo "[dry] would kill $pid ($why)"; return; fi
  say "killed $pid ($why)"
  kill -TERM "$pid" 2>/dev/null
  for _ in 1 2 3 4 5; do
    sleep 1
    kill -0 "$pid" 2>/dev/null || return 0
  done
  kill -KILL "$pid" 2>/dev/null
}

# 浏览器主体判定（v3）：看 /proc/PID/exe，不看命令行文本
is_browser(){
  local pid=$1 exe base cmd
  exe=$(readlink "/proc/$pid/exe" 2>/dev/null) || return 1
  [ -n "$exe" ] || return 1
  base=${exe##*/}
  case "$base" in
    chromium|chromium-browser|chrome|chrome.exe|headless_shell) ;;
    *) return 1 ;;
  esac
  # 渲染/GPU/utility 子进程、crashpad 之类不算主体
  cmd=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null)
  case "$cmd" in *"--type="*) return 1 ;; esac
  case "$base" in *crashpad*) return 1 ;; esac
  return 0
}

PROCS=()
for d in /proc/[0-9]*; do
  pid=${d#/proc/}
  [ "$pid" = "$$" ] && continue
  [ "$pid" = "1" ] && continue
  is_browser "$pid" || continue
  st=$(awk '{print $22}' "$d/stat" 2>/dev/null) || continue
  [ -n "$st" ] || continue
  ppid=$(awk '{print $4}' "$d/stat" 2>/dev/null)
  PROCS+=("$pid|$ppid|$st")
done

[ ${#PROCS[@]} -eq 0 ] && exit 0

# 1) 孤儿回收
for row in "${PROCS[@]}"; do
  IFS='|' read -r pid ppid st <<<"$row"
  [ "$ppid" = "1" ] || continue
  kill_pid "$pid" "orphan (ppid=1)"
done

# 2) 实例上限：按 starttime 排序（相对比较，不依赖墙钟），从最老开始杀
mapfile -t SORTED < <(for row in "${PROCS[@]}"; do IFS='|' read -r pid ppid st <<<"$row"; echo "$st $pid"; done | sort -n)
N=${#SORTED[@]}
if [ "$N" -gt "$MAX_BROWSERS" ]; then
  excess=$(( N - MAX_BROWSERS ))
  for ((i=0; i<excess; i++)); do
    set -- ${SORTED[$i]}
    kill_pid "$2" "over limit ${N}>${MAX_BROWSERS}"
  done
fi