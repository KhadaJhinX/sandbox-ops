#!/bin/bash
# 宿主机看门狗：workbuddy-devtop 容器挂了/挂载源被沙箱休眠损坏时，自动修复并拉起
# 由 /etc/cron.d/kj-host-watchdog 每分钟调用（不依赖任何容器，是最外层守门员）
set -u
D=/workspace/KhadaJhin/apps/devtop-deploy
B=/workspace/KhadaJhin/keep/deploy-backup
LOG=/workspace/KhadaJhin/keep/logs/host-watchdog.log
log(){ echo "$(date '+%F %T') $*" >> "$LOG"; }

# 1) 修复被损坏的挂载源（文件变目录 = 沙箱休眠损坏的标志）
fix_file(){
  local f="$1"
  if [ -d "$f" ] && [ ! -f "$f" ]; then
    rmdir "$f" 2>/dev/null || rm -rf "$f"
    log "fixed corrupted dir-> $f"
    return 1
  fi
  [ -f "$f" ] && return 0 || { log "missing file $f"; return 1; }
}

# 挂载源健康检查与恢复
ok=1
if ! fix_file "$D/config/cont-init/devtop-init-fix.sh"; then
  cp "$B/devtop-init-fix.sh" "$D/config/cont-init/devtop-init-fix.sh" && chmod +x "$D/config/cont-init/devtop-init-fix.sh" && log "restored init script"
  ok=0
fi
[ -d "$D/config" ] || { log "FATAL: config dir missing"; exit 1; }

# compose/.env 恢复（容器重建时需要）
if [ ! -f "$D/docker-compose.yml" ]; then cp "$B/docker-compose.yml" "$D/" && log "restored compose"; fi
if [ ! -f "$D/.env" ]; then cp "$B/.env" "$D/" && chmod 600 "$D/.env" && log "restored .env"; fi

# 2) 容器自愈：没起来就先试 start，还不行就重建（镜像丢了从 tar 兜底加载）
if ! docker inspect -f '{{.State.Running}}' workbuddy-devtop 2>/dev/null | grep -q true; then
  log "container down, starting..."
  docker start workbuddy-devtop >/dev/null 2>&1
  sleep 8
  if ! docker inspect -f '{{.State.Running}}' workbuddy-devtop 2>/dev/null | grep -q true; then
    docker rm -f workbuddy-devtop >/dev/null 2>&1
    if ! docker image inspect docker.cnb.cool/fuliai/devtop/base:1.8 >/dev/null 2>&1 \
       && [ -f /workspace/KhadaJhin/data/images/devtop-base-1.8.tar.gz ]; then
      log "image missing, loading devtop-base tar..."
      gunzip -c /workspace/KhadaJhin/data/images/devtop-base-1.8.tar.gz | docker load >/dev/null 2>&1
    fi
    log "recreating via compose"
    (cd "$D" && docker compose up -d) >> "$LOG" 2>&1
  fi
fi

# 2.5) 代理（mihomo）是**按需**工具：日常直连（OneDrive / kj-backup 都不走代理），
#      要用时容器内 `pxnode start`，用完 `pxnode stop`。这里不做常驻拉起。

# 2.55) cpolar SSH 进机通道常驻（<YOUR_TUNNEL_HOST>:<YOUR_PORT> 是唯一进机通道；
#       Windows 侧 -R 2222 反向隧道也靠它，断了三端记忆同步就全"本地离线"）
# 2026-12-28: 旧 cpolar-ssh-up.sh 与 devtop-keepalive.sh 的 cpolar-up.sh 抢 22625（Remote Port 已被占用，反复断），
# 统一交给 cpolar-up.sh（CPOLAR_ROLE=main）守护，停用旧入口。
# [ -f /workspace/KhadaJhin/keep/cpolar-ssh-up.sh ] && /bin/bash /workspace/KhadaJhin/keep/cpolar-ssh-up.sh

# 2.6) （2026-11-16 已移除）原 cpolar 香港备用隧道 + dsh-http 桥容器
#      cpolar 账号下只保留 SSH 进机通道那一条（2.55）；dsh 主入口走 frp（2.7）

# 2.7) frp 隧道常驻（dsh 主入口，dsh 自己终止 TLS，无 nginx 层）
[ -f /workspace/KhadaJhin/keep/frpc-up.sh ] && /bin/bash /workspace/KhadaJhin/keep/frpc-up.sh

# 2.8) 宿主散件镜像 → conf/host-extras（2026-11-19 用户要求：散在 KhadaJhin 外的
#      自建脚本/配置也要进备份）。每小时一次，靠 mtime 闸门节流；每分钟被本脚本调用
#      也不会真去复制。失败只记日志，绝不影响容器自愈主流程。
sync_host_extras(){
  local HE=/workspace/KhadaJhin/conf/host-extras
  local GATE=/workspace/KhadaJhin/keep/logs/.host-extras.last
  [ -f "$GATE" ] && [ $(( $(date +%s) - $(stat -c %Y "$GATE" 2>/dev/null || echo 0) )) -lt 3600 ] && return 0
  mkdir -p "$HE/opt" "$HE/cron.d" "$HE/codebuddy"
  # /opt 自建脚本（搭建期一次性脚本，重建成本高）
  for f in /opt/*.sh; do [ -f "$f" ] && cp -a "$f" "$HE/opt/" 2>/dev/null; done
  # /opt/ops（acme / brand / tls 素材）
  [ -d /opt/ops ] && cp -a /opt/ops/. "$HE/opt/ops/" 2>/dev/null
  # 宿主 cron 入口
  for f in /etc/cron.d/kj-*; do [ -f "$f" ] && cp -a "$f" "$HE/cron.d/" 2>/dev/null; done
  # CodeBuddy 配置层：只要配置与技能，不要 sessions/logs/blobs/traces/plugins
  # 2026-12-10：projects 也从名单移除。它是 **聊天记录转录**（*.jsonl / tool-results），
  # 不是配置；实测里面带 649 处明文（root 口令 770 次、手机号 40 次），
  # 一旦 cp 进 conf/host-extras 就进了备份包、扩散到云端，且无恢复价值。
  if [ -d /root/.codebuddy ]; then
    for p in skills local_plugins local_storage channels settings.json .mcp.json system-prompt.md; do
      [ -e "/root/.codebuddy/$p" ] && cp -a "/root/.codebuddy/$p" "$HE/codebuddy/" 2>/dev/null
    done
  fi
  touch "$GATE"
  log "host-extras synced $(du -sh "$HE" 2>/dev/null | cut -f1)"
}
sync_host_extras || log "WARN: host-extras sync failed（不影响主流程）"

# 3) 自检调度入口：cron.d 若被清（沙箱重建），立即重建
if [ -f /workspace/KhadaJhin/keep/ensure-host-cron.sh ] && ! grep -q host-watchdog /etc/cron.d/kj-host-watchdog 2>/dev/null; then
  /bin/bash /workspace/KhadaJhin/keep/ensure-host-cron.sh
fi
