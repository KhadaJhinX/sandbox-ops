#!/bin/bash
# cpolar SSH 进机通道守卫（2026-11-15 新增，替代 devtop-keepalive.sh:41 的 pgrep 判断）
#
# 背景：keep/cpolar/cpolar.yml 的 ssh 隧道（1.tcp.<YOUR_TUNNEL_HOST>:<YOUR_PORT> → 本机 22）是
#       沙箱**唯一**的 SSH 进机通道；Windows 侧的反向隧道（-R 2222）也依赖它。
#       旧逻辑只用 `pgrep -x cpolar` 判断在不在，而 cpolar-dsh（香港实例，2026-11-16 已移除）本身就
#       占着一个 cpolar 进程 → SSH 实例死了永远拉不起来。
#       2026-11-15 13:00 就是这么断的（断到 13:57 才被手动发现）：
#         · 2222 反向隧道随之消失 → 三端记忆同步全部"本地离线"
#         · 用户从外边再也 ssh 不进来
#
# 判据：**从本机拨一次 1.tcp.<YOUR_TUNNEL_HOST>:<YOUR_PORT>，能拿到 SSH banner 才算健康**
#       （比看进程/看 4443 连接都准，2026-11-15 实测 inside probe 可行）。
#       探针失败才重启，且 120s 内最多重启一次，避免抖动打死正在连的隧道。
set -u
B=${KJ_ROOT:-/workspace/KhadaJhin}
CONF=/usr/local/etc/cpolar/cpolar.yml
SRC=$B/keep/cpolar/cpolar.yml
LOG=$B/keep/logs/cpolar-ssh-up.log
TLOG=$B/keep/logs/cpolar-ssh.log
PIDF=$B/data/cpolar-ssh.pid
STAMP=$B/data/cpolar-ssh.lastrestart
mkdir -p "$B/keep/logs" "$B/data"
log(){ echo "$(date '+%F %T') $*" >>"$LOG"; }

# 1) 配置 / 二进制兜底
mkdir -p /usr/local/etc/cpolar
if [ -f "$SRC" ] && ! cmp -s "$SRC" "$CONF"; then cp -f "$SRC" "$CONF"; log "restore cpolar.yml"; fi
[ -f "$CONF" ] || { log "SKIP: $CONF 不存在"; exit 0; }
if [ ! -x /usr/local/bin/cpolar ] && [ -x "$B/bin/cpolar" ]; then
  cp -f "$B/bin/cpolar" /usr/local/bin/cpolar && chmod 755 /usr/local/bin/cpolar && log "restore cpolar binary"
fi

# 2) 入口探针：能连上并拿到 banner 才算通
probe() {
  python3 - <<'PY' 2>/dev/null
import socket, sys
try:
    s = socket.create_connection(("1.tcp.<YOUR_TUNNEL_HOST>", <YOUR_PORT>), 8)
    s.settimeout(6)
    b = s.recv(64)
    s.close()
    sys.exit(0 if b.startswith(b"SSH-") else 1)
except Exception:
    sys.exit(1)
PY
}
if probe; then exit 0; fi

# 3) 探针失败：限速（120s 内不重复重启）
now=$(date +%s)
last=0; [ -f "$STAMP" ] && last=$(cat "$STAMP" 2>/dev/null || echo 0)
case "$last" in ''|*[!0-9]*) last=0 ;; esac
if [ $((now - last)) -lt 120 ]; then
  log "probe FAIL 但 ${last} 刚重启过（<120s），本轮不动"
  exit 0
fi
echo "$now" > "$STAMP"

# 4) 清理自己那条旧实例（只碰 KhadaJhin 的，绝不碰 cpolar-dsh）
if [ -f "$PIDF" ]; then
  old=$(cat "$PIDF" 2>/dev/null || echo 0)
  case "$old" in ''|*[!0-9]*) old=0 ;; esac
  if [ "$old" -gt 1 ] && kill -0 "$old" 2>/dev/null; then
    kill "$old" 2>/dev/null; sleep 6; kill -9 "$old" 2>/dev/null
    # 2026-11-20：sleep 2→6。实测 2026-11-20 02:20-02:27 连续 7 分钟 START-FAILED，
    # 报 "Remote Port已经被自己使用中" —— 旧实例 kill 掉后 cpolar 服务端还没释放
    # remote port=<YOUR_PORT>，立刻重连就会撞自己的端口，白烧一轮（限速 120s）。
    # 等 6 秒再起，服务端基本已释放。
    log "killed stale cpolar-ssh pid=$old"
  fi
fi
for p in $(pgrep -x cpolar 2>/dev/null); do
  [ "$p" = "5291" ] && continue
  owner=$(ps -o user= -p "$p" 2>/dev/null | tr -d ' ')
  [ "$owner" = "KhadaJhin" ] || continue
  kill -9 "$p" 2>/dev/null && log "killed orphan cpolar pid=$p"
done

# 5) 拉起（以 KhadaJhin 身份，日志 append 到 logs/cpolar-ssh.log）
chown KhadaJhin:KhadaJhin "$B/keep/cpolar" 2>/dev/null
touch "$TLOG" 2>/dev/null; chown KhadaJhin:KhadaJhin "$TLOG" 2>/dev/null
su -s /bin/bash KhadaJhin -c "nohup /usr/local/bin/cpolar start-all -config=$CONF >> $TLOG 2>&1 &" 2>/dev/null
sleep 6
new=$(pgrep -u KhadaJhin -x cpolar 2>/dev/null | head -1)
echo "${new:-0}" > "$PIDF"
if probe; then
  log "cpolar-ssh UP pid=${new:-0}（入口探针通过）"
else
  log "cpolar-ssh START-FAILED pid=${new:-0}（探针仍失败，下一轮再试）"
fi

# 6) 日志修剪
for f in "$LOG" "$TLOG"; do
  [ -f "$f" ] && [ "$(stat -c %s "$f")" -gt 262144 ] && { tail -n 500 "$f" > "$f.n"; mv "$f.n" "$f"; }
done
exit 0
