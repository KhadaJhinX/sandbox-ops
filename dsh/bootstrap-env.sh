#!/bin/bash
# /opt/dsh-keep/bootstrap-env.sh
# 源: /workspace/KhadaJhin/keep/dsh/bootstrap-env.sh
#
# 作用：dsh 容器由 node:24-bookworm-slim 重建后，自动补齐 DSH 运行所需的全部环境。
# 背景：slim 镜像不带 git/curl/ps/python3/pnpm/chromium 等；老服务器是宿主机直装，
#       "本来就有"。迁进容器后每次 docker rm + run 就会丢。本脚本保证重建后自动齐全。
# 幂等：环境已齐全时秒级返回，不阻塞启动。
set -u

LOG=/opt/dsh/bootstrap-env.log
mkdir -p /opt/dsh
say() { echo "[$(date '+%F %T')] $*" | tee -a "$LOG"; }

# ---------- 0. apt 镜像 ----------
# 官方 deb.debian.org 在国内实测 ~108KB/s，chromium 全家桶 200MB+ 要下几个小时，
# 会把 bootstrap 卡死（web 也跟着起不来）。阿里云实测 3.8MB/s。
# 只在源里还是官方地址时改写：人工换过镜像就不再动（幂等，且尊重手工配置）。
for SRC in /etc/apt/sources.list /etc/apt/sources.list.d/*.sources /etc/apt/sources.list.d/*.list; do
  [ -f "$SRC" ] || continue
  grep -q 'deb.debian.org' "$SRC" 2>/dev/null || continue
  sed -i 's|http://deb.debian.org/debian-security|https://mirrors.aliyun.com/debian-security|g
          s|http://deb.debian.org/debian|https://mirrors.aliyun.com/debian|g' "$SRC"
  say "apt mirror -> mirrors.aliyun.com ($SRC)"
done

# ---------- 1. 基础系统包 ----------
PKGS="git curl wget procps python3 python3-pip jq unzip zip rsync less vim-tiny \
sqlite3 ripgrep file ca-certificates tzdata build-essential openssh-client"
NEED_CMDS="git curl wget ps python3 pip3 jq unzip zip rsync less vi sqlite3 rg file"

# ---------- 2. 无头浏览器 / OCR 栈 ----------
# chromium: dsh-vision-router 的 vision_html_screenshot、rea 的 playwright 都要用
# fonts-noto-cjk: 中文截图不出现豆腐块
# tesseract + chi_sim: vision 的 OCR 工具
BROWSER_PKGS="chromium fonts-noto-cjk fonts-liberation fonts-dejavu-core \
tesseract-ocr tesseract-ocr-chi-sim tesseract-ocr-eng"
BROWSER_CMDS="chromium tesseract"

missing=""
for c in $NEED_CMDS $BROWSER_CMDS; do
  command -v "$c" >/dev/null 2>&1 || missing="$missing $c"
done

if [ -n "$missing" ]; then
  say "missing:$missing -> apt install"
  export DEBIAN_FRONTEND=noninteractive
  # apt 缓存放持久层（/var 不持久），重建时可离线复用，省去重复下载 250MB+
  ARCH=/opt/dsh/.apt-archives
  mkdir -p "$ARCH"
  AOPT="-o Dir::Cache::archives=$ARCH -o Acquire::Retries=3 -o Acquire::http::Timeout=25"
  apt-get $AOPT update -qq >>"$LOG" 2>&1
  # shellcheck disable=SC2086
  apt-get $AOPT install -y -qq --no-install-recommends $PKGS >>"$LOG" 2>&1
  say "base apt rc=$?"
  # shellcheck disable=SC2086
  apt-get $AOPT install -y -qq --no-install-recommends $BROWSER_PKGS >>"$LOG" 2>&1
  say "browser apt rc=$?"
else
  say "system + browser tools complete"
fi

# ---------- 3. chromium 无沙箱包装器 ----------
# 容器内以 root 跑，Chrome 强制要求 --no-sandbox，而插件启动参数里没有，
# 所以用一个透明包装器注入；PUPPETEER_EXECUTABLE_PATH 指向它。
WRAP=/usr/local/bin/chromium-nosandbox
if [ -x /usr/bin/chromium ]; then
  cat > "$WRAP" <<'EOS'
#!/bin/sh
# 内存护栏（2026-11-16）：沙箱 cgroup 是 4GiB 硬限，Chromium 多进程模型很容易把
# 内存顶满后被宿主机 OOM kill。--single-process 会让多标签/多 target 变得不稳，
# 所以改成「限渲染进程数 + 限 V8 老生代堆」两刀，效果等价但不牺牲稳定性。
exec /usr/bin/chromium \
  --no-sandbox \
  --disable-dev-shm-usage \
  --disable-gpu \
  --renderer-process-limit=4 \
  --js-flags=--max-old-space-size=512 \
  --disable-features=Translate,BackForwardCache,AcceptCHFrame \
  --disable-background-networking \
  --disable-extensions \
  "$@"
EOS
  chmod +x "$WRAP"
  say "wrapper ready: $WRAP"
fi

# ---------- 4. pnpm（持久化在 /opt/dsh/global，属 bind mount，重建不丢）----------
PNPM=/opt/dsh/global/bin/pnpm
if [ ! -x "$PNPM" ] || ! "$PNPM" -v >/dev/null 2>&1; then
  say "pnpm missing -> install 11.28.5 into /opt/dsh/global"
  npm i -g pnpm@11.28.5 --prefix /opt/dsh/global >>"$LOG" 2>&1
fi
if [ -x "$PNPM" ]; then
  ln -sf "$PNPM" /usr/local/bin/pnpm 2>/dev/null
  [ -e /opt/dsh/global/bin/pnpx ] && ln -sf /opt/dsh/global/bin/pnpx /usr/local/bin/pnpx 2>/dev/null
  say "pnpm ready: $("$PNPM" -v 2>/dev/null)"
else
  say "WARN pnpm still unavailable"
fi

# ---------- 5. pnpm store 固定到持久层（否则报 UNEXPECTED_STORE）----------
if ! grep -q '^store-dir=' /opt/dsh/.npmrc 2>/dev/null; then
  echo 'store-dir=/opt/dsh/.pnpm-store' > /opt/dsh/.npmrc
  say "npmrc store-dir written"
fi

# ---------- 6. 浏览器环境变量（供登录 shell / 人工排查用）----------
if [ -x "$WRAP" ] && ! grep -q PUPPETEER_EXECUTABLE_PATH /etc/profile.d/dsh-env.sh 2>/dev/null; then
  cat > /etc/profile.d/dsh-env.sh <<EOS
export PATH=/opt/dsh/global/bin:\$PATH
export PUPPETEER_EXECUTABLE_PATH=$WRAP
export CHROME_PATH=$WRAP
EOS
  say "profile env written"
fi

# ---------- 7. git 安全目录（bind mount uid 不一致时 git 会拒绝）----------
git config --global --get-all safe.directory 2>/dev/null | grep -qx '\*' \
  || git config --global --add safe.directory '*' 2>/dev/null

# ---------- 8. 汇总 ----------
say "env ready | node=$(node -v 2>/dev/null) npm=$(npm -v 2>/dev/null) pnpm=$(pnpm -v 2>/dev/null) git=$(git --version 2>/dev/null | awk '{print $3}') py=$(python3 -V 2>/dev/null | awk '{print $2}') chrome=$(/usr/bin/chromium --version 2>/dev/null | awk '{print $2}') tess=$(tesseract --version 2>/dev/null | head -1 | awk '{print $2}')"
