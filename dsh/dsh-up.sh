#!/bin/bash
set -u
B=/workspace/KhadaJhin
A=$B/apps/dsh
LOG=$B/keep/logs/dsh-up.log
mkdir -p "$B/keep/logs" "$A/tls"
say(){ echo "$(date '+%F %T') $*" | tee -a "$LOG"; }
if [ ! -s "$A/tls/dsh.crt" ] || [ ! -s "$A/tls/dsh.key" ]; then
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -keyout "$A/tls/dsh.key" -out "$A/tls/dsh.crt" -subj "/CN=YOUR_DOMAIN" >/dev/null 2>&1 && say "cert created"
fi
cat > "$B/conf/dsh.env" <<'ENVF'
GATE_CERT=/opt/dsh/tls/dsh.crt
GATE_KEY=/opt/dsh/tls/dsh.key
GATE_LOG=/opt/dsh/dsh-web.log
GATE_PASS=/opt/dsh/login/passwd
GATE_USER=/opt/dsh/login/user
GATE_SECRET=/opt/dsh/gate/secret
GATE_BRAND=/opt/dsh/gate/brand
GATE_MODE_FILE=/opt/dsh/gate/mode
GATE_PORT=8000
GATE_BIND=0.0.0.0
# 仅作兜底；真正生效的是 /opt/dsh/gate/public-host（见 gate/server.mjs）
GATE_PUBLIC_HOST=YOUR_DOMAIN:5633
GATE_UP_HOST=127.0.0.1
GATE_UP_PORT=19000
ENVF
chmod 600 "$B/conf/dsh.env"
chmod 755 "$B/keep/dsh/supervise.sh" "$B/keep/dsh/bootstrap-env.sh" 2>/dev/null
if docker ps --format '{{.Names}}' | grep -qx dsh; then say "already running"; exit 0; fi
docker rm -f dsh-web dsh-gate dsh >/dev/null 2>&1
# 2026-11-18: docker run previously carried NO resource limits at all. The 3G cap
#   came from a manual `docker update` on 11-14; rebuilding via this script would
#   have silently dropped it -> unlimited, and ONE runaway container can freeze the
#   host (an 8G stress test once froze it for 20 minutes -- do not repeat).
#   The box REPORTS 32 vCPU / 123G but the plan is 4 vCPU / 8G memory.
#   So 6g / 2.5c / pids 4096 IS the guardrail, not an arbitrary leftover.
#   2026-11-20: 原脚本写 3g，线上是 11-20 在线 docker update 抬到的 3.5g。
#   两者不一致 = 任何一次按脚本重建都会把内存悄悄降回 3g（OOM 风险回升）。
#   现以上线实测值 3.5g 为准写死在本脚本，重建不再回退。
#   2026-11-22 19:45 修订：3.5g 已不适用。实测两个 240MB 级会话（解压后各 240/238MB）
#   同时续跑时，dsh cgroup 峰值 3.86G、web 进程 RSS 2.6G、堆上限 2560，3.5g 会被内核直接杀。
#   故上限改 6g（峰值占 64%，留 2.1G 余量）；整机峰值预算：dsh 3.86 + devtop 1.84 + mysql 0.5
#   + 其余 ~0.9 ≈ 7.1G < 8G 契约。CPU 仍 2.5 核、pids 4096 不变。
#   注意：抬上限必须同时压住 V8 堆（supervise.sh 里 2560），否则 V8 惰性 GC 会把 RSS 喂到上限
#   ——2026-11-22 曾把堆抬到 4096，RSS 立刻从 1.0G 涨到 3.1G，教训见 supervise.sh。
#   2026-12-14 修订：平台规格实测 32vCPU/123G，但用户契约仍按 4核/8G 算：dsh 6g/3核 + devtop 4g/2核。
#   12-13 一度写成 8g（跟随整机上报值），12-14 用户定稿改回 6g，docker update 同步生效。
# 2026-11-20: --log-opt 必须写在这里，不能靠"启动参数在只读镜像层改不了"。
#   只读的是容器内 /opt/dsh-keep（ro 挂载），但真实启动参数在本文件（宿主可写）。
#   漏掉它 dsh 的 json.log 就无上限 —— 之前误判为"不可控"，其实是本脚本漏写。
#   加完必须重建 dsh 容器才生效（docker update 不支持 log-opt）。
docker run -d --privileged --name dsh --restart unless-stopped --network kj_apps \
  --memory=6g --memory-swap=6g --cpus=3 --pids-limit=4096 \
  --log-opt max-size=10m --log-opt max-file=3 \
  -v "$A":/opt/dsh -v "$B/home":/root -v "$B/keep/dsh":/opt/dsh-keep:ro \
  -v "$B/apps/node":/opt/node:ro \
  -v "$B/apps/opt-data":/opt/data:ro \
  -v /var/run/docker.sock:/var/run/docker.sock \
  --env-file "$B/conf/dsh.env" \
  -e HOME=/root -e DSH_HOME=/opt/dsh/home -e DSHW_ADMIN_HOSTS=YOUR_DOMAIN \
  -e NODE_OPTIONS=--max-old-space-size=3072 -e TZ=Asia/Shanghai \
  -e PUPPETEER_EXECUTABLE_PATH=/usr/local/bin/chromium-nosandbox \
  -e CHROME_PATH=/usr/local/bin/chromium-nosandbox \
  -p 0.0.0.0:8000:8000 \
  --entrypoint /bin/bash dsh-base:local /opt/dsh-keep/supervise.sh >/dev/null 2>&1 \
  && say "dsh started" || say "dsh FAILED"
sleep 12
say "running=$(docker inspect -f '{{.State.Running}}' dsh 2>/dev/null)"
