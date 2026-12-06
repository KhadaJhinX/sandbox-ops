#!/bin/bash
# 日志体量兜底（老机 /etc/logrotate.d/{dsh-logs,ops-wechat-c2} 的等价物）
# 无 logrotate 包，改用"超阈值留尾"：单文件超阈值时保留最后 N 行。
set -u
B=${KJ_ROOT:-/workspace/KhadaJhin}
LIMIT=$((50*1024*1024))
KEEP=5000
FILES=(
  "$B/apps/dsh/dsh-web.log"
  "$B/apps/dsh/bootstrap-env.log"
  # 2026-11-20: 以下三个之前在裁剪名单外，是无上限增长的真实缺口。
  #   gate.log        gate 进程的 stdout（supervise.sh 里 >> gate.log）
  #   dsh-gate.log    老路径残留，仍有写入方
  #   bootstrap-boot.log  bootstrap-env 后台跑的启动输出
  # 只覆盖 json.log 不够 —— 容器内进程写的是 bind 挂载上的普通文件，跟 json.log 无关。
  "$B/apps/dsh/gate.log"
  "$B/apps/dsh/dsh-gate.log"
  "$B/apps/dsh/bootstrap-boot.log"
  "$B/apps/wechat-c2/c2.out"
  "$B/apps/wechat-c2/c2.log"
  "$B/apps/wechat-c2/bridge.out"
  "$B/apps/wechat-c2/autopull.log"
  "$B/apps/wechat-c2/autopull3.out"
)
for f in "${FILES[@]}"; do
  [ -f "$f" ] || continue
  s=$(stat -c%s "$f" 2>/dev/null || echo 0)
  if [ "$s" -gt "$LIMIT" ]; then
    t=$(mktemp "$f.XXXXXX") && tail -n "$KEEP" "$f" > "$t" && cat "$t" > "$f" && rm -f "$t"
    echo "$(date "+%F %T") trim $f $s -> $(stat -c%s "$f")" >> "$B/keep/logs/log-trim.log"
  fi
done

# ---------- logs/ 下的常驻日志 ----------
# cloudflared / host-watchdog / frpc 这类不在 FILES 里，但会稳定增长（都在 keep/logs/ 下）：
# debug 级别的隧道日志实测约 1MB/h，不设上限就是无界膨胀。阈值定 20MB，
# 相当于保留最近十几个小时的现场，够排查也不占盘。
LIMIT2=$((20*1024*1024))
for f in "$B"/keep/logs/*.log; do
  [ -f "$f" ] || continue
  case "$f" in
    */log-trim.log) continue ;;
  esac
  s=$(stat -c%s "$f" 2>/dev/null || echo 0)
  if [ "$s" -gt "$LIMIT2" ]; then
    t=$(mktemp "$f.XXXXXX") && tail -n "$KEEP" "$f" > "$t" && cat "$t" > "$f" && rm -f "$t"
    echo "$(date "+%F %T") trim $f $s -> $(stat -c%s "$f")" >> "$B/keep/logs/log-trim.log"
  fi
done

# ---------- 宿主 Docker 容器 json.log（2026-11-20 补） ----------
# 背景：13 个容器是历史上 docker run 起的旧实例，HostConfig 里没有 max-size；运行中容器的
# 日志上限改不了（`docker update` 不支持 log-opt，只能 recreate 会断业务）。所以上限分两层：
#   ① 所有 docker run 启动脚本（sites-up.sh / frpc-up.sh 等）已补
#      --log-opt max-size=10m --log-opt max-file=3，以后重建的容器自带上限；
#   ② 这里对现存旧实例做兜底：单个 json.log 超 128MB 才清零。
# 为什么清零而不是留尾：留尾会把 JSON 行从中间切断，docker logs 解析更乱；
# 清零等价 truncate -s 0，json-file driver 之后接着往后写，只是历史丢了 —— 128MB 的
# 历史本来也没人会翻。阈值定 128MB（当前实测最大 6MB），正常永远不触发。
# 日志在宿主 /var/lib/docker 下，容器内不可见，只能挂出来处理，所以借一次性 busybox。
DLOG="$B/keep/logs/docker-logs.state"
if command -v docker >/dev/null 2>&1; then
  _dl=$(timeout 120 docker run --rm -v /var/lib/docker/containers:/logs busybox:latest sh -c '
    L=$((128*1024*1024)); t=0; m=0; n=""; c=0
    for f in /logs/*/*-json.log; do
      [ -f "$f" ] || continue
      s=$(stat -c%s "$f" 2>/dev/null || echo 0)
      t=$((t+s))
      if [ "$s" -gt "$m" ]; then m=$s; n=$(basename "$f"); fi
      if [ "$s" -gt "$L" ]; then : > "$f"; c=$((c+1)); fi
    done
    echo "$t $m ${n:--} $c"' 2>/dev/null | tail -1)
  if [ -n "${_dl:-}" ]; then
    echo "$(date "+%F %T") $_dl" > "$DLOG"
    _dlc=$(printf "%s" "$_dl" | awk '{print $NF}')
    if [ "${_dlc:-0}" -gt 0 ] 2>/dev/null; then
      echo "$(date "+%F %T") trim container json.log x$_dlc" >> "$B/keep/logs/log-trim.log"
    fi
  else
    echo "$(date "+%F %T") FAILED docker-run" > "$DLOG"
  fi
fi
