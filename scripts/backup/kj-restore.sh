#!/bin/bash
# KJ 冷还原 v19（2026-12-01）—— 一条命令还原任意一天的全量沙箱状态
#
# 用法：
#   kj-restore.sh ls                       列出本地 / 云端可还原的日期（只列完整的）
#   kj-restore.sh <日期> [目标目录]         还原指定日期
#   kj-restore.sh latest [目标目录]         还原最新一天（自动跳过没传完的残包）
#   kj-restore.sh latest --inplace          直接覆盖回 /workspace/KhadaJhin（危险，需确认）
#   kj-restore.sh --file <tgz|目录> [目录]   用本机下载来的包还原（新机器没有 rclone 时用）
#
# 包的形态只有一种：$B/KJ-<日期>/ 下的 tgz + tgz.sha256（两个文件）。
#   · 完整 = tgz 非空 且 sha256 非空（云端另要求 tgz > 2048 字节，防 0 字节残包）
#   · 落地后包留在 $B/KJ-<日期>/，kj-upload.sh 核对远端同尺寸同 sha256 即跳过上传，
#     所以还原不会引发重传，也不需要任何账本文件。
#
# 环境变量：
#   WITH_DB=1     解包后把 data/mysql 覆盖到 $R/data/mysql 并重启 kj-mysql
#   SKIP_VERIFY=1 跳过解包后的条目数核对
set -u

R=${R:-/workspace/KhadaJhin}
B=${B:-/workspace/KJ-Backup}
LOG=$R/keep/logs/restore.log
CLOUD_ENV=$R/conf/cloud.env
CB_REMOTE=${CB_REMOTE:-od:KJ-Backup}
RCLONE=$R/bin/rclone
CLOUD_IDX=${CLOUD_IDX:-/tmp/.kj-restore-cloud.$$}

say(){ echo "$(date '+%F %T') $*" | tee -a "$LOG"; }
mkdir -p "$(dirname "$LOG")" 2>/dev/null || true

if [ -f "$CLOUD_ENV" ]; then set -a; . "$CLOUD_ENV"; set +a; fi
RCLONE=${RCLONE:-$R/bin/rclone}
have_rclone(){ [ -x "$RCLONE" ]; }

# ---------- 云端索引：一次 lsf 拉回整棵树，之后全部本地判断 ----------
# 旧实现每个目录发 3~4 次 rclone 请求，5 个包 = 20 次 OneDrive 往返（实测 90 秒）。
# 索引格式：<日期>|<tgz字节>|<sha256字节>
build_cloud_index(){
  have_rclone || return 0
  [ -s "$CLOUD_IDX" ] && return 0
  : > "$CLOUD_IDX"
  "$RCLONE" lsf "$CB_REMOTE/" --recursive --files-only --format "ps" 2>/dev/null \
    | awk -F';' '
      { p=$1; sz=$2+0; n=split(p,a,"/")
        if (n < 2) next
        d=a[1]; f=a[2]
        if (d !~ /^KJ-[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/) next
        if (f == d".tgz" && sz > 2048) tgz[d]=sz
        if (f == d".tgz.sha256" && sz > 0) sha[d]=sz
      }
      END { for (d in tgz) if (sha[d]) printf "%s|%d|%d\n", d, tgz[d], sha[d] }' > "$CLOUD_IDX"
}

cloud_size(){ awk -F'|' -v n="$1" '$1==n{print $2; exit}' "$CLOUD_IDX" 2>/dev/null; }
cloud_mode(){ [ -n "$(cloud_size "$1")" ] && echo single || echo ""; }

local_mode(){
  local n=$1 d=$B/$1
  [ -s "$d/$n.tgz" ] && [ -s "$d/$n.tgz.sha256" ] && echo single || echo ""
}

list_all(){
  build_cloud_index
  echo "== 本地（$B）=="
  local any=0 d n m
  for d in "$B"/KJ-*/; do
    [ -d "$d" ] || continue
    d=${d%/}; n=$(basename "$d")
    case "$n" in KJ-[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;; *) continue ;; esac
    m=$(local_mode "$n")
    if [ -n "$m" ]; then
      printf '  %s  单文件 %s bytes  [可还原]\n' "$n" "$(stat -c %s "$d/$n.tgz")"; any=1
    else
      printf '  %s  [不完整，跳过]\n' "$n"; any=1
    fi
  done
  [ "$any" = 0 ] && echo "  （无）"
  echo "== OneDrive（$CB_REMOTE）=="
  if ! have_rclone; then echo "  （本机没有 rclone，看不了云端）"; return; fi
  any=0
  for n in $(cut -d'|' -f1 "$CLOUD_IDX" 2>/dev/null | LC_ALL=C sort); do
    printf '  %s  [云端完整]  %s bytes\n' "$n" "$(cloud_size "$n")"; any=1
  done
  [ "$any" = 0 ] && echo "  （无）"
}

# ---------- --file：本机已有包（网页版下载的两个文件）----------
if [ "${1:-}" = "--file" ] || [ "${1:-}" = "-f" ]; then
  SRC=${2:-}
  [ -e "$SRC" ] || { say "FATAL: --file 需要一个 tgz 或含 tgz + tgz.sha256 的目录"; exit 1; }
  if [ -d "$SRC" ]; then
    # 目录名不一定是 KJ-<日期>（网页版下载常落在「下载」这种目录里），
    # 按里面的 KJ-<日期>.tgz 认，只有一个才是确定的，多个就要人指定。
    _c=$(ls -1 "$SRC"/KJ-[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9].tgz 2>/dev/null)
    _cn=$(printf '%s\n' "$_c" | grep -c .)
    if [ "$_cn" = 1 ]; then
      NAME=$(basename "$_c" .tgz)
    else
      NAME=$(basename "${SRC%/}")
      case "$NAME" in KJ-[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;;
        *) say "FATAL: $SRC 里找不到唯一的 KJ-<日期>.tgz（找到 ${_cn} 个），请指向只含一天两个文件的目录"; exit 1 ;; esac
    fi
    mkdir -p "$B/$NAME"
    [ "$(cd "$SRC" && pwd)" = "$(cd "$B/$NAME" && pwd)" ] || cp -f "$SRC/$NAME.tgz" "$SRC/$NAME.tgz.sha256" "$B/$NAME/" 2>/dev/null
  else
    bn=$(basename "$SRC")
    case "$bn" in KJ-[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9].tgz) ;;
      *) say "FATAL: 包名必须是 KJ-YYYY-MM-DD.tgz（当前 $bn）"; exit 1 ;; esac
    NAME=${bn%.tgz}
    mkdir -p "$B/$NAME"
    [ -s "$B/$NAME/$bn" ] || cp -f "$SRC" "$B/$NAME/$bn"
    if [ -s "$SRC.sha256" ]; then
      cp -f "$SRC.sha256" "$B/$NAME/$bn.sha256"
    elif [ ! -s "$B/$NAME/$bn.sha256" ]; then
      say "WARN: 没找到 $bn.sha256，按本机算出的 sha256 校验（只保拷贝不坏，不代表来源）"
      ( cd "$B/$NAME" && sha256sum "$bn" > "$bn.sha256" )
    fi
  fi
  say "使用本机包 $B/$NAME"
  set -- "${NAME#KJ-}" "${@:3}"
fi

case "${1:-}" in
  ls|list|"")
    list_all
    [ -z "${1:-}" ] && { echo; echo "用法：kj-restore.sh <日期|latest> [目标目录] | --file <tgz|目录> [目标目录]"; }
    exit 0 ;;
esac

# ---------- 选日期 ----------
WHEN=$1; shift || true
INPLACE=0
DEST=""
for a in "$@"; do
  case "$a" in
    --inplace) INPLACE=1 ;;
    *) DEST=$a ;;
  esac
done

if [ "$WHEN" = latest ]; then
  build_cloud_index
  _bl=""; _bc=""
  for d in "$B"/KJ-*/; do
    [ -d "$d" ] || continue
    n=$(basename "${d%/}")
    [ -n "$(local_mode "$n")" ] || continue
    [ "$n" \> "$_bl" ] && _bl=$n
  done
  _bc=$(cut -d'|' -f1 "$CLOUD_IDX" 2>/dev/null | LC_ALL=C sort | tail -1)
  if [ -n "$_bl" ] && [ -n "$_bc" ]; then
    [ "$_bl" \> "$_bc" ] && NAME=$_bl || NAME=$_bc
    say "latest 候选：本地 ${_bl:-无} / 云端 ${_bc:-无} → 选 $NAME"
  else
    NAME=${_bl:-$_bc}
  fi
  if [ -z "${NAME:-}" ]; then
    say "FATAL: 本地和云端都没有完整包。"
    say "       新机器只要一天的两个文件：OneDrive 网页版 KJ-Backup/KJ-<日期>/ 下 tgz + tgz.sha256，"
    say "       然后 sha256sum -c 校验、tar xzf 落地，或用 --file <目录> 让本脚本做。"
    exit 1
  fi
else
  case "$WHEN" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) NAME="KJ-$WHEN" ;;
    KJ-[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) NAME=$WHEN ;;
    *) say "FATAL: 日期格式 YYYY-MM-DD（收到 $WHEN）"; exit 1 ;;
  esac
fi

DATE=${NAME#KJ-}
DIR=$B/$NAME
PKG=$DIR/$NAME.tgz
SHA=$PKG.sha256

say "=== restore $NAME ==="
# .fetching：下载/校验期间标记，让 kj-resume 知道「这份在拉取中，别动」（退出自动清）
trap 'rm -f "$DIR/.fetching" 2>/dev/null' EXIT

# ---------- 本地没有就从云端取 ----------
if [ -z "$(local_mode "$NAME")" ]; then
  if ! have_rclone; then
    say "FATAL: 本地没有完整的 $NAME，本机也没有 rclone，取不了包。"
    say "       网页版下 $NAME/ 的两个文件，然后：kj-restore.sh --file <下载目录> [目标目录]"
    exit 1
  fi
  build_cloud_index
  if [ -z "$(cloud_mode "$NAME")" ]; then
    say "FATAL: 云端 $NAME 也不是完整包（缺 tgz 或 sha256，或 tgz 还是 0 字节），换一天或等上传完成"
    exit 1
  fi
  mkdir -p "$DIR"
  touch "$DIR/.fetching" 2>/dev/null
  say "从 OneDrive 拉取 $NAME（$(cloud_size "$NAME") bytes，慢链路可能要几小时）..."
  # 这条链路实测会「不报错、不前进」：两次不同包各等 60 秒都是 0 字节。
  # 所以带停滞检测：STALL_SEC 秒没有新字节就停手，并告诉人怎么人工下载后还原。
  _stall=${STALL_SEC:-180}
  _fetch(){
    local f=$1 pid last=0 cur=0 tick=0 idle=0 rc=0
    rm -f "$DIR/$f"
    "$RCLONE" copyto "$CB_REMOTE/$NAME/$f" "$DIR/$f" \
      --onedrive-chunk-size 20M --onedrive-upload-cutoff 100M \
      --retries 10 --low-level-retries 20 --timeout 10m \
      --stats-one-line --stats 5m >> "$LOG" 2>&1 &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
      sleep 10; tick=$((tick+10))
      cur=$(stat -c %s "$DIR/$f" 2>/dev/null || echo 0)
      if [ "$cur" -gt "$last" ]; then last=$cur; idle=0; else idle=$((idle+10)); fi
      if [ "$idle" -ge "$_stall" ]; then
        kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
        say "FATAL: $f 下载停滞（${tick}s 只到 ${cur} bytes，最后 ${idle}s 零增长）—— OneDrive 这条链路拉不动。"
        say "       改用网页版/手机客户端下载 $NAME/ 的两个文件，再：kj-restore.sh --file <下载目录> [目标目录]"
        rm -f "$DIR/$f"; [ -s "$PKG" ] || rm -rf "$DIR"; return 1
      fi
      [ $((tick % 300)) -eq 0 ] && say "  下载中 $f ${cur} bytes"
    done
    wait "$pid"; rc=$?
    if [ "$rc" = 0 ] && [ -s "$DIR/$f" ]; then return 0; fi
    say "FATAL: $f 下载失败 rc=$rc，看 $LOG"
    rm -f "$DIR/$f"; [ -s "$PKG" ] || rm -rf "$DIR"; return 1
  }
  [ -s "$SHA" ] || _fetch "$NAME.tgz.sha256" || exit 1
  [ -s "$PKG" ] || _fetch "$NAME.tgz"        || exit 1
  say "取包完成 $(stat -c %s "$PKG") bytes"
fi

# ---------- sha256 硬闸门 ----------
[ -s "$SHA" ] || { say "FATAL: 没有 $NAME.tgz.sha256，无法校验，拒绝解包"; exit 1; }
_expect=$(cut -d' ' -f1 "$SHA")
_got=$(sha256sum "$PKG" | cut -d' ' -f1)
if [ "$_got" = "$_expect" ]; then
  say "sha256 校验 OK（$_expect）"
  rm -f "$DIR/.fetching"
else
  say "FATAL: sha256 校验失败（期望 $_expect 实得 $_got），包已损坏，拒绝解包"
  exit 1
fi

# ---------- 解包 ----------
if [ "$INPLACE" = 1 ]; then
  DEST=$R
  say "--inplace：直接覆盖 $R（现网会被替换！）"
else
  DEST=${DEST:-/workspace/KJ-Restore/$NAME}
fi
mkdir -p "$DEST"
say "解包到 $DEST ..."
t0=$(date +%s)
tar -xzf "$PKG" -C "$DEST" 2>>"$LOG"
rc=$?
t1=$(date +%s)
[ "$rc" -ne 0 ] && { say "FATAL: 解包失败 rc=$rc"; exit 1; }
say "解包完成，用时 $((t1-t0)) 秒"

# ---------- 完整性核对 ----------
if [ "${SKIP_VERIFY:-0}" != 1 ]; then
  n_pkg=$(tar -tzf "$PKG" 2>/dev/null | awk '!/(\/)$/{n++} END{print n+0}')
  n_dst=$(find "$DEST" -mindepth 1 ! -type d 2>/dev/null | wc -l | tr -d ' ')
  if [ "$n_pkg" = "$n_dst" ]; then
    say "完整性核对 OK：包内 $n_pkg 个非目录条目 = 落地 $n_dst 个"
  else
    say "WARN: 条目数不一致（包内 $n_pkg / 落地 $n_dst），请人工检查 $LOG"
  fi
fi

# ---------- 归位 ----------
# 拉下来的这一份就留在备份目录：包在、tgz + sha256 齐，kj-upload.sh 核对远端同尺寸同
# sha256 后跳过上传 —— 还原不会引发重传，也不需要账本。
[ -d "$DIR" ] && say "包已归位 $DIR（tgz + sha256；本地只留还原用的这一份，其它日期按需再取）"

# ---------- 摘要 ----------
say "落地体积：$(du -sh "$DEST" 2>/dev/null | cut -f1)"
for d in apps data home bin conf keep; do
  [ -d "$DEST/$d" ] && say "  $d/ $(du -sh "$DEST/$d" 2>/dev/null | cut -f1)"
done
[ -d "$DEST/data/mysql" ] && say "  数据库：data/mysql $(du -sh "$DEST/data/mysql" 2>/dev/null | cut -f1)（InnoDB datadir 原始文件）"

# ---------- 可选：数据库就位 ----------
if [ "${WITH_DB:-0}" = 1 ]; then
  if [ -d "$DEST/data/mysql" ]; then
    say "数据库就位：把包内 data/mysql 覆盖到 $R/data/mysql 并重启 kj-mysql（InnoDB 自行恢复）"
    docker stop kj-mysql >/dev/null 2>&1 || true
    cp -a "$DEST/data/mysql/." "$R/data/mysql/" 2>>"$LOG"
    docker start kj-mysql >/dev/null 2>&1 || true
    sleep 8
    RP=$(cat "$R/conf/mysql_root" 2>/dev/null)
    if [ -n "$RP" ] && docker exec kj-mysql mysql -uroot -p"$RP" -N -e "show databases" 2>/dev/null | grep -qx kj_blog; then
      say "数据库已就位（kj_blog 可读）"
    else
      say "WARN: 容器起来了但连不上 kj_blog，看 $LOG 与 docker logs kj-mysql"
    fi
  else
    say "WARN: WITH_DB=1 但包内没有 data/mysql，跳过"
  fi
fi

# ---------- 接管 ----------
cat <<EOF

== 接管到一台新机器（4 步）==
1) 摆位：      cp -a $DEST/. $R/
2) 补软链：    ln -sfn $R/apps/devtop-deploy /workspace/workbuddy-devtop
3) 数据库：    无需导入 —— 步骤 1 已把 data/mysql（InnoDB datadir）摆回原位，
               docker compose 起 kj-mysql 时 InnoDB 自己做崩溃恢复
4) 起容器：    cd $R/apps/devtop-deploy && docker compose up -d

== 空机器第一次还原 ==
  每次只需要一天的两个文件：KJ-<日期>.tgz + KJ-<日期>.tgz.sha256
  a. 下载：OneDrive 网页版打开 KJ-Backup/KJ-<日期>/，两个文件一起下到同一目录
  b. 校验：cd 到该目录 && sha256sum -c KJ-<日期>.tgz.sha256
  c. 落地：mkdir -p $R && tar xzf KJ-<日期>.tgz -C $R
  d. 按上面 4 步接管
  想一次做完校验+解包+归位：kj-restore.sh --file <下载目录> $R
  还原后本地只留这一份，以后每天照常备份、一天天积累；云端永远保有最近 7 天。

== 数据库兜底（平时用不到）==
  每天的包里带一份打包时刻的逻辑快照：data/mysql-dump/KJ-<日期>.sql.gz
  正常还原走不到它（InnoDB 自己做崩溃恢复）。只有 data/mysql 真起不来时：
    a) 先 docker logs kj-mysql 看具体报错
    b) 再灌逻辑快照重建（丢的是打包那一刻之后的写入）：
       docker exec kj-mysql sh -c 'exec mysql -uroot -p"\$MYSQL_ROOT_PASSWORD" -e \
         "DROP DATABASE IF EXISTS kj_blog; DROP DATABASE IF EXISTS kj_nav"'
       zcat $DEST/data/mysql-dump/KJ-<日期>.sql.gz \
         | docker exec -i kj-mysql sh -c 'exec mysql -uroot -p"\$MYSQL_ROOT_PASSWORD"'
    c) 起业务容器前先确认 mysqladmin ping ok
EOF
