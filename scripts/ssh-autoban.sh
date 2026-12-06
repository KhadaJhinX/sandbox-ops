#!/usr/bin/env bash
# SSH 爆破自动封禁
#   - 10 分钟内失败 >= 12 次才封，封 15 分钟
#   - 动态白名单：近 30 天成功登录过的 IP 永不封（保护自己的 agent / 换网络重连）
#   - 私有网段与固定白名单永远不封
# 封禁走独立 nft 表 inet ssh_guard / set banned4（firewalld 的 rich rule 在本机不生效，
# 原因：缺 INPUT_ZONES 分发链，规则落在 filter_IN_public_pre/post 但无人跳转）。
LOG=/var/log/ssh-autoban.log
WINDOW="${1:--10min}"
TTL="${2:-900}"
THRESH=12
WHITE="${SSH_WHITELIST:-127.0.0.1}"   # 固定白名单：空格分隔，值与具体主机无关
ts(){ date '+%F %T'; }

# 选择封禁后端：优先 nft 集合
BACKEND=""
if nft list set inet ssh_guard banned4 >/dev/null 2>&1; then
  BACKEND=nft
elif command -v firewall-cmd >/dev/null 2>&1 && [ "$(systemctl is-active firewalld 2>/dev/null)" = "active" ]; then
  BACKEND=firewalld
fi
[ -n "$BACKEND" ] || { echo "$(ts) no backend, skip" >> "$LOG"; exit 0; }

banned(){ # $1=ip → 0 表示已被封
  if [ "$BACKEND" = nft ]; then
    nft list set inet ssh_guard banned4 2>/dev/null | grep -qE "(^|[[:space:]])$1([[:space:]]|,|$)"
  else
    firewall-cmd --zone=public --query-rich-rule="rule family=ipv4 source address=$1 reject" >/dev/null 2>&1
  fi
}
ban(){ # $1=ip $2=ttl
  if [ "$BACKEND" = nft ]; then
    nft add element inet ssh_guard banned4 "{ $1 timeout ${2}s }" >/dev/null 2>&1
  else
    firewall-cmd --zone=public --add-rich-rule="rule family=ipv4 source address=$1 reject" --timeout="$2" >/dev/null 2>&1
  fi
}

GOOD=$(journalctl -u sshd --since "-30days" --no-pager 2>/dev/null \
  | grep -E "Accepted (password|publickey)" \
  | awk '{for(i=1;i<=NF;i++) if($i=="from") print $(i+1)}' | sort -u | paste -sd' ')

journalctl -u sshd --since "$WINDOW" --no-pager 2>/dev/null \
  | grep -E "Failed password|Invalid user" \
  | awk '{for(i=1;i<=NF;i++) if($i=="from") print $(i+1)}' \
  | grep -E '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' \
  | grep -vE '^(10\.|127\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)' \
  | sort | uniq -c | sort -rn | while read -r cnt ip; do
      [ "$cnt" -lt "$THRESH" ] && continue
      case " $WHITE $GOOD " in *" $ip "*) continue;; esac
      banned "$ip" && continue
      ban "$ip" "$TTL" && echo "$(ts) BAN $ip failures=$cnt ttl=${TTL}s backend=$BACKEND" >> "$LOG"
    done
[ -f "$LOG" ] && [ "$(stat -c%s "$LOG")" -gt 1000000 ] && tail -n 2000 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
exit 0
