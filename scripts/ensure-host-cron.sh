#!/bin/bash
# 持久层钩子：重建宿主机 /etc/cron.d 下的关键 cron 文件（沙箱重建后 / 会被重置）
# 幂等；由 workbuddy-devtop init 脚本 + 容器内 crontab */10 双路调用（2026-11-18 降频后）
# 原理：容器内通过 docker.sock 起临时容器挂载宿主 /etc/cron.d 写入
set -u

write_cron() {  # $1=文件名 $2=单行内容
  f=/etc/cron.d/$1
  c=$2
  if [ -f "$f" ] && grep -qF "$c" "$f" 2>/dev/null; then return 0; fi
  if docker info >/dev/null 2>&1; then
    docker run --rm -v /etc/cron.d:/host-cron.d -e LINE="$c" -e NAME="$1" python:3.12-alpine       sh -c 'printf "%s\n" "$LINE" > "/host-cron.d/$NAME" && chmod 644 "/host-cron.d/$NAME"' >/dev/null 2>&1
  fi
  if [ -d /etc/cron.d ] && [ -w /etc/cron.d ]; then
    printf '%s\n' "$c" > "$f" 2>/dev/null && chmod 644 "$f" 2>/dev/null
  fi
}

write_cron kj-host-watchdog '* * * * * root /bin/bash ${KJ_ROOT:-/workspace/KhadaJhin}/keep/host-watchdog.sh >/dev/null 2>&1'
write_cron kj-acme '0 6 * * * root HOME=${KJ_ROOT:-/workspace/KhadaJhin}/home ${KJ_ROOT:-/workspace/KhadaJhin}/home/.acme.sh/acme.sh --cron >/dev/null 2>&1'

# crontab 恢复源同步：s6 的 init-crontab-config 在重建时读 /config/crontabs/root。
# 权威副本在 workspace，这里保证恢复源永远不落后（幂等，内容不同才写）。
# 没有这段时，改过 crontab 后 /config 里仍是旧版，重建会用旧版恢复，丢掉新加的任务。
SRC_CRON=${KJ_ROOT:-/workspace/KhadaJhin}/keep/crontabs/root
DST_CRON=/config/crontabs/root
if [ -f "$SRC_CRON" ] && [ -d /config/crontabs ]; then
  if ! cmp -s "$SRC_CRON" "$DST_CRON" 2>/dev/null; then
    install -m 600 -o root -g root "$SRC_CRON" "$DST_CRON" 2>/dev/null \
      && echo "$(date '+%F %T') synced crontab -> /config" >> ${KJ_ROOT:-/workspace/KhadaJhin}/keep/logs/host-watchdog.log 2>/dev/null
  fi
fi

exit 0
