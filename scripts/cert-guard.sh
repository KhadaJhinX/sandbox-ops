#!/usr/bin/env bash
# 证书兜底：正常续期固定在每天 06:00；本脚本每小时的 :20 只在"快过期"时才动手
#   剩余 <=72 小时且距上次尝试 >=6 小时 → 立即强制续一次
CERT=/opt/ops/tls/ip.crt
LOG=/var/log/cert-guard.log
STAMP=/var/tmp/cert-guard.last
ts(){ date '+%F %T'; }
[ -f "$CERT" ] || { echo "$(ts) SKIP 证书文件不存在 $CERT" >> "$LOG"; exit 0; }
END=$(openssl x509 -in "$CERT" -noout -enddate 2>/dev/null | cut -d= -f2)
[ -n "$END" ] || { echo "$(ts) SKIP 无法读取证书有效期" >> "$LOG"; exit 0; }
LEFT=$(( $(date -d "$END" +%s) - $(date +%s) ))
HOURS=$(( LEFT / 3600 ))
if [ "$LEFT" -gt 259200 ]; then exit 0; fi          # >72h 不管，交给 06:00 的正常 cron
if [ -f "$STAMP" ] && [ $(( $(date +%s) - $(stat -c %Y "$STAMP") )) -lt 21600 ]; then exit 0; fi
touch "$STAMP"
echo "$(ts) TRIGGER 剩余 ${HOURS}h，执行强制续期" >> "$LOG"
if "/root/.acme.sh/acme.sh" --renew -d <YOUR_SERVER_IP> --ecc --force >> "$LOG" 2>&1; then
  NEW=$(openssl x509 -in "$CERT" -noout -enddate 2>/dev/null | cut -d= -f2)
  echo "$(ts) OK 续期完成，新到期时间 $NEW" >> "$LOG"
else
  echo "$(ts) FAIL 强制续期失败，见上方输出" >> "$LOG"
fi
[ -f "$LOG" ] && [ "$(stat -c%s "$LOG")" -gt 500000 ] && tail -n 1000 "$LOG" > "$LOG.t" && mv "$LOG.t" "$LOG"
exit 0
