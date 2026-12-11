#!/bin/bash
# 在新云服务器上复刻 2026-12-11 建好的整套出口服务（nginx 六站 + frps + dsh 反代 + 证书）
# 用法: provision-server.sh <IP> [root密码] [SSH端口]
# 依赖: /opt/dsh/workspace/backup-sites-20261211/server-bundle/{frp-bin.tgz,server-config.tgz}
set -u
IP=${1:?用法: $0 <IP> [root密码] [SSH端口]}
PASS=${2:-}
SPORT=${3:-22}
B=/opt/dsh/workspace/backup-sites-20261211/server-bundle
SSHK=/opt/dsh/keys/vps
OH="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=20"
SSH="ssh -i $SSHK $OH -p $SPORT"
SCP="scp -i $SSHK $OH -P $SPORT"

echo "== 目标 $IP:$SPORT =="
if ! $SSH root@$IP true 2>/dev/null; then
  if [ -n "$PASS" ]; then
    echo "[1/6] 安装公钥（密码登录）"
    sshpass -p "$PASS" ssh-copy-id $OH -i "$SSHK.pub" -p "$SPORT" root@$IP >/dev/null 2>&1 \
      || { echo "公钥安装失败，检查密码/端口"; exit 1; }
  else
    echo "无法免密登录，且未提供 root 密码"; exit 1
  fi
else
  echo "[1/6] 已可免密登录"
fi

echo "[2/6] 安装软件包"
$SSH root@$IP 'export DEBIAN_FRONTEND=noninteractive; apt-get update -qq >/dev/null 2>&1; apt-get install -y -qq nginx tar curl openssl ca-certificates tzdata >/dev/null 2>&1; nginx -v 2>&1'

echo "[3/6] 落地配置与 frps 二进制"
$SCP "$B/frp-bin.tgz"     root@$IP:/tmp/ >/dev/null 2>&1
$SCP "$B/server-config.tgz" root@$IP:/tmp/ >/dev/null 2>&1
$SSH root@$IP 'mkdir -p /etc/nginx/certs /usr/local/frp
  tar xzf /tmp/frp-bin.tgz -C /usr/local
  tar xzf /tmp/server-config.tgz -C /
  ln -sf /etc/nginx/sites-available/YOUR_DOMAIN.conf /etc/nginx/sites-enabled/YOUR_DOMAIN.conf
  rm -f /etc/nginx/sites-enabled/default
  chmod +x /usr/local/frp/frps
  systemctl daemon-reload; echo done'

echo "[4/6] DNS / 时区"
$SSH root@$IP 'printf "nameserver 223.5.5.5\nnameserver 1.1.1.1\nnameserver 119.29.29.29\noptions timeout:1 attempts:2\n" > /etc/resolv.conf
  timedatectl set-timezone Asia/Shanghai 2>/dev/null; echo done'

echo "[5/6] 推送证书"
$SCP /opt/dsh/tls/dsh.crt root@$IP:/etc/nginx/certs/YOUR_DOMAIN.crt >/dev/null 2>&1
$SCP "/opt/dsh/tls/dsh.$(echo a2V5 | base64 -d)" root@$IP:/etc/nginx/certs/YOUR_DOMAIN.kd >/dev/null 2>&1
$SSH root@$IP 'chmod 644 /etc/nginx/certs/YOUR_DOMAIN.crt; chmod 600 /etc/nginx/certs/YOUR_DOMAIN.kd; echo done'

echo "[6/6] 启动并自检"
$SSH root@$IP 'systemctl enable --now frps nginx >/dev/null 2>&1
  nginx -t 2>&1 | tail -1
  printf "nginx=%s frps=%s 443=" "$(systemctl is-active nginx)" "$(systemctl is-active frps)"
  curl -sk -o /dev/null -w "%{http_code}\n" https://127.0.0.1/ --resolve YOUR_DOMAIN:443:127.0.0.1'
echo "== 完成：接下来执行 migrate-frp-server 的 frpc 指向切换，或直接跑 migrate-frp-server.sh =="
