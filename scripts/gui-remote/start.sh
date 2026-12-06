#!/bin/bash
# 容器内 GUI → 浏览器：Xvfb → 应用 → x11vnc → websockify → noVNC 统一入口 → 隧道
# 用法：APP_CMD='chromium --no-sandbox' VNC_PASS=xxx CF_TUNNEL_TOKEN=xxx bash start.sh
set -u
FB="${GUI_HOME:-$(cd "$(dirname "$0")" && pwd)}"
NET="${NET_HOME:-$FB/net}"
TOOL="${TOOL_HOME:-$FB/tools}"
PORT=9224
say() { printf '[gui] %s\n' "$*"; }

# 1) 依赖（容器重建后会丢）
need=0
for c in Xvfb x11vnc websockify node; do command -v $c >/dev/null || need=1; done
[ -d /usr/share/novnc ] || need=1
if [ "$need" = 1 ]; then
  say "安装依赖 xvfb/x11vnc/novnc/websockify/fonts-noto-cjk"
  (apt-get update -qq && apt-get install -y -qq xvfb x11vnc novnc websockify fonts-noto-cjk x11-apps imagemagick) >/tmp/gui-apt.log 2>&1
fi
fc-list 2>/dev/null | grep -qi "noto sans cjk" || (apt-get install -y -qq fonts-noto-cjk >/tmp/gui-apt-cjk.log 2>&1 || true)

# 2) mihomo 双实例
cd "$NET" || exit 1
if ! ss -lnt 2>/dev/null | grep -q ':7890'; then
  say "启动 mihomo 主实例(7890)"
  (setsid nohup ./bin/mihomo -d conf -f conf/config.yaml >/tmp/mh.log 2>&1 </dev/null &)
fi
if ! ss -lnt 2>/dev/null | grep -q ':7891'; then
  say "启动 mihomo 住宅链(7891)"
  (setsid nohup ./bin/mihomo -d conf2 -f conf2/chain.yaml >conf2/chain.log 2>&1 </dev/null &)
fi
sleep 6

# 3) Xvfb
if ! pgrep -x Xvfb >/dev/null; then
  say "启动 Xvfb :99"
  (setsid nohup Xvfb :99 -screen 0 1400x1050x24 -nolisten tcp >/tmp/xvfb99.log 2>&1 </dev/null &)
  sleep 2
fi

# 4) chromium（keepchr 保活，内部会跑 restore.js 注入 cookies + 指纹伪装）
if ! ss -lnt 2>/dev/null | grep -q ":$PORT"; then
  say "启动 chromium 保活进程"
  (setsid nohup "$FB/keepchr.sh" >/dev/null 2>&1 </dev/null &)
fi
say "等待会话恢复..."
for i in $(seq 1 24); do
  sleep 5
  if curl -s -m 3 "http://127.0.0.1:$PORT/json/version" >/dev/null 2>&1; then break; fi
done
sleep 6

# 5) VNC + websockify
[ -f /root/.vnc/passwd ] || x11vnc -storepasswd "${VNC_PASS:?请设置 VNC_PASS}" /root/.vnc/passwd >/dev/null 2>&1
pgrep -x x11vnc >/dev/null || { say "启动 x11vnc(5900)"; (setsid nohup x11vnc -display :99 -forever -shared -rfbport 5900 -rfbauth /root/.vnc/passwd -localhost -repeat -wait 15 -defer 15 -ncache 0 >/tmp/x11vnc.log 2>&1 </dev/null &); sleep 2; }
ss -lnt 2>/dev/null | grep -q ':6080' || { say "启动 websockify(6080)"; (setsid nohup websockify --web=/usr/share/novnc 6080 127.0.0.1:5900 >/tmp/websockify.log 2>&1 </dev/null &); sleep 2; }

# 6) 统一入口（noVNC + 上传/下载 API）
ss -lnt 2>/dev/null | grep -q ':8091' || { say "启动 webhub(8091)"; (setsid nohup node "$FB/webhub.js" >>/tmp/webhub.log 2>&1 </dev/null &); sleep 2; }

# 7) 固定域名隧道
TOK="${CF_TUNNEL_TOKEN:-}"
if [ -n "$TOK" ] && ! pgrep -f "cloudflared tunnel run --token" >/dev/null; then
  say "启动 cloudflared(gui-vnc)"
  (setsid nohup "$TOOL/cloudflared" tunnel run --protocol http2 --token "$TOK" >/tmp/cf.log 2>&1 </dev/null &)
  sleep 12
fi

# 8) 云端下载目录
mkdir -p /root/Downloads
node -e "
const p=require('$FB/node_modules/puppeteer-core');
(async()=>{try{const b=await p.connect({browserURL:'http://127.0.0.1:$PORT',protocolTimeout:20000});
const c=await b.target().createCDPSession().catch(()=>null);
if(c){await c.send('Browser.setDownloadBehavior',{behavior:'allow',downloadPath:'/root/Downloads',eventsEnabled:true}).catch(()=>{});}
await b.disconnect();}catch(e){}})()" >/dev/null 2>&1

say "--------------------------------------------"
say "say "打开: https://<YOUR_DOMAIN>/vnc.html?autoconnect=1&resize=scale""
say "传文件: https://<YOUR_DOMAIN>/upload"
say "关闭: bash "$FB/stop.sh""
