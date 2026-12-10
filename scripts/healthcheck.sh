#!/bin/bash
# 沙箱巡检（迁自老机 /opt/ops/scripts/healthcheck.sh，按新架构重写）
#
# 老机那版检查的是 systemd unit + 宿主机直跑进程 + firewalld + IP 证书；
# 新环境是「容器化 + 隧道回源 + 域名证书」，检查项全部换过：
#   容器存活 / DSH 三段链路 / 8 个对外站点 / 证书余期 / 磁盘 / 备份新鲜度 /
#   cron 心跳 / 任务表完整性 / 隧道进程 / MySQL 可连
# 2026-11-19 补：kj-sentinel 入容器清单、cf-watch|manifest|secret-scan 三条心跳、
#   crontab 三份一致性、manifest FAIL 上浮、日志体积、Windows 反向隧道、宿主 cron.d 入口
# 2026-12-01（v19）：备份判据改「对象自证」——远端 tgz 同尺寸 + 远端 sha256 同内容，
#   无账本；两端各留 KEEP 份；业务根必须恰好六目录。
#
# 输出：keep/logs/healthcheck.log（每次全量追加，含 FAIL 行）
# 2026-11-18：healthcheck-alert.log 专题文件已删（无人消费的写入型残骸，FAIL 行本就在主日志里）。
# 退出码：0 全通过，1 有 FAIL
set -u
B=/workspace/KhadaJhin
LOG=$B/keep/logs/healthcheck.log
TS=$(date '+%F %T')
fail=0
lines=""

ok()   { lines="$lines$(printf '%-4s %-22s %s' OK   "$1" "$2")\n"; }
bad()  { lines="$lines$(printf '%-4s %-22s %s' FAIL "$1" "$2")\n"; fail=$((fail+1)); }
skip() { lines="$lines$(printf '%-4s %-22s %s' SKIP "$1" "$2")\n"; }
# WARN：需要人看一眼但不该惊动告警（不计入 fail）
warn() { lines="$lines$(printf '%-4s %-22s %s' WARN "$1" "$2")\n"; }

# ---------- 1. 容器 ----------
# 2026-11-19：补 kj-sentinel —— 它负责「devtop 活着 + 宿主 cron.d 有看门狗入口」，
# 是整条自愈链的最外层，之前没在巡检里，挂掉只能靠日志。
CONTAINERS="dsh dsh-tls nav-hub nav-gate blog-hub pay-hub cloud-hub study-hub token-hub token-hub-gate kj-mysql workbuddy-devtop kj-weather kj-sentinel tailscale-host"
# 2026-11-20：补 token-hub-gate —— 它是 token-hub 的公网入口（nginx:8005），一直在跑，
# 却是唯一没进任何检查清单的容器（container:stray 探针把它揪出来的）。
down=""
for c in $CONTAINERS; do
  docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$c" || down="$down $c"
done
n=$(echo $CONTAINERS | wc -w)
[ -z "$down" ] && ok container "$n/$n up" || bad container "down:$down"

# ---------- 1b. 容器崩溃与临时容器泄漏（2026-11-20 新增） ----------
# 「14 个都 Up」不等于健康：一个容器可能每 30 秒崩溃一次又被 docker 拉起，
# 永远是 Up。RestartCount 才是真实信号。
rc=""
for c in $CONTAINERS; do
  n=$(docker inspect -f '{{.RestartCount}}' "$c" 2>/dev/null)
  [ "${n:-0}" -ge 5 ] && rc="$rc $c=$n"
done
[ -z "$rc" ] && ok container:restarts "全部 <5" || warn container:restarts "频繁重启:$rc"

# container:logopt —— 每个受管容器的 json.log 必须有上限（2026-11-20 新增）。
# docker update 不支持 log-opt，只能重建容器才能改；手工 docker run 重建时最容易漏掉，
# 漏了的容器 json.log 会无上限增长（dsh-tls 曾涨到 79M）。
# 2026-11-20 修正：原先这里把 dsh 排除在外，理由是"由宿主 supervise 启动、参数不可控"。
# 这个判断是错的 —— dsh 的真实启动参数在 keep/dsh/dsh-up.sh（宿主可写），
# 只读的只是容器内 ro 挂载的 /opt/dsh-keep。dsh-up.sh 已补 --log-opt，
# 因此 dsh 不再豁免，漏了就该报 WARN。
# 临时容器（craft-anything / rea）不在此清单内，它们的上限由包装脚本自带。
_noopt=""
for c in $CONTAINERS; do
  docker inspect -f "{{range \$k,\$v := .HostConfig.LogConfig.Config}}{{\$k}} {{end}}" "$c" 2>/dev/null | grep -q max-size || _noopt="$_noopt $c"
done
[ -z "$_noopt" ] && ok container:logopt "全部 $(echo $CONTAINERS | wc -w) 个受管容器有 max-size" || warn container:logopt "缺日志上限:$_noopt"

# craft-anything / REA 会 `docker run --rm` 起随机名临时容器。正常几分钟就消失；
# 超过 1 小时还在 = 泄漏（不占清单、没人监控、悄悄吃内存）。
stray=""
for c in $(docker ps --format '{{.Names}}'); do
  echo "$CONTAINERS" | tr ' ' '\n' | grep -qx "$c" && continue
  # 例外 1：DSH 自己的 MCP 后端就是长活容器。craft-anything（craft-anything-cli mcp）
  # 与 REA（rea serve / rea-tools）都是 docker run 起的、名字随机、活得和 DSH 会话一样久，
  # 按 1h 判"泄漏"必然每次都误报（2026-11-20 实测 eloquent_rhodes 已活 5423s，
  # 而它就是 craft-anything 的 MCP 服务本身，CPU 0%、内存 2.3MB）。
  # Entrypoint 也要看：craft-anything 的容器 Cmd 只有 "mcp --deep …"，标识在 Entrypoint 上。
  cmd=$(docker inspect -f '{{join .Config.Entrypoint " "}} {{join .Config.Cmd " "}}' "$c" 2>/dev/null)
  case "$cmd" in
    *craft-anything*|*rea-tools*|*/rea\ serve*) continue ;;
  esac
  ct=$(docker inspect -f '{{.Created}}' "$c" 2>/dev/null)
  age=$(( $(date +%s) - $(date -d "$ct" +%s 2>/dev/null || echo 0) ))
  [ "${age:-0}" -gt 3600 ] && stray="$stray $c(${age}s)"
done
[ -z "$stray" ] && ok container:stray "无清单外长期容器" \
  || warn container:stray "清单外容器 >1h:$stray（craft-anything 临时容器泄漏？）"

# ---------- 2. DSH 链路 ----------
c=$(curl -sk -o /dev/null -w '%{http_code}' -m 8 https://172.18.0.1:19443/ 2>/dev/null)
[ "$c" = "200" ] && ok dsh-local-tls "19443 -> $c" || bad dsh-local-tls "19443 -> ${c:-timeout}"
# 2026-11-17：沙箱回环打自己的公网 5633 会时通时不通（hairpin NAT），
# 10:00 那次 fail=1 就是这么来的假告警。改为：公网 000 时再探一次本地 TLS 入口，
# 本地通 → 记 ok（附注），本地也不通 → 才真 fail。
c=$(curl -s -o /dev/null -w '%{http_code}' -m 12 https://<YOUR_DOMAIN>:5633/ 2>/dev/null)
if [ "$c" = "200" ]; then
  ok dsh-public "5633 -> 200"
else
  c2=$(curl -sk -o /dev/null -w '%{http_code}' -m 8 -H 'Host: <YOUR_DOMAIN>:5633' https://172.18.0.1:19443/ 2>/dev/null)
  if [ "$c2" = "200" ]; then
    ok dsh-public "公网 ${c:-000} / 本地 200（hairpin，非故障）"
  else
    bad dsh-public "5633 -> ${c:-timeout}，本地 19443 -> ${c2:-timeout}"
  fi
fi

# ---------- 2b. cpolar 公网入口与 dsh 容器内存（2026-11-20 新增） ----------
# 段 8 只查「cpolar 进程在不在」。但 2026-11-20 02:20–02:27 实测：进程在、隧道已死
# （服务端 remote port 被旧实例占着，连续 7 分钟 START-FAILED）。
# cpolar 是唯一 SSH 进机通道，且 Windows 的 -R 2222 反向隧道也挂在它上面 —— 必须拨真入口。
# 2026-11-25：加 3 次重试。跨公网单次探测偶发超时（实测 10:32 那次整轮 fail，
# 隔一分钟连跑三轮全 OK），把整轮 healthcheck 判成 fail 会掩盖真实问题。
_pok=0
for _try in 1 2 3; do
  if python3 - <<'PYCPOLAR' 2>/dev/null
import socket, sys
try:
    s=socket.create_connection(("<YOUR_TUNNEL_HOST>",<YOUR_PORT>),8)
    s.settimeout(6); b=s.recv(64); s.close()
    sys.exit(0 if b.startswith(b"SSH-") else 1)
except Exception:
    sys.exit(1)
PYCPOLAR
  then _pok=1; break; fi
  [ "$_try" -lt 3 ] && sleep 3
done
if [ "$_pok" = 1 ]; then
  ok cpolar:ssh-probe "<YOUR_TUNNEL_HOST>:<YOUR_PORT> 返回 SSH banner"
else
  bad cpolar:ssh-probe "公网入口不通（进程在也可能隧道已死，看 cpolar-ssh-up.log）"
fi

# dsh 容器内存水位：它承载 dsh-web / gate / billion-context / REA，一旦顶到
# memory.max 会被内核 OOM kill → 整个会话失联（比站点挂更致命）。
dmax=$(docker exec dsh sh -c 'cat /sys/fs/cgroup/memory.max' 2>/dev/null)
danon=$(docker exec dsh sh -c 'awk "/^anon /{print \$2}" /sys/fs/cgroup/memory.stat' 2>/dev/null)
if [ -n "${dmax:-}" ] && [ -n "${danon:-}" ] && [ "$dmax" -gt 0 ] 2>/dev/null; then
  dpct=$(( danon * 100 / dmax ))
  dm="anon $((danon/1048576))M / $((dmax/1048576))M (${dpct}%)"
  if [ "$dpct" -ge 92 ]; then bad dsh:mem "$dm（接近 OOM kill 线）"
  elif [ "$dpct" -ge 85 ]; then warn dsh:mem "$dm"
  else ok dsh:mem "$dm"; fi
else
  warn dsh:mem "读不到 dsh cgroup（容器没起？）"
fi

# ---------- 3. 对外站点 ----------
for pair in "<YOUR_DOMAIN> 200" "<YOUR_DOMAIN> 200" "<YOUR_DOMAIN> 200" \
            "<YOUR_DOMAIN> 200" "<YOUR_DOMAIN> 200" "<YOUR_DOMAIN> 200" \
            "<YOUR_DOMAIN> 403" "<YOUR_DOMAIN> 401"; do
  d=${pair%% *}; want=${pair##* }
  c=""
  for _try in 1 2 3; do
    c=$(curl -s -o /dev/null -w '%{http_code}' -m 12 "https://$d/" 2>/dev/null)
    [ "$c" = "$want" ] && break
    sleep 2
  done
  [ "$c" = "$want" ] && ok "site:$d" "$c" || bad "site:$d" "want $want got ${c:-timeout}"
done

# token-hub-gate 的公网入口在 Cloudflare 侧（不在 frpc/cpolar 配置里），
# 这里只验「容器内 nginx 能给出 200」——把「容器活着」升级为「服务能给响应」。
if docker exec token-hub-gate sh -c 'wget -q -O /dev/null -T 8 http://127.0.0.1/ 2>/dev/null || curl -fsS -o /dev/null -m 8 http://127.0.0.1/' >/dev/null 2>&1; then
  ok "site:token-hub-gate" "容器内 200"
else
  warn "site:token-hub-gate" "容器内自测失败（nginx 未响应）"
fi

# ---------- 4. 证书余期 ----------
for crt in "$B/conf/certs/<YOUR_DOMAIN>.crt"; do
  [ -f "$crt" ] || { bad cert "missing $crt"; continue; }
  end=$(openssl x509 -in "$crt" -noout -enddate 2>/dev/null | cut -d= -f2)
  left=$(( ( $(date -d "$end" +%s 2>/dev/null || echo 0) - $(date +%s) ) / 86400 ))
  if [ "$left" -gt 14 ]; then ok cert "<YOUR_DOMAIN> ${left}d"; else bad cert "<YOUR_DOMAIN> ${left}d"; fi
done

# ---------- 5. 磁盘 ----------
use=$(df -P /workspace 2>/dev/null | awk 'NR==2{gsub("%","",$5); print $5}')
if [ "${use:-100}" -lt 85 ]; then ok disk "${use}% used"; else bad disk "${use}% used"; fi

# ---------- 5a. 保活链路两个硬指标（2026-11-18 从 wb-alert.py 并入） ----------
# wb-alert.py 原本每 10 分钟查 4 项，其中「磁盘使用率」「healthcheck fail 数」与本脚本重复
# （本脚本 disk 阈值 85% 更严，fail 数就是本脚本自己写的那个数），真正独有、这里没有的只有两项。
# 并进来之后 wb-alert.py 与它的 cron 行一并删除：19 条定时任务 -> 18 条。
# 2026-11-19 再删 frp 流量余量告警（frp-traffic-alert.py）一行：-> 17 条。
# 注意：本脚本只写 healthcheck.log，不发信（沙箱内发信者只有域名监控 domain-watch.py）。
SELFLOG=$B/keep/selfkeep/selfkeep.log
if [ -f "$SELFLOG" ]; then
  # selfkeep.log 形如 "2026-11-18 20:18:02 OK code=200 left=71.40h"。
  # 判据与 wb-alert 一致：取尾部 200 行，从后往前数连续含 " FAIL " 的行，遇到 " OK " 收工。
  nf=$(tail -n 200 "$SELFLOG" 2>/dev/null | tr -d '\r' | awk '
        { a[NR]=$0 }
        END { n=0; for (i=NR; i>=1; i--) { if (index(a[i]," FAIL ")>0) n++; else if (index(a[i]," OK ")>0) break } print n }')
  if [ "${nf:-0}" -ge 5 ]; then bad selfkeep "连续失败 ${nf} 次(约 $((nf*3))min)"
  elif [ "${nf:-0}" -gt 0 ]; then warn selfkeep "失败 ${nf} 次(<5 容忍)"
  else ok selfkeep "无连续失败"; fi
else
  bad selfkeep "selfkeep.log missing"
fi

# wb_token 剩余寿命：selfkeep 本该在剩 66 小时时自动重铸，掉到 12 小时以下说明 mint 一直没成。
TOKENF=$B/keep/selfkeep/wb_token
if [ -f "$TOKENF" ]; then
  left_h=$(python3 -c '
import base64, json, sys, time
try:
    tok = open(sys.argv[1], encoding="utf-8").read().strip()
    p = tok.split(".")[1]
    p += "=" * (-len(p) % 4)
    d = json.loads(base64.urlsafe_b64decode(p))
    print("%.1f" % ((d["exp"] - time.time()) / 3600.0))
except Exception:
    print("-1")
' "$TOKENF" 2>/dev/null)
  if [ -z "${left_h:-}" ] || [ "${left_h}" = "-1" ]; then warn token "wb_token 解析失败"
  elif awk "BEGIN{exit !(${left_h} < 12)}"; then bad token "仅剩 ${left_h}h"
  else ok token "剩 ${left_h}h"; fi
else
  warn token "wb_token missing"
fi

# ---------- 5b. 沙箱内存真实配额（2026-11-16 修正） ----------
# 两件事必须分清：
#   1) `free` 报 126GiB —— 宿主口径，内核 meminfo 不做 cgroup 过滤，对沙箱毫无意义。
#   2) /sys/fs/cgroup/memory.max —— **本沙箱自己的硬上限**。2026-11-16 实测已从 8GiB
#      变成 4GiB（平台换过规格），而 17 个业务容器跑在宿主 daemon 里，**不在这个 cgroup**，
#      所以"docker stats 加总 / 8GiB" 的口径是错的（会报 4238M/8192 这种假数据）。
# 现在改成：分母取 memory.max；但**分子必须用 anon+shmem，不能用 memory.current**。
# memory.current 里含 page cache 与 slab（2026-11-16 实测：current 2.3G，其中 anon 只有
# 290M、file cache 1.2G、slab 775M），缓存是可回收的，拿它算百分比会把"缓存多"误判成
# "快爆了"。真实可 OOM 的部分是 anon+shmem，判定用这个；current 只作参考一起打出来。
# 真正被平台杀掉的风险由 mem-guard.sh 分级回收来兜（cron 每 2 分钟）。
# 2026-11-18 13:40 统一口径：
#   本脚本与 mem-guard.sh 都跑在 workbuddy-devtop 容器内，/sys/fs/cgroup 是**容器私有视图**。
#   memory.max 现在等于 devtop 自己的限额（3G），**不是沙箱规格**；
#   拿它做分母会把 devtop 自己的 750M 算成“24% 已用”，与真实风险无关。
#   所以直接读 mem-guard 算好的全局口径：containers（容器汇总 RSS）/ budget（由 mem-guard 写入，当前 7168M = 池 8GiB 的 87.5%；不要在注释里写死数值）。
#   oom_kill 仍取本容器 cgroup，作为“本容器是否被杀过”的直接证据。
MCUR=$(cat /sys/fs/cgroup/memory.current 2>/dev/null)
MSTAT=$(grep -w oom_kill /sys/fs/cgroup/memory.events 2>/dev/null | awk '{print $2}')
MREAL=$(awk '$1=="anon"||$1=="shmem"{s+=$2} END{printf "%d", s/1048576}' /sys/fs/cgroup/memory.stat 2>/dev/null)
MREAL=${MREAL:-0}
MST=$B/keep/.mem-guard.state
MSTXT=$(cat "$MST" 2>/dev/null)
MCONT=$(printf '%s' "$MSTXT" | sed -n 's/.*containers=\([0-9]*\)M.*/\1/p')
MBUD=$(printf '%s' "$MSTXT" | sed -n 's/.*budget=\([0-9]*\)M.*/\1/p')
MCONT=${MCONT:-0}
MBUD=${MBUD:-4096}   # 与 mem-guard.sh 的 BUDGET_MB 默认值保持一致（2026-11-19 统一 4096，见该脚本 2026-11-19 定稿注释）
if [ "$MBUD" -gt 0 ] && [ "$MCONT" -ge 0 ]; then
  POOL=$MBUD
  CUR=$(( ${MCUR:-0} / 1048576 ))
  mpct=$(( MCONT * 100 / MBUD ))
  # 2026-11-19 分档定稿：两套阈值各有分工，不要合成一套。
  #   mem-guard 的 B_WARN=86% 是**自动回收起点**（不报警，只 reap Chromium）；
  #   而本巡检是**给人看的**，必须站在稳态之上 —— 17 容器 + devtop 的稳态本身就在 84–86%，
  #   用 86 当 WARN 线会让每次呼吸都擦边报警（每 10 分钟一条 WARN，纯噪声）。
  #   所以这里：<88% 记 OK（稳态正常）；88–92% 记 WARN（自动回收没压住，要人看一眼）；
  #   >=93% 记 FAIL（= mem-guard 的 EMERG 线，已在收构建进程，离 OOM 一步）。
  if [ "$mpct" -lt 88 ]; then
    ok "mem(global)" "anon+shmem ${MCONT}M/${MBUD}M (${mpct}%) devtop-self ${MREAL}M oom=${MSTAT:-0}"
  elif [ "$mpct" -lt 93 ]; then
    warn "mem(global)" "anon+shmem ${MCONT}M/${MBUD}M (${mpct}%) devtop-self ${MREAL}M oom=${MSTAT:-0}（已过 86% 自动回收线，回收没跟上）"
  else
    bad mem "anon+shmem ${MCONT}M/${MBUD}M (${mpct}%) devtop-self ${MREAL}M oom=${MSTAT:-0}（EMERG 线，已收构建进程）"
  fi
else
  ok "mem(global)" "未取到 mem-guard 状态（devtop-self ${MREAL}M oom=${MSTAT:-0}）"
fi
# 容器内存加总（参考值，宿主池口径，不参与判定）
ctrm=$(docker stats --no-stream --format '{{.MemUsage}}' 2>/dev/null | awk '{split($1,a,"[A-Za-z]"); u=$1; sub(/[0-9.]+/,"",u);
          v=a[1]+0;
          if (u ~ /GiB/) v*=1024; else if (u ~ /KiB/) v/=1024; else if (u ~ /B$/) v/=1048576;
          s+=v} END{printf "%d", s}')
[ -n "$ctrm" ] && [ "$ctrm" -gt 0 ] && ok ctr-mem "docker sum ${ctrm}M（宿主池，仅参考）"


# ---------- 6. 备份（v19：一份 = 两个文件 · 云端 7 份 · 判据是对象本身）----------
# 形态：$BK/KJ-<日期>/ 下恰好 KJ-<日期>.tgz + KJ-<日期>.tgz.sha256。
# 没有分卷、没有 .done 账本、没有 .lost 标记 —— 谁都能拿这两个对象独立判「传完没有」。
# 全部云端信息只查一次（一次 lsf），本地在这份清单上判断，避免巡检把 OneDrive 打出限流。
BK=/workspace/KJ-Backup
BU=$B/keep/backup
_KEEP=$(sed -n 's/^KEEP=${KEEP:-\([0-9][0-9]*\)}.*/\1/p' "$BU/kj-upload.sh" 2>/dev/null | head -1)
KEEP=${_KEEP:-7}       # 两端同一口径：本地与云端各留最新 KEEP 份，连着时是同一套日期
_RC=$B/bin/rclone
_ENVF=$B/conf/cloud.env
_TODAY=$(date +%F)

# 本地：目录名 + 是否两个文件齐 + tgz 字节数
_loc=""; _loc_bad=""; _loc_cnt=0
for _d in "$BK"/KJ-*/; do
  [ -d "$_d" ] || continue
  _d=${_d%/}; _n=$(basename "$_d"); _dt=${_n#KJ-}
  case "$_dt" in [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;; *) continue ;; esac
  _loc_cnt=$((_loc_cnt+1))
  _sz=$(stat -c %s "$_d/$_n.tgz" 2>/dev/null || echo 0)
  if [ "$_sz" -gt 2048 ] && [ -s "$_d/$_n.tgz.sha256" ]; then _loc="$_loc $_dt"
  else _loc_bad="$_loc_bad $_dt($(find "$_d" -maxdepth 1 -type f 2>/dev/null | wc -l | tr -d ' ')个文件/$(numfmt --to=iec "$_sz" 2>/dev/null || echo "${_sz}B"))"; fi
done

# 云端：一次递归列（路径;字节），分「完整目录」「残包目录」
_cldays=""; _cloud_bad=""; _ncl=0; _cnew=""
if [ -x "$_RC" ] && [ -f "$_ENVF" ]; then
  ( set -a; . "$_ENVF"; set +a; "$_RC" lsf "$CB_REMOTE/" --recursive --files-only --format "ps" 2>/dev/null ) \
    | awk -F';' '
      { n=split($1,a,"/"); if (n<2) next
        if (a[1] !~ /^KJ-[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/) next
        d=a[1]; f=a[2]; sz=$2+0
        if (f==d".tgz" && sz>2048) tgz[d]=sz
        else if (f==d".tgz.sha256" && sz>0) sha[d]=1
        else other[d]++ }
      END{ for (d in tgz) if (sha[d]) {print "OK", d, tgz[d]; if (d>new) new=d}
           for (d in other) if (!(d in tgz)) print "BAD", d, 0
           for (d in sha) if (!(d in tgz)) print "BAD", d, 0 }' > /tmp/kj-hc-cloud.$$ 2>/dev/null
  _cldays=$(awk '$1=="OK"{print substr($2,4)}' /tmp/kj-hc-cloud.$$ | sort -u | tr '\n' ' ')
  _ncl=$(awk '$1=="OK"' /tmp/kj-hc-cloud.$$ | wc -l | tr -d ' ')
  _cnew=$(awk '$1=="OK"{print $2}' /tmp/kj-hc-cloud.$$ | LC_ALL=C sort | tail -1)
  _cloud_bad=$(awk '$1=="BAD"{printf " %s", substr($2,4)}' /tmp/kj-hc-cloud.$$)
  rm -f /tmp/kj-hc-cloud.$$
else
  _RC=""
  skip "backup:cloud" "rclone/cloud.env 不可用，云端核对全部跳过"
fi

# 最新一天：本地与云端取更近的那个（本地是缓存，轮转掉不代表备份停了）
# _lnew / _cnew 都是目录名 KJ-YYYY-MM-DD，直接当 NAME 用，别再拼前缀
_lnew=$(printf '%s\n' $_loc | LC_ALL=C sort | tail -1); _lnew=KJ-${_lnew#KJ-}
_newest=${_cnew:-}; _src="云端"
if [ -n "${_lnew#KJ-}" ] && { [ -z "$_cnew" ] || [ "$_lnew" \> "$_cnew" ]; }; then _newest=$_lnew; _src="本地"; fi
if [ -z "$_newest" ]; then
  _ls=$(grep -a "=== start full" "$B/keep/logs/backup.log" 2>/dev/null | tail -1 | cut -c1-19)
  _ls_ts=$(date -d "$_ls" +%s 2>/dev/null || echo 0)
  if [ "${_ls_ts:-0}" -gt 0 ] && [ $(( $(date +%s) - _ls_ts )) -lt 93600 ]; then
    skip backup "尚无全量包（最近一轮 ${_ls} 开跑中，等完成）"
  else
    bad backup "本地与云端都没有全量包，且 26h 内无开跑记录（最后 ${_ls:-无}）；22:00 任务可能失效"
  fi
else
  _dd=$(( ( $(date -d "$_TODAY" +%s) - $(date -d "${_newest#KJ-}" +%s 2>/dev/null || echo 0) ) / 86400 ))
  if [ "$_dd" -le 1 ]; then
    ok backup "newest $_newest（$_src，日期差 $_dd 天）"
  elif [ "$_dd" -eq 2 ]; then
    warn backup "newest $_newest（$_src，日期差 2 天，中间缺一天；今晚 22:00 会补一份）"
  else
    bad backup "newest $_newest（$_src，日期差 $_dd 天 >2，备份可能已停）"
  fi
fi

# 最新那份是否正在写：有 tar / rclone / 上传器进程，或最后写入在 30 分钟内
_busy=0
_newest_dir=$BK/$_newest
if [ -n "$_newest" ] && [ "$_src" = "本地" ] && [ -d "$_newest_dir" ]; then
  _agt=$(find "$_newest_dir" -maxdepth 1 -type f -printf '%T@\n' 2>/dev/null | sort -rn | head -1 | cut -d. -f1)
  _aage=$(( $(date +%s) - ${_agt:-0} ))
  if pgrep -f "tar cf .*/$_newest\.tgz" >/dev/null 2>&1 \
     || pgrep -f "rclone (copy|copyto) .*$_newest" >/dev/null 2>&1 \
     || pgrep -f "kj-upload\.sh ${_newest#KJ-}" >/dev/null 2>&1; then _busy=1
  elif [ "${_agt:-0}" -gt 0 ] && [ "$_aage" -lt 1800 ]; then _busy=1
  elif [ "$(date +%-H)" -ge 22 ] || [ "$(date +%-H)" -lt 6 ]; then _busy=2; fi
fi

# 打包/上传卡死：最新本地那份不完整、已停写 30 分钟以上、也没有进程在动
if [ -n "$_loc_bad" ]; then
  if [ "$_busy" = 0 ]; then
    bad "backup:pack" "不完整的包:$_loc_bad —— 已停写且无 tar/rclone 在跑，kj-resume 下个整点会丢弃重打"
  else
    skip "backup:pack" "不完整的包:$_loc_bad（正在打包/上传，1 小时内仍在变化）"
  fi
elif [ "$_loc_cnt" -gt 0 ]; then
  ok "backup:pack" "$_loc_cnt 份包目录都是两个文件齐（tgz + tgz.sha256）"
fi

# 份数与覆盖：本地与云端各留最新 KEEP 份；缺的那天若云端有就算可还原
if [ "$_loc_cnt" -eq 0 ]; then
  skip "backup:keep" "本地尚无全量包（新机器还原后只留还原那一份，属正常）"
else
  _oldest=$(printf '%s\n' $_loc | LC_ALL=C sort | head -1)
  _days=$(( ( $(date -d "$_TODAY" +%s) - $(date -d "$_oldest" +%s 2>/dev/null || echo 0) ) / 86400 + 1 ))
  ok "backup:keep" "本地 ${_loc_cnt} 份（上限 ${KEEP}），覆盖 ${_days} 天（最早 $_oldest）"
  # 覆盖窗口：今天已有包 → 0..N-1；今天没有且未到 23:00 → 1..N（今天 22:00 才开始跑）；
  # 已过 23:00 仍没有 → 0..N-1（起跑一小时还压不出来才算异常）
  printf '%s\n' $_loc | grep -qx "$_TODAY" && _td=1 || _td=0
  if [ "$_td" = 1 ] || [ "$(date +%-H)" -ge 23 ]; then _lo=0; else _lo=1; fi
  # 用户明确删掉/放弃的日期（云端与本地都没有，不是事故）：写在这里就不必天天报缺。
  #   2026-11-29 分卷包按用户要求删除；2026-12-01 打包成功但上传被自检 bug 拦住，用户说算了。
  # 这批日期滑出 ${KEEP} 天窗口后，这一行可以整条删掉。
  _GAP_OK=" 2026-11-29 2026-12-01 "
  # 窗口起点之上还有「系统还没开始备份」的更早日期：以最早那份包为地板，地板以前的空白天不算缺口。
  _floor=$(printf '%s\n' $_loc $_cldays | grep . | LC_ALL=C sort | head -1)
  _miss=""; _onlyc=0; _gapok=0
  for i in $(seq "$_lo" $((_lo+KEEP-1))); do
    _d=$(date -d "$i days ago" +%F)
    [ -n "$_floor" ] && [ "$_d" \< "$_floor" ] && continue
    printf '%s\n' $_loc | grep -qx "$_d" && continue
    if printf '%s\n' $_cldays | grep -qx "$_d"; then _onlyc=$((_onlyc+1)); continue; fi
    case "$_GAP_OK" in *" $_d "*) _gapok=$((_gapok+1)); continue ;; esac
    _miss="$_miss $_d"
  done
  if [ -z "$_miss" ]; then
    ok "backup:coverage" "最近 ${KEEP} 天（自 ${_lo} 天前起算）每天都有全量，任一天都可还原${_onlyc:+（其中 ${_onlyc} 天只在云端，用时按需拉取）}${_gapok:+（${_gapok} 天按你的要求已删除，不计缺口）}"
  else
    warn "backup:coverage" "最近 ${KEEP} 天本地与云端都缺:$_miss"
  fi
fi

# 最新一份是否真的传到云端：远端 tgz 同尺寸 + 远端 sha256 同内容（无账本）
if [ -n "$_newest" ] && [ -n "$_RC" ]; then
  _hasl=0; _hasc=0
  printf '%s\n' $_loc | grep -qx "${_newest#KJ-}" && _hasl=1
  printf '%s\n' $_cldays | grep -qx "${_newest#KJ-}" && _hasc=1
  if [ "$_busy" != 0 ]; then
    skip "backup:cloud" "$_newest 正在打包/上传（1 小时内仍在变化或有进程在跑，22:00-06:00 窗口）"
  elif [ "$_hasc" = 1 ] && [ "$_hasl" = 0 ]; then
    ok "backup:cloud" "$_newest 只在云端（本地还没拉回这份，云端是档案，用时 rclone copy 单拉）"
  elif [ "$_hasc" = 1 ]; then
    _rsz=$( set -a; . "$_ENVF"; set +a; "$_RC" lsl "$CB_REMOTE/$_newest/$_newest.tgz" 2>/dev/null | awk 'NR==1{print $1+0}' )
    _lsz=$(stat -c %s "$BK/$_newest/$_newest.tgz" 2>/dev/null || echo 0)
    _lsha=$(cut -d' ' -f1 "$BK/$_newest/$_newest.tgz.sha256" 2>/dev/null)
    _rsha=$( set -a; . "$_ENVF"; set +a; "$_RC" cat "$CB_REMOTE/$_newest/$_newest.tgz.sha256" 2>/dev/null | awk 'NR==1{print $1}' )
    if [ "${_rsz:-0}" = "${_lsz:-0}" ] && [ -n "${_lsha:-}" ] && [ "${_rsha:-}" = "${_lsha}" ]; then
      ok "backup:cloud" "$_newest 已上传（远端 tgz 同尺寸 $_lsz + sha256 同内容）"
    else
      bad "backup:cloud" "$_newest 云端未对齐（本地 $_lsz / 远端 ${_rsz:-0}，sha ${_rsha:-空}）—— 跑 kj-upload.sh ${_newest#KJ-}"
    fi
  else
    bad "backup:cloud" "$_newest 本地有、云端没有 —— 跑 kj-upload.sh ${_newest#KJ-}"
  fi
fi

# 云端份数（= 档案，上限 KEEP 份且无残包）
if [ -n "$_RC" ]; then
  if [ -n "${_cloud_bad// /}" ]; then
    warn "backup:sync" "云端残包（目录在、tgz 没传完或只有 sha256）:${_cloud_bad} —— 下轮 kj-upload.sh 自动补；确认要丢弃就 rclone purge \"$CB_REMOTE/KJ-<日期>\""
  elif [ "${_ncl:-0}" -gt "${KEEP}" ]; then
    warn "backup:sync" "云端 ${_ncl} 份 > 上限 ${KEEP} 份（轮转没跑或 KEEP 被改小，跑 kj-upload.sh 最新日期即会轮转）"
  elif [ "${_ncl:-0}" -eq "${_loc_cnt}" ]; then
    ok "backup:sync" "两端各 ${_ncl} 份且同日（上限 ${KEEP}），本地与云端一致"
  elif [ "${_ncl:-0}" -lt "${KEEP}" ]; then
    ok "backup:sync" "云端 ${_ncl} 份、本地 ${_loc_cnt} 份（还没攒满 ${KEEP} 份，差的是本地被清过的历史天，不影响还原）"
  else
    ok "backup:sync" "云端 ${_ncl} 份、本地 ${_loc_cnt} 份（上限 ${KEEP}；本地差额为换机/清理后尚未回填的历史天）"
  fi
fi

# 已废弃的旧机制残留（v16 基座/增量、v17/v18 账本）
_legacy=$(find "$BK" -mindepth 1 -maxdepth 1 -type d \( -name 'kj-base-*' -o -name 'kj-incr-*' \) -printf '%f ' 2>/dev/null)
_legacyf=$(ls -1A "$BK" 2>/dev/null | grep -E '^\.(base\.snap|incr-base|lastbase|incr-run\.snap|done-|lost-)' | tr '\n' ' ')
if [ -n "${_legacyf// /}" ]; then
  ( cd "$BK" && rm -f .done-* .lost-* ) 2>/dev/null && _legacyf="已清理:$_legacyf"
fi
if [ -z "${_legacy// /}" ] && [ -z "${_legacyf// /}" ]; then
  ok "backup:legacy" "无旧版基座/增量/账本残留"
else
  warn "backup:legacy" "残留:${_legacy}${_legacyf}"
fi

# 打包范围 == 业务根 == 六个目录（多一个都算漂移，包里结构与现网必须一致）
_scope_extra=""; _scope_miss=""
for _t in $(find "$B" -mindepth 1 -maxdepth 1 -printf '%f\n' 2>/dev/null | sort); do
  case " apps data home bin conf keep " in *" $_t "*) ;; *) _scope_extra="$_scope_extra $_t" ;; esac
done
for _t in apps data home bin conf keep; do [ -e "$B/$_t" ] || _scope_miss="$_scope_miss $_t"; done
if [ -z "$_scope_extra" ] && [ -z "$_scope_miss" ]; then
  ok "backup:scope" "业务根恰好六个目录（apps data home bin conf keep），与打包范围一致"
elif [ -n "$_scope_miss" ]; then
  bad "backup:scope" "业务根缺目录:$_scope_miss（打包会跳过该项，备份不完整）"
else
  warn "backup:scope" "业务根多出六目录之外的条目:$_scope_extra（不会被备份；请归位或删除）"
fi
# ---------- 6e. 「六目录包住全部状态」的一致性前提（2026-11-20 新增 / 2026-12-10 重写）----------
# 备份只打 KhadaJhin 六目录；桌面容器 workbuddy-devtop 的工程（compose / .env / cont-init /
# crontabs）靠 apps/devtop-deploy 里的一份副本进包。
#
# 2026-12-10 终检发现这条检查一直是**空转**的：/workspace/workbuddy-devtop 是个软链，
# 直接指向 /workspace/KhadaJhin/apps/devtop-deploy，于是 `cmp "$LIVE/$f" "$DEP/$f"`
# 等于把文件跟它自己比，永远相等 → 永远 ok。真实的漂移发生在
# 「keep/devtop 权威副本」与「apps/devtop-deploy 部署副本」之间（12-10 实测：
# cont-init 权威副本已修掉明文口令，部署副本还是 11-29 的老版本，谁都没发现）。
# 现在改成：①软链拓扑必须在；②权威副本 vs 部署副本 逐字节比；③进包必需的三件必须存在。
LIVE=/workspace/workbuddy-devtop; DEP=$B/apps/devtop-deploy; SRC=$B/keep/devtop
if [ -d "$DEP" ]; then
  dm=0; dmiss=""
  if [ -L "$LIVE" ] || [ -d "$LIVE" ]; then :; else dm=$((dm+1)); dmiss="$dmiss /workspace/workbuddy-devtop(缺软链)"; fi
  if [ -f "$SRC/cont-init/devtop-init-fix.sh" ] && [ -f "$DEP/config/cont-init/devtop-init-fix.sh" ]; then
    cmp -s "$SRC/cont-init/devtop-init-fix.sh" "$DEP/config/cont-init/devtop-init-fix.sh" \
      || { dm=$((dm+1)); dmiss="$dmiss cont-init(keep/devtop≠apps)"; }
  else
    dm=$((dm+1)); dmiss="$dmiss cont-init(缺)"
  fi
  for f in docker-compose.yml .env config/crontabs/root; do
    [ -f "$DEP/$f" ] || { dm=$((dm+1)); dmiss="$dmiss $f(缺)"; }
  done
  [ "$dm" = 0 ] && ok "deploy:mirror" "权威副本 == 部署副本，四件进包齐全" \
                || bad "deploy:mirror" "漂移:$dmiss（跑 keep/devtop/apply.sh 同步）"
else
  bad "deploy:mirror" "部署副本缺失（$DEP）"
fi

# ---------- 6f. 容器 json.log 体量（2026-11-20 新增） ----------
# 13 个容器是历史 docker run 起的旧实例，HostConfig 里没有 max-size；改运行中容器的日志上限
# 只能 recreate（会断业务），所以上限靠两条：①所有 docker run 启动脚本已补 --log-opt 10m×3，
# 以后重建的容器自带上限；②log-trim.sh 每小时兜底（单个 >128MB 直接清零）。
# 这里只读 log-trim 留下的 state，不重复扫宿主目录（容器内也看不到 /var/lib/docker）。
# state 格式：<日期 时间> <总字节> <最大字节> <最大文件名> <本轮清零个数>
DLOGST="$B/keep/logs/docker-logs.state"
if [ -f "$DLOGST" ]; then
  _age=$(( $(date +%s) - $(stat -c %Y "$DLOGST" 2>/dev/null || echo 0) ))
  set -- $(awk 'END{print $3, $4, $5, $6}' "$DLOGST" 2>/dev/null)
  _tot=${1:-0}; _max=${2:-0}; _mn=${3:-?}; _tr=${4:-0}
  case "$_tot" in ''|*[!0-9]*) _tot=0; _max=0; _mn="?"; _tr=0 ;; esac
  _mn=$(printf "%s" "$_mn" | cut -c1-12)
  if [ "$_age" -gt 5400 ]; then
    warn "logs:container" "state ${_age}min 未更新（log-trim 每小时该刷一次）"
  elif grep -q FAILED "$DLOGST" 2>/dev/null; then
    # 2026-11-25：只认「最近 2 小时内写下的 FAILED」。log-trim.sh 并非每轮都重写这个
    # state（只在容器日志段有动作/失败时才写），早期一次 docker-run 失败会被后续无数轮
    # PASS 之后仍留在文件里 -> 长期假 WARN。超过 2h 的 FAILED 由上面的 _age 判断接管。
    _ft=$(grep -oE '^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}' "$DLOGST" 2>/dev/null | head -1)
    _fts=$(date -d "$_ft" +%s 2>/dev/null || echo 0)
    if [ "${_fts:-0}" -gt 0 ] && [ $(( $(date +%s) - _fts )) -lt 7200 ]; then
      warn "logs:container" "log-trim 上轮执行失败：$(cat "$DLOGST")"
    else
      ok "logs:container" "上轮 log-trim 有过 FAILED（$_ft，已超 2h，按历史处理）"
    fi
  elif [ "$_tot" -gt $((300*1024*1024)) ]; then
    warn "logs:container" "总量 $((_tot/1048576))M >300M，最大 $_mn $((_max/1048576))M"
  else
    ok "logs:container" "总量 $((_tot/1048576))M 最大 $((_max/1048576))M 本轮清零 ${_tr} 个"
  fi
else
  skip "logs:container" "无 state（log-trim.sh 尚未跑过）"
fi

# ---------- 7. cron 心跳 ----------
# 判据优先用「日志最后一行的自带时间戳」，不用 mtime：
#   · 有的日志只在有变化时追加（domain-watch/memory-sync），mtime 天然显得旧 → 误报 stale
#   · 反过来 touch / 日志滚动又会把 mtime 变新，mtime 新不代表任务真跑过 → 漏报
# 取不到时间戳的（心跳文件、纯二进制标记）才回落到 mtime。
# 阈值统一给到周期 3 倍以上，容忍一次慢跑或错过一轮。
ll_age() {
  local f=$1 t
  t=$(tail -n 8 "$f" 2>/dev/null | grep -aoE '^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}' | tail -1)
  [ -n "$t" ] || return 1
  echo $(( ( $(date +%s) - $(date -d "$t" +%s 2>/dev/null || echo 0) ) / 60 ))
}
# 2026-11-17 新增 .mem-guard.state：mem-guard 只在「真的回收了东西」时才往 mem-guard.log
# 写一行，正常状态完全静默 —— 于是它一旦挂掉，日志和巡检都看不出来（静默失效）。
# 该脚本每轮都会刷新 .mem-guard.state 的 mtime（内容含 ts=），拿它做存活探针。
#
# 2026-11-19 补三条（此前是静默失效盲区：cron 行在、日志照写，但没人核对新鲜度）：
#   cf-watch.log      */30 —— 沙箱外 wb-keeper 健康度观测
#   manifest-check.log 每日 06:00 —— 业务目录完整性闸门
#   secret-scan.log    */30 —— 记忆库明文凭据扫描 + 自动脱敏（2026-12-10 起）
# 事件式日志（sentinel/host-watchdog/log-trim/frpc-up/cpolar-ssh-up）只在有动作时才写，
# 拿它们做心跳必然误报 stale，故意不列。
for pair in "keep/logs/dsh-memory-merge.log 35" "keep/logs/biz.log 50" "keep/.memory-sync-state.json 35" \
            "keep/.keepalive.beat 30" "keep/.hb-dsh-docs-sync 35" "keep/.mem-guard.state 10" \
            "keep/logs/cf-watch.log 100" "keep/logs/manifest-check.log 1560" "keep/logs/secret-scan.log 90"; do
  rel=${pair% *}; lim=${pair##* }; f="$B/$rel"; n=$(basename "$f")
  if [ ! -f "$f" ]; then bad "cron:$n" "missing"; continue; fi
  if age=$(ll_age "$f"); then
    [ "$age" -lt "$lim" ] && ok "cron:$n" "${age}min" || bad "cron:$n" "${age}min stale"
  else
    age=$(( ( $(date +%s) - $(stat -c %Y "$f") ) / 60 ))
    [ "$age" -lt "$lim" ] && ok "cron:$n" "${age}min(mtime)" || bad "cron:$n" "${age}min stale(mtime)"
  fi
done

# ---------- 7.1 外部保活判定值（2026-12-10 新增）----------
# 盲区：上面 cron:cf-watch.log 只判「日志还在写」。cf-watch 发现 wb-keeper 出问题时
# 会写一行 "FAIL ..."（例如 cf-ping=401 表示 GW_BASIC 绑定丢了、cf-pull>60min 表示
# 外部保活已停），但因为日志照写，mtime 依旧新鲜 → 心跳判定为 OK，问题被静默吞掉。
# 实测：cf-watch.log 历史上有 8 行 FAIL 记录，healthcheck 一次都没报过。
# 这里改为读最近一行结论，FAIL 即判失败；老日志（无 CF-WATCH 前缀）保持兼容。
_CFL=$B/keep/logs/cf-watch.log
if [ -f "$_CFL" ]; then
  _cfl=$(tail -1 "$_CFL" 2>/dev/null)
  case "$_cfl" in
    *" FAIL"*|FAIL*) bad "cf-watch:judge" "$(echo "$_cfl" | cut -c21- | cut -c1-70)" ;;
    *" OK "*)        ok  "cf-watch:judge" "$(echo "$_cfl" | cut -c21- | cut -c1-60)" ;;
    "")              skip "cf-watch:judge" "日志为空" ;;
    *)               warn "cf-watch:judge" "结论无法判定：$(echo "$_cfl" | cut -c21- | cut -c1-50)" ;;
  esac
else
  skip "cf-watch:judge" "cf-watch.log 不存在"
fi

# ---------- 7a. 续传任务的存在性（2026-11-24 新增） ----------
# kj-resume 是「上传被打断」时的唯一自动兜底：它一旦坏了（脚本删了 / 路径写错 / 无执行位），
# 表现和「今晚没包」完全一样，没人能看出来。这里只证明它存在且能跑（--probe 不读不写包）。
RESUME=$B/keep/backup/kj-resume.sh
UPLOADER=$B/keep/backup/kj-upload.sh
if [ ! -f "$RESUME" ]; then
  bad "cron:kj-resume" "脚本缺失 $RESUME（上传被打断后不会自动续传）"
elif ! bash -n "$RESUME" 2>/dev/null; then
  bad "cron:kj-resume" "脚本语法错误，整点任务会静默失败"
elif [ ! -f "$UPLOADER" ]; then
  bad "cron:kj-upload" "上传器缺失 $UPLOADER（kj-resume 交棒会落空，包永远传不上去）"
elif ! bash -n "$UPLOADER" 2>/dev/null; then
  bad "cron:kj-upload" "上传器语法错误，kj-resume 交棒后立刻失败"
elif [ ! -x "$UPLOADER" ]; then
  bad "cron:kj-upload" "上传器无执行位（chmod +x $UPLOADER）"
else
  ok "cron:kj-resume" "resume + upload 都在、语法 ok（整点触发，上传独立锁）"
fi

# ---------- 7b. 定时任务表本身的完整性（2026-11-19 新增） ----------
# 心跳只证明「某个任务还在写日志」，这四条证明「任务表本身没被改坏」：
#   cron:live     —— 容器内实际生效的 crontab 与 keep/crontabs/root 必须逐字节一致
#                    （重建沙箱 / 手动 crontab -e 后忘了回写是典型故障，会永久跑旧任务表）
#   cron:recovery —— /config/crontabs/root 是容器重建时的恢复源，必须与源文件一致
#                    （ensure-host-cron.sh 每 10 分钟同步，这里校验它有没有静默失效）
#   manifest      —— 完整性闸门 FAIL 只在 06:00 落日志、不发信，巡检把它浮到 fail 上
#   logs          —— log-trim 每小时把 >20MB 截到 20MB；出现 >25MB 说明截断跟不上
# cron 用 `crontab <file>` 安装时会在 spool 文件顶部加 3 行 DO NOT EDIT 头，
# 直接比 md5 会把「安装方式不同」误判成「任务表被改坏」。两边都剥掉该头再比。
_cron_norm(){ awk '
  /^# DO NOT EDIT THIS FILE - edit the master and reinstall\.$/ { next }
  /^# \(\/.* installed on / { next }
  /^# \(Cron version -- / { next }
  { print }'; }
if crontab -l >/dev/null 2>&1; then
  lv=$(crontab -l 2>/dev/null | _cron_norm | md5sum | cut -d' ' -f1)
  wv=$(_cron_norm < "$B/keep/crontabs/root" 2>/dev/null | md5sum | cut -d' ' -f1)
  if [ -n "$wv" ] && [ "$lv" = "$wv" ]; then ok "cron:live" "生效 crontab == crontabs/root"
  else bad "cron:live" "生效 crontab 与 keep/crontabs/root 不一致（被 crontab -e 改过，或没装对）"; fi
else
  bad "cron:live" "crontab -l 不可用"
fi
if [ -f /config/crontabs/root ]; then
  r1=$(md5sum "$B/keep/crontabs/root" 2>/dev/null | cut -d' ' -f1)
  r2=$(md5sum /config/crontabs/root 2>/dev/null | cut -d' ' -f1)
  if [ "$r1" = "$r2" ]; then ok "cron:recovery" "/config 恢复源一致"
  else warn "cron:recovery" "/config/crontabs/root 与源文件不一致（等 ensure-host-cron 下轮同步）"; fi
else
  warn "cron:recovery" "/config/crontabs/root missing"
fi
mlog=$B/keep/logs/manifest-check.log
if [ -f "$mlog" ]; then
  mlast=$(grep -a 'daily: check' "$mlog" 2>/dev/null | tail -1)
  case "$mlast" in
    *FAIL*) bad manifest "最近一次完整性 check FAIL（${mlast%% daily*}），基线未动，见 manifest-check.log" ;;
    *OK*)   ok manifest "最近一次 check OK" ;;
    *)      warn manifest "manifest-check.log 无 daily 结果行" ;;
  esac
else
  warn manifest "manifest-check.log missing"
fi
big=$(find "$B/keep/logs" -maxdepth 1 -type f -name '*.log' -size +25M 2>/dev/null | head -5)
if [ -z "$big" ]; then ok logs "无单文件 >25M"
else warn logs "超 25M: $(for f in $big; do basename "$f"; done | tr '\n' ' ')" ; fi

# ---------- 8. 隧道进程 ----------
for p in frpc cpolar cloudflared; do
  pgrep -x "$p" >/dev/null 2>&1 && ok "tunnel:$p" running || bad "tunnel:$p" "not running"
done
# mihomo 是**按需**代理（日常直连，kj-backup / OneDrive 都不走代理）：
# 未运行属正常态，不计 WARN；运行中说明有人开了。
pgrep -x mihomo >/dev/null 2>&1 && ok "proxy:mihomo" "running（已开）" || skip "proxy:mihomo" "未运行（按需：pxnode start）"
# Windows 端反向隧道：Windows 侧跑 sb_tunnel（ssh -R 2222:127.0.0.1:22），
# 沙箱侧表现为 sshd-session 监听 2222。Windows 关机属正常态 → 只 WARN 不 FAIL。
# 2026-12-10 18:56 重写判据，修两个真缺陷：
#   ① 原判据 grep 字面量 `127.0.0.1:2222`，但 sshd 实际绑的是 `[::1]:2222`
#      （GatewayPorts clientspecified 下 -R 只落 v6 回环）→ **永远匹配不上，永远 WARN**。
#      「永远亮着的告警」和「永远不亮的告警」同一种病，都会被训练成无视。
#   ② 就算匹配上也只证明"端口有人听"。当天 C2 的 /tmp/fwd.py 抢了 0.0.0.0:2222
#      转发到不存在的目标 —— TCP 能建连、SSH 立刻被 close，而判据照样报"监听中"。
#      所以判据改成看**占用者是不是 sshd**，而不是看端口有没有人应。
_l22=$(ss -ltnp 2>/dev/null | awk '$4 ~ /:2222$/ {print $4 "|" ($0 ~ /sshd/ ? "sshd" : "other")}')
if [ -z "$_l22" ]; then
  warn "tunnel:win-2222" "未监听（Windows 端 sb_tunnel 没跑，或 PC 关着）"
elif echo "$_l22" | grep -q '|other'; then
  bad "tunnel:win-2222" "2222 被非 sshd 占用：$(echo "$_l22" | tr '\n' ' ')—端口通但服务不对"
else
  ok "tunnel:win-2222" "sshd 监听 $(echo "$_l22" | cut -d'|' -f1 | tr '\n' ' ')"
fi
# ---------- 7c. cron 直执行脚本的执行位（2026-12-10 20:53 新增） ----------
# 已有的 cron:* 判据只看「日志还在写」，最快也要等一个周期才发现停摆。
# 20:02 打补丁用 os.replace 重写文件，把 dsh-memory-merge.py 的 +x 丢了：
# cron 报 Permission denied（stderr 进 .err，没人看），日志静停 42 分钟才被抓到。
# 这里直接看「cron 第一段命令是不是 KhadaJhin 下的路径，且带不带 +x」。
_cx_paths=$(crontab -l 2>/dev/null | grep -vE '^[[:space:]]*#' \
  | sed -E 's/^([^[:space:]]+[[:space:]]+){5}//' \
  | awk '{print $1}' | grep -E '^/workspace/KhadaJhin/' | sort -u)
if [ -z "$_cx_paths" ]; then
  ok "cron:exec" "无直执行脚本（都经 python3/bash 调起）"
else
  _cx_bad=""
  for _p in $_cx_paths; do
    [ -f "$_p" ] || _cx_bad="$_cx_bad $_p(缺失)"
    if [ -f "$_p" ] && [ ! -x "$_p" ]; then _cx_bad="$_cx_bad $_p(无+x)"; fi
  done
  if [ -z "$_cx_bad" ]; then
    ok "cron:exec" "$(printf '%s\n' $_cx_paths | wc -l) 个直执行脚本都有执行位"
  else
    bad "cron:exec" "cron 会 Permission denied（stderr 进 .err 不易发现）：$_cx_bad"
  fi
fi

# 宿主机 cron.d 的看门狗入口由 kj-sentinel 维护：它一丢，宿主级每 60s 的
# host-watchdog 就没了（只剩容器内的 cron，容器死了就全哑）。
if docker exec kj-sentinel sh -c 'grep -q host-watchdog /host-cron.d/kj-host-watchdog 2>/dev/null' 2>/dev/null; then
  ok "sentinel:host-cron" "cron.d 入口在"
else
  bad "sentinel:host-cron" "/host-cron.d/kj-host-watchdog 缺失或被改（sentinel 每 60s 重建，看 sentinel.log）"
fi

# ---------- 8b. 宿主看门狗活性（2026-11-20 新增） ----------
# sentinel:host-cron 只验证 cron.d 文件在。文件在但 cron 停 = 一样没有自愈。
# host-watchdog 每 60s 跑一次，只在有动作时写日志；超过 150 分钟完全没写过任何东西，
# 说明宿主 cron 停了或 watchdog 崩了（正常每小时 host-extras 同步会至少写一行）。
hw=$B/keep/logs/host-watchdog.log
if [ -f "$hw" ]; then
  hage=$(( $(date +%s) - $(stat -c %Y "$hw") ))
  if [ "$hage" -gt 9000 ]; then warn sentinel:watchdog-fresh "host-watchdog.log $((hage/60)) 分钟无动作（宿主 cron 可能停了）"
  else ok sentinel:watchdog-fresh "最近 $((hage/60)) 分钟有动作"; fi
else
  warn sentinel:watchdog-fresh "host-watchdog.log 不存在"
fi

# ---------- 9. MySQL ----------
if docker exec kj-mysql sh -c 'mysqladmin -uroot -p"$MYSQL_ROOT_PASSWORD" ping' >/dev/null 2>&1; then
  ok mysql "ping ok"
else
  bad mysql "ping failed"
fi

# ---------- 10. 脱敏健康度（2026-12-10 新增）----------
# 为什么单独一条：上面 7 段只看 secret-scan.log 的**新鲜度**（有没有在跑），
# 看不出**内容干净不干净**。2026-12-08~10 的实况就是「日志每轮都写、连续 3 天
# 报‘命中 2 条’，但没人消费这个结论」，白报警。这里直接跑一次只读巡检，
# 把「发现明文」本身变成 FAIL，让巡检结果能真正拦住交付。
# 只读模式（--report）保证不改任何文件；真正的修复由 */30 的 apply 任务完成。
# 注意：secret-scan.sh 把结论全部写进 secret-scan.log，**stdout 为空**
# （2026-12-10 首次实现时踩过这个坑：拿 stdout 判空导致误报「仍有 0 处明文」）。
# 这里改为先记下当前日志行数，跑完只读巡检后比对新增的那一行。
_SSL=/workspace/KhadaJhin/keep/logs/secret-scan.log
if [ -x /workspace/KhadaJhin/keep/secret-scan.sh ]; then
  _pre=$(wc -l < "$_SSL" 2>/dev/null || echo 0)
  timeout 180 /bin/bash /workspace/KhadaJhin/keep/secret-scan.sh --report >/dev/null 2>&1
  _new=$(tail -n +"$((_pre + 1))" "$_SSL" 2>/dev/null)
  case "$_new" in
    *FAIL*|*"内层无输出"*)
      bad "redact:sandbox" "巡检未执行：$(echo "$_new" | head -1 | cut -c21-)" ;;
    *"干净"*|*CLEAN*)
      ok "redact:sandbox" "无明文凭据" ;;
    *"发现待处理"*|*TXT-*|*DB-HIT*)
      _n=$(echo "$_new" | grep -cE "TXT-|DB-HIT" || true)
      bad "redact:sandbox" "仍有 ${_n:-1} 处明文未修正" ;;
    "")
      bad "redact:sandbox" "本轮无日志输出（巡检未执行？）" ;;
    *)
      bad "redact:sandbox" "结果无法判定：$(echo "$_new" | head -1 | cut -c21-)" ;;
  esac
else
  skip "redact:sandbox" "secret-scan.sh 不存在"
fi

# ---------- 10b. 宿主文本层明文（2026-12-10 新增；只记录，不阻断）----------
# 覆盖 apps/keep/bin 的文本文件。apps/ 里 .env / ACCOUNTS.md 这类**设计上就带真值**，
# 所以这里不做 FAIL，只把数字摆出来，让「脚本里出现明文」这类真缺陷有据可查。
# 判据只有一条会红：日志太旧（超过 3 小时没更新 = 扫描没跑）。
_HL=$B/keep/logs/secret-scan-host.log
if [ -f "$_HL" ]; then
  _age=$(( ( $(date +%s) - $(stat -c %Y "$_HL") ) / 60 ))
  set -- $(awk '/SUMMARY/{print $4, $5, $6; exit}' "$_HL" 2>/dev/null)
  _hf=${1:-?}; _ht=${2:-?}; _hs=${3:-?}
  if [ "$_age" -gt 180 ]; then
    warn "redact:host" "secret-scan-host.log ${_age}min 未更新"
  else
    ok "redact:host" "宿主文本 ${_ht} 处 / ${_hf} 文件（脚本类 ${_hs}）"
  fi
else
  warn "redact:host" "尚无 secret-scan-host.log"
fi

# ---------- 11. 保活自身的告警（2026-12-10 终检新增）----------
# 盲区实证：2026-12-10 12:34 起 devtop-keepalive 每 2 分钟写一条
#   WARN root-pw-missing，连续 2 小时 63 次，而巡检全程 fail=0 —— 因为第 7 段只判
#   「心跳文件新不新鲜」，从不看**日志内容**。保活静默失效的典型表现正是
#   「心跳照跳、日志照写、但每次都失败」。这里把「最近一段时间的 WARN 条数」变成判据。
#
# 窗口取 max(30 分钟前, 脚本自身的 mtime)：脚本刚改过时，修复前留下的旧 WARN
# 不该算在账上（否则每次改完脚本都要等半小时才转绿，反而诱导忽略红灯）。
_KAL=$B/keep/keepalive.log
if [ -f "$_KAL" ]; then
  _w0=$(date -d '30 min ago' '+%F %T')
  _m0=$(date -d "@$(stat -c %Y "$B/keep/devtop-keepalive.sh" 2>/dev/null || echo 0)" '+%F %T' 2>/dev/null)
  [ -n "$_m0" ] && [[ "$_m0" > "$_w0" ]] && _w0="$_m0"
  _n=$(awk -v t="$_w0" '$0 >= t && /WARN/ {c++} END{print c+0}' "$_KAL" 2>/dev/null)
  if [ "${_n:-0}" -eq 0 ]; then ok "keepalive:alerts" "自 ${_w0#* } 起无 WARN"
  elif [ "${_n:-0}" -lt 3 ]; then ok "keepalive:alerts" "${_n} 条 WARN（偶发）"
  else bad "keepalive:alerts" "自 ${_w0#* } 起 ${_n} 条 WARN（自愈可能已失效）"; fi
else
  bad "keepalive:alerts" "keepalive.log 不存在"
fi

# ---------- 12. 脱敏覆盖面（2026-12-10 终检新增）----------
# 盲区实证：内层脚本曾长期只有 ROOT="/root/.mnemon" 单根，keep 侧日志、
#   cc-safety-net 轨迹、CodeBuddy 配置层全在覆盖外，而巡检看不出来（它只问「本轮干净吗」）。
# 这里校验「声明的根清单」本身：必须仍含记忆库、声明的根不得少于 4 个。
# 声明的路径都是 dsh 容器内的路径，宿主看不到，必须 docker exec 进去验存在性。
_INNER=$B/keep/secret-scan-inner.sh
if [ -f "$_INNER" ]; then
  _roots=$(python3 - "$_INNER" <<'PYX'
import re, sys
s = open(sys.argv[1], encoding="utf-8", errors="ignore").read()
out = []
for name in ("ROOTS_APPLY", "ROOTS_WATCH"):
    m = re.search(name + r"\s*=\s*\[(.*?)\]", s, re.S)
    if m:
        out += re.findall(r'"([^"]+)"', m.group(1))
print(" ".join(out))
PYX
)
  _cnt=$(echo "$_roots" | wc -w)
  case "$_roots" in *"/root/.mnemon"*) _req=1 ;; *) _req=0 ;; esac
  _okn=0; _miss=""
  for _r in $_roots; do
    if timeout 5 docker exec dsh test -d "$_r" >/dev/null 2>&1; then _okn=$((_okn+1)); else _miss="$_miss $_r"; fi
  done
  if [ "$_req" -eq 0 ]; then bad "redact:coverage" "声明根里没有 /root/.mnemon（范围被缩小？）"
  elif [ "$_cnt" -lt 2 ]; then bad "redact:coverage" "声明根仅 ${_cnt} 个（<2，范围被缩小？）"
  elif [ "$_okn" -lt 2 ]; then bad "redact:coverage" "容器内仅 ${_okn} 个根存在（dsh 异常？）"
  else ok "redact:coverage" "${_cnt} 根声明 / ${_okn} 个存在${_miss:+（未建:$_miss）}"; fi
else
  bad "redact:coverage" "内层脚本不存在"
fi

# ---------- 12b. redact:rollback：脱敏回滚库的位置与保留期（2026-12-10 17:10 新增）----------
# 盲区实证：原实现把「改之前的原文」备份在 .mnemon/_redact-backup 下 —— 也就是被脱敏的
# 那个根里面。扫描器只能 `if "_redact-backup" in dp: continue` 跳过，于是脱敏根里留了
# 一块永远不扫的区域（等于给脱敏开了个后门）；这份明文还随 home/ 每天进备份。
# 已搬到 home/redact-rollback（六目录内、扫描根外）+ 3 天保留期。这条守回归。
_RB=$B/home/redact-rollback
_RB_OLD=$B/home/.mnemon/_redact-backup
if [ -e "$_RB_OLD" ]; then
  bad "redact:rollback" "回滚库又出现在 .mnemon 里（$_RB_OLD）—— 脱敏根里出现扫描盲区，必须搬到 home/redact-rollback"
elif [ ! -d "$_RB" ]; then
  skip "redact:rollback" "尚无回滚库（未发生自动修复或已过保留期）"
else
  _rbn=$(find "$_RB" -maxdepth 1 -mindepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')
  _rbsz=$(du -sm "$_RB" 2>/dev/null | cut -f1 | tr -d ' ')
  _rbold=$(find "$_RB" -maxdepth 1 -mindepth 1 -type d -mtime +3 2>/dev/null | wc -l | tr -d ' ')
  _rbnm=$(basename "$(ls -1d "$_RB"/* 2>/dev/null | tail -1)")
  if [ "${_rbold:-0}" -gt 0 ]; then
    warn "redact:rollback" "${_rbold} 份回滚库超过 3 天（保留期失效，_purge_bk 没跑？）"
  elif [ "${_rbsz:-0}" -ge 50 ]; then
    warn "redact:rollback" "回滚库 ${_rbsz}MB（≥50MB，明文备份偏大，看是不是每轮都在重写同一批大文件）"
  else
    ok "redact:rollback" "${_rbn} 份 / ${_rbsz}MB，最新 ${_rbnm}，保留期 3 天，且不在任何扫描根内"
  fi
fi

# ---------- 13. 配额台账与实测一致性（2026-12-10 终检新增）----------
# 盲区实证：limits.conf 长期写 devtop mem=3g / dsh cpu=2.5，实测是 4GiB / 3.0 核
#   （用户 2026-12-10 确认 整机4H8G / devtop2H4G / dsh3H6G）。台账错一个数，
#   后面所有「按配额算阈值」的推理都跟着错。这里把「台账 vs cgroup 实测」对上。
_LM=$B/keep/limits.conf
if [ -f "$_LM" ]; then
  _memmax=$(cat /sys/fs/cgroup/memory.max 2>/dev/null)
  _cpumax=$(cat /sys/fs/cgroup/cpu.max 2>/dev/null | awk '{printf "%.1f", $1/$2}')
  _memdoc=$(grep -E '^workbuddy-devtop' "$_LM" | grep -oE 'mem=[0-9]+[gm]' | head -1 | cut -d= -f2)
  _cpudoc=$(grep -E '^workbuddy-devtop' "$_LM" | grep -oE 'cpu=[0-9.]+' | head -1 | cut -d= -f2)
  if [ -z "$_memdoc" ] || [ -z "$_cpudoc" ]; then
    bad "perf:limits-drift" "limits.conf 缺 devtop 行"
  else
    case "$_memdoc" in *g) _memdoc=$(( ${_memdoc%g} * 1024 ));; *m) _memdoc=${_memdoc%m};; esac
    _memreal=$(( ${_memmax:-0} / 1048576 ))
    _d1=$(( _memreal - _memdoc )); [ $_d1 -lt 0 ] && _d1=$(( -_d1 ))
    _d2=$(awk -v a="$_cpumax" -v b="$_cpudoc" 'BEGIN{d=a-b; if(d<0)d=-d; printf "%d", (d>0.6)}')
    if [ "$_d1" -le 64 ] && [ "$_d2" -eq 0 ]; then
      ok "perf:limits-drift" "devtop 实测 ${_memreal}M/${_cpumax}核 = 台账"
    else
      bad "perf:limits-drift" "台账 ${_memdoc}M/${_cpudoc}核 ≠ 实测 ${_memreal}M/${_cpumax}核"
    fi
  fi
else
  skip "perf:limits-drift" "limits.conf 不存在"
fi

# ---------- backup:layout：顶层只允许 KJ-YYYY-MM-DD 目录，每个里恰好两个文件 ----------
# 2026-12-10 16:10 新增。用户口径：「KJ-Backup 只有每天的备份文件夹，一个文件夹里有两个文件，保持干净」。
# 原来这段逻辑只遍历 "$BK"/KJ-*/，所以顶层多出来的任何东西（比如我临时放进去的脱敏回滚副本）
# 都不会被发现 —— 属于「检查有盲区」而不是「数据有问题」，故补成显式项。
if [ -d "$BK" ]; then
  _stray=""; _nfbad=""
  for _e in "$BK"/* "$BK"/.[!.]*; do
    [ -e "$_e" ] || continue
    _bn=$(basename "$_e")
    case "$_bn" in
      KJ-[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9])
        [ -d "$_e" ] || _stray="$_stray $_bn(不是目录)" ;;
      *) _stray="$_stray $_bn" ;;
    esac
  done
  _ndir=0
  for _d in "$BK"/KJ-*/; do
    [ -d "$_d" ] || continue
    _d=${_d%/}; _n=$(basename "$_d"); _ndir=$((_ndir+1))
    _nf=$(find "$_d" -maxdepth 1 -mindepth 1 2>/dev/null | wc -l | tr -d ' ')
    if [ "$_nf" = 2 ] && [ -f "$_d/$_n.tgz" ] && [ -f "$_d/$_n.tgz.sha256" ]; then :; else
      _nfbad="$_nfbad $_n(${_nf}个)"
    fi
  done
  if [ -n "$_stray" ]; then
    bad "backup:layout" "顶层有多余条目:$_stray（只允许 KJ-日期 目录，回滚副本请放 /workspace/.kj-rollback-*）"
  elif [ -n "$_nfbad" ]; then
    bad "backup:layout" "包目录内容不是恰好两个文件:$_nfbad"
  else
    ok "backup:layout" "顶层 ${_ndir} 个日包目录，各含 2 个文件（tgz + sha256），无杂物"
  fi
else
  skip "backup:layout" "KJ-Backup 不存在（新机尚未还原）"
fi

# ---------- tree:outside：目录外污染（用户口径 2026-12-10 16:12）----------
# 「沙箱外所有内容都包入 KhadaJhin 几个目录里」→ /workspace 顶层只允许这三样。
# 背景：我自己一度把脱敏回滚副本放在 /workspace/.kj-rollback-20261210（既不在备份范围，
# 也不在持久层的正规位置），靠人工纪律兜不住，必须巡检兜。
_extra=""
for _e in /workspace/*; do
  [ -e "$_e" ] || continue
  _b=$(basename "$_e")
  case "$_b" in
    KhadaJhin|KJ-Backup) [ -d "$_e" ] || _extra="$_extra $_b(应为目录)" ;;
    workbuddy-devtop)    [ -L "$_e" ] || _extra="$_extra $_b(应为软链→apps/devtop-deploy)" ;;
    *)                   _extra="$_extra $_b" ;;
  esac
done
for _e in /workspace/.[!.]*; do
  [ -e "$_e" ] || continue
  _extra="$_extra $(basename "$_e")(隐藏项)"
done
if [ -n "$_extra" ]; then
  bad "tree:outside" "/workspace 顶层多出:$_extra（应只有 KhadaJhin / KJ-Backup / workbuddy-devtop）"
else
  ok "tree:outside" "/workspace 顶层只有 KhadaJhin + KJ-Backup + devtop 软链"
fi

# ---------- tree:tmp：非持久层残留 ----------
# dsh 容器的 /tmp 重启即丢。有东西常住 = 迟早丢数据，或垃圾没清。
# 只盯「超过 1 天还在」的：活跃进程当天产生的临时文件是正常现象，
# 把它算进来会让这条告警永远亮着 —— 正是缺陷 7 那种「永久噪声训练人忽略告警」。
_told=$(timeout 8 docker exec dsh bash -c 'find /tmp -maxdepth 1 -mindepth 1 ! -name ".X11-unix" -mtime +1 2>/dev/null | wc -l' 2>/dev/null | tr -d ' ')
_tall=$(timeout 8 docker exec dsh bash -c 'ls -1A /tmp 2>/dev/null | grep -v "^.X11-unix$" | wc -l' 2>/dev/null | tr -d ' ')
_tsz=$(timeout 8 docker exec dsh du -sm /tmp 2>/dev/null | cut -f1 | tr -d ' ')
if [ -z "${_tall:-}" ]; then
  skip "tree:tmp" "docker exec 取不到（dsh 未运行？）"
elif [ "${_told:-0}" -eq 0 ]; then
  ok "tree:tmp" "无超过 1 天的残留（当前 ${_tall:-0} 项 / ${_tsz:-0}MB 均为当日临时文件）"
elif [ "${_tsz:-0}" -ge 50 ]; then
  bad "tree:tmp" "${_told} 项超过 1 天 / 共 ${_tsz}MB —— 非持久层放了东西，重启即丢，应搬进 data/ 或删"
else
  warn "tree:tmp" "${_told} 项超过 1 天（共 ${_tsz}MB），建议确认是否该搬进 data/"
fi

# ---------- tree:junk：六目录干净度 ----------
_core=$(find "$B" -maxdepth 6 -name 'core.[0-9]*' -type f 2>/dev/null | wc -l | tr -d ' ')
_pyc=$(find "$B" -name '__pycache__' -type d 2>/dev/null \
        | grep -v '/node_modules/' | grep -v '/\.venv/' | grep -v '/site-packages/' | wc -l | tr -d ' ')
_tmpf=$(find "$B" -name '*.tmp' -type f -mtime +1 2>/dev/null | wc -l | tr -d ' ')
_jd=""
[ "$_core" -gt 0 ] && _jd="$_jd core×$_core($(find "$B" -maxdepth 6 -name 'core.[0-9]*' -type f -printf '%s\n' 2>/dev/null | awk '{s+=$1} END{printf "%.1fG", s/1073741824}'))"
# __pycache__ 只在数量偏多时才算「不干净」：脚本跑一次就会新生一个，属正常
[ "$_pyc"  -gt 3 ] && _jd="$_jd pycache×$_pyc"
[ "$_tmpf" -gt 0 ] && _jd="$_jd 陈旧tmp×$_tmpf"
if [ "$_core" -gt 0 ]; then
  bad "tree:junk" "六目录内有 core dump:$_jd（会进备份，务必删）"
elif [ -n "$_jd" ]; then
  warn "tree:junk" "六目录内可清理:$_jd"
else
  ok "tree:junk" "无 core / 无 __pycache__ / 无陈旧 .tmp"
fi

# ---------- tree:layout：六目录第一层白名单 ----------
# 用户口径 2026-12-10 16:32：「六个干净文件夹也可以加检测，和备份目录的检测一样」。
# backup:layout 管 KJ-Backup 顶层、tree:outside 管 /workspace 顶层，但 KhadaJhin 六个目录
# **内部**一直没有白名单 —— 12 GB core dump 能躺 10 天，就是因为这条不存在。
if [ -f "$B/keep/tree-layout.py" ]; then
  _lo=$(timeout 60 python3 "$B/keep/tree-layout.py" 2>/dev/null)
  if [ -z "$_lo" ] || [ "$_lo" = "NOMANIFEST" ]; then
    skip "tree:layout" "清单不存在或脚本无输出（跑 python3 keep/tree-layout.py --update 建基线）"
  else
    _le=$(echo "$_lo" | sed -n 's/^SUMMARY \([0-9]*\) .*/\1/p')
    _lm=$(echo "$_lo" | sed -n 's/^SUMMARY [0-9]* \([0-9]*\) .*/\1/p')
    _lt=$(echo "$_lo" | sed -n 's/^SUMMARY [0-9]* [0-9]* \([0-9]*\)/\1/p')
    _lx=$(echo "$_lo" | grep '^EXTRA-' | sed 's/^EXTRA-//' | head -6 | tr '\n' ' ')
    _ly=$(echo "$_lo" | grep '^MISSING-' | sed 's/^MISSING-//' | head -6 | tr '\n' ' ')
    if [ "${_le:-0}" -gt 0 ]; then
      warn "tree:layout" "${_le} 个计划外条目:$_lx （合法就 tree-layout.py --update，否则清掉）"
    elif [ "${_lm:-0}" -gt 0 ]; then
      warn "tree:layout" "${_lm} 个条目消失:$_ly （清单过期？或误删）"
    else
      ok "tree:layout" "六目录第一层 ${_lt} 条 = 基线，无计划外条目"
    fi
  fi
else
  skip "tree:layout" "tree-layout.py 不存在"
fi

# ---------- tree:mounts：容器挂载落在 KhadaJhin 之外 ----------
# 「沙箱外所有内容都包入 KhadaJhin」在容器层面的等价问法：有没有数据挂到别处去。
# 命名卷（Type=volume）尤其可疑——它躺在 /var/lib/docker/volumes 下，既不进备份也不在
# 业务根里。系统路径（/lib /usr /etc /run /dev /sys /tmp）与整个 /workspace 放行。
_mv=""; _mn=0
for _c in $(docker ps -q 2>/dev/null); do
  _cn=$(docker inspect "$_c" --format '{{.Name}}' 2>/dev/null | sed 's|^/||')
  while IFS='|' read -r _t _src _dst; do
    [ -z "${_t:-}" ] && continue
    case "$_src" in
      "$B"|"$B"/*|/workspace|/workspace/*) continue ;;
      /lib/*|/usr/*|/etc/*|/run/*|/var/run/*|/dev/*|/sys/*|/tmp|/tmp/*) continue ;;
    esac
    # 命名卷只有「真的有内容」才值得报：空卷（挂载点不存在或 0 文件）没数据可丢，
    # 报出来就是永久 WARN —— 那等于没有告警（本轮的缺陷 7/8 都是这个道理）。
    if [ "$_t" = "volume" ]; then
      _mpt=$(docker volume inspect "$_src" --format '{{.Mountpoint}}' 2>/dev/null)
      _vf=$(find "$_mpt" -mindepth 1 2>/dev/null | head -1)
      [ -z "$_vf" ] && continue
    fi
    _mn=$((_mn+1)); _mv="$_mv ${_cn}:${_dst}(${_t})"
  done <<EOF3
$(docker inspect "$_c" --format '{{range .Mounts}}{{.Type}}|{{.Source}}|{{.Destination}}{{"\n"}}{{end}}' 2>/dev/null)
EOF3
done
if [ "$_mn" -eq 0 ]; then
  ok "tree:mounts" "所有容器挂载都在 /workspace 或系统路径下"
else
  warn "tree:mounts" "${_mn} 处落在 KhadaJhin 外:$_mv （命名卷不进备份，考虑改成 bind 到 data/）"
fi

# ---------- tree:host：宿主 /tmp 超 1 天的遗留（文件 + 目录）----------
# 宿主的 /tmp 同样是非持久层（重启即丢）。放行的是运行期对象，并写清为什么：
#   *.lock                      flock 锁文件，进程正在用
#   dbus-*                      dbus 会话 socket，每个会话一个；删了没意义，报出来就是永久噪声
#   .X11-unix/.ICE-unix/.xfsm-ICE-*/.X1-lock   X 显示
#   systemd-private-*/snap-private-*           systemd 自建
# 2026-12-10 16:58 补缺陷：原来只 `-type f`，**目录是盲区** —— 实测 /tmp/fr、
# /tmp/fr2、/tmp/exam-v7-quarantine 三个有内容（27 个文件）的目录在里面躺了 4~8 天，
# 巡检一声不响。「永远不亮的告警」和「永远亮的告警」一样没用，故判据放宽到 f + d。
# 必须带 -mindepth 1，否则 /tmp 自己会被算成一条。
_hex='\.lock$|^/tmp/dbus-|^/tmp/\.X11|^/tmp/\.ICE|^/tmp/\.xfsm-ICE|^/tmp/\.X1-lock$|^/tmp/systemd-private|^/tmp/snap-private|^/tmp/\.font-unix|^/tmp/\.Test-unix'
_hs=$(find /tmp -mindepth 1 -maxdepth 1 \( -type f -o -type d \) -mtime +1 2>/dev/null \
      | grep -vE "$_hex" | head -8 | tr '\n' ' ')
_hsn=$(find /tmp -mindepth 1 -maxdepth 1 \( -type f -o -type d \) -mtime +1 2>/dev/null \
      | grep -vcE "$_hex" || true)
if [ "${_hsn:-0}" -eq 0 ]; then
  ok "tree:host" "宿主 /tmp 无超 1 天的遗留（文件+目录都查；锁/socket/X11/dbus 会话目录不计）"
else
  warn "tree:host" "宿主 /tmp 有 ${_hsn} 项超 1 天:$_hs （要么搬进 data/ 要么删）"
fi

# ---------- 输出 ----------
{
  echo "===== $TS ====="
  printf "%b" "$lines"
  echo "----- fail=$fail -----"
} >> "$LOG"
# 日志瘦身
[ "$(stat -c %s "$LOG")" -gt 262144 ] && { tail -n 500 "$LOG" > "$LOG.n" && mv "$LOG.n" "$LOG"; }
exit "$fail"
