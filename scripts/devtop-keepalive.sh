#!/bin/bash
# devtop 保活 v6（2026-11-11）：sshd + cpolar + nginx + crontab 自愈；无 frp、无 tailscale
K=/workspace/KhadaJhin/keep
LOG=$K/keepalive.log
log(){ echo "$(date '+%F %T') $*" >> $LOG; }
NEED_HUP=0

# 0) docker 自定义网络兜底（2026-12-13 新增）
#    docker daemon 重启 / 平台抖动会丢自定义网络 kj_apps，挂在它上面的容器随即退出。
#    以前要等流程走到最后 sites-up 才补，期间容器反复"退出-重建"，每次重建都触发
#    InnoDB 崩溃恢复 → btrfs IO 风暴 → 整个桌面卡死。现在第一步就补齐。
for _n in kj_apps pay_hub_default; do
  docker network inspect "$_n" >/dev/null 2>&1 || {
    docker network create "$_n" >/dev/null 2>&1 && log "recreate network $_n"
  }
done

# ---- 自锁（2026-12-09）----
# 本脚本是四个高频任务里唯一没有加锁的（healthcheck/mem-guard/cf-watch 都有）。
# cron */2 与 @reboot、bootstrap.sh（启动时连调两次）并发时，实例A 在
# `pkill -> sleep 2` 的窗口内，实例B 的 pgrep 必然落空，于是把「A 正在重启」
# 误记为 "process missing"，并再启一个 cloudflared。
# 实测 2026-12-09 单日：cloudflared 真实启动 17 次（按 INF Version 计，不含边缘重连），
# 其中 00:26:17 与 00:50:34 各出现「同一秒启动两个」——即并发重复启动。
# 而 restart 只记 15 条、graceful shutdown 14 次，账对不上，差额正是并发所致。
# 注意：下面三个后台启动点必须显式 `9>&-`，否则 cloudflared 等子进程会继承
# 锁 fd，锁到子进程退出才释放 —— 等于永久占死，后续保活全部被挡。
# fail-open：锁文件建不出来（/tmp 满、权限异常）时放行并记一笔，
# 宁可偶发并发也绝不能让保活整体停摆。
if exec 9>/tmp/devtop-keepalive.lock 2>/dev/null; then
  if ! flock -n 9; then
    exit 0          # 已有实例在跑，本轮直接跳过
  fi
else
  log "WARN lock-open-failed, run unlocked"
fi

# 1. root 密码（2026-12-10 改为从 conf 读取，不再硬编码）
# 口令本身按用户要求固定（不随 Web 登录口令变），值是 conf/secrets.list 的第 1 条。
# 硬编码在脚本里的问题：脚本会被备份/镜像/同步扩散，口令跟着散出去；
# conf/secrets.list 是唯一允许存明文的两处之一（另一处是本机 ~/.workbuddy）。
_SL=$K/../conf/secrets.list
if [ -r "$_SL" ]; then
  # 2026-12-10 终检修：原写法 sed -n '/^#/d; /^$/d; 1p' 里的 1p 只针对「输入第 1 行」，
  # 而 secrets.list 第 1 行是注释 → 被 /^#/d 删掉后 1p 不会命中任何行 → 取空 → 每 2 分钟
  # 打一条 WARN root-pw-missing，root 口令自愈静默失效（12:34 起实测 63 次）。
  # 改成显式过滤后取第一条非空非注释行。
  _PW=$(grep -vE '^[[:space:]]*(#|$)' "$_SL" 2>/dev/null | head -1)
  if [ -n "$_PW" ]; then
    echo "root:$_PW" | chpasswd 2>/dev/null
  else
    log "WARN root-pw-missing in $_SL"
  fi
else
  log "WARN secrets.list unreadable, skip chpasswd"
fi

# 2. ssh 自愈（authorized_keys + drop-in）
mkdir -p /root/.ssh /etc/ssh/sshd_config.d
if [ -f $K/ssh/authorized_keys ]; then
  if ! cmp -s $K/ssh/authorized_keys /root/.ssh/authorized_keys; then
    cp -f $K/ssh/authorized_keys /root/.ssh/authorized_keys; chmod 600 /root/.ssh/authorized_keys
    log "restore authorized_keys"; NEED_HUP=1
  fi
fi
# 2.5) 单钥化兜底（2026-12-09）：/root 不在持久挂载里，容器重建后软链会丢。
#      唯一私钥真身固定在 $K/ssh/win_local（$K=/workspace/KhadaJhin/keep，持久层）。
#      这里保证 $HOME/.ssh/win_local 始终指向它，兼容仍按旧路径取钥的脚本。
if [ -f "$K/ssh/win_local" ]; then
  [ -L /root/.ssh/win_local ] || ln -sfn "$K/ssh/win_local" /root/.ssh/win_local 2>/dev/null
fi

# 2.6) sshrc 兜底（2026-12-09）：/etc/ssh 不在持久挂载里，容器重建就丢。
#      作用见 keep/ssh/sshrc 头注释：会话建立瞬间把承载反向隧道的 sshd-session
#      压到 -950，堵住 mem-guard 每 2 分钟轮询之间的裸奔窗口。
if [ -f "$K/ssh/sshrc" ]; then
  if ! cmp -s "$K/ssh/sshrc" /etc/ssh/sshrc; then
    cp -f "$K/ssh/sshrc" /etc/ssh/sshrc && chmod 755 /etc/ssh/sshrc
    log "restore sshrc"
  fi
fi

if [ -f $K/ssh/99-devtop.conf ]; then
  if ! cmp -s $K/ssh/99-devtop.conf /etc/ssh/sshd_config.d/99-devtop.conf; then
    cp -f $K/ssh/99-devtop.conf /etc/ssh/sshd_config.d/99-devtop.conf
    log "restore sshd drop-in"; NEED_HUP=1
  fi
fi
pgrep -x sshd >/dev/null 2>&1 || { /usr/sbin/sshd >/dev/null 2>&1; log "start sshd"; NEED_HUP=1; }
if [ "$NEED_HUP" = 1 ]; then
  pkill -HUP -x sshd >/dev/null 2>&1
  log "hup sshd"
fi

# 3. cpolar（yml 自愈 + start-all）
if [ -f $K/cpolar/cpolar.yml ]; then
  if ! cmp -s $K/cpolar/cpolar.yml /usr/local/etc/cpolar/cpolar.yml; then
    cp -f $K/cpolar/cpolar.yml /usr/local/etc/cpolar/cpolar.yml; log "restore cpolar.yml"
  fi
fi
# 3.0) cpolar 二进制兜底（重建后若镜像里丢了，从 workspace 恢复）
if [ ! -x /usr/local/bin/cpolar ] && [ -x /workspace/KhadaJhin/bin/cpolar ]; then
  cp -f /workspace/KhadaJhin/bin/cpolar /usr/local/bin/cpolar && chmod 755 /usr/local/bin/cpolar && log "restore cpolar binary"
fi
# 3.1) cpolar SSH 隧道交给守卫脚本（旧 `pgrep -x cpolar` 判断会被 cpolar-dsh 误导
#      （该 dsh 实例已于 2026-11-16 按用户要求移除，现在只剩 SSH 一条）：
#      香港实例占着一个 cpolar 进程 → SSH 实例死了永远不拉起，2026-11-15 13:00 事故）
[ -f $K/cpolar-up.sh ] && /bin/bash $K/cpolar-up.sh 9>&-   # 主+备选统一守卫（探针+pidfile，120s 限速）

# 3.2) 代理工具链兜底（mihomo/px/pxctl/pxnode 是**按需**工具，不常驻）：
#      容器重建后 /usr/local 会回退，从持久层补回，保证想用时直接能用。
for _f in mihomo px pxctl pxnode; do
  [ -x /usr/local/bin/$_f ] || { cp -f /workspace/KhadaJhin/bin/$_f /usr/local/bin/$_f 2>/dev/null && chmod 755 /usr/local/bin/$_f && log "restore $_f"; }
done
mkdir -p /usr/local/etc/mihomo
[ -s /usr/local/etc/px.conf ] || { cp -f /workspace/KhadaJhin/conf/px.conf /usr/local/etc/px.conf 2>/dev/null && chmod 600 /usr/local/etc/px.conf && log "restore px.conf"; }
for _f in nodes.json config.yaml selected.txt sub.url; do
  [ -s /usr/local/etc/mihomo/$_f ] || { cp -f /workspace/KhadaJhin/conf/mihomo/$_f /usr/local/etc/mihomo/$_f 2>/dev/null && log "restore mihomo/$_f"; }
done

# 3.2b) 反向同步：live 里改过节点/订阅就回写持久层（pxnode add/sub 之后不会丢）
for _f in nodes.json selected.txt sub.url; do
  if [ -s /usr/local/etc/mihomo/$_f ] && ! cmp -s /usr/local/etc/mihomo/$_f /workspace/KhadaJhin/conf/mihomo/$_f; then
    cp -f /usr/local/etc/mihomo/$_f /workspace/KhadaJhin/conf/mihomo/$_f 2>/dev/null && log "sync mihomo/$_f -> conf"
  fi
done

# 4. nginx 站点配置自愈（含 443 监听，容器重建后 /etc/nginx 会回退）
if [ -f $K/nginx/default ]; then
  if ! cmp -s $K/nginx/default /etc/nginx/sites-available/default; then
    cp -f $K/nginx/default /etc/nginx/sites-available/default && nginx -s reload >/dev/null 2>&1 && log "restore nginx default"
  fi
fi

# 5. crontab 自愈（s6 启动时会用镜像里的 /etc/crontabs/root 覆盖）
if ! cmp -s <(crontab -l 2>/dev/null) "$K/crontabs/root"; then
  crontab "$K/crontabs/root" && log "restore crontab"
fi

# ---- 6) cloudflared 隧道（Cloudflare Tunnel：六个子域名 -> 各站端口）----
CFTOK=/workspace/KhadaJhin/conf/cloudflared_token
CFBIN=/workspace/KhadaJhin/bin/cloudflared
if [ -x "$CFBIN" ] && [ -s "$CFTOK" ]; then
  # 2026-12-04: 原来只看 `pgrep -x cloudflared`。进程在、四条边连接全断时（曾持续 5 小时）
  #   探测不出来 —— Web 桌面直接 530。现在加"出口链路探针"：本机入口正常、但经
  #   Cloudflare 的 HTTPS 探针连续失败 2 次，就杀掉重启隧道。
  CFST=$K/logs/cf-probe.fail
  mkdir -p /workspace/KhadaJhin/keep/logs
  _restart_cf=0
  if ! pgrep -x cloudflared >/dev/null 2>&1; then
    _restart_cf=1; _why="process missing"
  else
    _local=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:3000/ 2>/dev/null)
    if [ "$_local" = "000" ]; then
      : # 本机桌面自己就没起来，不归隧道管（另有容器自愈）
    else
      _code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 https://desktop.YOUR_DOMAIN/ 2>/dev/null)
      case "$_code" in
        000|5??)
          _n=$(cat "$CFST" 2>/dev/null || echo 0); _n=$((_n+1)); echo $_n > "$CFST"
          log "cf probe fail ($_code) x$_n"
          [ "$_n" -ge 2 ] && { _restart_cf=1; _why="probe $_code x$_n"; } ;;
        *)  rm -f "$CFST" ;;
      esac
    fi
  fi
  if [ "$_restart_cf" = 1 ]; then
    pkill -x cloudflared >/dev/null 2>&1; sleep 2; pkill -9 -x cloudflared >/dev/null 2>&1
    nohup "$CFBIN" tunnel --no-autoupdate --edge-ip-version 4 --protocol http2 \
      run --token "$(cat "$CFTOK")" 9>&- >> /workspace/KhadaJhin/keep/logs/cloudflared.log 2>&1 &
    rm -f "$CFST"
    # 启动后验证：之前只记 restart 不校验，起不来会静默到下一轮才被发现
    sleep 1
    if pgrep -x cloudflared >/dev/null 2>&1; then
      echo "$(date '+%F %T') restart cloudflared ($_why)" >> /workspace/KhadaJhin/keep/keepalive.log
    else
      echo "$(date '+%F %T') START-FAIL cloudflared ($_why)" >> /workspace/KhadaJhin/keep/keepalive.log
    fi
  fi
fi

# ---- 8) 站点容器自愈（pod 重建后 docker 状态会丢，/workspace 里的镜像 tar 兜底）----
_n=$(docker ps --format "{{.Names}}" 2>/dev/null | grep -cE "^(nav-hub|token-hub|cloud-hub|pay-hub|study-hub|blog-hub|kj-mysql)\$")
if [ "${_n:-0}" -lt 7 ]; then
  /bin/bash /workspace/KhadaJhin/keep/sites-up.sh 9>&-
fi

# ---- 9) DSH 自愈 ----
# dsh / wechat 拉起（2026-12-13 改循环：新增 wechat 容器自愈，同一套 DISABLE 开关）
for _c in dsh wechat; do
  # 禁用开关：存在 DISABLE 文件则不自动拉起（临时停服务用）
  [ -f "${KJ_ROOT:-/workspace/KhadaJhin}/keep/$_c/DISABLE" ] && continue
  if ! docker ps --format "{{.Names}}" 2>/dev/null | grep -qx "$_c"; then
    case "$_c" in
      dsh)    /bin/bash ${KJ_ROOT:-/workspace/KhadaJhin}/keep/dsh/dsh-up.sh 9>&- ;;
      wechat) /bin/bash ${KJ_ROOT:-/workspace/KhadaJhin}/keep/wechat/wechat-up.sh 9>&- ;;
    esac
  fi
done

# 心跳：供 healthcheck 判断保活本身是否在跑（日志只在有动作时写，稳态下是空的；healthcheck 里按 keep/.keepalive.beat 30 分钟判活）
date +%s > ${KJ_ROOT:-/workspace/KhadaJhin}/keep/.keepalive.beat 2>/dev/null
