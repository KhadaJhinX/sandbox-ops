#!/bin/bash
# 把 dsh-base:local 新镜像应用到运行中的 dsh 容器；起不来自动回滚旧镜像
set -u
OLD=${OLD:-447a1879556fad0617d9373ba9d8f8dc47cab0d88bf22601e78e7faf12}
LOG=${KJ_ROOT:-/workspace/KhadaJhin}/keep/logs/dsh-image-apply.log
say(){ echo "$(date "+%F %T") $*" | tee -a "$LOG"; }

say "=== apply new dsh image ==="
docker rm -f dsh-web dsh-gate dsh >/dev/null 2>&1
bash ${KJ_ROOT:-/workspace/KhadaJhin}/keep/dsh/dsh-up.sh >>"$LOG" 2>&1

for i in $(seq 1 30); do
  sleep 4
  code=$(curl -sk -o /dev/null -w "%{http_code}" --max-time 5 https://172.18.0.1:19443/ 2>/dev/null || true)
  if [ "$code" = "200" ]; then say "OK after $((i*4))s"; exit 0; fi
done

say "FAILED health, rollback to old image"
docker tag "$OLD" dsh-base:local
docker rm -f dsh-web dsh-gate dsh >/dev/null 2>&1
bash ${KJ_ROOT:-/workspace/KhadaJhin}/keep/dsh/dsh-up.sh >>"$LOG" 2>&1
say "rollback done"
