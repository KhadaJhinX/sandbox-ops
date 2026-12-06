#!/bin/bash
# patch-auto-continue.sh —— 插件升级/重装后自动恢复冷读上限（2026-11-29）
# 背景：dsh-client-auto-continue 启动时会冷读最多 STORED_SWEEP_READ_LIMIT 个已存会话，
#       默认 32。本机有 7 个 14-71MB 的巨型会话，32 个会把 2GB V8 老年代打满
#       （dsh-web.log 历史上 7 次 Ineffective mark-compacts / heap OOM）。
#       改成 8 后实测：启动 0 OOM、0 ERR_MODULE，auto-continue 续跑照常。
# 注意：这是**插件**源码（node_modules 下），不是 DSH 本体；pnpm 重装 / dshmarket
#       升级该插件会覆盖它，所以每次升级后跑一次本脚本（本地用 winget/桌面版同理传路径参数）。
set -u
T="${1:-/opt/dsh/home/profiles/web/node_modules/dsh-client-auto-continue/lib/index.js}"
[ -f "$T" ] || { echo "skip: $T not found"; exit 0; }
if grep -q 'STORED_SWEEP_READ_LIMIT = 8;' "$T"; then echo "already 8"; exit 0; fi
cp -a "$T" "$T.bak-32to8-$(date +%Y%m%d-%H%M%S)"
python3 - "$T" <<'PY'
import io, sys
p = sys.argv[1]
s = io.open(p, encoding="utf-8").read()
old = "var STORED_SWEEP_READ_LIMIT = 32;"
new = "var STORED_SWEEP_READ_LIMIT = 8; // 32->8: 冷读巨型会话会打满 2GB 老年代（历史 7 次 OOM），8 个足以恢复最近中断"
n = s.count(old)
if n == 1:
    io.open(p, "w", encoding="utf-8").write(s.replace(old, new, 1))
    print("patched -> 8")
else:
    print("pattern count", n, "-> no change")
PY