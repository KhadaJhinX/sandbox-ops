#!/bin/bash
# 六站 DNS 快速切换：CF 隧道 <=> 自建服务器
# 用法: cf-cutover.sh to-server <IP>    |    cf-cutover.sh to-cf
set -u
. /opt/dsh/frp2/cf.env
. /opt/dsh/frp2/vps.env
TUNNEL=bba581bb-8acd-48f5-b0a9-24fccea35088.cfargotunnel.com
NAMES="YOUR_DOMAIN YOUR_DOMAIN YOUR_DOMAIN YOUR_DOMAIN YOUR_DOMAIN YOUR_DOMAIN"
API=https://api.cloudflare.com/client/v4
AUTH=(-H "X-Auth-Email: $CF_EMAIL" -H "X-Auth-Key: $CF_KEY" -H "Content-Type: application/json")
MODE=${1:-}
IP=${2:-$VPS_IP}

case "$MODE" in
  to-server) NEWTYPE=A;    NEWCONTENT="$IP";                     PROXIED=true ;;
  to-cf)     NEWTYPE=CNAME; NEWCONTENT="$TUNNEL";                PROXIED=true ;;
  *) echo "用法: $0 to-server <IP> | to-cf"; exit 2 ;;
esac

for n in $NAMES; do
  ID=$(curl -s "${AUTH[@]}" "$API/zones/$CF_ZONE/dns_records?name=$n" \
       | python3 -c 'import sys,json;r=json.load(sys.stdin)["result"];print(r[0]["id"] if r else "")')
  PYP=$( [ "$PROXIED" = true ] && echo True || echo False )
  BODY=$(python3 -c "import json;print(json.dumps({'type':'$NEWTYPE','name':'$n','content':'$NEWCONTENT','proxied':$PYP,'ttl':1}))")
  if [ -z "$ID" ]; then
    R=$(curl -s -X POST "${AUTH[@]}" -d "$BODY" "$API/zones/$CF_ZONE/dns_records")
  else
    R=$(curl -s -X PUT "${AUTH[@]}" -d "$BODY" "$API/zones/$CF_ZONE/dns_records/$ID")
  fi
  echo "$R" | python3 -c 'import sys,json;d=json.load(sys.stdin);print("  %-24s %s"%("'"$n"'","OK" if d.get("success") else d.get("errors")))'
done

curl -s -X POST "${AUTH[@]}" -d '{"purge_everything":true}' "$API/zones/$CF_ZONE/purge_cache" >/dev/null 2>&1
echo "已清除 CF 缓存，模式=$MODE"
