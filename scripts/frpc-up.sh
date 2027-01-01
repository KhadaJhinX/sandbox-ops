#!/bin/bash
# frp 隧道常驻守卫（dsh 的主入口走的这条）。
# 与 cpolar 的关系：cpolar 的 dsh 备用隧道已于 2026-11-16 移除（用户要求
# cpolar 只留 SSH 进机通道），frp 现在是 dsh 的唯一公网入口。
#
# 链路：浏览器 → 52frp 香港精品(:5633) → frpc → dsh-tls(19443, nginx 终止 TLS + gzip)
#       → dsh:8000 (gate) → dsh web:19000
# 端口分工（2026-11-13 恢复原状）：
#   19442 = 原 cpolar 回源桥，2026-11-16 随备用隧道一起下线，端口已空出
#   19443 = frp 的 TLS 终止层（本脚本负责），带 gzip
set -u
B=${KJ_ROOT:-/workspace/KhadaJhin}
LOG=$B/keep/logs/frpc-up.log
CONF=$B/conf/frpc-kh.toml
PIDF=$B/data/frpc-kh.pid
mkdir -p "$B/keep/logs" "$B/data"
log(){ echo "$(date '+%F %T') $*" >>"$LOG"; }

# TLS 终止层（frp 是 TCP 隧道，证书必须在这里终止；同时承担 gzip）
if ! docker inspect -f '{{.State.Running}}' dsh-tls 2>/dev/null | grep -q true; then
  if docker ps -a --format '{{.Names}}' | grep -qx dsh-tls; then
    docker start dsh-tls >/dev/null 2>&1 && log 'restart dsh-tls'
  else
    docker run -d --privileged --name dsh-tls --restart unless-stopped --log-opt max-size=10m --log-opt max-file=3 --network kj_apps \
      -v "$B/conf/dsh-tls.conf:/etc/nginx/conf.d/default.conf:ro" \
      -v "$B/conf/certs:/etc/nginx/certs:ro" \
      -p 19443:8443 --memory 128m --cpus 0.3 nginx:1.27-alpine >/dev/null 2>&1 \
      && log 'create dsh-tls'
  fi
fi

# frpc
if [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF")" 2>/dev/null; then exit 0; fi
[ -f "$CONF" ] || { log "SKIP: $CONF 不存在"; exit 0; }
cd "$B" || exit 0
setsid ./bin/frpc -c conf/frpc-kh.toml </dev/null >>"$B/keep/logs/frpc-kh.log" 2>&1 &
echo $! > "$PIDF"
sleep 2
if kill -0 "$(cat "$PIDF")" 2>/dev/null; then
  log "frpc started pid=$(cat "$PIDF")"
else
  log 'frpc FAILED'
fi
if [ -f "$LOG" ] && [ "$(stat -c %s "$LOG")" -gt 262144 ]; then tail -n 300 "$LOG" >"$LOG.n"; mv "$LOG.n" "$LOG"; fi
exit 0
