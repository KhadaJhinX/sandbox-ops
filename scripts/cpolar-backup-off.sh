#!/usr/bin/env bash
# 关掉 cpolar 备选，只留主实例
K=/workspace/KhadaJhin/keep
rm -f "$K/cpolar/cpolar-backup.enable"
MAIN=$(ps -eo pid,lstart,cmd --sort=start_time | grep -i "cpolar: master" | grep -v grep | head -1 | awk '{print $1}')
for p in $(pgrep -x cpolar); do
  [ "$p" = "$MAIN" ] && continue
  kill "$p" 2>/dev/null && echo "killed $p"
done
sleep 2
echo "剩余 cpolar=$(pgrep -c -x cpolar || echo 0)  (主实例 $MAIN 保留)"
