#!/bin/bash
# 业务自动化统一入口（沙箱内）
set -u
B=${KJ_ROOT:-/workspace/KhadaJhin}
S=$B/apps/ops-scripts
L=$B/keep/logs
mkdir -p "$L" "$B/data/domain-watch"
export DW_CONF=$B/apps/ops-private/domain-watch.conf
export DW_STATE=$B/data/domain-watch/state.json
# 2026-11-18（用户 m00627）：域名告警要发 QQ 邮件，恢复注入 mail.env ——
#   2026-11-19 起 domain-watch.py 是沙箱内唯一的发信者（frp 流量告警已删）。
export DW_MAILENV=$B/apps/ops-private/secrets/mail.env
case "${1:-}" in
  domain)
    python3 "$S/domain-watch.py" check >> "$L/domain-watch.log" 2>&1 ;;
  daily)
    # 示例：按你的业务补一个"日报"分支。要点是**显式传昨天的日期**——
    # 06:00 跑"今天"只能拿到当天 0-6 点的数据，日报会短一大截。
    # cd "$B/apps/<YOUR_APP>" && python3 daily.py "$(date -d yesterday +%F)" >> "$L/daily.log" 2>&1 ;;
    echo "daily: 未配置业务脚本（见本文件注释）"; exit 2 ;;
  *) echo "usage: biz.sh domain|daily"; exit 2 ;;
esac
rc=$?   # 必须先取，$(date) 会把它冲成 0
echo "$(date '+%F %T') $1 rc=$rc" >> "$L/biz.log"
exit $rc
