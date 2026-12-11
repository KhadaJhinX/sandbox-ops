#!/bin/bash
# 证书分发：把 /opt/dsh/tls/dsh.crt|dsh.key 同步到 dsh-tls 容器与云服务器，并按需重启 gate。
# 由 acme.sh 续期后自动调用（reloadcmd），也可手动执行。
set -u
SRC_CRT=/opt/dsh/tls/dsh.crt
SRC_KEY=/opt/dsh/tls/dsh.key
HOSTCERTDIR=/workspace/KhadaJhin/conf/certs
. /opt/dsh/frp2/vps.env
SSHK=$VPS_SSHK
SRV=$VPS_IP
LOG=/opt/dsh/bin/cert-fanout.log

log(){ echo "$(date '+%F %T') $*" >> "$LOG"; }
[ -s "$SRC_CRT" ] && [ -s "$SRC_KEY" ] || { log "源证书缺失"; exit 1; }

FP=$(openssl x509 -in "$SRC_CRT" -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2)
log "start fp=$FP"

# 1) dsh-tls（宿主目录，容器内不可见，走一次性 alpine + stdin）
docker run --rm -i -v "$HOSTCERTDIR:/c" alpine:3.20 sh -c 'cat > /c/YOUR_DOMAIN.crt' < "$SRC_CRT"
if [ $? -eq 0 ]; then
  docker run --rm -i -v "$HOSTCERTDIR:/c" alpine:3.20 sh -c 'cat > /c/YOUR_DOMAIN.key && chmod 600 /c/YOUR_DOMAIN.key' < "$SRC_KEY"
  docker exec dsh-tls nginx -s reload 2>/dev/null && log "dsh-tls reloaded" || log "dsh-tls reload failed"
fi

# 2) 云服务器（把 nginx -t / reload 的真实报错带回日志，不再吞掉）
if scp -i "$SSHK" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=15 \
     "$SRC_CRT" "root@$SRV:/etc/nginx/certs/YOUR_DOMAIN.crt" >/dev/null 2>&1 &&
   scp -i "$SSHK" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=15 \
     "$SRC_KEY" "root@$SRV:/etc/nginx/certs/YOUR_DOMAIN.kd" >/dev/null 2>&1; then
  ROUT=$(ssh -i "$SSHK" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=15 "root@$SRV" \
    'chmod 600 /etc/nginx/certs/YOUR_DOMAIN.kd 2>/dev/null
     STRAY=$(ls /etc/nginx/sites-enabled/ 2>/dev/null | grep -E "\.bak|\.orig|~$" | tr "\n" "," )
     [ -n "$STRAY" ] && echo "WARN stray-in-sites-enabled: $STRAY"
     if ! T=$(nginx -t 2>&1); then echo "NGINX_T_FAIL: $T"; exit 3; fi
     if ! R=$(systemctl reload nginx 2>&1); then echo "RELOAD_FAIL: $R"; exit 4; fi
     echo OK' 2>&1)
  RC=$?
  if [ $RC -eq 0 ]; then
    log "server reloaded"
    case "$ROUT" in *WARN*) log "server warn: $(printf '%s' "$ROUT" | tr '\n' ' ' | cut -c1-300)";; esac
  else
    log "server reload failed(rc=$RC): $(printf '%s' "$ROUT" | tr '\n' ' ' | cut -c1-400)"
  fi
else
  log "server push failed"
fi

# 3) gate：只在证书指纹与上次记录不同时才重启（否则白白断流一次）
FPMARK=/opt/dsh/tls/.last-fp
PREV=$(cat "$FPMARK" 2>/dev/null || echo none)
if [ "$PREV" = "$FP" ]; then
  log "证书未变，跳过 gate 重启"
else
  PID=$(pgrep -f 'gate/serve[r]\.mjs' | head -1)
  if [ -z "$PID" ]; then
    log "gate 未运行，跳过重启"
  else
    kill "$PID" 2>/dev/null && log "gate restarted (pid $PID)" || log "gate kill failed"
  fi
  echo "$FP" > "$FPMARK"
fi
log "done fp=$FP"
