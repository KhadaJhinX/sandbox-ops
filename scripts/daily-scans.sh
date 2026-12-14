#!/bin/bash
# 全盘扫描批处理入口（2026-12-13 建，2026-12-14 改频率型）
#
# 用户规矩（2026-12-14 更新）：定点任务只保留 22:00 备份一个刻度；
# 其余一律改成**频率型**并降频。本入口原为 0 6 * * *，现为 0 */6 * * *（每 6 小时）。
# 实测单次耗时约 22 秒（biz 1s + manifest 1s + secret-scan 20s），一天 4 次负担极轻。
# 内部**串行**跑，逐个 ionice -c3 nice -n 19，保证任何时刻只有一个重 IO 任务在跑
# （12-13 那次 IO 风暴就是三个全盘扫描同时起造成的）。
set -u
K=/workspace/KhadaJhin
L=$K/keep/logs/daily-0600.log
mkdir -p "$K/keep/logs" 2>/dev/null
say(){ echo "$(date "+%F %T") $*" >> "$L"; }

run(){ # name cmd...
  n=$1; shift
  say "start $n"
  ionice -c3 nice -n 19 "$@" >/dev/null 2>&1
  say "end   $n rc=$?"
}

say "=== 全盘扫描批处理开始 (每6h) ==="
run biz         /bin/bash "$K/keep/biz.sh" daily
run manifest    /bin/bash "$K/keep/manifest-daily.sh"
run secret-scan /bin/bash "$K/keep/secret-scan.sh"
say "=== 全盘扫描批处理结束 ==="
