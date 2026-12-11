#!/bin/bash
# 单容器内跑 dsh-web(127.0.0.1:19000) + dsh-gate(0.0.0.0:18000)
# 启动前先跑 bootstrap-env.sh 补齐系统环境（容器重建自 node:24-bookworm-slim 时会缺失）
set -u
# core dump 上限归零。core_pattern 是本容器 CWD 相对的 "core"，宿主 /proc/sys 只读改不了；
# 本容器 CWD = /opt/dsh = 宿主 /workspace/KhadaJhin/apps/dsh，ulimit -c 原本是 unlimited。
# 结果：任何进程崩一次就在宿主 /workspace 落一个 ~1.5G 的 core.<pid>。
# 2026-11-14 07:55–08:14 的 8 个 core（名义 12G）就是这么来的，已清理。
ulimit -c 0 2>/dev/null || true
# bootstrap 后台跑：不阻塞 web 启动（首次重建要装 200+ 包，同步会白等十几分钟）
if [ -x /opt/dsh-keep/bootstrap-env.sh ]; then
  ( /opt/dsh-keep/bootstrap-env.sh >>/opt/dsh/bootstrap-boot.log 2>&1 & )
fi
# 无头浏览器：容器内 root 跑 Chromium 必须 --no-sandbox，包装器已注入该参数
export PUPPETEER_EXECUTABLE_PATH=/usr/local/bin/chromium-nosandbox
export CHROME_PATH=/usr/local/bin/chromium-nosandbox
# chromium 实例看门狗（2026-11-29）：playwright/puppeteer 反复 launch 不 close 时，
# 十几个实例能把 3 核吃满（11-28 整机负载 228 根因）。单实例护栏在 chromium-nosandbox
# （renderer 4 / V8 512MB），这里补实例数上限 + 孤儿回收，默认留 3 个。
if [ -x /opt/dsh/bin/chromium-guard.sh ] || [ -x /opt/dsh-keep/chromium-guard.sh ]; then
  ( while :; do sleep 120; if [ -x /opt/dsh/bin/chromium-guard.sh ]; then /opt/dsh/bin/chromium-guard.sh; else /opt/dsh-keep/chromium-guard.sh; fi; done >/dev/null 2>&1 & )
fi
export PATH=/opt/dsh/global/bin:$PATH
# V8 老年代上限。原来硬写 --max-old-space-size=8192，但本容器内存天花板实测只有
# 约 5.5 GiB（/sys/fs/cgroup/memory.peak 峰值 5.66 GiB、memory.events oom_kill=8，
# 与 11-14 那 8 个 core 一一对应）。V8 被告知"你有 8G"就不肯积极 GC，一路涨到被
# 内核 OOM 硬杀。2.5G 老年代 + 留 ~2G 给 Chromium(300–500M)/gate/子进程/billion-context，在 8 GiB 池里才是安全值。
# 沙箱池内存只有 8 GiB（dsh 5g + devtop 4g + 14 个业务容器共享），
# node 堆上限必须压住，否则 V8 迟迟不 GC 会把池撑爆（2026-11-14 因此 OOM 杀进程 8 次）。
# 2026-11-30 调整：2048 在 6 GiB 池下撑不过一个长跑日——11-30 10:06 出现第 8 次 OOM，
#   崩溃进程 uptime 40277058 ms(≈11.2h)，属长跑堆增长（不是启动冷读），当前进程又回到 2.1G。
#   提到 3072：DSH ≤3G + billion-context ~0.9G + chromium(守卫限 3 个) ≤1.5G，仍在 6G 内留余量；
#   实测 memory.peak 5255MB，未触及 memory.max，oom_kill 保持 0。
export NODE_OPTIONS="${NODE_OPTIONS_OVERRIDE:---max-old-space-size=3072}"
# 2026-11-20 18:27–19:30 事故：dsh 每 8–20 秒崩一次，oom_kill 累计 60+。
#   真因不是 web 有 bug，是「V8 被告知可用 2560MB 堆」，而它所在 cgroup 上限 3.5G，
#   且整台沙箱总池只有 8G（dsh 3.5G + devtop 3G + 14 个业务容器）。
#   堆上限接近容器上限 → V8 疏于 GC → 启动爬升期直接撞 cgroup 硬限被内核杀。
#   dsh-up.sh 的注释里早写过同一个教训（8200 → 2560），这次是 2560 仍然偏高。
#   2026-11-27 收敛：容器上限已于 11-22 抬到 6g，1536/2560 两个值在 dsh-up.sh、容器 env、
#   本文件三处互相矛盾（注释写 1536、代码写 2560、线上容器实际 1536），导致 web 反复
#   "Reached heap limit" 自尽。现三处统一为 2048：留 ~3G 给 Chromium/gate/子进程。
# 2026-11-22 19:30 更正：1536MB 这条路走不通。dsh-web.log 里 22 次崩溃全是
#   「FATAL ERROR: ... JavaScript heap out of memory」（V8 自尽），而 cgroup 的
#   memory.events 里 oom_kill 一直是 0 —— 内核从没杀过它，所以"压堆上限防内核杀"
#   这个前提不成立，压得越低只是让大会话更早撞 V8 天花板。
#   真正的内存尖峰来自 dsh-client-auto-continue 的启动扫描：
#   engine.ts 的 STORED_SWEEP_READ_LIMIT=32，每次启动最多冷读 32 个存储会话，
#   每个都整份解压 + 逐行 JSON.parse；云端那两个会话解压后是 240MB / 238MB、近 4 万行，
#   1536MB 堆直接被这一份打满 → 崩 → 重启 → 再冷读 → 循环。
#   现状：容器内存 10G（dsh-up.sh 同步改），堆 4096（约 40%，仍守住"堆别接近 cgroup 上限"的教训）。
#   实测重启后冷读完 32 个会话：内存 1.49G→1.27G，OOM 计数停在 22 未增。

# purge 的插件路由有同源准入：Host 必须是回环/绑定地址/显式信任列表，否则一律 403
# "cross-origin blocked"。云端经 https://YOUR_DOMAIN 访问，Host 是公网域名，
# 不写进白名单的话 Purge 面板、技能管理这类插件页全都读不到状态。
export PURGE_TRUSTED_HOSTS=YOUR_DOMAIN,127.0.0.1,localhost
NODE=/usr/local/bin/node
WEB=/opt/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js
GATE=/opt/dsh/gate/server.mjs
# 2026-12-11：容器一起来就把 frp 出口拉起（六站隧道）。幂等，已在跑则 5ms 内退出。
[ -x /opt/dsh/bin/frp2-up.sh ] && ( bash /opt/dsh/bin/frp2-up.sh >/dev/null 2>&1 & )
say(){ echo "$(date '+%F %T') $*"; }

# CA 证书：容器镜像不带 ca-certificates，会让 cloudflared(pocket 快速隧道) 等 Go 程序
# 报 x509: certificate signed by unknown authority。证书包放在挂载的 /opt/node 里。
if [ -f /opt/node/etc-certs/ca-certificates.crt ] && [ ! -f /etc/ssl/certs/ca-certificates.crt ]; then
  mkdir -p /etc/ssl/certs && cp -f /opt/node/etc-certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt 2>/dev/null
fi
[ -f /etc/ssl/certs/ca-certificates.crt ] && export SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt

# craft-anything 的包装脚本要调宿主机 docker，而宿主机 daemon 看不到容器内的 /opt/dsh，
# 必须传宿主机上等价的绝对路径（本沙箱 /workspace/KhadaJhin/apps/dsh = 容器内 /opt/dsh）
export CRAFT_ROOT=/workspace/KhadaJhin/apps/dsh

# vendor 工具软链：老机 /usr/local/bin 里有 jadx/adb/apktool/wabt，技能按名字直接调。
# 镜像里已建过一次，这里幂等补建（vendor 内容变了也不会漏）。
ln -sf /opt/dsh/vendor/rea-tools/jadx/bin/jadx /usr/local/bin/jadx 2>/dev/null
ln -sf /opt/dsh/vendor/rea-tools/android/platform-tools/adb /usr/local/bin/adb 2>/dev/null
for _b in wasm2c wasm2wat wasm-interp wasm-objdump wasm-stats wasm-strip wasm-validate wast2json wat2wasm wat-desugar spectest-interp; do
  ln -sf "/opt/dsh/vendor/rea-tools/wabt/bin/$_b" "/usr/local/bin/$_b" 2>/dev/null
done
# craft-anything CLI（老机 /usr/local/bin/craft-anything-cli 是软链）
ln -sf /opt/dsh/vendor/craft-anything/craft-anything-cli /usr/local/bin/craft-anything-cli 2>/dev/null
ln -sf /opt/dsh/bin/cs /usr/local/bin/cs 2>/dev/null
# nuclei 模板目录（老机 /opt/data/nuclei-templates，purge 的 config.json 写死这个路径）
[ -d /opt/data/nuclei-templates ] || mkdir -p /opt/data 2>/dev/null

# mnemon 软链（dsh 的记忆系统/技能管理依赖 Mnemon CLI；容器内默认没有）
# 包来自挂载的 /opt/node（= 宿 host 的 apps/node，从老机迁来的 node 全局包）
# docker 客户端软链（craft-anything 的包装脚本要调 docker run）
if [ -x /opt/node/bin/docker ] && [ ! -e /usr/local/bin/docker ]; then
  ln -sf /opt/node/bin/docker /usr/local/bin/docker 2>/dev/null
fi
if [ -x /opt/node/bin/mnemon ] && [ ! -e /usr/local/bin/mnemon ]; then
  ln -sf /opt/node/bin/mnemon /usr/local/bin/mnemon 2>/dev/null && say "mnemon 软链已建"
fi

# 2026-11-26: dsh-web.log 轮转。超过 8MB 归档为 .1~.3，避免单文件无限增长。
if [ -f /opt/dsh/dsh-web.log ] && [ "$(stat -c%s /opt/dsh/dsh-web.log 2>/dev/null || echo 0)" -gt 8388608 ]; then
  mv -f /opt/dsh/dsh-web.log /opt/dsh/dsh-web.log.1 2>/dev/null
  : > /opt/dsh/dsh-web.log
  ls -t /opt/dsh/dsh-web.log.[0-9] 2>/dev/null | tail -n +4 | xargs -r rm -f 2>/dev/null
  say "dsh-web.log rotated (>8MB)"
fi
# 2026-11-26: 崩溃退避计数器。连续异常启动时逐次拉长等待，打断 OOM 冷读风暴。
BACKOFF=3
while true; do
  START=$(date +%s)
  # 2026-11-20: 拉起 web 前先校验 .credentials.yaml。
  # 该文件被 DSH 高频重写，写盘中断会留下非法 YAML，导致 credentials 插件
  # 起不来 → "1 required plugin did not activate" → 本循环无脑重启 → 崩溃循环。
  # 守卫非法就回滚到最后一份合法快照，再放行（退出码恒 0，不会挡住启动）。
  if [ -x /opt/dsh-keep/credentials-guard.sh ]; then
    bash /opt/dsh-keep/credentials-guard.sh
  fi
  # 2026-12-11：对外地址只认这一个文件（KhadaJhin 持久层），换端口/域名改它即可，
  # 不用重建容器；本循环每轮都重读，所以 pkill 掉 web 就会用新值拉起。
  PUBHOST=$(tr -d ' \r\n' < /opt/dsh/gate/public-host 2>/dev/null)
  [ -n "$PUBHOST" ] || PUBHOST=YOUR_DOMAIN:5633
  PUBHOSTNAME=${PUBHOST%%:*}
  NODE_OPTIONS="${NODE_OPTIONS_OVERRIDE:---max-old-space-size=3072}" "$NODE" "$WEB" web --host 127.0.0.1 --port 19000 \
    --public-url "https://$PUBHOST" --no-open --trusted-host "$PUBHOSTNAME" \
    >>/opt/dsh/dsh-web.log 2>&1 &
  W=$!
  # 未登录时 19000 回 401，用 -f 会判失败并白等 40 秒；端口一旦应答就算就绪
  for i in $(seq 1 40); do code=$(curl -s -o /dev/null -m 2 -w "%{http_code}" http://127.0.0.1:19000/ 2>/dev/null); { [ "$code" = 200 ] || [ "$code" = 401 ]; } && break; sleep 1; done
  # 2026-11-20 修复：原实现是 `wait -n` + `kill $W $G` —— wait -n 在「任意一个」子进程退出时返回，
  # 随后无条件把另一个仍然健康的进程一起 kill。于是 gate 一次抖动（例如读不到证书）就会连累 web，
  # 两者每 15 秒一起重建一轮，形成自我放大的重启环（19:19–19:32 实测 30+ 轮）。
  # 现在改为：只盯着真正退出的那个，并且只重建它；web 活着时 gate 重启不影响服务，反之亦然。
  while kill -0 "$W" 2>/dev/null; do
    # gate 只在这一处启动。2026-11-20 教训：此前外层也启动一次、内层再启动一次，
    # 两个 gate 抢 8000 端口 → EADDRINUSE 无限重试。gate 的启停完全由本循环负责。
    "$NODE" "$GATE" >>/opt/dsh/gate.log 2>&1 &
    G=$!
    say "started gate=$G (web=$W)"
    FAIL=0
    while kill -0 "$G" 2>/dev/null && kill -0 "$W" 2>/dev/null; do
      sleep 5
      # 2026-11-27: gate 僵死探测。gate 是 TLS 服务，必须用 -k https 探测（用 http 探永远 000，会把健康 gate 误杀）。
      # 原来只判 kill -0 会永远挂住 -> 8000 长期不可用。连续 5 次（约 40s）无应答即判死。
      code=$(curl -sk -o /dev/null -m 3 -w "%{http_code}" https://127.0.0.1:8000/ 2>/dev/null)
      if [ -z "$code" ] || [ "$code" = "000" ]; then
        FAIL=$(( FAIL + 1 ))
        if [ "$FAIL" -ge 5 ]; then
          say "gate HUNG (pid=$G, 8000 no reply x$FAIL) -> kill and restart"
          kill -9 "$G" 2>/dev/null
          wait "$G" 2>/dev/null || true
          break
        fi
      else
        FAIL=0
      fi
    done
    if kill -0 "$G" 2>/dev/null; then
      # web 退出、gate 仍在：收拾 gate，交回外层重建 web
      kill "$G" 2>/dev/null
      wait "$G" 2>/dev/null || true
      # 2026-11-30: 记录退出码/信号（17:50:58 那次静默退出无 FATAL、无 oom_kill，查不出根因）
      wait "$W" 2>/dev/null; WRC=$?
      say "web exited (rc=$WRC, gate=$G alive) -> restart web"
      break
    fi
    say "gate exited -> restart gate in 3s (web still $W)"
    sleep 3
  done
  kill "$W" 2>/dev/null
  wait "$W" 2>/dev/null || true
  # 2026-11-26: 崩溃退避。web 存活不足 60s 视为异常启动（多为 OOM 冷读循环），
  # 按 3->6->12->24->48->60s 指数退避；正常存活则复位为 3s。
  # 原来固定 sleep 3，OOM 时每 3 秒重启一轮、每轮重读会话日志，等于自己加油。
  DUR=$(( $(date +%s) - START ))
  if [ "$DUR" -lt 60 ]; then
    BACKOFF=$(( BACKOFF * 2 ))
    [ "$BACKOFF" -gt 60 ] && BACKOFF=60
    say "web survived ${DUR}s (<60s) -> backoff ${BACKOFF}s"
  else
    BACKOFF=3
  fi
  sleep "$BACKOFF"
  say "restart loop"
done
