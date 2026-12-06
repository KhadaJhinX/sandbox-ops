# KJ 自愈钩子：登录即检查，缺什么补什么（静默、幂等、只跑一次）
if [ -x ${KJ_ROOT:-/workspace/KhadaJhin}/keep/bootstrap.sh ]; then
  if ! crontab -l 2>/dev/null | grep -q devtop-keepalive; then
    ( setsid /bin/bash ${KJ_ROOT:-/workspace/KhadaJhin}/keep/bootstrap.sh >/dev/null 2>&1 & ) 2>/dev/null
  fi
fi
