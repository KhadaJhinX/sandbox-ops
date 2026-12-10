#!/bin/bash
# 沙箱内存安全线 / OOM 护栏（2026-11-16 建立）
#
# 背景（2026-12-10 校正）：旧版这段写「没有 cgroup 内存硬限」，与下文 2026-11-19 定稿
# 冲突——devtop/dsh 都有硬限（memory.max=4096M/6144M），下文为准。原文保留作历史：
# 旧记录：本沙箱当时**没有** cgroup 内存硬限（memory.max=max，宿主
# 123G 共享池）；早期文档写的 4GiB 硬限已不成立。无论有无硬限，内核 OOM killer 都可能
# 按 oom_score 随机挑进程杀 —— 挑中 sshd / cloudflared / cpolar 就是「远程连接直接断」。
# 所以「把断线就回不来的进程压到最低优先级」必须无条件执行；「按百分比分级回收」只在
# 有硬限时才有意义（无限制时跳过，避免拿宿主共享池的口径误杀）。
#
# 两个关键设计：
#   1) 占用量用 anon+shmem，不用 memory.current。
#      memory.current 含 page cache 和 slab（本机实测：current 2.4G，其中
#      anon 只有 290M、file cache 1.2G、slab 775M），拿它算百分比会把「缓存多」
#      误判成「快爆了」，然后去杀进程 —— 反而制造故障。缓存是可回收的，不算数。
#   2) 分级动手：WARN 只收 Chromium（泄漏最多的东西），EMERG 才动构建类 node，
#      永不主动杀 DSH 主进程 / 隧道 / sshd。
set -u
C=/sys/fs/cgroup
B=/workspace/KhadaJhin
LOG=$B/keep/logs/mem-guard.log
STATE=$B/keep/.mem-guard.state
WARN=75          # 旧 cgroup 模式遗留，当前逻辑不读（保留是为了 grep 兼容），真正生效的是下面的 B_*
EMERG=88         # 同上
# 2026-11-18 新增「预算模式」（当时前提：本机 cgroup 无硬限 memory.max=max，故原逻辑整段跳过
#   分级回收，等于只会降权永不回收 —— 那次 8G 压测把宿主机冻死 20 分钟，就是没有任何回收闸）。
# 2026-11-19 旧口径（已被 11-20 取代，勿再启用）：预算 4096M。当时的前提是「本机 cgroup
#   无硬限（memory.max=max）」，8G 压测把宿主机冻死过 20 分钟，所以按真实口径 3.8-4G 设闸。
# 2026-11-20 纠偏（依据 11-10 mnemon 记忆 + 11-16 迁移总验收报告，两处均记载配额为 4 核 8 GiB）：
#   docker run --privileged --pid=host -v /sys/fs/cgroup:/hcg:ro alpine cat /hcg/memory.max
#   = 8589934592（8 GiB）；同处 cpu.max = 400000 100000（4 核）。
#   故本机一直是**有硬限**的，11-18/11-19 两条注释「memory.max=max」与前述记载相矛盾，以此处为准。
#   有硬限之后超用只会 OOM kill 容器，不会再冻死宿主机，旧 4G 闸失去依据；
#   而 4096 会让常态占用长期停在 85-102%，WARN/EMERG 反复误触发（11-20 实测 pct=102 emergency）。
#   故预算改 7168 = 池 87.5%（留 1G 给内核不可回收部分）：WARN 86% = 6164M、EMERG 93% = 6667M。
#   为何不是 6144：实测本会话高峰时全池 anon+shmem 已达 5413M（dsh 单容器 4486M），
#   6144 会让常态占用停在 88% 反复 WARN，而可回收对象（Chromium/构建）当轮为 0，WARN 不产生动作、纯噪声。
#   保护仍落在容器 OOM kill 之前。可用 BUDGET_MB 环境变量临时覆盖。
BUDGET_MB=${BUDGET_MB:-7168}
B_WARN=${B_WARN:-86}
B_EMERG=${B_EMERG:-93}
mkdir -p "$B/keep/logs"

# 2026-11-18 13:20 修正口径（关键）：
#   本脚本由 cron 运行，实际落在 workbuddy-devtop 容器内，/sys/fs/cgroup 是**容器私有视图**，
#   只能看到 devtop 自己的 memory.max / memory.stat —— 看不到 dsh、mysql 等其它容器。
#   早前用 memory.max 判断「宿主有没有硬限」在容器内是无效的（devtop 一加限制就误判为有硬限，
#   然后拿 devtop 自己的 2G 当分母，百分比彻底失真）。所以改为：
#     · 全局占用 = docker stats 全部容器 MemUsage 之和 + 本容器自身 anon+shmem
#     · 分母固定用预算 BUDGET_MB（4096M = 真实 anon+shmem 口径下的冻机点，见上方 2026-11-19 定稿）
#   cgroup 硬限只用来给「本容器」兜底参考，不再决定分支。
MAX=$(cat "$C/memory.max" 2>/dev/null || echo max)
SELF_MAX_MB=0
case "$MAX" in ''|max) SELF_MAX_MB=0 ;; *) SELF_MAX_MB=$((MAX/1048576)) ;; esac
HAVE_LIMIT=0
# 2026-11-17：无硬限时不再整体 exit —— 「关键进程降权」与「孤儿 Chromium 清理」跟限值
# 无关，必须照常执行（否则宿主级 OOM 时 sshd/cloudflared 仍可能被随机杀掉导致失联）。
HAVE_LIMIT=1
case "$MAX" in ''|max) HAVE_LIMIT=0; MAX=0 ;; esac

stat_of() { awk -v k="$1" '$1==k{print $2; found=1} END{if(!found) print 0}' "$C/memory.stat" 2>/dev/null; }
ANON=$(stat_of anon); SHMEM=$(stat_of shmem)
ANON=${ANON:-0}; SHMEM=${SHMEM:-0}
USED=$((ANON + SHMEM))
CUR=$(cat "$C/memory.current" 2>/dev/null || echo 0)
# ---------- 全局总量：真实 anon+shmem（排除 page cache / slab）----------
# 2026-11-18 14:50 修正（重要）：上一版用 docker stats 的 MemUsage 求和，但那个数字
# **含 page cache**。实测对比：docker stats 求和 5164M，而容器真实 anon+shmem 只有 2359M；
# dsh 容器报 1.86G，但它的 Node 堆只用了 4MB——剩下全是可回收的缓存。
# 拿含缓存的数字算百分比，会把“缓存多”误判成“快爆了”然后去杀进程——反而制造故障。
# 这正是本脚本头部第 1) 条原本就写明的坑，上一版重新踩了一次。
# 现在改为逐容器读它自己 cgroup 的 memory.stat；读不到时才回退到 docker stats（偏保守）。
CS=0
CS_FALLBACK=0
for _n in $(docker ps --format '{{.Names}}' 2>/dev/null); do
  _v=$(docker exec "$_n" sh -c 'awk "\$1==\"anon\"||\$1==\"shmem\"{s+=\$2}END{printf \"%d\", s/1048576}" /sys/fs/cgroup/memory.stat 2>/dev/null' 2>/dev/null)
  if [ -z "$_v" ]; then
    # 回退：该容器没有 sh 或读不到 cgroup，用 docker stats 的值代替（会偏高，属安全侧）
    _u=$(docker stats --no-stream --format '{{.MemUsage}}' "$_n" 2>/dev/null | sed 's|/.*||')
    _v=$(printf '%s' "$_u" | awk '/GiB/{gsub(/GiB/,"");printf "%d",$1*1024;exit} /MiB/{gsub(/MiB/,"");printf "%d",$1;exit} {print 0}')
    CS_FALLBACK=$((CS_FALLBACK + 1))
  fi
  CS=$(( CS + ${_v:-0} ))
done
CS=${CS:-0}

SELF_MB=$(( USED / 1048576 ))
# 2026-11-18 13:25 修正重复计入：本脚本跑在 workbuddy-devtop 容器内，
#   SELF_MB（本容器 anon+shmem）已包含在 docker stats 的 devtop 一行里；
#   再与 CS 相加会多算约 750M。故以容器汇总 CS 为唯一基准，
#   SELF_MB 仅作诊断信息写入 state，不参与阈值计算。
#   仅当 docker 不可用（CS=0）时才退化为用 SELF_MB 兜底。
if [ "$CS" -gt 0 ]; then TOTAL_MB=$CS; else TOTAL_MB=$SELF_MB; fi
PCT=$(( TOTAL_MB * 100 / BUDGET_MB ))

say() { echo "$(date '+%F %T') $*" >>"$LOG"; }

# ---------- 1. 关键进程 oom_score_adj 分层（2026-12-09 重构）----------
# 取值 -1000..1000，越小越不容易被杀。用户明确要求「三层分值互不相同」且
#   ① 隧道最后杀（甚至不杀）② DSH 第二杀 ③ 桌面最先杀。
# 每轮重写：进程重启后 oom_score_adj 会回到 0，只能靠 cron 反复压回去。
#
# 2026-12-09 修的两个真缺陷（此前一直是坏的）：
#   a) 旧代码只保护 sshd 守护进程，**漏了 sshd-session**。实测 2222 端口的反向隧道
#      （cpolar → 127.0.0.1:2222）是由 sshd-session 子进程承载的，而它的默认 adj 是
#      +1000（最容易被杀）。也就是说「隧道最后死」这条一直是反的。
#   b) 旧代码在 devtop 内用 pgrep 找 dsh/lib/bin.js 和 tailscaled，但 devtop 是独立
#      PID namespace（PidMode 为空），**根本看不到**。实测 dsh 主进程 adj 至今仍是
#      +1000、tailscaled 也是 +1000，-500 一行从未生效过。改为 docker exec 跨容器写。
#
# 分层（四档，数值互不相同、间隙足够大，OOM killer 按 adj 递减挑人）：
#   -950  隧道层：sshd/sshd-session/cpolar/frpc/cloudflared/tailscaled
#         被杀 = 外部彻底失联且无法自愈，必须最后。留 -50 余量不用 -1000，
#         是为了「宿主真到绝境时仍可被内核强杀」，避免不可杀的僵局。
#   -300  DSH 层：被杀丢当前会话但隧道还在，连上去重启即可，故排第二。
#   -700  底座层：s6/dockerd/nginx/cron/dbus，杀它们等于把容器拆了，仅次于隧道。
#   +600  桌面层：Xvfb/selkies/xfwm4/xfdesktop。用户「桌面不常用最先杀」。
#         安全性已实测：svc-xorg 与 svc-selkies 都是 s6 的 longrun，被 kill 后
#         自动重启（实测 kill 后 2s 内恢复），所以先杀它不会留下不可恢复状态。
#           +600 而非 +1000：留出比「普通进程(0)」更高的优先级，但别顶满，
#           免得内核在极端情况下只盯桌面反复杀、陷入 kill-restart 抖动。

# --- 1a. 隧道层（最后杀）---
for name in sshd cpolar frpc cloudflared tailscaled tailscale; do
  for pid in $(pgrep -x "$name" 2>/dev/null); do
    echo -950 >"/proc/$pid/oom_score_adj" 2>/dev/null
  done
done
# sshd-session 是 2222 反向隧道的真正承载者（cpolar → 127.0.0.1:2222 由它 listen），
# 必须和最外层守护进程同档。不能简单 `pgrep -f sshd-session`：mem-guard 自身被
# cron/docker exec 调起时，命令行里就含这个字面量，会把自己也设成 -950。
# 改用 `pgrep -x sshd-session`（按 comm 精确匹配，comm 是内核截断的 15 字符名，
# 不参与这条命令行匹配），再按 comm 前缀兜住内核可能给的变体。
for pid in $(pgrep -x sshd-session 2>/dev/null) $(pgrep -f '^sshd-session: ' 2>/dev/null); do
  [ "$pid" = "$$" ] && continue
  echo -950 >"/proc/$pid/oom_score_adj" 2>/dev/null
done
# tailscale 跑在独立容器 tailscale-host 里（PID 1 就是 tailscaled），
# devtop 的 pgrep 看不见它，只能进容器写。写失败不报错（该容器可能没起）。
# 套 timeout：docker 守护进程偶发卡住时不能把 mem-guard 一起拖死。
for _tp in $(timeout 5 docker exec tailscale-host sh -c 'pgrep -x tailscaled 2>/dev/null' 2>/dev/null); do
  timeout 5 docker exec tailscale-host sh -c "echo -950 >/proc/$_tp/oom_score_adj" 2>/dev/null
done

# --- 1b. 底座层（仅次隧道）---
for name in s6-svscan s6-supervise ssh cron crond mihomo dockerd containerd nginx dbus-daemon; do
  for pid in $(pgrep -x "$name" 2>/dev/null); do
    echo -700 >"/proc/$pid/oom_score_adj" 2>/dev/null
  done
done

# --- 1c. 桌面层（最先杀）---
# 必须先于 -900 的老循环执行，且这几个名字已从任何「保护」列表里移除。
for name in Xvfb selkies xfwm4 xfdesktop xfsettingsd xsettingsd picom; do
  for pid in $(pgrep -x "$name" 2>/dev/null); do
    echo 600 >"/proc/$pid/oom_score_adj" 2>/dev/null
  done
done

# --- 1d. DSH 层（第二杀）---
# dsh 在独立容器，devtop 内 pgrep 到的是自己的命令行（旧代码的老 bug），
# 必须 docker exec 进去按锚定正则找，才不会误伤 sh -c 这类临时进程。
for _dp in $(timeout 5 docker exec dsh sh -c "pgrep -f '^/usr/local/bin/node .*bin\.js' 2>/dev/null" 2>/dev/null); do
  timeout 5 docker exec dsh sh -c "echo -300 >/proc/$_dp/oom_score_adj" 2>/dev/null
done
# dsh 容器的 supervise.sh（PID 1 及其 64 号子进程）负责拉起 dsh，杀掉它 dsh 就没人管了。
# 同样不能宽匹配 "dsh-keep/supervise.sh"：docker exec 的 sh -c 命令行含这串字面量，
# 会被自己匹配到并把临时 shell 设成 -700。改为按 argv[0] 锚定 + 排除 sh/bash。
for _dp in $(timeout 5 docker exec dsh sh -c 'pgrep -f "^/bin/bash /opt/dsh-keep/supervise\.sh$" 2>/dev/null' 2>/dev/null); do
  timeout 5 docker exec dsh sh -c "echo -700 >/proc/$_dp/oom_score_adj" 2>/dev/null
done

# ---------- 1b. 孤儿 SysV 共享内存回收（2026-11-19 加）----------
# Xvfb -shmem 的帧缓冲是 SysV 共享段；`s6-svc -r` 重启后老段可能不被清掉，留下 nattch=0
# 的 500M 级孤儿（实测重启两次就漏 1.5G，把总占用直接顶到 116% 触发假 EMERG）。
# 坑：本容器没有 CAP_IPC_OWNER，root 反而删不掉（段的 owner 是 uid 1000），
#     必须 setpriv 降成属主再 ipcrm。判据只认 nattch=0 且 >16MB，绝不动有人挂着的段。
orph=$(ipcs -m 2>/dev/null | awk 'NR>3 && $6==0 && $5>16777216 {print $2" "$5}')
if [ -n "$orph" ]; then
  rn=0; rf=0
  for id in $(printf '%s\n' "$orph" | awk '{print $1}'); do
    if setpriv --reuid 1000 --regid 1000 --clear-groups ipcrm -m "$id" 2>/dev/null; then
      rn=$((rn + 1))
      rf=$((rf + $(printf '%s\n' "$orph" | awk -v i="$id" '$1==i{print int($2/1048576)}')))
    fi
  done
  [ "$rn" -gt 0 ] && say "shm-reap 回收孤儿 SysV 段 ${rn} 个 约 ${rf}M"
fi

# ---------- 2. 分级回收 ----------
# 候选：Chromium 全家（含 --type=renderer/gpu-process 子进程），按 RSS 从大到小
chrom_pids() {
  ps -eo pid,rss,comm 2>/dev/null \
    | awk '$3 ~ /^chrom/ {print $1" "$2}' | sort -k2 -nr | awk '{print $1}'
}
build_pids() {
  ps -eo pid,rss,args 2>/dev/null \
    | grep -E '(vite|webpack|esbuild|tsc |next build|pnpm|npm (run|install)|yarn) ' \
    | grep -v grep | grep -v 'dsh/lib/bin.js' \
    | sort -k2 -nr | awk '{print $1}'
}
reap() {  # $1=最多杀几个  $2=来源函数名；只杀自己点中的，不误伤列表里其他进程
  local n=$1 got=0 pid killed=""
  for pid in $("$2"); do
    [ "$got" -ge "$n" ] && break
    [ -d "/proc/$pid" ] || continue
    if kill -TERM "$pid" 2>/dev/null; then
      killed="$killed $pid"
      got=$((got + 1))
    fi
  done
  [ "$got" -gt 0 ] && sleep 3
  for pid in $killed; do
    [ -d "/proc/$pid" ] && kill -9 "$pid" 2>/dev/null
  done
  echo "$got"
}

# 常驻清理：只清「孤儿」Chromium —— 父进程已经退了（ppid<=1）且活了 10 分钟以上。
# 起因：曾观察到 16 个残留 headless Chromium 跑了 3.5 小时，把 CPU 基准测试都带偏。
# 判据刻意加 ppid，避免把用户正在用的浏览器会话一起杀掉。
for pid in $(chrom_pids); do
  et=$(ps -o etimes= -p "$pid" 2>/dev/null | tr -d ' ')
  pp=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
  [ -n "$et" ] || continue
  [ -n "$pp" ] || pp=0
  if [ "$pp" -le 1 ] && [ "$et" -gt 600 ]; then
    kill -TERM "$pid" 2>/dev/null && LEAK=$((LEAK + 1))
  fi
done
[ "${LEAK:-0}" -gt 0 ] && say "leak-reap 清理孤儿 Chromium ${LEAK} 个（ppid<=1 且 >10min）"

ACTION=none
# 统一按预算口径分级（不再区分有无 cgroup 硬限）
if [ "$TOTAL_MB" -gt 0 ]; then
  _W=$B_WARN; _E=$B_EMERG
  if [ "$PCT" -ge "$_E" ]; then
    n1=$(reap 8 chrom_pids)
    n2=$(reap 4 build_pids)
    ACTION="emergency chrom=${n1} build=${n2}"
    say "EMERG ${PCT}% total=${TOTAL_MB}M budget=${BUDGET_MB}M (anon=$((ANON/1048576))M shmem=$((SHMEM/1048576))M) $ACTION"
  elif [ "$PCT" -ge "$_W" ]; then
    n1=$(reap 4 chrom_pids)
    ACTION="warn chrom=${n1}"
    say "WARN ${PCT}% total=${TOTAL_MB}M budget=${BUDGET_MB}M (anon=$((ANON/1048576))M shmem=$((SHMEM/1048576))M) $ACTION"
  fi
fi


# ---------- 3. 容器限额自愈 ----------
# 2026-11-18 新增：docker update 设的限额只存在容器配置里，**容器重建就丢**。
#   dsh 有 dsh-up.sh 兜底，但 workbuddy-devtop / kj-* / romantic_maxwell 是平台镜像启的，
#   没有任何启动脚本会重新加回限制。一旦被重建就变回「无限制」，
#   下一次内存泄漏就能直接把宿主拖到冻机。所以每轮（2 分钟）比对一次。
#   只补「缺失或为 0」的项，不覆盖人工调高的值；值来源就是当前实测配置，确保可重复。
ensure_limits() {
  local changed=0 n mem swap nano pids
  # 名字|内存字节|内核数（NanoCpus）|进程数上限
  LIMITS_NAMED=" "
  while IFS='|' read -r n mem nano pids; do
    [ -n "$n" ] || continue
    LIMITS_NAMED="$LIMITS_NAMED$n "
    docker inspect "$n" >/dev/null 2>&1 || continue
    local curmem curnano curpids
    curmem=$(docker inspect "$n" --format '{{.HostConfig.Memory}}' 2>/dev/null || echo 0)
    curnano=$(docker inspect "$n" --format '{{.HostConfig.NanoCpus}}' 2>/dev/null || echo 0)
    curpids=$(docker inspect "$n" --format '{{.HostConfig.PidsLimit}}' 2>/dev/null || echo 0)
    [ "$curpids" = "<no value>" ] && curpids=0
    if [ "$curmem" = "0" ] || [ "$curnano" = "0" ] || [ "$curpids" = "0" ]; then
      if docker update --memory="$mem" --memory-swap="$mem" \
                      --cpus="$nano" --pids-limit="$pids" "$n" >/dev/null 2>&1; then
        changed=$((changed + 1))
        say "limit-heal 容器 $n 限额缺失已补齐 (内存 ${mem} 核 ${nano} pids ${pids})"
      fi
    fi
  done <<'LIMITS'
dsh|6g|3|4096
workbuddy-devtop|4g|2|4096
kj-mysql|1g|1|1024
kj-sentinel|256m|0.5|512
kj-weather|256m|0.5|256
token-hub|800m|1|256
token-hub-gate|128m|0.5|128
nav-hub|512m|1|512
nav-gate|128m|0.5|128
pay-hub|512m|1|512
study-hub|512m|1|512
blog-hub|512m|1|512
cloud-hub|512m|1|512
dsh-tls|128m|0.3|256
romantic_maxwell|1g|1|512
LIMITS
  [ "$changed" -gt 0 ] && say "limit-heal 本轮修复 ${changed} 个容器限额"
}

# ---------- 3b. 兜底：任何「无限额」容器一律补默认限额（2026-11-19 加）----------
# 起因：DSH 平台会自己用 docker run 起临时 MCP 容器（craft-anything-cli 等），
#   镜像 debian:bookworm-slim、Restart=no、**名字随机**（见过 romantic_maxwell、
#   eager_elion 两次不同名），上面那份固定名单永远追不上它。
#   这类容器实测只占 2M，但 HostConfig.Memory=0 / NanoCpus=0 意味着它可以无限膨胀，
#   一次泄漏就能把 4G 宿主拖死。所以不再按名字，按「是否缺限额」判定，统一补默认值。
# 默认值刻意小（256M/0.5 核/512 pids）：临时 MCP 壳进程用不到更多；
#   若将来某个容器确实需要更多，在固定名单里显式写它、并把它从本兜底里排除即可。
ensure_limits_auto() {
  local n mem nano changed=0
  for n in $(docker ps --format '{{.Names}}' 2>/dev/null); do
    # 固定名单里已覆盖的跳过（避免和上面的人工定值打架）
    case " $LIMITS_NAMED " in *" $n "*) continue ;; esac
    mem=$(docker inspect "$n" --format '{{.HostConfig.Memory}}' 2>/dev/null || echo 0)
    nano=$(docker inspect "$n" --format '{{.HostConfig.NanoCpus}}' 2>/dev/null || echo 0)
    [ "$mem" = "<no value>" ] && mem=0
    [ "$nano" = "<no value>" ] && nano=0
    if [ "$mem" = "0" ] || [ "$nano" = "0" ]; then
      if docker update --memory=256m --memory-swap=256m --cpus=0.5 --pids-limit=512 "$n" >/dev/null 2>&1; then
        changed=$((changed + 1))
        say "limit-heal-auto 容器 $n 无限额，已补默认 256m/0.5核/512pids"
      else
        say "limit-heal-auto 容器 $n 补限额失败（权限或容器状态）"
      fi
    fi
  done
  [ "$changed" -gt 0 ] && say "limit-heal-auto 本轮兜底修复 ${changed} 个"
}

# 每 5 轮（约 10 分钟）才扫一次，避免 docker update 高频调用本身拉高 CPU
SKIPF=$B/keep/.mem-guard.skiplim
cnt=$(cat "$SKIPF" 2>/dev/null || echo 0)
cnt=$(( ${cnt:-0} + 1 ))
if [ "$cnt" -ge 5 ]; then cnt=0; ensure_limits; ensure_limits_auto; fi
echo "$cnt" >"$SKIPF" 2>/dev/null

# ---------- 3. 状态落盘（只在变化时写，供 healthcheck 读） ----------
MAXH="unlimited"; [ "$SELF_MAX_MB" -gt 0 ] && MAXH="${SELF_MAX_MB}M"
line="pct=${PCT} anon=$((ANON/1048576))M shmem=$((SHMEM/1048576))M cur=$((CUR/1048576))M self_max=${MAXH} containers=${CS}M self=${SELF_MB}M total=${TOTAL_MB}M budget=${BUDGET_MB}M action=${ACTION} ts=$(date +%s)"
if [ "$(cat "$STATE" 2>/dev/null)" != "$line" ]; then
  printf '%s\n' "$line" >"$STATE"
fi
exit 0
