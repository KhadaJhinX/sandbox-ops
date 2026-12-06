#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
域名释放监控 (domain-watch)

用途：盯着某个已丢失的域名，一旦它出现"将要释放/已可注册/易主"的迹象，写日志告警。

用法：
    domain-watch.py check          # 正常巡检（cron 调这个，内部自带节流）
    domain-watch.py check --force  # 忽略节流，强制查一次
    domain-watch.py status         # 打印当前事实 + 释放倒计时，不发信
    domain-watch.py test-mail      # 发一封测试邮件，验证 mail.env / SMTP

判据（按严重度）：
    critical  域名已从注册库消失（RDAP 404 / whois 无记录）→ 现在就能注册
    high      状态码出现 redemptionPeriod / pendingDelete / autoRenewPeriod
    high      注册人 handle 或注册商变更 → 换手了
    medium    到期日变化（延后=对方续费了；提前或到期后仍在=有风险）
    low       NS 变化
    另外：连续 3 次查不到结果 → 记一条"监控自身故障"告警

数据源：RDAP（.top 走 rdap.zdnsgtld.com）+ whois.nic.top 兜底。
"""

# ── 发信（2026-11-18 用户确认 m00627；2026-11-19 起沙箱内唯一发信者）───────────
# 用户定的发信清单现在只剩两条，其余一律不发：
#   ① 本脚本               —— 域名释放/易主（沙箱内，biz.sh domain 每 30 分钟调）
#   ② Cloudflare wb-watch —— 沙箱外保活判死（Email Routing，不在本仓运行）
# 2026-11-19：52frp 流量余量告警（keep/frp-traffic-alert.py）已按用户要求整条删除，
# frp 只留隧道本体，不再发信；沙箱内发信者只剩本脚本。
# 2026-11-18 白天曾按"沙箱内只留 frp"把这里的 SMTP 整段删除；用户当晚补充说明
# 域名监控也要发信，故恢复（不是加开关，是恢复原实现）。SMTP 凭据仍读
# apps/ops-private/secrets/mail.env。

import json
import os
import smtplib
import ssl
import subprocess
import sys
import urllib.request
import urllib.error
from datetime import datetime, timedelta, timezone
from email.header import Header
from email.mime.text import MIMEText
from email.utils import formataddr

CONF = os.environ.get("DW_CONF", "/opt/ops/private/domain-watch.conf")
STATE = os.environ.get("DW_STATE", "/var/lib/domain-watch/state.json")
LOG = os.environ.get("DW_LOG", "/var/log/domain-watch.log")
MAILENV = os.environ.get("DW_MAILENV",
                         "/workspace/KhadaJhin/apps/ops-private/secrets/mail.env")

CST = timezone(timedelta(hours=8))
UA = "domain-watch/1.0 (+ops; contact <YOUR_EMAIL>)"

RDAP_BASE = {
    "top": "https://rdap.zdnsgtld.com/top/domain/",
    "com": "https://rdap.verisign.com/com/v1/domain/",
    "net": "https://rdap.verisign.com/net/v1/domain/",
    "xyz": "https://rdap.centralnic.com/xyz/domain/",
}
WHOIS_SERVER = {
    "top": "whois.nic.top",
    "com": "whois.verisign-grs.com",
    "net": "whois.verisign-grs.com",
    "xyz": "whois.nic.xyz",
}

RELEASE_STATUS = ("redemptionPeriod", "pendingDelete", "autoRenewPeriod")
NUMERIC_STATUS = ("pending delete", "redemption period", "auto renew period", "on hold")


# ---------------------------------------------------------------- 基础设施
def now_cst():
    return datetime.now(CST)


def ts():
    return now_cst().strftime("%Y-%m-%d %H:%M:%S")


def note(msg):
    line = "%s %s" % (ts(), msg)
    try:
        with open(LOG, "a") as f:
            f.write(line + "\n")
    except Exception:
        pass
    print(line)


def load_json(path, default):
    if not os.path.exists(path):
        return default
    try:
        with open(path) as f:
            return json.load(f)
    except Exception:
        return default


def save_json(path, obj):
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(obj, f, ensure_ascii=False, indent=2, sort_keys=True)
    os.replace(tmp, path)


def load_mail_env():
    """读 mail.env（KEY=VALUE、# 注释、可带引号），缺文件返回 {}。"""
    env = {}
    try:
        with open(MAILENV, encoding="utf-8") as f:
            for ln in f:
                ln = ln.strip()
                if not ln or ln.startswith("#") or "=" not in ln:
                    continue
                k, v = ln.split("=", 1)
                env[k.strip()] = v.strip().strip('"').strip("'")
    except Exception as e:
        note("读取 mail.env 失败：%s" % e)
    return env


def send_mail(subject, body):
    """发 QQ 邮件。凭据读 apps/ops-private/secrets/mail.env，同一套 SMTP_SSL。

    返回 True/False，不发信的原因一律落日志（凭据缺失、网络、认证失败）。
    """
    env = load_mail_env()
    host = env.get("SMTP_HOST", "")
    port = env.get("SMTP_PORT", "465")
    user = env.get("SMTP_USER", "")
    pw = env.get("SMTP_PASS", "")
    to = env.get("MAIL_TO", "")
    if not all([host, user, pw, to]):
        note("发信跳过：mail.env 缺字段（%s）" % MAILENV)
        return False
    msg = MIMEText(body or "", "plain", "utf-8")
    msg["Subject"] = Header(subject, "utf-8")
    msg["From"] = formataddr((str(Header("KJ域名监控", "utf-8")), user))
    msg["To"] = to
    try:
        ctx = ssl.create_default_context()
        with smtplib.SMTP_SSL(host, int(port), context=ctx, timeout=25) as sm:
            sm.login(user, pw)
            sm.sendmail(user, [to], msg.as_string())
        note("已发信：%s" % subject)
        return True
    except Exception as e:
        note("发信失败：%s" % e)
        return False


def alert(subject, body):
    """告警 = 落日志 + 发 QQ 邮件（沙箱内两个发信者之一，见文件头）。

    返回 True 表示邮件确实发出去了，False 表示只落了日志。
    """
    note("ALERT " + subject)
    for ln in (body or "").splitlines():
        if ln.strip():
            note("    " + ln)
    return send_mail(subject, body)


def rdap_lookup(domain, tld):
    base = RDAP_BASE.get(tld)
    if not base:
        return None, "no-rdap-endpoint"
    url = base + domain
    req = urllib.request.Request(url, headers={"User-Agent": UA, "Accept": "application/rdap+json"})
    try:
        with urllib.request.urlopen(req, timeout=25) as r:
            return json.loads(r.read().decode("utf-8", "replace")), None
    except urllib.error.HTTPError as e:
        if e.code == 404:
            return None, "404"
        return None, "http-%d" % e.code
    except Exception as e:
        return None, "error:%s" % e


def whois_lookup(domain, tld):
    srv = WHOIS_SERVER.get(tld)
    if not srv:
        return None, "no-whois-server"
    try:
        p = subprocess.run(["whois", "-h", srv, domain], capture_output=True, timeout=30)
    except Exception as e:
        return None, "error:%s" % e
    text = p.stdout.decode("utf-8", "replace")
    if "No match" in text or "NOT FOUND" in text.upper() or "Domain not found" in text:
        return None, "404"
    fields = {}
    for line in text.splitlines():
        if ":" not in line:
            continue
        k, v = line.split(":", 1)
        k, v = k.strip(), v.strip()
        if not v:
            continue
        fields.setdefault(k, []).append(v)
    if not fields:
        return None, "empty"
    return fields, None


def facts_from_rdap(d):
    st = []
    for s in d.get("status") or []:
        if s == "client transfer prohibited":
            s = "clientTransferProhibited"
        st.append(s)
    ev = {}
    for e in d.get("events") or []:
        a = e.get("eventAction")
        if a:
            ev[a] = e.get("eventDate")
    reg, expire = None, None
    for ent in d.get("entities") or []:
        roles = ent.get("roles") or []
        if "registrant" in roles:
            reg = ent.get("handle")
    registrar = None
    for ent in d.get("entities") or []:
        if "registrar" in (ent.get("roles") or []):
            vc = ent.get("vcardArray")
            if vc and len(vc) > 1:
                for f in vc[1]:
                    if f[0] == "fn":
                        registrar = f[3]
    return {
        "registered": True,
        "status": st,
        "registrar": registrar,
        "registrant": reg,
        "expiration": ev.get("expiration"),
        "registration": ev.get("registration"),
        "changed": ev.get("last changed"),
        "ns": sorted([(n.get("ldhName") or "").lower().rstrip(".") for n in (d.get("nameservers") or [])]),
        "source": "rdap",
    }


def facts_from_whois(f):
    def first(k):
        v = f.get(k)
        return v[0] if v else None

    st = [s for s in f.get("Domain Status", [])]
    st = [s.split()[0] if s else s for s in st]
    return {
        "registered": True,
        "status": st,
        "registrar": first("Registrar"),
        "registrant": first("Registry Registrant ID"),
        "expiration": first("Registry Expiry Date"),
        "registration": first("Creation Date"),
        "changed": first("Updated Date"),
        "ns": sorted([x.lower().rstrip(".") for x in f.get("Name Server", [])]),
        "source": "whois",
    }


def collect(domain, tld):
    d, err = rdap_lookup(domain, tld)
    if d:
        return facts_from_rdap(d), None
    if err == "404":
        return {"registered": False, "source": "rdap"}, None
    f, err2 = whois_lookup(domain, tld)
    if f:
        return facts_from_whois(f), None
    if err2 == "404":
        return {"registered": False, "source": "whois"}, None
    return None, "rdap=%s whois=%s" % (err, err2)


# ---------------------------------------------------------------- 分析
def parse_dt(s):
    """宽松解析 ISO8601 / RDAP 时间戳；Python 3.6 的 %z 不吃 '+00:00'，这里手工拆偏移。"""
    if not s:
        return None
    s = str(s).strip()
    if not s:
        return None
    # 统一：Z → +00:00
    if s.endswith("Z"):
        s = s[:-1]
    offset = timedelta(0)
    sign = 1
    for i, ch in enumerate(s):
        if ch in "+-" and i > 9:
            body, tail = s[:i], s[i + 1:]
            if ch == "-":
                sign = -1
            tail = tail.replace(":", "")
            if len(tail) >= 2:
                hh = int(tail[:2])
                mm = int(tail[2:4]) if len(tail) >= 4 else 0
                offset = sign * timedelta(hours=hh, minutes=mm)
            s = body
            break
    # 去掉小数秒
    frac = 0.0
    if "." in s:
        head, _, rest = s.partition(".")
        digits = ""
        for ch in rest:
            if ch.isdigit():
                digits += ch
            else:
                break
        if digits:
            frac = float("0." + digits)
        s = head
    dt = None
    for fmt in ("%Y-%m-%dT%H:%M:%S", "%Y-%m-%d %H:%M:%S", "%Y-%m-%dT%H:%M", "%Y-%m-%d"):
        try:
            dt = datetime.strptime(s, fmt)
            break
        except Exception:
            continue
    if dt is None:
        return None
    dt = dt.replace(tzinfo=timezone.utc, microsecond=int(frac * 1e6))
    return (dt - offset).astimezone(CST)


def normalize_expiration(v):
    dt = parse_dt(v)
    return dt.strftime("%Y-%m-%d %H:%M") + " (北京时间)" if dt else (v or "")


def drop_window(expiration):
    """按 .top 常见生命周期估算释放窗口：宽限期 30-45 天 + 赎回期 30 天 + pendingDelete 5 天。"""
    dt = parse_dt(expiration)
    if not dt:
        return None, None
    early = dt + timedelta(days=30 + 5)
    late = dt + timedelta(days=45 + 30 + 5)
    return early, late


def diff_events(old, new):
    """返回 [(severity, key, title, detail)]"""
    out = []
    if old is None:
        return out

    if new.get("registered") is False and old.get("registered") is not False:
        out.append(("critical", "now-unregistered",
                    "%s 已从注册库消失（现在就能注册）",
                    "RDAP/whois 已查不到该域名记录，说明它已过 pendingDelete 被删除，"
                    "任何人现在都可以注册。请立刻到注册商下单。"))
        return out

    if new.get("registered") and not old.get("registered"):
        out.append(("high", "re-registered",
                    "%s 重新出现在注册库（已被他人注册）",
                    "域名从'未注册'状态回到了已注册，通常意味着有人在抢注。"))
        return out

    old_st = {s for s in (old.get("status") or [])}
    new_st = {s for s in (new.get("status") or [])}
    for s in sorted(new_st - old_st):
        low = s.lower().replace(" ", "")
        if low in ("redemptionperiod", "pendingdelete", "autorenewperiod"):
            out.append(("high", "status:" + s,
                        "%s 进入 %s" % (new.get("_domain", ""), s),
                        "状态码 %s 表示域名正在走向删除。这是最关键的窗口期，"
                        "建议立即在注册商侧做抢注预定（backorder）。" % s))

    if old.get("registrant") and new.get("registrant") and old["registrant"] != new["registrant"]:
        out.append(("high", "registrant-change",
                    "%s 注册人变了",
                    "注册人 handle: %s → %s" % (old["registrant"], new["registrant"])))
    if old.get("registrar") and new.get("registrar") and old["registrar"] != new["registrar"]:
        out.append(("high", "registrar-change",
                    "%s 注册商变了",
                    "注册商: %s → %s" % (old["registrar"], new["registrar"])))

    oe = normalize_expiration(old.get("expiration"))
    ne = normalize_expiration(new.get("expiration"))
    if oe and ne and oe != ne:
        od, nd = parse_dt(oe), parse_dt(ne)
        if od and nd and nd > od:
            out.append(("medium", "expiry-extended",
                        "%s 到期日被延后（对方已续费）",
                        "到期日: %s → %s\n说明当前持有人续费了，这次释放周期指望不上；"
                        "继续监控即可，等下一个到期周期。" % (oe, ne)))
        else:
            out.append(("medium", "expiry-changed",
                        "%s 到期日变化",
                        "到期日: %s → %s" % (oe, ne)))

    if sorted(old.get("ns") or []) != sorted(new.get("ns") or []):
        out.append(("low", "ns-change",
                    "%s NS 变了",
                    "NS: %s → %s" % (", ".join(old.get("ns") or []) or "-",
                                     ", ".join(new.get("ns") or []) or "-")))
    return out


# ---------------------------------------------------------------- 报告
def fmt_facts(dom, f):
    lines = ["域名     : %s" % dom]
    if not f.get("registered", True):
        lines.append("状态     : 未注册（可注册！）")
        return "\n".join(lines)
    lines.append("注册商   : %s" % (f.get("registrar") or "-"))
    lines.append("注册人   : %s" % (f.get("registrant") or "-"))
    lines.append("注册时间 : %s" % (normalize_expiration(f.get("registration")) or "-"))
    lines.append("到期时间 : %s" % (normalize_expiration(f.get("expiration")) or "-"))
    lines.append("最近变更 : %s" % (normalize_expiration(f.get("changed")) or "-"))
    lines.append("状态码   : %s" % (", ".join(f.get("status") or []) or "-"))
    lines.append("NS       : %s" % (", ".join(f.get("ns") or []) or "-"))
    lines.append("数据源   : %s" % (f.get("source") or "-"))
    exp = parse_dt(f.get("expiration"))
    if exp:
        left = (exp - now_cst()).days
        lines.append("距到期   : %d 天" % left)
        early, late = drop_window(f.get("expiration"))
        if early:
            lines.append("预计释放 : %s ~ %s（按 宽限期30~45天 + 赎回30天 + 删除5天 估算）"
                         % (early.strftime("%Y-%m-%d"), late.strftime("%Y-%m-%d")))
            dl = (early - now_cst()).days
            if dl > 0:
                lines.append("距最早释放: %d 天" % dl)
    return "\n".join(lines)


def gate(cfg, st, f):
    """返回 True 表示这次要真正查询。"""
    g = cfg.get("gating") or {}
    normal_h = float(g.get("normal_interval_hours", 6))
    near_m = float(g.get("near_interval_minutes", 15))
    near_d = float(g.get("near_window_days", 45))

    last = st.get("last_query_ts")
    if not last:
        return True, "首次"
    elapsed = (now_cst() - datetime.fromtimestamp(last, CST)).total_seconds()

    near = False
    exp = parse_dt(f.get("expiration")) if f else None
    if exp and (exp - now_cst()).days <= near_d:
        near = True
    if f:
        for s in f.get("status") or []:
            if s.lower().replace(" ", "") in ("redemptionperiod", "pendingdelete", "autorenewperiod"):
                near = True
    if near:
        return elapsed >= near_m * 60, "临近释放窗口(%.0f分钟)" % near_m
    return elapsed >= normal_h * 3600, "常规(%.0f小时)" % normal_h


# ---------------------------------------------------------------- 主流程
def cmd_check(force=False):
    cfg = load_json(CONF, {"domains": []})
    st = load_json(STATE, {})
    changed_any = False

    for item in cfg.get("domains") or []:
        dom = item["name"]
        tld = item.get("tld") or dom.rsplit(".", 1)[-1]
        rec = st.get(dom) or {}
        old_facts = rec.get("facts")

        ok, why = gate(cfg, rec, old_facts)
        if not ok and not force:
            note("SKIP %s 未到查询窗口（%s）" % (dom, why))
            continue

        facts, err = collect(dom, tld)
        if not facts:
            fails = int(rec.get("fail_count", 0)) + 1
            rec["fail_count"] = fails
            rec["last_error"] = err
            st[dom] = rec
            note("WARN %s 查询失败(%d/3): %s" % (dom, fails, err))
            if fails == 3:
                alert("【域名监控故障】%s 连续 3 次查不到" % dom,
                      "域名 %s 连续 3 次查询失败，最近错误：\n%s\n\n"
                      "可能是 RDAP/whois 限速或网络问题。监控不会自动重装，"
                      "请手动跑一次：\n  /opt/ops/scripts/domain-watch.py check --force\n" % (dom, err))
            save_json(STATE, st)
            continue

        rec["fail_count"] = 0
        rec["last_query_ts"] = now_cst().timestamp()
        rec["facts"] = facts
        facts_view = dict(facts)
        facts_view["_domain"] = dom

        events = diff_events(old_facts, facts_view)
        fired = []
        alerts = rec.get("alerts") or {}
        for sev, key, title, detail in events:
            ak = sev + "|" + key
            last_sent = alerts.get(ak)
            if last_sent and (now_cst().timestamp() - last_sent) < 7 * 86400:
                note("DEDUP %s 事件 %s 7 天内已发过" % (dom, ak))
                continue
            fired.append((sev, key, title % dom if "%s" in title else title, detail))
            alerts[ak] = now_cst().timestamp()

        if fired:
            sev_rank = {"critical": 0, "high": 1, "medium": 2, "low": 3}
            fired.sort(key=lambda x: sev_rank.get(x[0], 9))
            top = fired[0][0]
            prefix = {"critical": "【立刻抢注】", "high": "【注意】",
                      "medium": "【状态变化】", "low": "【低优先】"}.get(top, "【变化】")
            subject = "%s%s 监控有变化" % (prefix, dom)
            body = []
            body.append("域名监控报告  %s" % ts())
            body.append("=" * 46)
            body.append("")
            body.append("【当前事实】")
            body.append(fmt_facts(dom, facts))
            body.append("")
            body.append("【发生的变化】")
            for sev, key, title, detail in fired:
                body.append("· [%s] %s" % (sev.upper(), title))
                for ln in detail.splitlines():
                    body.append("    " + ln)
                body.append("")
            body.append("【建议动作】")
            if top == "critical":
                body.append("1. 马上到注册商下单注册 %s（谁先付款谁拿到）。" % dom)
                body.append("2. 建议优先在 .top 官方注册商 / Gname / 阿里云万网 三处都试，速度最快的那家先落。")
                body.append("3. 抢到后立刻续 3-5 年，避免再次遗失。")
            elif top == "high":
                body.append("1. 在注册商做域名预定/抢注（backorder），提前占位。")
                body.append("2. 保持本监控运行，进入 pendingDelete 后会每 15 分钟探测一次。")
            else:
                body.append("记录即可，无需操作。")
            body.append("")
            body.append("（本告警由 /workspace/KhadaJhin/apps/ops-scripts/domain-watch.py 生成，只写日志）")
            alert(subject, "\n".join(body))
            changed_any = True
        else:
            note("OK %s 无变化" % dom)

        rec["alerts"] = alerts
        st[dom] = rec
        save_json(STATE, st)

    if not changed_any:
        note("DONE 本轮无变化")
    return 0


def cmd_status():
    cfg = load_json(CONF, {"domains": []})
    st = load_json(STATE, {})
    for item in cfg.get("domains") or []:
        dom = item["name"]
        rec = st.get(dom) or {}
        f = rec.get("facts")
        print("=" * 46)
        if not f:
            print("%s : 尚无数据（先跑一次 check --force）" % dom)
            continue
        print(fmt_facts(dom, f))
        print("上次查询 : %s" % (
            datetime.fromtimestamp(rec["last_query_ts"], CST).strftime("%Y-%m-%d %H:%M:%S")
            if rec.get("last_query_ts") else "-"))
        print("失败次数 : %d" % rec.get("fail_count", 0))
        al = rec.get("alerts") or {}
        if al:
            print("已发告警 : %s" % ", ".join(sorted(al.keys())))
    print("=" * 46)
    return 0


def main():
    argv = sys.argv[1:]
    cmd = argv[0] if argv else "check"
    force = "--force" in argv
    if cmd == "check":
        return cmd_check(force=force)
    if cmd == "status":
        return cmd_status()
    if cmd == "test-mail":
        ok = send_mail("【域名监控】测试邮件",
                       "这是一封 domain-watch.py 的自检邮件。\n"
                       "收到即说明 mail.env 与 SMTP 链路正常。\n"
                       "时间：%s" % ts())
        print("test-mail:", "OK" if ok else "FAILED（原因见日志）")
        return 0 if ok else 1
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main())
