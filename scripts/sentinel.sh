#!/bin/sh
# 哨兵：唯一职责 = 保证 workbuddy-devtop 活着 + 保证宿主机 cron.d 有看门狗入口
# 由 kj-sentinel 容器（restart: always）每 60 秒调用，不依赖 /etc/cron.d
mkdir -p ${KJ_ROOT:-/workspace/KhadaJhin}/keep/logs
while true; do
  # 1) 桌面容器没跑就拉起（start 对手动 stop 过的容器也有效）
  if ! docker inspect -f '{{.State.Running}}' workbuddy-devtop 2>/dev/null | grep -q true; then
    docker start workbuddy-devtop >/dev/null 2>&1 || \
    (cd ${KJ_ROOT:-/workspace/KhadaJhin}/apps/devtop-deploy && docker compose up -d) >/dev/null 2>&1
    echo "$(date '+%F %T') sentinel: restarted workbuddy-devtop" >> ${KJ_ROOT:-/workspace/KhadaJhin}/keep/logs/sentinel.log
  fi
  # 2) 重建宿主机看门狗 cron 入口（挂载宿主 /etc/cron.d 直写）
  if ! grep -q host-watchdog /host-cron.d/kj-host-watchdog 2>/dev/null; then
    printf '* * * * * root /bin/bash ${KJ_ROOT:-/workspace/KhadaJhin}/keep/host-watchdog.sh >/dev/null 2>&1\n' > /host-cron.d/kj-host-watchdog
    chmod 644 /host-cron.d/kj-host-watchdog 2>/dev/null || true
    echo "$(date '+%F %T') sentinel: rebuilt cron.d" >> ${KJ_ROOT:-/workspace/KhadaJhin}/keep/logs/sentinel.log
  fi
  sleep 60
done
