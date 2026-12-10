#!/bin/sh
# 凭据巡检 + 自动脱敏内层脚本（在 dsh 容器内跑；2026-12-10 重写）
#
# 历史：
#   2026-11-21 从 /tmp 搬进 keep/（/tmp 容器一重启就丢，巡检会静默退出）。
#   2026-12-10 重写：原版有三个结构性缺陷，导致「每天报命中、从不修」——
#     · --apply 只把明文换成 `***`，与本机/记忆里的 ‹已脱敏› 不统一，后续比对会误判；
#     · .db 只统计不修（怕改坏 btree），于是库里的明文永远躺着；
#     · 只按 conf/secrets.list 做固定串匹配，吃不到「密码：xxx」「root/xxx」
#       这类上下文写法，也吃不到只在轨迹里出现的裸口令。
#   新版与 WorkBuddy 侧 redact.mjs 保持同一套 token（‹已脱敏›）与同一套
#   上下文规则，数据库改为「读出→脱敏→参数化写回→VACUUM→integrity_check」。
#
# 口径：
#   1. 默认只读巡检（report）；--apply 才改文件，改前一律备份。
#   2. .db 用 sqlite3 参数化 UPDATE + VACUUM，绝不 sed；改完必须 integrity_check=ok，
#      不 ok 就用备份回滚（2026-11-18 那次 sed 改坏 btree 的教训）。
#   3. 输出协议：CLEAN / TXT-<路径> <次数> / DB-HIT <路径> <次数>
MODE=${1:-report}
LIST=/tmp/secrets.list
DB=/root/.mnemon/data/default/mnemon.db
PH='‹已脱敏›'
# 2026-12-10 17:05：回滚库从 .mnemon 里搬出来 —— 原文不能躺在「被脱敏的根」里。
#   搬走后扫描器不再需要跳过它，脱敏根里也就没有盲区；它仍在 home/（六目录）内，
#   照常持久化与备份。保留期 3 天，见下面 _purge_bk()。
BK=/root/redact-rollback/$(date +%F)

[ -f "$LIST" ] || { echo "NOLIST"; exit 2; }

python3 - "$MODE" "$LIST" "$DB" "$PH" "$BK" <<'PYEOF'
import sys, os, io, json, shutil, sqlite3, re, time

MODE, LIST, DB, PH, BK = sys.argv[1:6]
APPLY = (MODE == "apply")


def _purge_bk(keep_days=3):
    """回滚库只留最近 keep_days 天：它是急救用的，不是归档。

    2026-12-10 17:05 加。理由：回滚库里放的是**脱敏前的原文**，留着越久越像在
    偷偷保存明文历史；而它所在的 home/ 每天进备份，等于每天多复制一份。
    """
    root = os.path.dirname(BK)
    if not os.path.isdir(root):
        return
    cutoff = time.time() - keep_days * 86400
    for name in os.listdir(root):
        p = os.path.join(root, name)
        if not (os.path.isdir(p) and re.fullmatch(r"\d{4}-\d{2}-\d{2}", name)):
            continue
        if os.path.getmtime(p) < cutoff:
            shutil.rmtree(p, ignore_errors=True)


_purge_bk()

ROOT = "/root/.mnemon"
# 2026-12-10 终检补：原版只扫 ROOT 单根，keep 侧日志、cc-safety-net 轨迹、
# CodeBuddy 配置层全在覆盖外 —— 结构性盲区（这些目录正是历史上出过明文的地方）。
# 改「多根 + 分级」：
#   APPLY 根：可再生的文本/日志，允许自动改写
#   WATCH 根：可能是用户正在用的活文件（脚本/工具参数），只统计不落刀
ROOTS_APPLY = [
    "/root/.mnemon",
    "/root/.cc-safety-net/logs",
]
ROOTS_WATCH = [
    # 2026-12-10 16:40 按用户口径清空：脱敏只管「会跨端流动的记忆与轨迹」。
    #   /tmp                  —— 已清零，且非持久层（重启即丢，没有留凭据的耐久性）
    #   /root/.codebuddy      —— 沙箱里根本没建（之前 redact:coverage 一直报「未建」）
    #   /root/.local/share    —— 108M 全是 billion-context / NuGet / apktool 缓存
    # 保留这两条为空列表而★不是删掉变量★：以后要加回来只需填名字，巡检口径不用改。
]

# ---------- 1. 规则（与 WorkBuddy side redact.mjs 对齐） ----------
LABEL = r'(?<![A-Za-z])(?:密码|口令|password|passwd|pwd)\s*(?:已|被)?\s*(?:重置为|重置成|重设为|改成|改为|设为|设置为|是|为|[:：=])?\s*'
VALUE = r'(?!\.)[A-Za-z0-9!@#$%^&*._+-]{4,64}'
TECH = {"securitycenter2","securitycenter","cimv2","subscription","default",
        "standardcimv2","wmi","directory","rsop","policy","hardware","applications"}


def _pw_label(m):
    """password-label 的替换器（2026-12-10 15:55 从匿名 lambda 提出来）。

    为什么要单独写：中文分词词典把「密码」本身当词条收录，后面跟的是**词频**，
    于是每轮扫描都在 /tmp/dy/.../jieba/ 下报 11 处命中，日志永远写着
    「另有 2 处 WATCH 只读命中」—— 这种永久噪声会训练人忽略告警，是真缺陷。
    （上一轮加的固定串词边界只作用于 SECRETS 路径，管不到 RULES 这条。）

      dict.txt : 密码 1023 n        -> 纯整数 + 行尾词性标签
      idf.txt  : 密码 13.2785483    -> 纯小数（含小数点）+ 行尾为空
    这两种判为词频/权重表，跳过。真正的「密码：<样例>」「密码 <样例>」行尾
    没有词性标签、也不是小数，照旧命中，不产生盲区。
    """
    v = m.group(2)
    if not re.search(r'[\d!@#$%^&*]', v):
        return None
    tail = m.string[m.end():].split("\n", 1)[0]
    if re.fullmatch(r"\d+", v) and re.fullmatch(r"[ \t]+[A-Za-z]{1,4}[ \t]*", tail):
        return None      # dict.txt：词条 + 整数词频 + 词性
    if re.fullmatch(r"\d+\.\d+", v) and re.fullmatch(r"[ \t]*", tail):
        return None      # idf.txt：词条 + 浮点权重
    return m.group(1) + PH

RULES = [
    # (name, compiled regex, replacer(groupdict-like) -> str or None if no change)
    ("user/pass",
     re.compile(r'(?<![/\w])((?:root|admin|ubuntu|centos|debian)\s*[/:：]\s*)([A-Za-z0-9]{4,24})(?!\w)', re.I),
     lambda m: (m.group(1) + PH) if (re.search(r'\d', m.group(2)) and m.group(2).lower() not in TECH) else None),
    ("password-wrapped",
     re.compile('(%s)([*`]{1,3})(%s)([*`]{1,3})' % (LABEL, VALUE), re.I),
     lambda m: (m.group(1) + m.group(2) + PH + m.group(4)) if re.search(r'[\d!@#$%^&*]', m.group(3)) else None),
    ("password-label",
     re.compile('(%s)(%s)' % (LABEL, VALUE), re.I),
     _pw_label),
    ("token-literal",
     re.compile(r'\b(?:sk-[A-Za-z0-9_-]{16,}|ghp_[A-Za-z0-9]{20,}|gho_[A-Za-z0-9]{20,}|glpat-[A-Za-z0-9_-]{16,})\b'),
     lambda m: PH),
    ("key-assign",
     re.compile(r'((?:api[_-]?key|access[_-]?token|token|secret)\s*[:：=]\s*)([A-Za-z0-9._\-+/=]{12,})', re.I),
     lambda m: m.group(1) + PH),
]

def load_secrets():
    vals = []
    try:
        with io.open(LIST, encoding="utf-8", errors="replace") as f:
            for line in f:
                v = line.strip()
                if v and not v.startswith("#") and len(v) >= 5:
                    vals.append(v)
    except Exception:
        pass
    # 长值优先，避免短口令先替换后破坏长口令的匹配
    return sorted(set(vals), key=len, reverse=True)

SECRETS = load_secrets()

def redact(text):
    """返回 (new_text, hit_count)。两轮：上下文规则 + 已知值无条件清除。"""
    out = text
    hits = 0
    for name, rx, fn in RULES:
        def _sub(m):
            nonlocal hits
            r = fn(m)
            if r is None or r == m.group(0):
                return m.group(0)
            hits += 1
            return r
        out = rx.sub(_sub, out)
    for s in SECRETS:
        # 2026-12-10 终检：原来是纯 substring 计数，在中文分词词典
        # （/tmp/dy/app/语痕速析/_internal/jieba/dict.txt 这类词频表）里把
        # 数字词频当成口令，实测误报 11 处、把「干净」判成「发现待处理」。
        # 加词边界：左右紧邻不得是字母/数字。password=<样例>、root/<样例>、
        # "<样例>" 仍然命中；夹在更长数字串中间的片段不再算。
        # 注意：注释里绝不能写字面口令——脚本会被同步/备份扩散，注释同样算泄露。
        _rx = re.compile(r'(?<![0-9A-Za-z])' + re.escape(s) + r'(?![0-9A-Za-z])')
        out, c = _rx.subn(PH, out)
        hits += c
    return out, hits

# ---------- 2. 文本层（多根；2026-12-10 改造）----------
TEXT_EXT = (".md", ".json", ".txt", ".yml", ".yaml")
out_lines = []
n_files_changed = 0
n_text_hits = 0
n_watch_hits = 0

def _scan(root, apply_it):
    """apply_it=True 才会写盘；False 只回报 WATCH-HIT。返回 (changed, hits, watch)"""
    global n_files_changed, n_text_hits, n_watch_hits
    if not os.path.isdir(root):
        return
    for dp, dn, fn in os.walk(root):
        # _redact-backup 是旧位置（已废弃，见 17:05 那条注释）。留着这条以防老容器/老镜像
        # 里还有残留 —— 但新回滚库在 /root/redact-rollback，本函数根本走不到，不存在盲区。
        if "_redact-backup" in dp or "/node_modules" in dp or "/.git/" in dp:
            dn[:] = []
            continue
        for name in fn:
            if not name.endswith(TEXT_EXT):
                continue
            p = os.path.join(dp, name)
            try:
                if os.path.getsize(p) > 20 * 1024 * 1024:
                    continue
                with io.open(p, encoding="utf-8", errors="surrogateescape", newline="") as f:
                    t = f.read()
            except Exception:
                continue
            new, hits = redact(t)
            if hits == 0 or new == t:
                continue
            if not apply_it:
                out_lines.append("WATCH-%s %d" % (p, hits))
                n_watch_hits += hits
                continue
            if p.endswith(".json"):
                try:
                    json.loads(new)
                except Exception:
                    out_lines.append("SKIP-JSON %s (脱敏后不可解析)" % p)
                    continue
            rel = os.path.relpath(p, root)
            dst = os.path.join(BK, os.path.dirname(rel))
            try:
                os.makedirs(dst, exist_ok=True)
                shutil.copy2(p, os.path.join(BK, rel))
            except Exception:
                pass
            try:
                with io.open(p, "w", encoding="utf-8", errors="surrogateescape", newline="") as f:
                    f.write(new)
                out_lines.append("TXT-%s %d" % (p, hits))
                n_files_changed += 1
                n_text_hits += hits
            except Exception as e:
                out_lines.append("ERR-WRITE %s (%s)" % (p, e))

for _r in ROOTS_APPLY:
    _scan(_r, True)
for _r in ROOTS_WATCH:
    _scan(_r, False)

# ---------- 3. 数据库层 ----------
db_hits = 0
if os.path.exists(DB):
    DB_TARGETS = [("insights", "content"), ("insights", "entities"), ("oplog", "detail")]
    try:
        conn = sqlite3.connect(DB)
        cur = conn.cursor()
        before = cur.execute("PRAGMA integrity_check").fetchone()[0]
        tables = {r[0] for r in cur.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        rows_changed = 0
        if APPLY:
            os.makedirs(BK, exist_ok=True)
            try:
                shutil.copy2(DB, os.path.join(BK, "mnemon.db"))
            except Exception:
                pass
        for t, col in DB_TARGETS:
            if t not in tables:
                continue
            rows = cur.execute("SELECT rowid, %s FROM %s" % (col, t)).fetchall()
            for rid, v in rows:
                if v is None or v == "":
                    continue
                if not isinstance(v, str):
                    v = str(v)
                new, hits = redact(v)
                if hits == 0 or new == v:
                    continue
                db_hits += hits
                rows_changed += 1
                if APPLY:
                    cur.execute("UPDATE %s SET %s=? WHERE rowid=?" % (t, col), (new, rid))
        if APPLY and rows_changed > 0:
            conn.commit()
            cur.execute("VACUUM")   # UPDATE 后旧值仍留在空闲页，只有 VACUUM 能真正抹掉
            conn.commit()
        after = cur.execute("PRAGMA integrity_check").fetchone()[0]
        if APPLY and after != "ok":
            # 库坏了就回滚 —— 宁可留着明文，也不能毁掉记忆库
            try:
                shutil.copy2(os.path.join(BK, "mnemon.db"), DB)
                out_lines.append("DB-ROLLBACK %s integrity %s -> restored" % (DB, after))
                db_hits = 0
            except Exception:
                out_lines.append("DB-ROLLBACK-FAIL %s integrity=%s" % (DB, after))
        elif db_hits > 0:
            out_lines.append("DB-HIT %s %d (integrity %s->%s)" % (DB, db_hits, before, after))
        conn.close()
    except Exception as e:
        out_lines.append("DB-ERR %s (%s)" % (DB, e))

# ---------- 4. 输出 ----------
if not out_lines:
    print("CLEAN")
else:
    for l in out_lines:
        print(l)
PYEOF
exit 0