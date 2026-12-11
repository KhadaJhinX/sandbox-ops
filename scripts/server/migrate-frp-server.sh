#!/bin/bash
# 一键迁移：新服务器装好整套出口 + 沙箱 frpc 改指向 + 重启 + 验证 + 更新单一事实源
# 用法: migrate-frp-server.sh <新IP> [root密码] [SSH端口]
set -u
IP=${1:?用法: $0 <新IP> [root密码] [SSH端口]}
PASS=${2:-}
SPORT=${3:-22}

bash /opt/dsh/bin/provision-server.sh "$IP" "${PASS:-}" "$SPORT" || { echo "装机失败，未改动 frpc"; exit 1; }

echo "== 切换沙箱 frpc 指向 =="
sed -i "s|^VPS_IP=.*|VPS_IP=$IP|" /opt/dsh/frp2/vps.env
sed -i "s|^serverAddr = .*|serverAddr = \"$IP\"|" /opt/dsh/frp2/frpc.toml
grep -E '^serverAddr' /opt/dsh/frp2/frpc.toml
pkill -x frpc 2>/dev/null; sleep 1
bash /opt/dsh/bin/frp2-up.sh
sleep 4

echo "== 验证 =="
printf 'dsh(10001) '; curl -sk -m 12 -o /dev/null -w '%{http_code}\n' --resolve YOUR_DOMAIN:10001:$IP https://YOUR_DOMAIN:10001/
for h in YOUR_DOMAIN YOUR_DOMAIN YOUR_DOMAIN YOUR_DOMAIN YOUR_DOMAIN YOUR_DOMAIN; do
  printf '%-24s ' "$h"; curl -sk -m 12 -o /dev/null -w '%{http_code}\n' --resolve "$h:443:$IP" "https://$h/"
done
echo "== 若 DNS 仍指向旧机，执行: cf-cutover.sh to-server $IP ；回滚到 CF: cf-cutover.sh to-cf =="
