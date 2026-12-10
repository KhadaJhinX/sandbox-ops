#!/usr/bin/with-contenv bash
# v7（2026-11-13）：适配 KhadaJhin v6 保活体系
# 容器每次启动：重设凭据 → 跑 bootstrap（幂等，恢复 crontab/cpolar/sshd/nginx/cloudflared/全部业务容器）
set +e

echo "[devtop-init-fix] 开始..."

# 1) Web 登录凭据（KhadaJhin / ‹已脱敏›.，来自 .env 注入的环境变量）
if [ -n "${PASSWORD:-}" ]; then
    WEB_USER="${CUSTOM_USER:-root}"
    # Web 登录口令：只写 htpasswd
    printf '%s:%s\n' "${WEB_USER}" "$(openssl passwd -apr1 "${PASSWORD}")" > /etc/nginx/.htpasswd
    # 系统账号口令：与 Web 登录**刻意分离**，SSH 保持稳定
    SSH_PASS="${SSH_PASSWORD:-‹已脱敏›}"
    echo "root:${SSH_PASS}" | chpasswd
    echo "KhadaJhin:${SSH_PASS}" | chpasswd
    echo "[devtop-init-fix] 凭据已设置: ${WEB_USER}"
fi

# 1b) 把 UID 1000 的显示名改成 KhadaJhin（容器重建后 /etc/passwd 会回退成 dockremap）
#     只改名字，UID/GID/home 全部不动，桌面进程与文件属主不受影响。
if getent passwd 1000 | grep -q '^dockremap:'; then
    sed -i 's/^dockremap:/KhadaJhin:/' /etc/passwd /etc/group 2>/dev/null
    if [ -d /home/dockremap ] && [ ! -d /home/KhadaJhin ]; then
        mv /home/dockremap /home/KhadaJhin 2>/dev/null
    fi
    sed -i 's|^KhadaJhin:x:1000:1000::/home/dockremap:|KhadaJhin:x:1000:1000::/home/KhadaJhin:|' /etc/passwd
    sed -i 's/^KhadaJhin:x:1000:dockremap$/KhadaJhin:x:1000:/' /etc/group
    echo "[devtop-init-fix] UID 1000 显示名已改为 KhadaJhin"
fi

# 2) SSH host key 持久化
SSH_PERSIST="/config/.ssh-persist"
mkdir -p "${SSH_PERSIST}" 2>/dev/null
if [ -f "${SSH_PERSIST}/ssh_host_ed25519_key" ]; then
    cp -a "${SSH_PERSIST}"/ssh_host_* /etc/ssh/ 2>/dev/null
else
    cp -a /etc/ssh/ssh_host_* "${SSH_PERSIST}/" 2>/dev/null
fi
chmod 600 /etc/ssh/ssh_host_*_key 2>/dev/null

# 3) sshd 配置 + 启动（纯密码，允许 root）
mkdir -p /run/sshd
cat > /etc/ssh/sshd_config.d/99-devtop.conf << 'SSHEOF'
Port 22
ListenAddress 0.0.0.0
PubkeyAuthentication no
PasswordAuthentication yes
KbdInteractiveAuthentication yes
PermitEmptyPasswords no
PermitRootLogin yes
MaxAuthTries 6
X11Forwarding yes
UseDNS no
SSHEOF
pgrep -x sshd >/dev/null 2>&1 || /usr/sbin/sshd

# 4) 重建宿主机看门狗 cron（关键：/etc/cron.d 不在持久层，沙箱重建即丢）
if [ -f /workspace/KhadaJhin/keep/ensure-host-cron.sh ]; then
    /bin/bash /workspace/KhadaJhin/keep/ensure-host-cron.sh
fi

# 5) 跑 KhadaJhin bootstrap（幂等：crontab/cpolar/nginx/cloudflared/业务容器全自愈）
if [ -f /workspace/KhadaJhin/keep/bootstrap.sh ]; then
    /bin/bash /workspace/KhadaJhin/keep/bootstrap.sh
else
    echo "[devtop-init-fix] bootstrap.sh 不存在，跳过"
fi

# 1c) 壁纸：用 /config/wallpapers/khada-earth.jpg 覆盖 Xubuntu 默认壁纸
#     为什么这么做：这套 Selkies 桌面里 xfdesktop 不读 xfconf 的 backdrop 配置，
#     始终画 /usr/share/xfce4/backdrops/xubuntu-resolute-plucky-remix.png（实测确认）。
#     所以直接替换文件最可靠。原图备份为 .orig。
WP=/config/wallpapers/khada-earth.jpg
[ -f "$WP" ] || WP=/workspace/KhadaJhin/keep/devtop/wallpapers/khada-earth.jpg
if [ -f "$WP" ]; then
    D=/usr/share/xfce4/backdrops
    if [ ! -f "$D/xubuntu-resolute-plucky-remix.png.orig" ]; then
        cp -a "$D/xubuntu-resolute-plucky-remix.png" "$D/xubuntu-resolute-plucky-remix.png.orig" 2>/dev/null
    fi
    if command -v ffmpeg >/dev/null 2>&1; then
        ffmpeg -y -i "$WP" -vf scale=1920:1080 \
            "$D/xubuntu-resolute-plucky-remix.png" >/dev/null 2>&1
    fi
    echo "[devtop-init-fix] 壁纸已应用 khada-earth"
fi

# 1d) 彻底移除 aican.do：镜像重建后 /etc/s6-overlay 与 /etc/passwd 会还原，
#     这里统一把 s6 的取权用户改回 KhadaJhin，并删掉 aican.do 条目。
#     注意：必须在 s6-rc 服务启动前完成（cont-init.d 正好早于 s6-rc），
#     否则 svc-* 会因找不到用户而启动失败。
if getent passwd aican.do >/dev/null 2>&1; then
    # a) s6 启动脚本里的取权用户
    for f in $(grep -rl 'aican\.do' /etc/s6-overlay 2>/dev/null); do
        sed -i 's/aican\.do/KhadaJhin/g' "$f"
    done
    # b) profile.d 的 DEVTOP_USER / DEVTOP_GROUP
    if [ -f /etc/profile.d/99-devtop-env.sh ]; then
        sed -i 's/aican\.do/KhadaJhin/g' /etc/profile.d/99-devtop-env.sh
    fi
    # c) 组成员（sudo / users / docker），不改会丢权限
    sed -i 's/aican\.do/KhadaJhin/g' /etc/group /etc/gshadow
    # d) 删账号条目
    sed -i '/^aican\.do:/d' /etc/passwd /etc/shadow /etc/group /etc/gshadow
    echo "[devtop-init-fix] aican.do 已并入 KhadaJhin"
fi

# 1e) KhadaJhin 家目录固定为 /config（桌面配置与 cpolar 都在这）
if getent passwd KhadaJhin | grep -q '/home/KhadaJhin'; then
    sed -i 's|^KhadaJhin:x:1000:1000::/home/KhadaJhin:|KhadaJhin:x:1000:1000::/config:|' /etc/passwd
    echo "[devtop-init-fix] KhadaJhin home -> /config"
fi

# 1f) 浏览器标签页图标（草帽路飞）：替换 Selkies 前端的 icon.png / favicon.ico
#     原文件备份为 .orig，可随时还原。
for _f in icon.png favicon.ico; do
    _src=/workspace/KhadaJhin/keep/devtop/icons/$_f
    _dst=/usr/share/selkies/web/$_f
    if [ -f "$_src" ] && [ -f "$_dst" ]; then
        [ -f "$_dst.orig" ] || cp -a "$_dst" "$_dst.orig" 2>/dev/null
        cp -f "$_src" "$_dst" 2>/dev/null && echo "[devtop-init-fix] 图标已应用 $_f"
    fi
done

echo "[devtop-init-fix] 完成"
exit 0
