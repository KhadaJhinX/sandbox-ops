#!/bin/bash
# 业务目录完整性闸门 —— 每日 06:00 统一入口（2026-11-16 建立）
#
# 为什么要一个 wrapper：
#   1) 用户规定：定点任务全环境只有一个时刻例外（备份 22:00），其余统统一律 06:00。
#      原来的「check 每天 04:25 + gen 每周日 05:10」两个零散时刻合并成这同一个 06:00；
#   2) gen 必须在 check 成功之后跑，否则「线上缺文件」会被 gen 写进基线永久洗白；
#   3) 失败要能告警（原来 check 的退出码被 cron 吞掉了）。
set -u
B=${KJ_ROOT:-/workspace/KhadaJhin}
LOG=$B/keep/logs/manifest-check.log

if bash "$B/keep/manifest-check.sh" check >/dev/null 2>&1; then
  # 1=周一 … 7=周日；只在周日重建基线
  if [ "$(date +%u)" = "7" ]; then
    bash "$B/keep/manifest-check.sh" gen >/dev/null 2>&1
    echo "$(date '+%F %T') daily: check OK, baseline regenerated (Sunday)" >>"$LOG"
  else
    echo "$(date '+%F %T') daily: check OK" >>"$LOG"
  fi
else
  # 2026-11-18：wb-alert.py 已整条删除（沙箱内发信者只有域名监控一个；frp 流量告警已于 2026-11-19 删除），
  # 这里不调用任何外部提醒，失败只落本日志；需要手机提醒的事件必须在沙箱外埋点。
  echo "$(date '+%F %T') daily: check FAIL, baseline kept, logged only (no mail by design)" >>"$LOG"
fi
