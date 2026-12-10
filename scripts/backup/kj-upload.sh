#!/bin/bash
# KJ 备份上传器 v19（2026-12-01）
#
# 一份包 = $B/KJ-<日期>/ 下 tgz + tgz.sha256 两个文件，云端镜像同一个目录。
# 「已上传」的判据只有对象本身：远端 tgz 字节数 == 本地、远端 sha256 内容 == 本地。
# 没有账本文件，没有分卷，没有隐藏状态 —— 任何机器随时可独立核对。
#
# 与打包器分两把锁：打包 10 分钟、上传数小时，锁必须先分开，否则补传巡检永远进不来。
#
# 用法：
#   kj-upload.sh <YYYY-MM-DD>   上传该日期的包（幂等：远端已一致就直接退出）
#   kj-upload.sh --selftest     只打印参数
set -u

R=${R:-/workspace/KhadaJhin}
B=${B:-/workspace/KJ-Backup}
L=$R/keep/logs/backup.log
RCLONE=$R/bin/rclone
CLOUD_ENV=$R/conf/cloud.env
KEEP=${KEEP:-7}                # 两端各留最新 N 份：本地与云端同一套日期、同一个上限
UPLOAD_TIMEOUT=${UPLOAD_TIMEOUT:-86400}  # 16.6G 慢链路要 11h+，rclone 超时会从零重传，给足
LOCKDIR=${LOCKDIR:-/var/lock}

say(){ echo "$(date '+%F %T') $*" >> "$L"; }

PKG_DATE=${1:-}
case "$PKG_DATE" in
  --selftest) echo "SELFTEST v19 单文件 KEEP=$KEEP（两端同口径）TIMEOUT=${UPLOAD_TIMEOUT}s"
              echo "SELFTEST 判据：远端 tgz 尺寸==本地 且 远端 sha256 内容==本地（无账本、无分卷）"; exit 0 ;;
  [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;;
  *) echo "用法: $0 <YYYY-MM-DD>|--selftest"; exit 2 ;;
esac

NAME="KJ-$PKG_DATE"
DIR=$B/$NAME
TGZ=$DIR/$NAME.tgz
SHA=$TGZ.sha256

[ -x "$RCLONE" ] && [ -f "$CLOUD_ENV" ] || { say "FATAL: rclone 或 cloud.env 缺失，无法上传"; exit 1; }
set -a; . "$CLOUD_ENV"; set +a
: "${CB_REMOTE:?CB_REMOTE 未定义}"

local_size(){ stat -c %s "$1" 2>/dev/null || echo 0; }
cloud_size(){ "$RCLONE" lsl "$CB_REMOTE/$NAME/$1" 2>/dev/null | awk 'NR==1{print $1+0}'; }
cloud_sha(){  "$RCLONE" cat "$CB_REMOTE/$NAME/$NAME.tgz.sha256" 2>/dev/null | head -1 | cut -d' ' -f1; }
# sha256 文件里是「hash␣␣文件名」两列。只取首列再比，否则永远拿整行去和裸 hash 比，必假。
local_sha(){  cut -d' ' -f1 "$SHA" 2>/dev/null; }

# 本地这一份是否可用：两个文件都在，tgz 不是空壳
[ -s "$TGZ" ] && [ -s "$SHA" ] && [ "$(local_size "$TGZ")" -gt 2048 ] \
  || { say "upload wait: $PKG_DATE 包还不完整（缺 tgz 或 sha256），等打包收尾"; exit 0; }

mkdir -p "$LOCKDIR" 2>/dev/null || true
exec 8>"$LOCKDIR/kj-upload.lock"
flock -n 8 || { say "upload skip: 有另一个上传正在跑"; exit 0; }
pgrep -f "rclone .*$DIR" >/dev/null 2>&1 && { say "upload skip: 已有 rclone 在传 $NAME"; exit 0; }

# ---------- 对象判据 ----------
SZ=$(local_size "$TGZ")
L_SHA=$(local_sha)
R_SZ=$(cloud_size "$NAME.tgz")
say "核对 $NAME（本地 $SZ bytes / 远端 ${R_SZ:-0} bytes）"

R_SHA_TXT=$(cloud_sha)

if [ "${R_SZ:-0}" = "$SZ" ] && [ "$R_SHA_TXT" = "$L_SHA" ]; then
  say "cloud already complete $NAME（同尺寸 + 同 sha256），跳过上传"
else
  # 尺寸不一致时先确认「本地这份自己没坏」——否则会把云端的好档案覆盖成残包。
  # 只在需要上传时才做 sha256，16GB 约 1 分钟，正常路径（已一致）一次都不算。
  if [ "${R_SZ:-0}" != "$SZ" ]; then
    _now_sha=$(sha256sum "$TGZ" | cut -d' ' -f1)
    if [ "$_now_sha" != "$L_SHA" ]; then
      if [ "$R_SHA_TXT" = "$L_SHA" ]; then
        say "WARN 本地 $NAME.tgz 与自身 sha256 不符（实得 $_now_sha），云端档案完好，从云端重拉本地副本"
        if timeout "$UPLOAD_TIMEOUT" "$RCLONE" copyto "$CB_REMOTE/$NAME/$NAME.tgz" "$TGZ" \
             --onedrive-chunk-size 20M --retries 10 --low-level-retries 20 --timeout 10m >> "$L" 2>&1; then
          say "本地副本已修复（$(local_size "$TGZ") bytes），下轮按正常路径核对"
        else
          say "WARN 重拉失败，本地副本仍是坏的；已放弃上传以免覆盖云端好档案"; exit 1
        fi
        exit 0
      fi
      say "FATAL 本地 $NAME.tgz 与自身 sha256 不符（实得 $_now_sha），且云端无同源副本 —— 拒绝上传（不覆盖任何东西），需人工确认哪一边是好的"
      exit 1
    fi
    say "cloud 传整包（远端 ${R_SZ:-0} != 本地 $SZ，本地 sha256 自检通过）"
    timeout "$UPLOAD_TIMEOUT" "$RCLONE" copy "$DIR" "$CB_REMOTE/$NAME/" \
      --include "$NAME.tgz" --include "$NAME.tgz.sha256" \
      --onedrive-chunk-size 20M --onedrive-upload-cutoff 100M \
      --transfers 1 --retries 10 --low-level-retries 20 --timeout 10m \
      --stats-one-line --stats 10m >> "$L" 2>&1 \
      || { say "cloud upload FAILED（本地包保留，下轮重试；rclone 支持断点续传）"; exit 1; }
    R_SZ=$(cloud_size "$NAME.tgz")
    [ "${R_SZ:-0}" = "$SZ" ] || { say "cloud size MISMATCH remote=${R_SZ:-0} local=$SZ"; exit 1; }
    say "cloud pushed $NAME.tgz $SZ"
    R_SHA_TXT=$(cloud_sha)   # 刚传完，远端 sha 也变了；不刷新会把同一个 sha 再传一遍
  fi
  if [ "$R_SHA_TXT" != "$L_SHA" ]; then
    say "cloud 补 sha256（远端「$R_SHA_TXT」≠ 本地「$L_SHA」）"
    timeout 3600 "$RCLONE" copyto "$SHA" "$CB_REMOTE/$NAME/$NAME.tgz.sha256" \
      --onedrive-chunk-size 20M --retries 10 --low-level-retries 20 >> "$L" 2>&1 \
      || { say "cloud upload FAILED at $NAME.tgz.sha256"; exit 1; }
  fi
fi

# ---------- 轮转：两端各留最新 KEEP 份 ----------
# 顺序不能反：先删本地（此刻云端还在，可核对同尺寸），再清云端。反过来的话本地会拿
# 「云端已 purge → 0 字节」当依据，永远不删，本地就无限膨胀。
CLOUD_DIRS=$("$RCLONE" lsf "$CB_REMOTE/" --dirs-only 2>/dev/null \
  | sed 's:/$::' | grep -E '^KJ-[0-9]{4}-[0-9]{2}-[0-9]{2}$' | LC_ALL=C sort)

for _d in $(ls -1d "$B"/KJ-*/ 2>/dev/null | sed 's:/$::' | LC_ALL=C sort | head -n -"$KEEP"); do
  _n=$(basename "$_d")
  _ls=$(local_size "$_d/$_n.tgz")
  _rs=$("$RCLONE" lsl "$CB_REMOTE/$_n/$_n.tgz" 2>/dev/null | awk 'NR==1{print $1+0}')
  if [ "${_ls:-0}" -gt 2048 ] && [ "${_rs:-0}" = "$_ls" ]; then
    rm -rf "$_d" && say "rot local $_n（云端同尺寸 $_ls，安全删除）"
  else
    say "keep local $_n（云端 ${_rs:-0} != 本地 ${_ls:-0}，不删）"
  fi
done

for _n in $(printf '%s\n' "$CLOUD_DIRS" | head -n -"$KEEP"); do
  if "$RCLONE" purge "$CB_REMOTE/$_n" >/dev/null 2>&1; then say "rot cloud $_n（超过 $KEEP 份，清理最早一天）"
  else say "WARN rot cloud FAILED $_n（下轮自动重试）"; fi
done

_ncl=$("$RCLONE" lsf "$CB_REMOTE/" --dirs-only 2>/dev/null | sed 's:/$::' \
  | grep -cE '^KJ-[0-9]{4}-[0-9]{2}-[0-9]{2}$')
_nlo=$(ls -1d "$B"/KJ-*/ 2>/dev/null | wc -l | tr -d ' ')
say "=== done full $PKG_DATE ===（本地 $_nlo 份 / 云端 $_ncl 份，两端上限 $KEEP 份）"
exit 0
