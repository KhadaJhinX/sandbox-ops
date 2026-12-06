#!/bin/bash
# KJ 补传巡检 v19（2026-12-01，每小时由 cron 拉起）
#
# 只做一件事：把「本地已完整、但云端还没对齐」的包交给上传器。
#   · 完整的包 → 交给 kj-upload.sh（它自己核对远端尺寸/sha256，一致就一行 cloud already
#     complete 退出，不做任何传输）；
#   · 不完整的包 → 只有「今天」值得重打；历史天丢弃并记一行日志（源数据已变，重打只会
#     得到「名字是那天、内容是今天」的假包），该日缺失由 healthcheck backup:coverage 报出；
#   · 正在从云端拉取（.fetching 标记）或仍有进程在写 → 一律不碰。
set -u

R=${R:-${KJ_ROOT:-/workspace/KhadaJhin}}
B=${B:-/workspace/KJ-Backup}
L=$R/keep/logs/backup.log
UPLOADER=${UPLOADER:-$R/keep/backup/kj-upload.sh}
TODAY=$(date +%F)
say(){ echo "$(date '+%F %T') resume: $*" >> "$L"; }

[ -d "$B" ] || exit 0

complete(){  # $1=目录 $2=包名
  [ -s "$1/$2.tgz" ] && [ -s "$1/$2.tgz.sha256" ] \
    && [ "$(stat -c %s "$1/$2.tgz" 2>/dev/null || echo 0)" -gt 2048 ]
}

repack_needed=0
upload_list=""
for d in $(ls -1d "$B"/KJ-*/ 2>/dev/null | sed 's:/$::' | LC_ALL=C sort); do
  n=$(basename "$d"); dt=${n#KJ-}
  # 只跟最近 7 天（= 云端保留份数），更老的包早该被轮转掉
  # 超出保留窗口的目录不再参与补传：完整的无所谓（上传器会核），残缺的直接清掉，
  # 否则「名字是那天、内容是半截」的空壳会一直躺在备份目录里（源数据早变了，无法重打）。
  if [ "$(date -d "$dt" +%s 2>/dev/null || echo 0)" -lt "$(date -d '7 days ago' +%s)" ]; then
    if ! complete "$d" "$n"; then
      say "清理超出保留窗口的残目录 $n（$(find "$d" -maxdepth 1 -type f 2>/dev/null | wc -l | tr -d ' ') 个文件，无法重打，不伪造）"
      rm -rf "$d"
    fi
    continue
  fi

  if complete "$d" "$n"; then
    upload_list="$upload_list $dt"
    continue
  fi

  # 正在从云端拉取？（慢链路一次 copyto 停半小时很常见，只按写入时间判死会删掉新机
  # 辛苦拉了几小时的目录）
  if [ -f "$d/.fetching" ]; then
    _fm=$(stat -c %Y "$d/.fetching" 2>/dev/null || echo 0)
    if [ $(( $(date +%s) - _fm )) -lt 43200 ]; then
      say "$dt 正在从云端拉取（.fetching $(( ( $(date +%s) - _fm ) / 60 ))min 前更新），本轮不动"
      continue
    fi
    say "$dt 的 .fetching 已停 12h 以上（上次还原被中断），按残包处理"
    rm -f "$d/.fetching"
  fi
  pgrep -f "rclone .*${B}/${n}" >/dev/null 2>&1 && { say "$dt 有 rclone 在读写该目录，本轮不动"; continue; }

  # 仍在写入？（30 分钟内有新文件）
  _newest=$(find "$d" -mindepth 1 -maxdepth 1 -type f -printf '%T@\n' 2>/dev/null | sort -rn | head -1 | cut -d. -f1)
  _age=$(( $(date +%s) - ${_newest:-0} ))
  if [ "${_newest:-0}" -gt 0 ] && [ "$_age" -lt 1800 ]; then
    say "$dt 的包还在写（$((_age/60))min 前有更新），本轮不动"
    continue
  fi
  pgrep -f "tar cf .*${n}\.tgz" >/dev/null 2>&1 && { say "$dt 有 tar 在跑，本轮不动"; continue; }

  if [ "${_newest:-0}" -gt 0 ]; then
    say "$dt 的包不完整（缺 tgz 或 sha256，最后写入 $((_age/60))min 前）"
  else
    say "$dt 的目录是空壳（无任何文件）"
  fi
  if [ "$dt" = "$TODAY" ]; then
    say "$dt 就是今天，丢弃残包重打"
    repack_needed=1
  else
    say "WARN $dt 已过重打窗口（源数据已变），丢弃残包且不伪造历史包；该日缺失由 backup:coverage 报出"
  fi
  rm -rf "$d"
done

# 串行复核：一个后台 subshell 里逐天跑，避免多实例抢同一把上传锁，也不拖住整轮巡检
if [ -n "${upload_list// /}" ] && [ -x "$UPLOADER" ]; then
  ( for _dt in $upload_list; do "$UPLOADER" "$_dt" >/dev/null 2>&1; done ) 9>&- &
  say "已交给上传器核对:${upload_list}（pid $!，串行、共享上传锁）"
fi

if [ "$repack_needed" = 1 ]; then
  say "重打今天这份 $TODAY"
  FORCE=1 "$R/keep/backup/kj-backup.sh" >/dev/null 2>&1 &
fi
exit 0
