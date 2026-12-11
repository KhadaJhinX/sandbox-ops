#!/bin/bash
# 业务目录完整性闸门（2026-11-16 建立）
#
# 背景：2026-11-16 11:00 YOUR_DOMAIN 突然 500，原因是 Blog 插件
# zibll_Add_ons_MJ/inc/options/core.php 从磁盘上消失了；而备份脚本当时写的
# --exclude='core.*' 又把它排除在增量包外 —— 「线上缺文件 + 备份也缺」双杀，
# 直到访问报错才发现。这个脚本专防这一类：
# 用基线清单（app / 字节数 / 相对路径）比对当前磁盘，谁少了、谁被清空立刻报。
#
# 用法：
#   manifest-check.sh gen    重建基线（每周日 05:10）
#   manifest-check.sh check  比对基线（每天 healthcheck 内）
# 退出码：check 有问题 = 1，正常 = 0。
#
# 2026-11-17 加固 / 2026-11-18 补一条：scan() 排除四类「非业务文件」——
#   1) OS 垃圾：.DS_Store / Thumbs.db / desktop.ini
#   2) 运行时日志：*.log、data/logs/*
# 2026-12-11 补：轮转日志 *.log.N 此前漏排除 —— `! -name "*.log"` 只匹配以 .log 结尾的，
#   pay_hub.log.2/.3 被轮转清掉后触发 MISSING=2 误报（6734 vs 6736）。已加 ! -name "*.log.[0-9]*"。
#   3) SQLite 瞬时文件：*-wal / *-shm / *-journal（checkpoint 时会被截为 0 或
#      消失，实测 17:21 触发过一次 ZEROED 假阳性）
# 原因：这些不是业务文件，却会被 find 扫进基线，一旦清理/轮转就触发「缺失/
# 清零」→ check FAIL；而 check 失败时按设计不重建基线（防「线上缺文件」被
# 洗白）→ 形成死锁。注意 composer.lock 是真实文件，不可用 *.lock 一刀切。
set -u
export LC_ALL=C
B=${KJ_ROOT:-/workspace/KhadaJhin}
M=$B/keep/manifest
BASE=$M/apps.manifest
LOG=$B/keep/logs/manifest-check.log
APPS="Blog_Hub Nav_Hub Pay_Hub Study_Hub Cloud_Hub Token_Hub"
mkdir -p "$M"

scan() {
  for a in $APPS; do
    d=$B/apps/$a
    [ -d "$d" ] || continue
    ( cd "$d" && find . -type f \
        ! -path "*/.git/*" ! -path "*/node_modules/*" ! -path "*/__pycache__/*" \
        ! -path "*/.venv/*" ! -path "*/data/backup/*" ! -path "*/data/backups/*" \
        ! -path "*/data/logs/*" \
        ! -name "*.log" ! -name "*.log.[0-9]*" ! -name ".DS_Store" ! -name "Thumbs.db" ! -name "desktop.ini" \
        ! -name "*-wal" ! -name "*-shm" ! -name "*-journal" \
        ! -name "*.bak" ! -name "*.bak-*" ! -name "*.bak.*" ! -name "*.orig" ! -name "*~" \
        -printf "$a\t%s\t%p\n" 2>/dev/null )
  done | sort -t$'\t' -k1,1 -k3,3
}

case "${1:-check}" in
  gen)
    scan > "$BASE.new" && mv "$BASE.new" "$BASE"
    n=$(wc -l < "$BASE")
    echo "$(date '+%F %T') baseline regenerated: $n files" | tee -a "$LOG"
    ;;
  check)
    if [ ! -f "$BASE" ]; then
      echo "$(date '+%F %T') NO BASELINE, skip" >> "$LOG"; exit 0
    fi
    scan > "$M/.cur"
    # 丢失 = 基线有 (app,path)，当前没有
    cut -f1,3 "$BASE" > "$M/.b"
    cut -f1,3 "$M/.cur" > "$M/.c"
    miss=$(comm -23 "$M/.b" "$M/.c")
    # 清零 = 当前 size=0 而基线 size!=0（同 app,path）
    zero=$(awk -F'\t' 'NR==FNR{z[$1"\t"$3]=$2; next} ($1"\t"$3) in z && $2=="0" && z[$1"\t"$3]!="0" {print $1"\t"$3}' "$BASE" "$M/.cur")
    n_miss=$(printf '%s' "$miss" | grep -c . || true)
    n_zero=$(printf '%s' "$zero" | grep -c . || true)
    n_cur=$(wc -l < "$M/.cur")
    if [ "$n_miss" -gt 0 ] || [ "$n_zero" -gt 0 ]; then
      echo "$(date '+%F %T') FAIL missing=$n_miss zeroed=$n_zero current=$n_cur" | tee -a "$LOG"
      [ "$n_miss" -gt 0 ] && printf '%s\n' "$miss" | head -30 | sed 's/^/  MISSING /' | tee -a "$LOG"
      [ "$n_zero" -gt 0 ] && printf '%s\n' "$zero" | head -30 | sed 's/^/  ZEROED  /' | tee -a "$LOG"
      rm -f "$M/.b" "$M/.c" "$M/.cur"
      exit 1
    fi
    rm -f "$M/.b" "$M/.c" "$M/.cur"
    echo "$(date '+%F %T') OK files=$n_cur" >> "$LOG"
    exit 0
    ;;
  *) echo "usage: $0 gen|check"; exit 2 ;;
esac
