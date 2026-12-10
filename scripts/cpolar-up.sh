#!/bin/bash
# cpolar 统一守卫 v2（2026-11-19）
#  - 主(SSH <YOUR_TUNNEL_HOST>:<YOUR_PORT>) + 备选(HTTP khadajhin-local) 各自独立管理
#  - 判据只信「入口探针」：<YOUR_PORT> 拿 SSH banner；khadajhin-local 回 200
#  - 进程身份用 CPOLAR_ROLE 环境变量标记（/proc/PID/environ），不靠 pgrep 猜、不按名字乱杀
#  - 失败才重启，每条 120s 内最多一次；先杀本角色旧进程再起新的
set -u
B=/workspace/KhadaJhin
K=$B/keep
DATA=$B/data
LOGS=$K/logs
mkdir -p "$DATA" "$LOGS"

log(){ echo "$(date '+%F %T') $*" >> "$LOGS/cpolar-up.log"; }

probe_ssh(){
  python3 - <<'PY' 2>/dev/null
import socket, sys
try:
    s = socket.create_connection(("<YOUR_TUNNEL_HOST>", <YOUR_PORT>), 8)
    s.settimeout(6)
    b = s.recv(64)
    s.close()
    sys.exit(0 if b.startswith(b"SSH-") else 1)
except Exception:
    sys.exit(1)
PY
}

probe_http(){
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 12 https://khadajhin-local.cpolar.top/ 2>/dev/null)
  [ "$code" = "200" ]
}

# 按 CPOLAR_ROLE 找本角色的 cpolar 进程；/proc/PID/environ 读不到时按配置文件名兜底
role_pids(){
  local want="$1" p env
  for p in $(pgrep -x cpolar 2>/dev/null); do
    # 用 cat 而不是重定向：非本用户进程的 /proc/PID/environ 用 < 会直接报 Permission denied
    env=$(cat "/proc/$p/environ" 2>/dev/null | tr '\0' '\n')
    if [ -n "$env" ]; then
      printf '%s\n' "$env" | grep -qx "CPOLAR_ROLE=$want" && echo "$p"
    elif tr '\0' ' ' < /proc/$p/cmdline 2>/dev/null | grep -q "cpolar-$want.yml"; then
      echo "$p"   # 无权限读 environ：按 --config 里的角色文件名认
    fi
  done
}

guard(){
  local name="$1" cfg="$2" probe="$3" stamp="$4" tlog="$5"
  local pidf="$DATA/cpolar-$name.pid"

  if [ -f "$cfg" ] && $probe; then
    local pids; pids=$(role_pids "$name")
    if [ -n "$pids" ]; then echo "$(echo "$pids" | head -1)" > "$pidf"; fi
    rm -f "$DATA/cpolar-$name.failcount"   # 2026-12-09：探针通了就清零连续失败计数
    return 0
  fi
  [ -f "$cfg" ] || { log "SKIP $name: cfg 缺失"; return 0; }

  local now last
  now=$(date +%s); last=0
  [ -f "$stamp" ] && last=$(cat "$stamp" 2>/dev/null || echo 0)
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  if [ $((now - last)) -lt 120 ]; then log "$name probe FAIL，${last} 刚重启过（<120s），本轮不动"; return 0; fi
  echo "$now" > "$stamp"

  # 2026-12-09 修正（单实例护栏 v2）：旧判据用 [ -r /proc/PID/environ ] 判断「外部实例」，
  #   但 root 对该文件 -r 返回真、真去 read 却 Permission denied（用户命名空间），
  #   于是外部实例（uid KhadaJhin 的孤儿 cpolar）永远识别不到 → 每轮探针失败就再起一份 →
  #   新实例被服务端以「Remote Port已经被自己使用中」拒绝 → 反把老会话踢掉 → 探针再失败，循环恶化。
  #   新判据：只要系统里存在「不属于本角色」的 cpolar 进程，就一律不重复起。
  #   仅当连续 FAIL_CONSEC 轮（默认 3 轮≈6 分钟）都失败时才接管：杀外部实例，自己起一份。
  local other="" pid
  local mine; mine=" $(role_pids "$name" | tr "\n" " ") "
  for pid in $(pgrep -x cpolar 2>/dev/null); do
    case "$mine" in *" $pid "*) ;; *) other="$other $pid" ;; esac
  done
  local fc="$DATA/cpolar-$name.failcount" fails=0
  [ -f "$fc" ] && fails=$(cat "$fc" 2>/dev/null || echo 0)
  case "$fails" in ''|*[!0-9]*) fails=0 ;; esac
  fails=$((fails + 1)); echo "$fails" > "$fc"
  if [ -n "$other" ]; then
    if [ "$fails" -lt "${FAIL_CONSEC:-3}" ]; then
      log "$name probe FAIL（第 $fails 轮），外部实例（$other）在跑，不重复起以免抢注"
      return 0
    fi
    log "$name 连续 $fails 轮探针失败，接管：终止外部实例（$other）"
    for pid in $other; do kill "$pid" 2>/dev/null; done
    sleep 3
    for pid in $other; do kill -9 "$pid" 2>/dev/null; done
  fi

  # 杀本角色的全部旧进程（含 pidfile 记录但未打标记的历史进程只在 pidfile 里）
  for p in $(role_pids "$name"); do kill "$p" 2>/dev/null; done
  if [ -f "$pidf" ]; then
    local old; old=$(cat "$pidf" 2>/dev/null || echo 0)
    case "$old" in ''|*[!0-9]*) old=0 ;; esac
    if [ "$old" -gt 1 ] && kill -0 "$old" 2>/dev/null; then kill "$old" 2>/dev/null; fi
  fi
  sleep 3
  for p in $(role_pids "$name"); do kill -9 "$p" 2>/dev/null; done

  setsid nohup env CPOLAR_ROLE="$name" /usr/local/bin/cpolar start-all -config="$cfg" >> "$tlog" 2>&1 &
  local new=$!
  echo "$new" > "$pidf"
  sleep 10
  if $probe; then log "$name UP pid=$new role=$name"; else log "$name START-WAIT pid=$new（下一轮再验）"; fi
}

guard main   "$K/cpolar/cpolar.yml"        probe_ssh  "$DATA/cpolar-main.stamp"   "$LOGS/cpolar-ssh.log"
if [ -f "$K/cpolar/cpolar-backup.enable" ]; then
  guard backup "$K/cpolar/cpolar-backup.yml" probe_http "$DATA/cpolar-backup.stamp" "$K/cpolar/backup.log"
else
  # 2026-11-19：备选子域 khadajhin-local 已被 cpolar 回收（DNS NXDOMAIN），
  #   enable 开关因此关闭。这里改成**每小时只记一行**，否则每 2 分钟刷一条把日志刷爆。
  #   要恢复：先在 cpolar 控制台重新占用子域，再跑 keep/cpolar/backup-on.sh。
  _h=$(date +%F_%H)
  if [ "$(cat "$DATA/cpolar-backup.offstamp" 2>/dev/null)" != "$_h" ]; then
    echo "$_h" > "$DATA/cpolar-backup.offstamp"
    log "SKIP backup（已关闭：子域 khadajhin-local 已回收，见 keep/cpolar/README）"
  fi
fi

for f in "$LOGS/cpolar-up.log" "$LOGS/cpolar-ssh.log" "$K/cpolar/backup.log"; do
  [ -f "$f" ] && [ "$(stat -c %s "$f")" -gt 262144 ] && { tail -n 500 "$f" > "$f.n"; mv "$f.n" "$f"; }
done
exit 0