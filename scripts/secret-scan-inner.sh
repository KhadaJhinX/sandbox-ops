#!/bin/sh
# 凭据巡检内层脚本（在 dsh 容器内跑；2026-11-21 重建）
#
# 背景：原版是 /tmp/scan-inner.sh —— 放在 /tmp，容器一重启就没了，
#   而外层 secret-scan.sh 写的是 `docker cp /tmp/scan-inner.sh … || exit 0`，
#   于是 2026-11-20 17:21 容器重启后，每天 06:00 的巡检变成"静默退出"：
#   rc=0、日志一行不写、巡检只看到日志 27 小时没更新。现在脚本搬进 keep/（持久），
#   外层缺文件时也改成写 FAIL 行而不是静默退出。
#
# 口径（沿用 2026-11-19 定稿）：
#   1. 默认只读巡检；--apply 才改文件。
#   2. 只改文本（.md/.json/.txt/.yml/.yaml），**.db 一律不碰** —— 2026-11-18 旧版用
#      sed 改过二进制 mnemon.db，把 btree 弄坏了 7 页，这条是血的教训。
#   3. 输出协议：CLEAN / TXT-<路径> <命中行数> / DB-HIT <路径> <命中次数>
#
MODE=${1:-report}
LIST=/tmp/secrets.list
[ -f "$LIST" ] || { echo "NOLIST"; exit 2; }

PAT=/tmp/.secpat.$$
grep -v '^[[:space:]]*#' "$LIST" 2>/dev/null | sed '/^[[:space:]]*$/d' > "$PAT"
if [ ! -s "$PAT" ]; then rm -f "$PAT"; echo CLEAN; exit 0; fi

OUT=/tmp/.secout.$$
: > "$OUT"
FILES=/tmp/.secfiles.$$
find /root/.mnemon -type f \
     \( -name '*.md' -o -name '*.json' -o -name '*.txt' -o -name '*.yml' -o -name '*.yaml' \) \
     -size -20M 2>/dev/null > "$FILES"

while IFS= read -r f; do
  [ -f "$f" ] || continue
  n=$(grep -a -F -f "$PAT" -c -- "$f" 2>/dev/null)
  n=${n:-0}
  if [ "$n" -gt 0 ]; then
    echo "TXT-$f $n" >> "$OUT"
    if [ "$MODE" = apply ]; then
      # 逐条替换成 ***（用 -F 固定串，避免密码里的正则元字符被解释）
      while IFS= read -r p; do
        [ -n "$p" ] || continue
        grep -a -q -F -- "$p" "$f" 2>/dev/null && \
          python3 - "$f" "$p" <<'PYEOF' 2>/dev/null
import sys
f, p = sys.argv[1], sys.argv[2]
try:
    b = open(f, 'rb').read()
except Exception:
    sys.exit(0)
t = b.decode('utf-8', 'surrogateescape').replace(p, '***')
open(f, 'wb').write(t.encode('utf-8', 'surrogateescape'))
PYEOF
      done < "$PAT"
    fi
  fi
done < "$FILES"

# 数据库只统计不平仓（改二进制 DB 会毁 btree）
while IFS= read -r dbf; do
  [ -f "$dbf" ] || continue
  n=$(grep -a -o -F -f "$PAT" -- "$dbf" 2>/dev/null | wc -l)
  [ "${n:-0}" -gt 0 ] && echo "DB-HIT $dbf $n" >> "$OUT"
done <<EOF2
$(find /root/.mnemon -type f -name '*.db' 2>/dev/null)
EOF2

if [ -s "$OUT" ]; then cat "$OUT"; else echo CLEAN; fi
rm -f "$PAT" "$OUT" "$FILES"
exit 0
