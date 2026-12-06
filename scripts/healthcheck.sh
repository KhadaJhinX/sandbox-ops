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
B=${KJ_ROOT:-/workspace/KhadaJhin}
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
CONTAINERS="dsh dsh-tls nav-hub nav-gate blog-hub pay-hub cloud-hub study-hub token-hub token-hub-gate wechat kj-mysql workbuddy-devtop kj-weather kj-sentinel"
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
            "<YOUR_DOMAIN> 200" "<YOUR_DOMAIN> 401"; do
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
# ---------- 6e. 「六目录包住全部状态」的一致性前提（2026-11-20 新增） ----------
# 备份只打 KhadaJhin 六目录；桌面容器 workbuddy-devtop 的工程（compose / .env / cont-init /
# crontabs）在 /workspace/workbuddy-devtop，靠 apps/devtop-deploy 里的一份副本进包。
# 两者一旦漂移，换新机还原出来的环境就和当前不一样 —— 而且这种漂移**不会报任何错**。
# 这里只比对 4 个决定「能不能起来、起来后跑什么」的关键文件，不比对运行时缓存。
LIVE=/workspace/workbuddy-devtop; DEP=$B/apps/devtop-deploy
if [ -d "$LIVE" ] && [ -d "$DEP" ]; then
  dm=0; dmiss=""
  for f in docker-compose.yml .env config/cont-init/devtop-init-fix.sh config/crontabs/root; do
    if [ -f "$LIVE/$f" ] && [ -f "$DEP/$f" ]; then
      cmp -s "$LIVE/$f" "$DEP/$f" || { dm=$((dm+1)); dmiss="$dmiss $f"; }
    else
      dm=$((dm+1)); dmiss="$dmiss $f(缺)"
    fi
  done
  [ "$dm" = 0 ] && ok "deploy:mirror" "4 份关键文件 == apps/devtop-deploy" \
                || warn "deploy:mirror" "与备份副本不一致:$dmiss（同步到 apps/devtop-deploy 才会进包）"
else
  warn "deploy:mirror" "live 或备份副本缺失（$LIVE / $DEP）"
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
#   secret-scan.log    每日 06:00 —— 记忆库明文凭据扫描
# 事件式日志（sentinel/host-watchdog/log-trim/frpc-up/cpolar-ssh-up）只在有动作时才写，
# 拿它们做心跳必然误报 stale，故意不列。
for pair in "keep/logs/dsh-memory-merge.log 35" "keep/logs/biz.log 50" "keep/.memory-sync-state.json 35" \
            "keep/.keepalive.beat 30" "keep/.hb-dsh-docs-sync 35" "keep/.mem-guard.state 10" \
            "keep/logs/cf-watch.log 100" "keep/logs/manifest-check.log 1560" "keep/logs/secret-scan.log 1560"; do
  rel=${pair% *}; lim=${pair##* }; f="$B/$rel"; n=$(basename "$f")
  if [ ! -f "$f" ]; then bad "cron:$n" "missing"; continue; fi
  if age=$(ll_age "$f"); then
    [ "$age" -lt "$lim" ] && ok "cron:$n" "${age}min" || bad "cron:$n" "${age}min stale"
  else
    age=$(( ( $(date +%s) - $(stat -c %Y "$f") ) / 60 ))
    [ "$age" -lt "$lim" ] && ok "cron:$n" "${age}min(mtime)" || bad "cron:$n" "${age}min stale(mtime)"
  fi
done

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
# Windows 端反向隧道：<YOUR_HOME>/sb_tunnel.cmd 里 ssh -R 2222:127.0.0.1:22，
# 在沙箱侧表现为 127.0.0.1:2222 监听。Windows 关机属正常态 → 只 WARN 不 FAIL。
if (ss -ltn 2>/dev/null || netstat -ltn 2>/dev/null) | grep -q '127.0.0.1:2222'; then
  ok "tunnel:win-2222" "监听中"
else
  warn "tunnel:win-2222" "未监听（Windows 端 sb_tunnel.cmd 没跑或 PC 关着）"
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

# ---------- 输出 ----------
{
  echo "===== $TS ====="
  printf "%b" "$lines"
  echo "----- fail=$fail -----"
} >> "$LOG"
# 日志瘦身
[ "$(stat -c %s "$LOG")" -gt 262144 ] && { tail -n 500 "$LOG" > "$LOG.n" && mv "$LOG.n" "$LOG"; }
exit "$fail"
