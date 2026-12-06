#!/bin/bash
# cf-watch —— 读 Cloudflare KV，核对「沙箱外保活」wb-keeper 的真实状态。
#
# 定位（2026-11-18 用户定）：**纯观测，只写一条日志，不发任何邮件、不写告警专线文件。**
#   沙箱内允许发 QQ 邮件的只剩域名监控（domain-watch.py）；
#   「沙箱彻底死掉」的判死发信在沙箱外，由 Cloudflare Worker wb-watch 负责。
#   本脚本的价值只是：沙箱还活着的时候，能从内部提前看到 wb-keeper 的健康度
#   （比如 GW_BASIC 绑定掉了导致 ping 401），便于在它演变成"真失联"之前修掉。
#   它读 conf/cloudflare.env 只是为了调 Cloudflare API 读 KV，与发信凭据无关
#   （发信走 Email Routing 绑定，不用 SMTP、也不用 API Key）。
#
# 为什么独立成脚本而不是塞进 healthcheck.sh：
#   2026-11-18 一天内 healthcheck.sh 被并发全量重写过 3 次（15:33 / 15:49 / 15:58），
#   每次都会把往里加的新检查段静默吃掉（文件被整体覆盖，grep 都查不到）。
#   这条检查放在独立脚本 + 独立 cron（自己的锁、自己的日志），别人重写 healthcheck 也带不走它。
#
# 判据（全部来自 wb-keeper 写进 KV 的字段）：
#   lastPingCode  桌面网关 ping 的返回码，必须 200。非 200 说明 GW_BASIC 绑定丢了或口令变了。
#   lastPull      每 20 分钟无条件写，是最灵敏的存活信号（wb-watch 用 90 分钟判死，这里收紧到 60）。
#   left          token 剩余小时数，<12h 说明 selfkeep 重铸失败。
# 注意：lastBeat / lastPing 的时间戳**不能**当心跳看 —— Worker 有 KV 写预算，
#       状态不变时只在整点写一次，停在 HH:00 是正常的。
set -u
R="${KJ_ROOT:-/workspace/KhadaJhin}"
ENVF=$R/conf/cloudflare.env
LOG=$R/keep/logs/cf-watch.log
NS="${CF_KV_NS:-<YOUR_KV_NAMESPACE_ID>}"
TS=$(date '+%F %T')

say() { echo "$TS $*" >> "$LOG"; }
mkdir -p "$(dirname "$LOG")" 2> /dev/null
[ -f "$LOG" ] && [ "$(stat -c %s "$LOG" 2> /dev/null || echo 0)" -gt 131072 ] && {
  tail -n 800 "$LOG" > "$LOG.n" && mv "$LOG.n" "$LOG"
}
[ -r "$ENVF" ] || {
  say "SKIP 无 conf/cloudflare.env"
  exit 0
}

CFE=$(sed -n 's/^CF_EMAIL=//p' "$ENVF" | tr -d '"' | head -1)
CFK=$(sed -n 's/^CF_API_KEY=//p' "$ENVF" | tr -d '"' | head -1)
CFA=$(sed -n 's/^CF_ACCOUNT_ID=//p' "$ENVF" | tr -d '"' | head -1)

kvget() {
  curl -s -m 10 -H "X-Auth-Email: $CFE" -H "X-Auth-Key: $CFK" \
    "https://api.cloudflare.com/client/v4/accounts/$CFA/storage/kv/namespaces/$NS/values/$1" 2> /dev/null
}

PC=$(kvget lastPingCode)
LP=$(kvget lastPull)
CL=$(kvget left)

bad=0
msg=""
lpa=""
if [ -z "$PC" ]; then
  msg="$msg kv-unreadable"
elif [ "$PC" != 200 ]; then
  bad=1
  msg="$msg cf-ping=$PC(网关鉴权/链路异常，查 wb-keeper 的 GW_BASIC 绑定)"
fi

if [ -z "$LP" ]; then
  bad=1
  msg="$msg cf-pull=(无记录)"
elif lpts=$(date -d "$LP" +%s 2> /dev/null); then
  lpa=$((($(date +%s) - lpts) / 60))
  [ "$lpa" -le 60 ] || {
    bad=1
    msg="$msg cf-pull=${lpa}min(>60，外部保活已停)"
  }
else
  msg="$msg cf-pull(时间解析失败:$LP)"
fi

case "$CL" in
  '' | *[!0-9]*) ;;
  *) [ "$CL" -ge 12 ] || {
    bad=1
    msg="$msg token_left=${CL}h(<12h，selfkeep 重铸失败)"
  } ;;
esac

if [ "$bad" = 0 ]; then
  say "OK cf-ping=200 cf-pull=${lpa:-?}min left=${CL:-?}h"
  exit 0
fi

say "FAIL$msg"
exit 1
