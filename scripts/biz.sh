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
    # 生成**昨天**的日报。06:00 跑"今天"只能拿到当天 0-6 点这几小时的采集数据，
    # 实测同一天：06:00 生成 1152B（notif=0 usage=47）/ 全天数据 4189B（notif=502 usage=228）。
    # 改成显式传昨天的日期，日报才是完整一天。
    cd "$B/apps/wechat-c2" && python3 daily.py "$(date -d yesterday +%F)" >> "$L/wechat-daily.log" 2>&1 ;;
  *) echo "usage: biz.sh domain|daily"; exit 2 ;;
esac
rc=$?   # 必须先取，$(date) 会把它冲成 0
echo "$(date '+%F %T') $1 rc=$rc" >> "$L/biz.log"
exit $rc
