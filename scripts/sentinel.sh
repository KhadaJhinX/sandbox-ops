#!/bin/sh
# 哨兵：唯一职责 = 保证 workbuddy-devtop 活着 + 保证宿主机 cron.d 有看门狗入口
# 由 kj-sentinel 容器（restart: always）每 60 秒调用，不依赖 /etc/cron.d
mkdir -p ${KJ_ROOT:-/workspace/KhadaJhin}/keep/logs
while true; do
  # 1) 桌面容器没跑就拉起（start 对手动 stop 过的容器也有效）
  #    2026-12-13: IO 饥饿时 `docker inspect` 会超时返回空，被误判成"没在跑"，
  #    日志里刷出一堆假的 restarted。改为连续 2 轮确认为 stopped 才动手。
  _st=$(docker inspect -f '{{.State.Running}}' workbuddy-devtop 2>/dev/null)
  if [ "$_st" != "true" ]; then
    _miss=$(( ${_miss:-0} + 1 ))
    if [ "$_miss" -ge 2 ]; then
      _st2=$(docker inspect -f '{{.State.Running}}' workbuddy-devtop 2>/dev/null)
      if [ "$_st2" != "true" ]; then
        docker start workbuddy-devtop >/dev/null 2>&1 || \
        (cd ${KJ_ROOT:-/workspace/KhadaJhin}/apps/devtop-deploy && docker compose up -d) >/dev/null 2>&1
        echo "$(date '+%F %T') sentinel: restarted workbuddy-devtop" >> ${KJ_ROOT:-/workspace/KhadaJhin}/keep/logs/sentinel.log
      fi
      _miss=0
    fi
  else
    _miss=0
  fi
  # 2) 重建宿主机看门狗 cron 入口（挂载宿主 /etc/cron.d 直写）
  if ! grep -q host-watchdog /host-cron.d/kj-host-watchdog 2>/dev/null; then
    printf '* * * * * root /bin/bash ${KJ_ROOT:-/workspace/KhadaJhin}/keep/host-watchdog.sh >/dev/null 2>&1\n' > /host-cron.d/kj-host-watchdog
    chmod 644 /host-cron.d/kj-host-watchdog 2>/dev/null || true
    echo "$(date '+%F %T') sentinel: rebuilt cron.d" >> ${KJ_ROOT:-/workspace/KhadaJhin}/keep/logs/sentinel.log
  fi
  # 3) 容器内 crontab 兜底（2026-12-13 新增）
  #    /etc/crontabs 整个目录会随镜像层丢失，且恢复它的 keepalive.sh 本身
  #    就是 cron 拉起的 —— cron 一空，自救链全灭（12-13 两次事故都是这个）。
  #    所以必须由容器外的哨兵来补。每 5 轮（约 5 分钟）检查一次，省开销。
  _n=$(( ${_n:-0} + 1 ))
  if [ $(( _n % 5 )) -eq 0 ]; then
    _lines=$(docker exec workbuddy-devtop sh -c 'wc -l < /etc/crontabs/root 2>/dev/null || echo 0' 2>/dev/null | tr -dc '0-9')
    if [ "${_lines:-0}" -lt 50 ]; then
      docker exec workbuddy-devtop sh -c 'mkdir -p /etc/crontabs && cp -f ${KJ_ROOT}/keep/crontabs/root /etc/crontabs/root && chmod 600 /etc/crontabs/root' >/dev/null 2>&1  # KJ_ROOT 由容器 env 注入
      docker exec workbuddy-devtop sh -c 'pkill -x cron; sleep 1; rm -f /var/run/crond.pid; /usr/sbin/cron' >/dev/null 2>&1
      echo "$(date '+%F %T') sentinel: restored crontab (was ${_lines:-0} lines)" >> ${KJ_ROOT:-/workspace/KhadaJhin}/keep/logs/sentinel.log
    fi
  fi

  sleep 60
done
