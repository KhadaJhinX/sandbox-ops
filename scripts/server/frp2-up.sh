#!/bin/bash
# 拉起 frpc -> YOUR_VPS_IP，并在"刚从宕机恢复"时清一次 CF 缓存
# 由 workbuddy-devtop 的 /etc/cron.d/dsh-frp2 每 5 分钟调用；已在跑则直接退出
set -u
for v in http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY; do unset "$v"; done

pgrep -x frpc >/dev/null && exit 0

setsid nohup env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u all_proxy -u ALL_PROXY \
  /opt/dsh/frp2/frpc -c /opt/dsh/frp2/frpc.toml >>/opt/dsh/frp2/frpc.out 2>&1 < /dev/null &
sleep 5

if ! pgrep -x frpc >/dev/null; then
  echo "frpc failed to start: $(date '+%F %T')" >> /opt/dsh/frp2/start.log
  tail -5 /opt/dsh/frp2/frpc.log
  exit 1
fi
echo "frpc started pid=$(pgrep -x frpc) at $(date '+%F %T')" >> /opt/dsh/frp2/start.log

# 恢复后清 CF 边缘缓存，避免把宕机期间的 404 长时间挂在边缘
if [ -f /opt/dsh/frp2/cf.env ]; then
  . /opt/dsh/frp2/cf.env
  sleep 10
  curl -s -m 20 -X POST "https://api.cloudflare.com/client/v4/zones/$CF_ZONE/purge_cache" \
    -H "X-Auth-Email: $CF_EMAIL" -H "X-Auth-Key: $CF_KEY" \
    -H 'Content-Type: application/json' --data '{"purge_everything":true}' >> /opt/dsh/frp2/purge.log 2>&1
  echo "" >> /opt/dsh/frp2/purge.log
fi
