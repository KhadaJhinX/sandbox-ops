#!/bin/bash
# 保活 GUI 应用进程：持久 profile + 崩溃自动重启 + CDP 端口探测
# 崩溃/被杀后 3 秒自动重启，并重新注入 cookies 与伪装脚本
export DISPLAY=:99
export TZ=America/New_York
FB="${GUI_HOME:-$(cd "$(dirname "$0")" && pwd)}"
PROFILE=$FB/profile
mkdir -p "$PROFILE"
while true; do
  /usr/lib/chromium/chromium \
    --remote-debugging-port=9224 \
    --user-data-dir="$PROFILE" \
    --no-sandbox --disable-dev-shm-usage \
    --no-first-run --no-default-browser-check --disable-quic --test-type --noerrdialogs \
    --lang=en-US --force-webrtc-ip-handling-policy=disable_non_proxied_udp \
    --window-size=1200,800 \
    --proxy-server=http://127.0.0.1:7891 \
    --user-agent="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/156.0.0.0 Safari/537.36" \
    --app=https://gui.ai/ --start-fullscreen >> /tmp/chr5.log 2>&1 &
  CPID=$!
  sleep 12
  # 恢复会话 + 注入伪装（platform/geolocation）
  (cd "$FB" && node restore.js >> /tmp/chr5.log 2>&1)
  wait $CPID
  echo "[keepchr] $(date -Is) chromium exited, restarting in 3s" >> /tmp/chr5.log
  sleep 3
done
