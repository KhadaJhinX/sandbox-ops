#!/bin/bash
# 凭据巡检（2026-11-17 建立；2026-11-19 改造）
#
# 改造原因：旧版用 `grep -rl` + `sed -i` 扫 /root/.mnemon 全目录，把二进制
#   mnemon.db 也改了（2026-11-18 20:23 命中 2 处 → 该库 integrity_check 报 7 页 btree 错误）。
#
# 新规则（2026-12-10 定稿：从「只报警」升级为「自动修」）：
#   1. 默认 apply —— 发现明文即修（内层先备份到 .mnemon/_redact-backup/<日期>/）。
#      要只看不改时显式传 --report。
#   2. 文本（*.md/*.json/*.txt/*.yml/*.yaml）改成统一占位符 ‹已脱敏›（与 WorkBuddy
#      侧 redact.mjs 同一 token），不再是 `***`，这样三端比对不会误判。
#   3. .db 改走 sqlite3 参数化 UPDATE + VACUUM（不再永远跳过），改完 integrity_check
#      必须 ok，不 ok 就自动回滚 —— 保住「绝不毁库」这条底线。
#   4. 匹配规则与本机对齐：已知清单 + 上下文（密码:/root:/token 等），能吃到轨迹里的裸口令。
#   5. 不发提醒，结果只在 keep/logs/secret-scan.log。
set -u
K=/workspace/KhadaJhin
LOG=$K/keep/logs/secret-scan.log
LIST=$K/conf/secrets.list
MODE=apply
[ "${1:-}" = "--report" ] && MODE=report

[ -f "$LIST" ] || { echo "$(date '+%F %T') 无 $LIST，跳过" >> "$LOG"; exit 0; }

# ---------- 宿主文本层（2026-12-10 新增；只读、只记录，绝不改文件）----------
# 内层脚本在 dsh 容器里，看到的只有 /root 和 bind 进来的 /opt/dsh；
# apps/ 下的服务工程、legacy 脚本、ops 笔记它完全看不到 —— 2026-12-10 就是在这一层
# 发现 devtop-deploy/docker-compose.yml 注释里写着口令（该文件会进每日备份包）。
# 这一层**只写日志不落刀**：apps/ 里的 .env / ACCOUNTS.md 是设计上要放真值的地方，
# 自动改写会让服务起不来。真缺陷（脚本类 .sh/.py/.js 里的明文）由人来看这份日志。
_HL=$K/keep/logs/secret-scan-host.log
if [ -f "$K/keep/secret-scan-host.py" ]; then
  _HO=$(timeout 120 python3 "$K/keep/secret-scan-host.py" 2>/dev/null)
  if [ -n "$_HO" ]; then
    { echo "$(date '+%F %T') $(echo "$_HO" | grep '^SUMMARY ')"; echo "$_HO" | grep '^HOST-' | head -20; } > "$_HL"
  else
    echo "$(date '+%F %T') SUMMARY 0 0 0 (扫描无输出，需人工确认)" > "$_HL"
  fi
fi


# 2026-11-21 修：内层脚本原先放在 /tmp/scan-inner.sh，容器一重启就没了，而这里的
# `|| exit 0` 让它静默退出（rc=0、日志不写一行），巡检只能靠日志变陈旧才发现。
# 现在：脚本放 keep/（持久），缺了就写 FAIL 行并返回非 0，让巡检立刻看见。
INNER=$K/keep/secret-scan-inner.sh
[ -f "$INNER" ] || { echo "$(date '+%F %T') FAIL 缺内层脚本 $INNER，本轮未扫描" >> "$LOG"; exit 1; }
docker cp "$LIST" dsh:/tmp/secrets.list >/dev/null 2>&1 || { echo "$(date '+%F %T') FAIL 注入清单失败，本轮未扫描" >> "$LOG"; exit 1; }
docker cp "$INNER" dsh:/tmp/scan-inner.sh >/dev/null 2>&1 || { echo "$(date '+%F %T') FAIL 内层脚本注入失败，本轮未扫描" >> "$LOG"; exit 1; }

OUT=$(docker exec dsh sh /tmp/scan-inner.sh "$MODE" 2>/dev/null)
# 2026-12-10 16:20：注入文件用完即删。secrets.list 是明文凭据清单，扫描器本体也不需要
# 留在容器里；/tmp 既非持久层也不在备份范围，留着只有坏处（还会被 tree:tmp 判成残留）。
docker exec dsh rm -f /tmp/secrets.list /tmp/scan-inner.sh >/dev/null 2>&1 || true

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
WATCHN=$(echo "$OUT" | grep -c '^WATCH-' || true)
DBHIT=$(echo "$OUT" | grep -c '^DB-HIT' || true)
FAILN=$(echo "$OUT" | grep -cE '^(SKIP-JSON|ERR-WRITE|DB-ERR|DB-ROLLBACK|DB-ROLLBACK-FAIL|NOLIST)' || true)
# 2026-12-10 终检：WATCH 根（/tmp、CodeBuddy 配置层等）命中的是「只读发现」，
# 不是待修项 —— 那些地方可能是用户正在用的活脚本，自动改会坏。只有 TXT/DB 才算待处理。
if [ "$TXT" -eq 0 ] && [ "$DBHIT" -eq 0 ] && [ "$WATCHN" -gt 0 ]; then
  { echo "$(date '+%F %T') 干净（$MODE，可改根无明文；另有 $WATCHN 处 WATCH 只读命中，未改动）"
    echo "$OUT" | sed 's/^/  /'; } >> "$LOG"
  exit 0
fi
{
  if [ "$MODE" = apply ]; then
    if [ "$FAILN" -gt 0 ]; then
      echo "$(date '+%F %T') 自动修复：文本 $TXT 份、数据库 $DBHIT 条，另有 $FAILN 项需人工（模式 apply）"
    else
      echo "$(date '+%F %T') 已自动修复：文本 $TXT 份、数据库 $DBHIT 条（模式 apply）"
    fi
  else
    echo "$(date '+%F %T') 发现待处理：文本 $TXT 份、数据库 $DBHIT 条（模式 report，未改动）"
  fi
  echo "$OUT" | sed 's/^/  /'
} >> "$LOG"
# 有命中是"巡检结果"，不是"脚本失败"：结尾显式 exit 0，别让最后一条 [ ] 的假值
# 把退出码带成 1（cron 与调用方会误以为脚本挂了）。
exit 0
