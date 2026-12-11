#!/bin/bash
# 十分钟一次的健康检查 + 自愈：frpc / gate / 证书三方一致性 / 服务器可达性
set -u
LOG=/opt/dsh/bin/health.log
. /opt/dsh/frp2/vps.env
SSHK=$VPS_SSHK
SRV=$VPS_IP
log(){ echo "$(date '+%F %T') $*" >> "$LOG"; }

# 1) frpc
if ! pgrep -f 'frp[c] -c' >/dev/null 2>&1; then
  log "frpc 不在，拉起"
  timeout 40 bash /opt/dsh/bin/frp2-up.sh >/dev/null 2>&1
fi

# 2) gate（supervise.sh 自己会重建，仅记录）
G=$(curl -sk -m 6 -o /dev/null -w "%{http_code}" https://127.0.0.1:8000/ 2>/dev/null)
[ "$G" = "200" ] || log "gate 异常 code=$G"

# 3) 证书一致性：acme 源 vs gate vs 服务器
ACME=/root/.acme.sh/YOUR_DOMAIN_ecc/fullchain.cer
fp(){ openssl x509 -in "$1" -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2; }
A=$(fp "$ACME"); B=$(fp /opt/dsh/tls/dsh.crt)
if [ -n "$A" ] && [ "$A" != "$B" ]; then
  log "gate 证书与 acme 不一致，重新分发"
  bash /opt/dsh/bin/cert-fanout.sh >/dev/null 2>&1
fi
DAYS=$(openssl x509 -in /opt/dsh/tls/dsh.crt -noout -checkend 1209600 2>/dev/null && echo ok || echo soon)
[ "$DAYS" = "soon" ] && log "证书 14 天内到期，等待 acme cron 续期"

# 4) 服务器可达
if ! ssh -i "$SSHK" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 \
      "root@$SRV" 'systemctl is-active nginx >/dev/null && systemctl is-active frps >/dev/null' 2>/dev/null; then
  log "服务器 nginx/frps 或 SSH 不可达"
fi
log "ok gate=$G"
# 日志滚动
[ -f "$LOG" ] && [ "$(stat -c%s "$LOG")" -gt 512000 ] && tail -500 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
exit 0
