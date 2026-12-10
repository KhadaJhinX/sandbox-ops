#!/usr/bin/env bash
# 沙箱 CF 通道故障时手动打开 cpolar 备选（HTTP c2web + SSH ssh2）
K=/workspace/KhadaJhin/keep
touch "$K/cpolar/cpolar-backup.enable"
N=$(pgrep -c -x cpolar 2>/dev/null || echo 0)
if [ "$N" -lt 2 ]; then
  nohup cpolar start-all -config "$K/cpolar/cpolar-backup.yml" >/dev/null 2>&1 &
fi
sleep 6
echo "cpolar 进程=$(pgrep -c -x cpolar || echo 0)"
for i in 1 2 3; do
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 https://khadajhin-local.cpolar.top/ || true)
  echo "试 $i: https://khadajhin-local.cpolar.top/ -> $code"
  [ "$code" = "200" ] && break
  sleep 4
done
