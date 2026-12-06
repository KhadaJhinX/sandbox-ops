#!/bin/bash
# KJ 每日全量备份 v19（2026-12-01，cron 22:00 拉起）
#
# 一份包 = $B/KJ-<日期>/ 下两个文件：
#   KJ-<日期>.tgz         六个目录 apps data home bin conf keep 的 gzip 全量
#   KJ-<日期>.tgz.sha256  上面那个文件的 sha256
# 没有分卷、没有账本文件、没有隐藏状态。打包完把日期交给 kj-upload.sh 慢慢传，
# 传输与打包各用一把锁，互不阻塞。
#
# 环境变量：
#   FORCE=1              忽略已有完整包，强制重打今天
#   KJ_PKG_DATE=YYYY-MM-DD 打到指定日期（补历史用，源数据是今天的）
set -u

R=${R:-${KJ_ROOT:-/workspace/KhadaJhin}}
B=${B:-/workspace/KJ-Backup}
L=$R/keep/logs/backup.log
UPLOADER=${UPLOADER:-$R/keep/backup/kj-upload.sh}
LOCKDIR=${LOCKDIR:-/var/lock}

TODAY=$(date +%F)
PKG_DATE=${KJ_PKG_DATE:-$TODAY}
NAME="KJ-$PKG_DATE"
DIR=$B/$NAME
PKG=$DIR/$NAME.tgz
SHA=$PKG.sha256
DUMPDIR=$R/data/mysql-dump

# 备份范围固定六目录；顶层多出来的东西只告警不打包（保证包里结构与业务根一致）
PATHS=(apps data home bin conf keep)

say(){ echo "$(date '+%F %T') $*" >> "$L"; }
mkdir -p "$B" "$(dirname "$L")" 2>/dev/null || true

mkdir -p "$LOCKDIR" 2>/dev/null || true
exec 9>"$LOCKDIR/kj-backup.lock"
flock -n 9 || { say "backup skip: 另一个打包正在跑"; exit 0; }

# 已经开始写另一个日期的包？（cron 22:00 与 resume 补打不会撞，但手工可能撞）
pgrep -f "tar cf .*$B/KJ-[0-9]{4}" >/dev/null 2>&1 && { say "backup skip: 有 tar 在写别的包"; exit 0; }

complete(){  # 这一天的包是否已经完整可用
  [ -s "$PKG" ] && [ -s "$SHA" ] && [ "$(stat -c %s "$PKG" 2>/dev/null || echo 0)" -gt 2048 ]
}

if [ "${FORCE:-0}" != 1 ] && complete; then
  say "backup reuse: $NAME 已完整（$(stat -c %s "$PKG") bytes），跳过打包，交给上传器核对"
  nohup "$UPLOADER" "$PKG_DATE" >/dev/null 2>&1 9>&- &
  exit 0
fi

# ---------- 数据库逻辑快照（随包落地 data/mysql-dump/，物理 datadir 之外的兜底）----------
prep_db(){
  # 打包的是热 datadir，InnoDB 崩溃恢复通常够用；这份逻辑快照是万一恢复不了时的
  # 确定性兜底，成本 0~2 秒 / 1.5MB。任何一步失败只告警，绝不作废整份备份。
  local _t0 _out=$DUMPDIR/KJ-$PKG_DATE.sql.gz
  if ! docker ps --format '{{.Names}}' 2>/dev/null | grep -qx 'kj-mysql'; then
    say "db skip: kj-mysql 没在跑（裸文件仍会进包）"
    return 0
  fi
  docker exec kj-mysql sh -c 'mysqladmin -uroot -p"$MYSQL_ROOT_PASSWORD" flush-tables' >/dev/null 2>&1 \
    && say "db flush-tables ok（脏页落盘，不加锁）" || say "db WARN: flush-tables 失败（继续）"
  mkdir -p "$DUMPDIR" 2>/dev/null || true
  _t0=$(date +%s)
  # 先写 .tmp 再 mv：中途死掉不会留下一份「名字像成品」的半截 dump
  if docker exec kj-mysql sh -c 'exec mysqldump -uroot -p"$MYSQL_ROOT_PASSWORD" --single-transaction --quick --routines --events --all-databases' 2>>"$L" \
       | gzip -6 > "$_out.tmp" && gzip -t "$_out.tmp" 2>/dev/null; then
    mv -f "$_out.tmp" "$_out"
    say "db dump ok $(stat -c %s "$_out") bytes，$(( $(date +%s)-_t0 ))s"
  else
    rm -f "$_out.tmp"; say "db WARN: dump 失败（裸文件备份不受影响）"
  fi
}

# ---------- 打包 ----------
mkdir -p "$DIR" "$DUMPDIR"
rm -f "$PKG" "$SHA"                       # 重打时清掉半成品，避免 tgz 与 sha256 不同代

# 只打存在的目录；EXTRA 仅告警
EFF=()
for p in "${PATHS[@]}"; do [ -d "$R/$p" ] && EFF+=("$p"); done
[ ${#EFF[@]} -gt 0 ] || { say "FATAL: $R 下一个业务目录都没有，拒绝打空包"; exit 1; }
while IFS= read -r _x; do
  [ -n "$_x" ] && say "WARN 顶层多出 $_x（不在六个目录内，本次不打包；请移进六个目录之一）"
done < <(cd "$R" && find . -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null \
         | grep -vxE 'apps|data|home|bin|conf|keep' | LC_ALL=C sort)

prep_db
say "打包全量 ${EFF[*]} → $NAME（预计 16~17GB）"
t0=$(date +%s)
tar cf "$PKG" -C "$R" -I 'gzip -6' "${EFF[@]}" 2>>"$L"
RC=$?
t1=$(date +%s)
if [ "$RC" -ge 2 ]; then
  say "FATAL tar 失败 rc=$RC，丢弃残包"
  rm -f "$PKG"; rmdir "$DIR" 2>/dev/null
  exit 1
fi
[ "$RC" -eq 1 ] && say "WARN tar 报告文件变动（rc=1），按成功处理（打包期间有文件被改写）"
say "压缩完成 $(stat -c %s "$PKG") bytes，用时 $((t1-t0)) 秒"

( cd "$DIR" && sha256sum "$NAME.tgz" > "$NAME.tgz.sha256" ) || { say "FATAL sha256 生成失败"; exit 1; }
say "sha256 $(cut -d' ' -f1 "$SHA")"

# 闸门：一个目录恰好两个文件
_n=$(find "$DIR" -maxdepth 1 -type f 2>/dev/null | wc -l | tr -d ' ')
if [ "$_n" != 2 ]; then
  say "FATAL $DIR 里有 $_n 个文件（应恰好 2 个：tgz + tgz.sha256）"
  exit 1
fi
# 快照已经进了包（包内 data/mysql-dump/），工作目录不留副本：data/ 里永远只有活的数据库，
# 不会出现「一份昨天的 dump 被明天又打一遍」的重复。
rm -f "$DUMPDIR/KJ-$PKG_DATE.sql.gz"

# 打包完成即交给上传器（独立锁、独立进程，不拖住 cron）
if [ -x "$UPLOADER" ]; then
  nohup "$UPLOADER" "$PKG_DATE" >/dev/null 2>&1 9>&- &
  say "已交给上传器 $PKG_DATE（pid $!）"
fi
exit 0
