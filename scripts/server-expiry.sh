#!/usr/bin/env bash
# 服务器到期提醒
#   server-expiry.sh                 → 检查并按档位发邮件
#   server-expiry.sh set "<到期时间>" ["<名称>"] ["<IP>"]   → 更新配置
#   server-expiry.sh status          → 查看剩余天数
set -u
CONF=${SERVER_EXPIRY_CONF:-${KJ_ROOT:-/workspace/KhadaJhin}/conf/server-expiry.conf}
MAILENV=${MAIL_ENV:-${KJ_ROOT:-/workspace/KhadaJhin}/conf/mail.env}
STATE=${KJ_ROOT:-/workspace/KhadaJhin}/data/expiry-reminder/sent.json
LOG=${KJ_ROOT:-/workspace/KhadaJhin}/keep/logs/server-expiry.log
ts(){ date '+%F %T'; }
mkdir -p "$(dirname "$STATE")" "$(dirname "$LOG")" 2>/dev/null || true

case "${1:-check}" in
  set)
    [ -n "${2:-}" ] || { echo "用法: $0 set \"2026-11-23 21:02\" [名称] [IP]"; exit 1; }
    date -d "$2" >/dev/null 2>&1 || { echo "时间格式无法识别: $2"; exit 1; }
    NORM=$(date -d "$2" '+%Y-%m-%d %H:%M')
    sed -i "s|^EXPIRY=.*|EXPIRY=\"$NORM\"|" "$CONF"
    [ -n "${3:-}" ] && sed -i "s|^NAME=.*|NAME=\"$3\"|" "$CONF"
    [ -n "${4:-}" ] && sed -i "s|^IP=.*|IP=\"$4\"|" "$CONF"
    echo '{}' > "$STATE"
    echo "已更新：$NORM"; "$0" status
    exit 0;;
  status)
    . "$CONF"
    LEFT=$(( ( $(date -d "$EXPIRY" +%s) - $(date +%s) ) / 86400 ))
    echo "服务器 : $NAME ($IP)  面板: $PANEL"
    echo "到期   : $EXPIRY   还剩 $LEFT 天"
    exit 0;;
esac

. "$CONF"; . "$MAILENV"
python3 - "$EXPIRY" "$NAME" "$IP" "$PANEL" "$ALERT_DAYS" "$STATE" "$LOG" \
  "$SMTP_HOST" "$SMTP_PORT" "$SMTP_USER" "$SMTP_PASS" "$MAIL_TO" <<'PY'
import sys, os, json, time, smtplib, ssl, datetime
from email.mime.text import MIMEText
from email.header import Header
from email.utils import formataddr

expiry, name, ip, panel, days, state, log, host, port, user, pw, to = sys.argv[1:13]
exp = datetime.datetime.strptime(expiry, "%Y-%m-%d %H:%M")
left = (exp - datetime.datetime.now()).total_seconds() / 86400.0
thresholds = sorted({int(x) for x in days.split()}, reverse=True)

def note(m):
    with open(log, "a") as f: f.write(f"{datetime.datetime.now():%F %T} {m}\n")

if left < 0:
    key, subject, tag = "overdue", f"【已过期】{name} 已于 {expiry} 到期", "已过期"
else:
    hit = next((t for t in thresholds if left <= t), None)
    if hit is None:
        sys.exit(0)
    key, subject, tag = f"d{hit}", f"【续费提醒】{name} 还有 {int(left)} 天到期（{expiry}）", f"还剩 {int(left)} 天"

st = {}
if os.path.exists(state):
    try: st = json.load(open(state))
    except Exception: st = {}
sig = f"{expiry}|{name}"
if st.get("sig") != sig:
    st = {"sig": sig, "sent": []}
if key in st.get("sent", []):
    sys.exit(0)

body = f"""服务器续费提醒
========================================
服务器 : {name}
IP     : {ip}
面板   : {panel}
到期   : {expiry}
状态   : {tag}

操作提示
----------------------------------------
1. 登录面板续费 / 或换新服务器
2. 换服务器后，在新机器上执行下面这一条，提醒就跟着迁过去：

   server-expiry.sh set "新的到期时间" "{name}" "新IP"

3. 本机提醒依赖本机 cron（每天 09:00）。若本机已经下线，
   本提醒不会响 —— 所以请同时把这个日期记在手机日历里。

（本邮件由 {ip} 上的 server-expiry.sh 自动发送）
"""
msg = MIMEText(body, "plain", "utf-8")
msg["Subject"] = Header(subject, "utf-8")
msg["From"] = formataddr((str(Header("KJ服务器监控", "utf-8")), user))
msg["To"] = to

ctx = ssl.create_default_context()
try:
    with smtplib.SMTP_SSL(host, int(port), context=ctx, timeout=20) as s:
        s.login(user, pw)
        s.sendmail(user, [to], msg.as_string())
except Exception as e:
    note(f"FAIL 发送失败({key}): {e}"); sys.exit(1)

st.setdefault("sent", []).append(key)
json.dump(st, open(state, "w"))
note(f"OK 已发送({key}) 主题: {subject}")
print("已发送:", subject)
PY
