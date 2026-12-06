#!/bin/bash
# GUI 全套关闭：只杀本栈进程，不动宿主自身的其他服务
set -u
FB="${GUI_HOME:-$(cd "$(dirname "$0")" && pwd)}"
say() { printf '[gui-stop] %s\n' "$*"; }
SELF=$$
PARENT=$PPID
safekill() { # 跳过自身/父进程，避免误杀当前脚本所在 shell
  for pid in "$@"; do
    [ "$pid" = "$SELF" ] && continue
    [ "$pid" = "$PARENT" ] && continue
    kill "$pid" 2>/dev/null
  done
}


say "停止 keepchr（保活守护）"
safekill $(ps -eo pid=,args= | awk '/[k]eepchr\.sh/ {print $1}')
sleep 1

say "停止 chromium（GUI profile）"
safekill $(ps -C chromium -o pid=,args= | awk '$0 ~ /gui-profile|\/tmp\/gui5/ {print $1}')
sleep 3
for pid in $(ps -C chromium -o pid=,args= | awk '$0 ~ /gui-profile|\/tmp\/gui5/ {print $1}'); do [ "$pid" = "$SELF" ] || kill -9 "$pid" 2>/dev/null; done

say "停止 webhub / websockify / x11vnc / Xvfb"
safekill $(ps -eo pid=,args= | awk '/[n]ode .*webhub\.js/ {print $1}')
safekill $(ps -C websockify -o pid=)
safekill $(ps -C x11vnc -o pid=)
safekill $(ps -C Xvfb -o pid=,args= | awk '$0 ~ /:99/ {print $1}')
sleep 2

say "停止 cloudflared（仅 gui-vnc 隧道，保留 DSH 自身隧道）"
safekill $(ps -C cloudflared -o pid=,args= | awk '$0 ~ /tunnel run --token/ {print $1}')
sleep 2

say "停止 mihomo（conf / conf2 两实例）"
safekill $(ps -C mihomo -o pid=,args= | awk '$0 ~ /conf2|conf\/config\.yaml|-d conf/ {print $1}')
sleep 2
for pid in $(ps -C mihomo -o pid=,args= | awk '$0 ~ /conf2|-d conf/ {print $1}'); do [ "$pid" = "$SELF" ] || kill -9 "$pid" 2>/dev/null; done

say "结果："
cnt() { c=$(pgrep -c -x "$1" 2>/dev/null); echo "${c:-0}"; }
for n in chromium Xvfb x11vnc websockify mihomo; do printf '  %-11s %s\n' "$n" "$(cnt $n)"; done
printf '  %-11s %s\n' "webhub" "$(ps -eo pid=,args= | awk '/[n]ode .*webhub\.js/' | wc -l)"
printf '  %-11s %s\n' "gui隧道" "$(ps -C cloudflared -o args= | grep -c 'tunnel run --token')"
# DSH 自身隧道不由本脚本管理（由 pocket/gate 承载），只做健康探测，不参与计数
echo
echo "GUI 栈已全部关闭；需要时执行：./start-gui.sh"
