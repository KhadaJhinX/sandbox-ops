#!/usr/bin/env python3
# 宿主侧明文巡检（只读、只统计、绝不改文件）
#
# 为什么需要它：内层 secret-scan-inner.sh 在 dsh 容器里跑，只看得到 /root(.mnemon 等)
# 和 bind 进来的 /opt/dsh；而 **apps/ 下的服务工程、legacy 脚本、ops 笔记完全看不到**。
# 2026-12-10 终检正是在这里发现 devtop-deploy/docker-compose.yml 注释里写着 Web 口令
# 和 SSH 口令（该文件会进每日备份包，本地 7 份 + OneDrive 7 份）。
# 口径：只写日志。apps/ 里的 .env / ACCOUNTS.md / *credentials* 是**设计上**要放真值的地方，
#       不能自动改（改了服务就起不来）；脚本类（.sh/.py/.js）出现明文才是真缺陷。
#
# 输出协议（供 healthcheck 消费）：
#   SUMMARY <文件数> <命中总数> <脚本类命中数>
#   HOST-<路径> <次数>
import os, re, sys, collections

K = "/workspace/KhadaJhin"
LIST = K + "/conf/secrets.list"
PRUNE = {"node_modules", ".git", ".next", "dist", "build", "vendor", "__pycache__",
         ".venv", "venv", "site-packages", ".pnpm-store", ".cache", ".pydeps",
         "mysql", "mysql-dump", "shots", "models", "_redact-backup"}
TEXT_EXT = {".md", ".json", ".txt", ".yml", ".yaml", ".log", ".jsonl", ".sh",
            ".py", ".js", ".ts", ".conf", ".ini", ".toml", ".sql", ".csv",
            ".xml", ".html", ".htm", ".ps1", ".bat", ".cmd"}
SCRIPT_EXT = {".sh", ".py", ".js", ".ts", ".ps1", ".bat", ".cmd"}
MAXSZ = 2 * 1024 * 1024
EXEMPT = (".env", "ACCOUNTS.md", "SECURITY-CHANGELOG.md", "credentials",
          "INITIAL_ADMIN_PASSWORD")

# 例外：有些目录本身就是「凭据工作区」（账号库、密钥库），里面的明文是业务数据而非泄露，
# 删了业务就没了。用 KJ_CRED_DIRS 声明（冒号分隔的绝对路径）：
#   KJ_CRED_DIRS="/workspace/x/apps/account-lab" python3 secret-scan-host.py
# 处理方式：单独计数、不计入泄露数，但照旧打印（EXEMPT-* 行 + SUMMARY 末两位），不做扫描盲区。
EXEMPT_DIRS = tuple(d for d in os.environ.get("KJ_CRED_DIRS", "").split(":") if d)

secrets = []
for line in open(LIST, encoding="utf-8", errors="ignore"):
    s = line.strip()
    if s and not s.startswith("#"):
        secrets.append(s)
pats = [re.compile(r"(?<![0-9A-Za-z])" + re.escape(s) + r"(?![0-9A-Za-z])") for s in secrets]

per_file = collections.Counter()
ex_files = collections.Counter()
for root in (K + "/apps", K + "/keep", K + "/bin"):
    for dp, dn, fn in os.walk(root):
        dn[:] = [d for d in dn if d not in PRUNE]
        _ex = any(dp == e or dp.startswith(e + "/") for e in EXEMPT_DIRS)
        for name in fn:
            ext = os.path.splitext(name)[1].lower()
            if ext not in TEXT_EXT:
                continue
            if any(e in name for e in EXEMPT):
                continue
            p = os.path.join(dp, name)
            try:
                if os.path.getsize(p) > MAXSZ:
                    continue
                txt = open(p, "rb").read().decode("utf-8", errors="ignore")
            except Exception:
                continue
            n = sum(len(rx.findall(txt)) for rx in pats)
            if n:
                (ex_files if _ex else per_file)[p] = n

scripts = sum(c for f, c in per_file.items() if os.path.splitext(f)[1].lower() in SCRIPT_EXT)
print(f"SUMMARY {len(per_file)} {sum(per_file.values())} {scripts} "
      f"{len(ex_files)} {sum(ex_files.values())}")
for f, c in per_file.most_common(20):
    print(f"HOST-{f} {c}")
for f, c in ex_files.most_common(10):
    print(f"EXEMPT-{f} {c}")
