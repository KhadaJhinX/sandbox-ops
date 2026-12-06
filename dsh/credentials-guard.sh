#!/bin/bash
# credentials 文件启动守卫（2026-11-20 新增，2026-11-20 19:45 修复）
#
# 背景：2026-11-20 18:27–18:32，dsh 每 45 秒崩一次并重启，共 7 次。
#   根因是 /opt/dsh/home/.credentials.yaml 在被改写的中途被读到 —— GEMINI_ACCOUNT
#   那段值是整段 JSON，写盘若在换行处被打断，YAML 就变成「引号未闭合 + 裸行 https://」，
#   解析器把 https 当成重复键 → DUPLICATE_KEY at line 44/45 → credentials 插件起不来
#   → 1 required plugin did not activate。该文件由 DSH 自身高频重写，任何一次写盘被
#   中断都会复发，而 supervise.sh 的旧 while 循环只会无脑重启，越重启越糟。
#
# 2026-11-20 19:45 修复：原版用 python3 + pyyaml 校验，但镜像里根本没有 pyyaml
#   （python3 有、yaml 模块没有），于是每次都在 "SKIP: 无 pyyaml" 处静默退出 ——
#   守卫从来没生效过，18:27 那次事故它一点忙都没帮上。
#   现改用容器自带的 node + /opt/dsh/node_modules/yaml（与 DSH 解析器同一套规则），
#   校验口径和 DSH 完全一致，不会再出现「守卫说合法、DSH 说非法」的分歧。
#
# 职责：拉起 web 之前校验一次；非法就回滚到最后一份合法快照，再放行。
#   合法快照 = /opt/dsh/home/.credentials.yaml.ok（每次校验通过时刷新）。
#   第一次运行若还没有 .ok，则从现有备份里挑一份合法的做基线。
# 退出码恒为 0（绝不阻塞启动）。
set -u
F=/opt/dsh/home/.credentials.yaml
OK=$F.ok
LOG=/opt/dsh/credentials-guard.log
CHECK=/opt/dsh/home/tools/yamlcheck.mjs
NODE=/usr/local/bin/node
say(){ echo "$(date '+%F %T') $*" >> "$LOG" 2>/dev/null || true; }

# 校验器不在就静默跳过（守卫不能因为自己的依赖缺失而挡住启动）
[ -x "$NODE" ] && [ -f "$CHECK" ] || { say "SKIP: 校验器缺失 ($CHECK)"; exit 0; }
[ -f "$F" ] || { say "SKIP: 凭据文件不存在"; exit 0; }

valid() { "$NODE" "$CHECK" "$1" >/dev/null 2>&1; }

if valid "$F"; then
  cp -f "$F" "$OK" 2>/dev/null || true
  say "OK 当前文件合法，快照已刷新"
  exit 0
fi

say "BAD 当前 credentials.yaml 非法：$("$NODE" "$CHECK" "$F" 2>&1 | head -1)"
if [ -f "$OK" ] && valid "$OK"; then
  cp -f "$OK" "$F" && chmod 600 "$F" 2>/dev/null
  say "ROLLBACK 已用 .ok 覆盖"
  exit 0
fi
for b in $(ls -t "$F".bak-* 2>/dev/null); do
  if valid "$b"; then
    cp -f "$b" "$F" && chmod 600 "$F" 2>/dev/null
    cp -f "$b" "$OK" 2>/dev/null
    say "ROLLBACK 已用备份 $(basename "$b") 覆盖"
    exit 0
  fi
done
say "FAIL 无任何合法副本可回滚；保持原样让 DSH 自己报错"
exit 0