#!/bin/bash
# 凭据巡检（2026-11-17 建立；2026-11-19 改造）
#
# 改造原因：旧版用 `grep -rl` + `sed -i` 扫 /root/.mnemon 全目录，把二进制
#   mnemon.db 也改了（2026-11-18 20:23 命中 2 处 → 该库 integrity_check 报 7 页 btree 错误）。
#
# 新规则（重要）：
#   1. 默认「只读巡检」，只把命中写进日志，不改任何文件；要改必须显式传 --apply。
#   2. 只改文本（*.md/*.json/*.txt/*.yml/*.yaml），**.db 一律不碰**。
#   3. 数据库命中只统计处数并告警；真要清库请用 sqlite3 + REPLACE()，并先备份。
#   4. 不发提醒，结果只在 keep/logs/secret-scan.log。
set -u
K=${KJ_ROOT:-/workspace/KhadaJhin}
LOG=$K/keep/logs/secret-scan.log
LIST=$K/conf/secrets.list
MODE=report
[ "${1:-}" = "--apply" ] && MODE=apply

[ -f "$LIST" ] || { echo "$(date '+%F %T') 无 $LIST，跳过" >> "$LOG"; exit 0; }

# 2026-11-21 修：内层脚本原先放在 /tmp/scan-inner.sh，容器一重启就没了，而这里的
# `|| exit 0` 让它静默退出（rc=0、日志不写一行），巡检只能靠日志变陈旧才发现。
# 现在：脚本放 keep/（持久），缺了就写 FAIL 行并返回非 0，让巡检立刻看见。
INNER=$K/keep/secret-scan-inner.sh
[ -f "$INNER" ] || { echo "$(date '+%F %T') FAIL 缺内层脚本 $INNER，本轮未扫描" >> "$LOG"; exit 1; }
docker cp "$LIST" dsh:/tmp/secrets.list >/dev/null 2>&1 || { echo "$(date '+%F %T') FAIL 注入清单失败，本轮未扫描" >> "$LOG"; exit 1; }
docker cp "$INNER" dsh:/tmp/scan-inner.sh >/dev/null 2>&1 || { echo "$(date '+%F %T') FAIL 内层脚本注入失败，本轮未扫描" >> "$LOG"; exit 1; }

OUT=$(docker exec dsh sh /tmp/scan-inner.sh "$MODE" 2>/dev/null)

if [ "$OUT" = "CLEAN" ]; then
  echo "$(date '+%F %T') 干净（$MODE，未发现明文凭据）" >> "$LOG"
  exit 0
fi
# 内层没输出 = 扫描实际没跑（容器没起、python 崩了等），不能当干净处理
if [ -z "$OUT" ]; then
  echo "$(date '+%F %T') FAIL 内层无输出（扫描未执行？dsh 容器状态异常）" >> "$LOG"
  exit 1
fi

TXT=$(echo "$OUT" | grep -c '^TXT-' || true)
DBHIT=$(echo "$OUT" | grep -c '^DB-HIT' || true)
{
  echo "$(date '+%F %T') 命中文本 $TXT 条、数据库 $DBHIT 条（模式 $MODE）"
  echo "$OUT" | sed 's/^/  /'
  [ "$DBHIT" -gt 0 ] && echo "  ⚠️ 数据库命中未自动处理：请先 cp 备份，再用 sqlite3 UPDATE ... REPLACE() 清理"
} >> "$LOG"
# 有命中是"巡检结果"，不是"脚本失败"：结尾显式 exit 0，别让最后一条 [ ] 的假值
# 把退出码带成 1（cron 与调用方会误以为脚本挂了）。
exit 0
