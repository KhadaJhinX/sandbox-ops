#!/usr/bin/with-contenv bash
# 容器启动钩子（linuxserver custom-cont-init.d）：把 workspace 里的自愈链拉起来
if [ -x ${KJ_ROOT:-/workspace/KhadaJhin}/keep/bootstrap.sh ]; then
  nohup /bin/bash ${KJ_ROOT:-/workspace/KhadaJhin}/keep/bootstrap.sh >${KJ_ROOT:-/workspace/KhadaJhin}/keep/logs/init-bootstrap.log 2>&1 &
fi
exit 0
