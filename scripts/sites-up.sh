#!/bin/bash
# 站点自愈：容器/网络/镜像缺了就重建。由 keepalive 每分钟调用（仅当数量不足时）。
set -u
R=${KJ_ROOT:-/workspace/KhadaJhin}
IMG=$R/data/images
L=$R/keep/logs/sites.log
mkdir -p "$R/keep/logs"
touch "$L" 2>/dev/null
say(){ echo "$(date "+%F %T") $*" >> "$L"; }

# ---- docker 可用性前置闸（2026-12-13 新增）----
# 踩坑：dockerd 不在本 PID 命名空间时，docker 命令全部"快速失败"(0.1s)。
#   sites-up 里 `for i in $(seq 1 60); do docker exec ...; sleep 2; done` 会空转满 120s，
#   于是 keepalive 每 4 分钟就"跑一次、卡 2 分钟"，日志里刷出假的
#   "net kj_apps created" / "start kj-mysql"（say 在 create 失败时也会执行）。
#   这不是容器真的在重建，是误报 + 无谓 IO。
# 做法：docker 不可用就直接退出（exit 0 不告警），并**只在状态变化时**记一行。
if ! docker info >/dev/null 2>&1; then
  _ST=$R/keep/logs/.sites-docker-down
  if [ ! -f "$_ST" ]; then
    say "docker unavailable, skip self-heal (will not spam)"
    : > "$_ST"
  fi
  exit 0
fi
rm -f "$R/keep/logs/.sites-docker-down" 2>/dev/null

need(){ docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null | grep -q true; }
have_img(){ docker image inspect "$1" >/dev/null 2>&1; }
load_img(){ # name file
  have_img "$1" && return 0
  [ -f "$IMG/$2" ] || { say "image missing & no tar: $1"; return 1; }
  say "load image $1"
  gunzip -c "$IMG/$2" | docker load >/dev/null 2>&1
}

docker network inspect kj_apps >/dev/null 2>&1 || { docker network create kj_apps >/dev/null 2>&1 && say "net kj_apps created"; }
docker network inspect pay_hub_default >/dev/null 2>&1 || docker network create pay_hub_default >/dev/null 2>&1

# MySQL
if ! need kj-mysql; then
  # 2026-12-13: 网络抖动（kj_apps 丢失）时容器会退出。旧逻辑直接 rm -f 重建，
  #   每次重建 InnoDB 都要做崩溃恢复 —— 在 btrfs 上是 IO 风暴（实测 load 冲到 150+、
  #   桌面端整体超时）。绝大多数情况容器本身是好的，只是停了/网络没了。
  #   所以先尝试 start 复用原实例，只有 start 也失败才重建。
  if docker start kj-mysql >/dev/null 2>&1; then
    say "resume kj-mysql (soft start, no rebuild)"
    for i in $(seq 1 30); do docker inspect -f '{{.State.Running}}' kj-mysql 2>/dev/null | grep -q true && break; sleep 2; done
  fi
fi
if ! need kj-mysql; then
  docker rm -f kj-mysql >/dev/null 2>&1
  RP=$(cat "$R/conf/mysql_root" 2>/dev/null)
  if docker run -d --privileged --name kj-mysql --restart unless-stopped --log-opt max-size=10m --log-opt max-file=3 --network kj_apps \
    -e TZ=Asia/Shanghai -e MYSQL_ROOT_PASSWORD="$RP" \
    -v "$R/data/mysql:/var/lib/mysql" --memory 1g --memory-swap 1g --cpus 1 --pids-limit 1024 \
    mysql:8.0.30 --sql-mode=NO_ENGINE_SUBSTITUTION --character-set-server=utf8mb4 \
    --collation-server=utf8mb4_unicode_ci --innodb-buffer-pool-size=768M \
    --default-authentication-plugin=mysql_native_password >/dev/null 2>&1; then
    say "start kj-mysql (rebuilt)"
  else
    say "FAILED to start kj-mysql (docker run error)"
  fi
  for i in $(seq 1 30); do docker exec kj-mysql mysql -uroot -p"$RP" -Nse "select 1" >/dev/null 2>&1 && break; sleep 2; done
fi

# 导航
if ! need nav-hub; then
  load_img nav-hub:latest nav-hub.tar.gz
  docker rm -f nav-hub >/dev/null 2>&1; say "start nav-hub"
  docker run -d --privileged --name nav-hub --restart unless-stopped --log-opt max-size=10m --log-opt max-file=3 --network kj_apps -e TZ=Asia/Shanghai -e NODE_ENV=production \
    -v "$R/apps/Nav_Hub/data:/app/data" -v "$R/apps/Nav_Hub/public/uploads:/app/public/uploads" \
    -v "$R/apps/Nav_Hub/views:/app/views:ro" \
    --memory 512m --memory-swap 512m --cpus 1 --pids-limit 512 nav-hub:latest >/dev/null 2>&1
fi

# [示例中移除：中转站（new-api）启动块，需要时按同样模式补回]
# --- 中转站块结束 ---

# 云主机
if ! need cloud-hub; then
  load_img cloud-hub:latest cloud-hub.tar.gz
  docker rm -f cloud-hub >/dev/null 2>&1; say "start cloud-hub"
  docker run -d --privileged --name cloud-hub --restart unless-stopped --log-opt max-size=10m --log-opt max-file=3 --network kj_apps -e TZ=Asia/Shanghai \
    -e HOST=0.0.0.0 -e PORT=8006 -e DATA_DIR=/app/data -e WEB_ROOT=/app/web \
    -v "$R/apps/Cloud_Hub/data:/app/data" -p 0.0.0.0:8006:8006 --memory 512m --memory-swap 512m --cpus 1 --pids-limit 512 cloud-hub:latest >/dev/null 2>&1
fi

# [示例中移除：支付站点启动块，需要时按同样模式补回]
# --- 支付块结束 ---

# 学习
if ! need study-hub; then
  load_img study-hub:latest study-hub.tar.gz
  docker rm -f study-hub >/dev/null 2>&1; say "start study-hub"
  docker run -d --privileged --name study-hub --restart unless-stopped --log-opt max-size=10m --log-opt max-file=3 --network kj_apps -e TZ=Asia/Shanghai \
    -e STUDY_HUB_PORT=8001 -e STUDY_HUB_HOST=0.0.0.0 --env-file "$R/conf/study.env" \
    -v "$R/apps/Study_Hub/data:/app/data" -p 0.0.0.0:8003:8001 --memory 512m --memory-swap 512m --cpus 1 --pids-limit 512 study-hub:latest >/dev/null 2>&1
fi

# 博客
if ! need blog-hub; then
  load_img wordpress:php8.4-apache x
  docker rm -f blog-hub >/dev/null 2>&1; say "start blog-hub"
  WP_DB_PASS=$(grep -m1 '^WP_DB_PASS' "$R/conf/blog.env" 2>/dev/null | cut -d= -f2-)
  docker run -d --privileged --name blog-hub --restart unless-stopped --log-opt max-size=10m --log-opt max-file=3 --network kj_apps -e TZ=Asia/Shanghai \
    -e WORDPRESS_DB_HOST=kj-mysql -e WORDPRESS_DB_NAME=kj_blog -e WORDPRESS_DB_USER=kj_blog \
    -e WORDPRESS_DB_PASSWORD="$WP_DB_PASS" \
    -v "$R/apps/Blog_Hub:/var/www/html" -p 0.0.0.0:8002:80 --memory 512m --memory-swap 512m --cpus 1 --pids-limit 512 wordpress:php8.4-apache >/dev/null 2>&1
fi

# 天气小服务（兜底北京；给站点天气组件用，仅内网。运行时会按访客公网 IP 定位）
if ! need kj-weather; then
  load_img kj-weather:latest kj-weather.tar.gz
  docker rm -f kj-weather >/dev/null 2>&1; say "start kj-weather"
  docker run -d --privileged --name kj-weather --restart unless-stopped --log-opt max-size=10m --log-opt max-file=3 --network kj_apps -e TZ=Asia/Shanghai \
    -e CITY=北京 -e LAT=39.9042 -e LON=116.4074 --memory 256m --memory-swap 256m --cpus 0.5 --pids-limit 256 kj-weather:latest >/dev/null 2>&1
fi

# ---------- nginx 网关容器（原先缺失：挂了只能人工重建） ----------
ngx(){ # name port_map mounts
  need "$1" && return 0
  load_img nginx:1.27-alpine nginx-1.27-alpine.tar.gz
  docker rm -f "$1" >/dev/null 2>&1; say "start $1"
  docker run -d --privileged --name "$1" --restart unless-stopped --log-opt max-size=10m --log-opt max-file=3 --network kj_apps $2 $3 --memory "${4:-128m}" --memory-swap "${4:-128m}" --cpus "${5:-0.5}" --pids-limit "${6:-128}" nginx:1.27-alpine >/dev/null 2>&1
}
# [示例中移除：中转站反向代理]
[ -f "$R/apps/Nav_Hub/docker/nav-gate.conf" ] && ngx nav-gate "-p 8001:3001" \
  "-v $R/apps/Nav_Hub/docker/nav-gate.conf:/etc/nginx/conf.d/default.conf:ro"
[ -f "$R/conf/dsh-tls.conf" ] && ngx dsh-tls "-p 19443:8443" \
  "-v $R/conf/dsh-tls.conf:/etc/nginx/conf.d/default.conf:ro -v $R/conf/certs:/etc/nginx/certs:ro" 512m 1 256

[ -f "$L" ] && { tail -n 300 "$L" > "$L.n"; mv "$L.n" "$L"; }
