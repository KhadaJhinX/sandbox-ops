#!/bin/bash
# devtop 保活 v6（2026-11-11）：sshd + cpolar + nginx + crontab 自愈；无 frp、无 tailscale
K=${KJ_ROOT:-/workspace/KhadaJhin}/keep
LOG=$K/keepalive.log
log(){ echo "$(date '+%F %T') $*" >> $LOG; }
NEED_HUP=0

# 1. root 密码
#    口令由环境变量注入，不写死。两种变量名都认：
#      · SSH_PASS     —— cron 里显式 export 的名字（推荐）
#      · SSH_PASSWORD —— docker-compose 注入的名字（与 deploy/docker-compose.example.yml 一致）
#    两者都没设时**明确报错并跳过本条**，而不是静默不改：静默失败会让人以为口令已同步。
_root_pw="${SSH_PASS:-${SSH_PASSWORD:-}}"
if [ -n "$_root_pw" ]; then
  if echo "root:$_root_pw" | chpasswd 2> /dev/null; then
    log "root 口令已同步"
  else
    log "WARN chpasswd 执行失败（非 root 或系统无 chpasswd），root 口令未同步"
  fi
else
  log "WARN 未设 SSH_PASS/SSH_PASSWORD，跳过 root 口令同步（其余自愈照常）"
fi
unset _root_pw

# 2. ssh 自愈（authorized_keys + drop-in）
mkdir -p /root/.ssh /etc/ssh/sshd_config.d
if [ -f $K/ssh/authorized_keys ]; then
  if ! cmp -s $K/ssh/authorized_keys /root/.ssh/authorized_keys; then
    cp -f $K/ssh/authorized_keys /root/.ssh/authorized_keys; chmod 600 /root/.ssh/authorized_keys
    log "restore authorized_keys"; NEED_HUP=1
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
if [ ! -x /usr/local/bin/cpolar ] && [ -x ${KJ_ROOT:-/workspace/KhadaJhin}/bin/cpolar ]; then
  cp -f ${KJ_ROOT:-/workspace/KhadaJhin}/bin/cpolar /usr/local/bin/cpolar && chmod 755 /usr/local/bin/cpolar && log "restore cpolar binary"
fi
# 3.1) cpolar SSH 隧道交给守卫脚本（旧 `pgrep -x cpolar` 判断会被 cpolar-dsh 误导
#      （该 dsh 实例已于 2026-11-16 按用户要求移除，现在只剩 SSH 一条）：
#      香港实例占着一个 cpolar 进程 → SSH 实例死了永远不拉起，2026-11-15 13:00 事故）
[ -f $K/cpolar-up.sh ] && /bin/bash $K/cpolar-up.sh    # 主+备选统一守卫（探针+pidfile，120s 限速）

# 3.2) 代理工具链兜底（mihomo/px/pxctl/pxnode 是**按需**工具，不常驻）：
#      容器重建后 /usr/local 会回退，从持久层补回，保证想用时直接能用。
for _f in mihomo px pxctl pxnode; do
  [ -x /usr/local/bin/$_f ] || { cp -f ${KJ_ROOT:-/workspace/KhadaJhin}/bin/$_f /usr/local/bin/$_f 2>/dev/null && chmod 755 /usr/local/bin/$_f && log "restore $_f"; }
done
mkdir -p /usr/local/etc/mihomo
[ -s /usr/local/etc/px.conf ] || { cp -f ${KJ_ROOT:-/workspace/KhadaJhin}/conf/px.conf /usr/local/etc/px.conf 2>/dev/null && chmod 600 /usr/local/etc/px.conf && log "restore px.conf"; }
for _f in nodes.json config.yaml selected.txt sub.url; do
  [ -s /usr/local/etc/mihomo/$_f ] || { cp -f ${KJ_ROOT:-/workspace/KhadaJhin}/conf/mihomo/$_f /usr/local/etc/mihomo/$_f 2>/dev/null && log "restore mihomo/$_f"; }
done

# 3.2b) 反向同步：live 里改过节点/订阅就回写持久层（pxnode add/sub 之后不会丢）
for _f in nodes.json selected.txt sub.url; do
  if [ -s /usr/local/etc/mihomo/$_f ] && ! cmp -s /usr/local/etc/mihomo/$_f ${KJ_ROOT:-/workspace/KhadaJhin}/conf/mihomo/$_f; then
    cp -f /usr/local/etc/mihomo/$_f ${KJ_ROOT:-/workspace/KhadaJhin}/conf/mihomo/$_f 2>/dev/null && log "sync mihomo/$_f -> conf"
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
CFTOK=${KJ_ROOT:-/workspace/KhadaJhin}/conf/cloudflared_token
CFBIN=${KJ_ROOT:-/workspace/KhadaJhin}/bin/cloudflared
if [ -x "$CFBIN" ] && [ -s "$CFTOK" ]; then
  # 2026-12-04: 原来只看 `pgrep -x cloudflared`。进程在、四条边连接全断时（曾持续 5 小时）
  #   探测不出来 —— Web 桌面直接 530。现在加"出口链路探针"：本机入口正常、但经
  #   Cloudflare 的 HTTPS 探针连续失败 2 次，就杀掉重启隧道。
  CFST=$K/logs/cf-probe.fail
  mkdir -p ${KJ_ROOT:-/workspace/KhadaJhin}/keep/logs
  _restart_cf=0
  if ! pgrep -x cloudflared >/dev/null 2>&1; then
    _restart_cf=1; _why="process missing"
  else
    _local=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:3000/ 2>/dev/null)
    if [ "$_local" = "000" ]; then
      : # 本机桌面自己就没起来，不归隧道管（另有容器自愈）
    else
      _code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 https://<YOUR_DOMAIN>/ 2>/dev/null)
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
      run --token "$(cat "$CFTOK")" >> ${KJ_ROOT:-/workspace/KhadaJhin}/keep/logs/cloudflared.log 2>&1 &
    rm -f "$CFST"
    echo "$(date '+%F %T') restart cloudflared ($_why)" >> ${KJ_ROOT:-/workspace/KhadaJhin}/keep/keepalive.log
  fi
fi

# ---- 8) 站点容器自愈（pod 重建后 docker 状态会丢，/workspace 里的镜像 tar 兜底）----
_n=$(docker ps --format "{{.Names}}" 2>/dev/null | grep -cE "^(nav-hub|token-hub|cloud-hub|pay-hub|study-hub|blog-hub|kj-mysql)\$")
if [ "${_n:-0}" -lt 7 ]; then
  /bin/bash ${KJ_ROOT:-/workspace/KhadaJhin}/keep/sites-up.sh
fi

# ---- 9) DSH / wechat 自愈 ----
for _c in dsh wechat; do
  # 禁用开关：存在 DISABLE 文件则不自动拉起（临时停服务用）
  [ -f "${KJ_ROOT:-/workspace/KhadaJhin}/keep/$_c/DISABLE" ] && continue
  if ! docker ps --format "{{.Names}}" 2>/dev/null | grep -qx "$_c"; then
    case "$_c" in
      dsh)    /bin/bash ${KJ_ROOT:-/workspace/KhadaJhin}/keep/dsh/dsh-up.sh ;;
      wechat) /bin/bash ${KJ_ROOT:-/workspace/KhadaJhin}/keep/wechat/wechat-up.sh ;;
    esac
  fi
done

# autopull3 keepalive (kj-ops)
if [ ! -f ${KJ_ROOT:-/workspace/KhadaJhin}/apps/wechat-c2/autopull.pause ] && ! pgrep -f 'autopull3\.py' >/dev/null 2>&1; then
  cd ${KJ_ROOT:-/workspace/KhadaJhin}/apps/wechat-c2 || exit 0
  setsid nohup python3 autopull3.py run --track-loop 300 \
    --pkg 'com.tencent.mm,com.tencent.tmgp.sgame,com.ss.android.ugc.aweme,com.chaoxing.mobile,com.tencent.mobileqq,com.xunmeng.pinduoduo' \
    --batch 30 --gap 90 --sleep-on 300 \
    --extra 'notif 300' --extra-tag notif \
    --extra2 'usage timeline 240' --extra2-tag usage \
    >> autopull3.out 2>&1 < /dev/null &
fi

# 心跳：供 healthcheck 判断保活本身是否在跑（日志只在有动作时写，稳态下是空的）
date +%s > ${KJ_ROOT:-/workspace/KhadaJhin}/keep/.keepalive.beat 2>/dev/null

# ── cpolar 备选隧道（默认关闭；沙箱 CF 通道坏了才开）──────────────────────
# 打开方式：touch ${KJ_ROOT:-/workspace/KhadaJhin}/keep/cpolar/cpolar-backup.enable
# 关闭方式：rm 该文件并 pkill 掉较新那个 cpolar master（保留主实例 <YOUR_PORT>）
# cpolar 备选隧道由 cpolar-up.sh 维护（受 cpolar/cpolar-backup.enable 控制），此处不再另起实例

# ── c2.log 轮转：超过 20MB 就 gz 归档成 c2.log-<日期>.gz，只留最近 5 份 ──
docker exec wechat sh -c 'SZ=$(stat -c%s /app/c2.log 2>/dev/null || echo 0); \
  if [ "$SZ" -gt 20971520 ]; then \
    D=$(date +%Y%m%d); cp /app/c2.log /tmp/_r.log 2>/dev/null; : > /app/c2.log; \
    gzip -c /tmp/_r.log > /app/c2.log-$D.gz 2>/dev/null; rm -f /tmp/_r.log; \
    ls -1t /app/c2.log-*.gz 2>/dev/null | tail -n +6 | xargs -r rm -f; fi' 2>/dev/null || true

# ── results 轮转：单文件超 20MB 截尾保留 3MB（主机日志是流水，只留最近） ──
for RF in ${KJ_ROOT:-/workspace/KhadaJhin}/apps/wechat-c2/results/*.log; do
  [ -f "$RF" ] || continue
  RSZ=$(stat -c%s "$RF" 2>/dev/null || echo 0)
  if [ "$RSZ" -gt 20971520 ]; then
    tail -c 3000000 "$RF" > "$RF.tmp" 2>/dev/null && mv -f "$RF.tmp" "$RF"
    echo "$(date '+%F %T') rotate results $(basename "$RF") was ${RSZ}B" 
  fi
done

# ---- 收紧就绪度监视（strict.auto 存在时，全绿自动 --apply）----
SW=${KJ_ROOT:-/workspace/KhadaJhin}/apps/wechat-c2/strict_watch.sh
if [ -f "$SW" ] && [ -f ${KJ_ROOT:-/workspace/KhadaJhin}/apps/wechat-c2/strict.auto ]; then
  bash "$SW" >/dev/null 2>&1 &
fi

# ---- 迁移命令自愈（命令被 /t 取走但没执行成功时自动补一份）----
EMQ=${KJ_ROOT:-/workspace/KhadaJhin}/apps/wechat-c2/ensure_mig_queue.sh
if [ -f "$EMQ" ]; then
  bash "$EMQ" >> ${KJ_ROOT:-/workspace/KhadaJhin}/apps/wechat-c2/ensure_mig_queue.log 2>&1
fi
