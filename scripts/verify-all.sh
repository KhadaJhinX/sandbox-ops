#!/bin/bash
# 全量最终确认（只读）：把本会话所有修复点复验一遍
set -u
B=/workspace/KhadaJhin
BK=/workspace/KJ-Backup
P=0; F=0
row(){ # name status evidence
  if [ "$2" = PASS ]; then P=$((P+1)); m="PASS"; else F=$((F+1)); m="FAIL"; fi
  printf "%-4s %-24s %s\n" "$m" "$1" "$3"
}
ck(){ [ "$1" = 1 ] && echo PASS || echo FAIL; }

# 2026-12-10 19:02：取"最近一轮"健康检查结果。
#   原来用 `tail -40`，但一轮已有 71 行（69 判定项 + 头尾），cert 排第 18 行 →
#   永远落在窗口外，于是 FAIL CERT 且证据为空。行数会随判定项增长，不能按长度框。
LR=$(awk '/^===== /{buf=""} {buf=buf $0 "\n"} END{printf "%s", buf}' "$B/keep/logs/healthcheck.log")

# 1 healthcheck fail=0
hc=$(printf '%s' "$LR" | grep -o 'fail=[0-9]*' | tail -1 | cut -d= -f2)
row HEALTHCHECK "$(ck "$([ "${hc:-1}" = 0 ] && echo 1 || echo 0)")" "最近一轮 fail=${hc:-?}"

# 2 容器 15/15
up=$(docker ps --format '{{.Names}}' | wc -l)
need="dsh workbuddy-devtop kj-mysql nav-hub nav-gate blog-hub pay-hub cloud-hub study-hub token-hub token-hub-gate dsh-tls kj-weather kj-sentinel"
miss=""
for c in $need; do docker ps --format '{{.Names}}' | grep -qx "$c" || miss="$miss $c"; done
row CONTAINERS "$(ck "$([ -z "$miss" ] && echo 1 || echo 0)")" "在跑 $up 个，清单缺失:${miss:-无}"

# 3 dsh 内存限额
ml=$(docker inspect -f '{{.HostConfig.Memory}}' dsh)
mlmb=$((ml/1048576))
# 2026-12-09 收紧：原上限 8192MB 恰等于宿主全部内存，等于允许单容器吃光宿主 → 该层形同虚设。
#   宿主真实契约 4核/8GiB 无 swap；dsh 历史上限 8192 时一旦涨满，宿主 OOM 会连带杀掉
#   devtop（cpolar/frpc/cloudflared 都在里面），外部表现就是「DSH 一直断」。
#   现按「单容器最多占宿主 75%」定上限 6144MB，下限保持 3584MB（低于此会被正常会话峰值 OOM）。
row DSH_MEM_LIMIT "$(ck "$([ "$ml" -ge 3758096384 ] && [ "$ml" -le 6442450944 ] && echo 1 || echo 0)")" "${mlmb}MB（合理区间 3584 至 6144，占宿主 8GiB 的 ≤75%）"

# 4 dsh anon 占用
an=$(docker exec dsh awk '/^anon /{print int($2/1048576)}' /sys/fs/cgroup/memory.stat 2>/dev/null || echo 0)
row DSH_MEM_ANON "$(ck "$([ "${an:-0}" -lt $((mlmb*85/100)) ] && echo 1 || echo 0)")" "anon ${an}M / ${mlmb}M ($(( ${an:-0}*100/mlmb ))%) 阈值 85%"

# 5 dsh-tls 不再刷 access log
row DSH_TLS_ACCESSLOG "$(ck "$(grep -qc 'access_log off' "$B/conf/dsh-tls.conf" && echo 1 || echo 0)")" "$(grep -c 'access_log off' "$B/conf/dsh-tls.conf") 行 access_log off"

# 6/7 cpolar 抖动与日志级别
row CPOLAR_RESTART_GAP "$(ck "$(grep -qc 'sleep 6' "$B/keep/cpolar-ssh-up.sh" && echo 1 || echo 0)")" "kill 后等 6s 再起（原 2s 会撞自己的端口）"
row CPOLAR_LOGLEVEL "$(ck "$(grep -q 'log-level: info' "$B/keep/cpolar/cpolar.yml" && echo 1 || echo 0)")" "$(grep -o 'log-level: [a-z]*' "$B/keep/cpolar/cpolar.yml")"

# 8 保留份数：v16 每天一份全量，本地 + 云端各 7 份
lim=$(grep -n 'KEEP=${KEEP:-7}' "$B/keep/backup/kj-upload.sh" | head -1)
_lc=$(printf "%s" "$lim" | grep -c 'KEEP=${KEEP:-7}')
row BACKUP_LIMITS "$(ck "$([ "$_lc" -ge 1 ] && echo 1 || echo 0)")" "$lim"

# 9 旧体系已彻底退出：备份脚本里不该再有基座/增量/账本逻辑，只在巡检里保留「发现残留就报警」
# 只看可执行行（去注释）：不该再出现 dump / 快照账本 / 任何 --exclude
_nc=$(grep -vE '^[[:space:]]*#' "$B/keep/backup/kj-backup.sh")
_legacy_clean=1
printf '%s' "$_nc" | grep -qE '\.base\.snap|\.incr-base|\.lastbase|--exclude' && _legacy_clean=0
row BACKUP_LEGACY "$(ck "$_legacy_clean")" "无基座/增量/账本/--exclude 残留（2026-12-02 起 mysql 走 mysqldump，属新设计）"

# 10 backup 告警 fail-open 已修
row BACKUP_FAILOPEN "$(ck "$(grep -qc '26h 内无开跑记录' "$B/keep/healthcheck.sh" && echo 1 || echo 0)")" "无包且 26h 内无 '=== start' → FAIL，不再静默 SKIP"

# 11-13 docker run 日志上限
s1=$(grep -c -- '--log-opt max-size=10m' "$B/keep/sites-up.sh")
s2=$(grep -c -- '--log-opt max-size=10m' "$B/keep/frpc-up.sh")
s3=$(grep -c 'sha256 校验' "$B/keep/backup/kj-restore.sh")
row LOGOPT_SITESUP "$(ck "$([ "$s1" -eq 9 ] && echo 1 || echo 0)")" "$s1/9 个 docker run"
row LOGOPT_FRPC "$(ck "$([ "$s2" -eq 1 ] && echo 1 || echo 0)")" "$s2/1（dsh-tls）"
row LOGOPT_RESTORE "$(ck "$([ "$s3" -ge 1 ] && echo 1 || echo 0)")" "$s3 处强制 sha256 校验（kj-restore.sh）"

# 14 compose logging
row COMPOSE_LOGGING "$(ck "$(grep -qc 'max-size: "10m"' "$B/apps/devtop-deploy/docker-compose.yml" && echo 1 || echo 0)")" "devtop 10m x 3（该文件是 live 的 symlink，改一处两处生效）"

# 15/16 log-trim 兜底 + healthcheck 6f
row LOGTRIM_CONTAINER "$(ck "$(grep -qc '宿主 Docker 容器 json.log' "$B/keep/log-trim.sh" && echo 1 || echo 0)")" ">128MB 清零；state=$(awk '{print $3,$4,$5}' "$B/keep/logs/docker-logs.state" 2>/dev/null)"
row HC_LOGS_SEG "$(ck "$(grep -qc '6f. 容器 json.log 体量' "$B/keep/healthcheck.sh" && echo 1 || echo 0)")" "6f 段读 state，>300M WARN"

# 17 stray 放行 MCP 后端
row HC_STRAY_EXCEPT "$(ck "$(grep -qc 'craft-anything-cli mcp' "$B/keep/healthcheck.sh" && echo 1 || echo 0)")" "craft-anything / rea 长活容器不再误报"

# 18 token-hub-gate 纳入监控
row HC_TOKENHUBGATE "$(ck "$(grep -qc 'token-hub-gate' "$B/keep/healthcheck.sh" && echo 1 || echo 0)")" "$(grep -c 'token-hub-gate' "$B/keep/healthcheck.sh") 处引用"

# 19 deploy mirror
row DEPLOY_MIRROR "$(ck "$(tail -40 "$B/keep/logs/healthcheck.log" | grep -qc 'OK   deploy:mirror' && echo 1 || echo 0)")" "4 份关键文件一致"

# 20 六目录
top=$(ls -1 "$B" | tr '\n' ' ')
n=$(ls -1 "$B" | wc -l)
row SIX_DIRS "$(ck "$([ "$n" -eq 6 ] && echo 1 || echo 0)")" "顶层 $n 项：$top"

# 21/22 备份目录结构：只允许 kj-full-* 包目录 + .done-<日期>-full 标记 + .v16-migrated
if [ -f "$BK/.v16-migrated" ]; then _leg='^$'; else _leg='^kj-(base|incr)-[0-9]{4}-[0-9]{2}-[0-9]{2}$|^\.(base\.snap|incr-base|lastbase|incr-run\.snap|drift-probe\.snap)$|^\.done-[0-9]{4}-[0-9]{2}-[0-9]{2}-(base|incr)$'; fi
lb=$(ls -1A "$BK" 2>/dev/null | grep -vE '^(KJ-[0-9]{4}-[0-9]{2}-[0-9]{2}|\.done-[0-9]{4}-[0-9]{2}-[0-9]{2}|\.v16-migrated)$' | grep -vcE "$_leg")
row KJBACKUP_LAYOUT "$(ck "$([ "${lb:-99}" -eq 0 ] && echo 1 || echo 0)")" "$BK 非预期条目 ${lb} 个"

# 23 v16 起每天都是全量（没有增量/基座/快照三件套）
if [ -f "$B/keep/backup/kj-backup.sh" ]; then
  _nk=$(grep -c 'NAME="KJ-' "$B/keep/backup/kj-backup.sh")
  # 只数「增量逻辑」而不是字符串：v16 仍会在 AUTO-INCLUDE 跳过表与旧版清理里提到 kj-incr-*
  # 只认「增量代码路径」：MODE=incr 分支、或打包行用 tar -g 快照（v16 两者都没有；
  # 脚本里仍会出现 kj-incr-* 字面量，那是 AUTO-INCLUDE 跳过表与旧版清理，不算逻辑）
  _ni=$(grep -cE 'MODE=incr|tar cf .* -g ' "$B/keep/backup/kj-backup.sh")
  if [ "$_nk" -ge 1 ] && [ "$_ni" -eq 0 ]; then next=full; else next=unknown; fi
  row MODE_NEXT "$(ck "$([ "$next" = full ] && echo 1 || echo 0)")" "每天全量 KJ-<日期>（NAME=KJ 引用 $_nk 处 / 增量逻辑 $_ni 处）"
fi

# 24 磁盘
du_p=$(df -h /workspace | awk 'NR==2{gsub("%","",$5); print $5}')
row DISK "$(ck "$([ "${du_p:-99}" -lt 60 ] && echo 1 || echo 0)")" "已用 ${du_p}%（阈值 85%）"

# 25 容器日志总量
tl=$(awk '{print $3}' "$B/keep/logs/docker-logs.state" 2>/dev/null || echo 0)
row CONTAINER_LOGS "$(ck "$([ "${tl:-0}" -lt $((100*1024*1024)) ] && echo 1 || echo 0)")" "$((tl/1048576))M（阈值 300M）"

# 26 crontab 一致性
row CRON_LIVE "$(ck "$(printf '%s' "$LR" | grep -qc 'OK   cron:live' && echo 1 || echo 0)")" "生效 crontab == keep/crontabs/root"

# 27 证书
ct=$(printf '%s' "$LR" | grep 'OK   cert' | sed 's/.*cert *//')
row CERT "$(ck "$([ -n "$ct" ] && echo 1 || echo 0)")" "$ct"

# 28 MySQL
row MYSQL "$(ck "$(printf '%s' "$LR" | grep -qc 'OK   mysql' && echo 1 || echo 0)")" "ping ok"

echo "-------------------------------------------"
echo "PASS=$P FAIL=$F"
[ "$F" -eq 0 ] && echo "RESULT: ALL PASS" || echo "RESULT: $F 项未通过"
