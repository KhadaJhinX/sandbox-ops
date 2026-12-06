#!/bin/bash
# 一键自举：沙箱重建后（哪怕 /config 也被重置）跑这一条就能全部恢复
# 用法：${KJ_ROOT:-/workspace/KhadaJhin}/keep/bootstrap.sh
set -u
R=${KJ_ROOT:-/workspace/KhadaJhin}
K=$R/keep
LOG=$R/keep/logs/bootstrap.log
mkdir -p "$R/keep/logs"
say(){ echo "$(date '+%F %T') $*" | tee -a "$LOG"; }

say "=== bootstrap start ==="

# 1) 二进制兜底（重建后镜像里的 cpolar 若丢失，从 workspace 恢复）
if [ ! -x /usr/local/bin/cpolar ] && [ -x "$R/bin/cpolar" ]; then
  cp -f "$R/bin/cpolar" /usr/local/bin/cpolar && chmod 755 /usr/local/bin/cpolar && say "restore cpolar binary"
fi

# 2) crontab 装回去（workspace 里是权威副本）
if [ -f "$K/crontabs/root" ]; then
  crontab "$K/crontabs/root" && say "crontab installed"
  mkdir -p /config/crontabs && crontab -l > /config/crontabs/root 2>/dev/null && chmod 600 /config/crontabs/root
fi

# 3) cpolar 配置
mkdir -p /usr/local/etc/cpolar
[ -f "$K/cpolar/cpolar.yml" ] && cp -f "$K/cpolar/cpolar.yml" /usr/local/etc/cpolar/cpolar.yml

# 4) 一次性把 sshd/cpolar/nginx/cloudflared/容器/隧道 全部拉齐（幂等）
/bin/bash "$K/devtop-keepalive.sh"

# 5) 等容器起齐后再跑一遍（DB 未就绪时站点可能首启失败）
sleep 20
/bin/bash "$K/devtop-keepalive.sh"

say "=== bootstrap done：容器 $(docker ps -q | wc -l) 个，cloudflared $(pgrep -xc cloudflared 2>/dev/null || echo 0)，cpolar $(pgrep -xc cpolar 2>/dev/null || echo 0) ==="
