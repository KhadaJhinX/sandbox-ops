#!/bin/bash
# apply.sh —— 在新环境/容器重建后，一键恢复 workbuddy-devtop 桌面的个人定制
#
# 作用：
#   1. 把 cont-init 权威副本同步回 devtop 的 config 挂载点
#   2. 在运行中的容器里执行：UID 1000 显示名改 KhadaJhin
#   3. 壁纸换成太空地球（替换默认壁纸文件）
#   4. 浏览器标签页图标换成草帽路飞
#   5. 重启 xfdesktop 让壁纸生效
#
# 用法：
#   bash /workspace/KhadaJhin/keep/devtop/apply.sh
#
# 背景（为什么壁纸要替换文件而不是改配置）：
#   这套 Selkies 桌面的 xfdesktop **不读** xfconf 的 /backdrop 配置，
#   实测它始终画 /usr/share/xfce4/backdrops/xubuntu-resolute-plucky-remix.png。
#   所以只能直接替换那个文件。原图备份为 .orig。
#
# 背景（为什么改名要写 cont-init）：
#   容器镜像自带的 UID 1000 叫 dockremap，s6 的 14 个服务都用 s6-setuidgid aican.do
#   （aican.do 也是 UID 1000）。改 /etc/passwd 里 UID 1000 的显示名即可，
#   UID/GID/home 不动，不影响 s6 取权。
set -u
K=/workspace/KhadaJhin/keep/devtop
C=/workspace/KhadaJhin/apps/devtop-deploy/config
CT=workbuddy-devtop
LOG=/workspace/KhadaJhin/keep/logs/devtop-apply.log
mkdir -p "$(dirname "$LOG")"
say() { echo "$(date '+%F %T') $*" | tee -a "$LOG"; }

say "=== devtop 定制恢复开始 ==="

# ---------- 1. 同步 cont-init 权威副本 ----------
if [ -f "$K/cont-init/devtop-init-fix.sh" ]; then
    mkdir -p "$C/cont-init"
    if ! cmp -s "$K/cont-init/devtop-init-fix.sh" "$C/cont-init/devtop-init-fix.sh"; then
        cp -f "$K/cont-init/devtop-init-fix.sh" "$C/cont-init/devtop-init-fix.sh"
        chmod +x "$C/cont-init/devtop-init-fix.sh"
        say "cont-init 已同步（容器下次启动生效）"
    else
        say "cont-init 已是最新"
    fi
else
    say "WARN: 找不到 $K/cont-init/devtop-init-fix.sh"
fi

# ---------- 2. 容器在跑就立即应用 ----------
if ! docker ps --format '{{.Names}}' | grep -qx "$CT"; then
    say "容器 $CT 未运行，跳过即时应用（下次启动由 cont-init 自动处理）"
    exit 0
fi

# 2a) UID 1000 显示名
if docker exec "$CT" getent passwd 1000 | grep -q '^dockremap:'; then
    docker exec "$CT" sh -c "
        cp -a /etc/passwd /config/passwd.bak-apply 2>/dev/null
        cp -a /etc/group  /config/group.bak-apply 2>/dev/null
        sed -i 's/^dockremap:/KhadaJhin:/' /etc/passwd /etc/group
        if [ -d /home/dockremap ] && [ ! -d /home/KhadaJhin ]; then
            mv /home/dockremap /home/KhadaJhin
        fi
        sed -i 's|^KhadaJhin:x:1000:1000::/home/dockremap:|KhadaJhin:x:1000:1000::/home/KhadaJhin:|' /etc/passwd
        sed -i 's/^KhadaJhin:x:1000:dockremap\$/KhadaJhin:x:1000:/' /etc/group
    " && say "UID 1000 显示名 -> KhadaJhin"
else
    say "UID 1000 已是 KhadaJhin"
fi

# 2b) 壁纸
WP="$K/wallpapers/khada-earth.jpg"
if [ -f "$WP" ]; then
    docker cp "$WP" "$CT:/tmp/khada-earth.jpg" >/dev/null 2>&1
    docker exec "$CT" sh -c '
        D=/usr/share/xfce4/backdrops
        [ -f "$D/xubuntu-resolute-plucky-remix.png.orig" ] || \
            cp -a "$D/xubuntu-resolute-plucky-remix.png" "$D/xubuntu-resolute-plucky-remix.png.orig"
        if command -v ffmpeg >/dev/null 2>&1; then
            ffmpeg -y -i /tmp/khada-earth.jpg -vf scale=1920:1080 "$D/xubuntu-resolute-plucky-remix.png" >/dev/null 2>&1
        else
            cp -f /tmp/khada-earth.jpg "$D/xubuntu-resolute-plucky-remix.png"
        fi
    ' && say "壁纸已替换"
else
    say "WARN: 找不到壁纸 $WP"
fi

# 2c) 浏览器标签页图标（草帽路飞）
for f in icon.png favicon.ico; do
    if [ -f "$K/icons/$f" ]; then
        docker exec "$CT" sh -c "[ -f /usr/share/selkies/web/$f.orig ] || cp -a /usr/share/selkies/web/$f /usr/share/selkies/web/$f.orig" 2>/dev/null
        if docker cp "$K/icons/$f" "$CT:/usr/share/selkies/web/$f" >/dev/null 2>&1; then
            say "图标已替换 $f"
        else
            say "WARN: 图标替换失败 $f"
        fi
    fi
done

# 2d) 重启 xfdesktop 让壁纸生效
docker exec -u 1000 "$CT" sh -c '
    export DISPLAY=:1 HOME=/config XDG_RUNTIME_DIR=/config/.XDG
    S=$(pgrep -x xfce4-session | head -1)
    if [ -n "$S" ]; then
        export DBUS_SESSION_BUS_ADDRESS=$(tr "\0" "\n" < /proc/$S/environ 2>/dev/null | grep DBUS_SESSION | cut -d= -f2-)
    fi
    pkill -x xfdesktop 2>/dev/null
    sleep 2
    setsid xfdesktop >/dev/null 2>&1 < /dev/null &
' && say "xfdesktop 已重启"

say "=== devtop 定制恢复完成 ==="

# ---------- 3. 面板配置（去掉 pager 工作区切换器） ----------
PK="$K/panel/xfce4-panel.xml"
PC="/config/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-panel.xml"
if [ -f "$PK" ] && [ -f "$PC" ]; then
    if ! cmp -s "$PK" "$PC"; then
        cp -f "$PC" "$PC.bak-apply" 2>/dev/null
        cp -f "$PK" "$PC"
        say "面板配置已同步（无 pager）"
        docker exec -u 1000 "$CT" sh -c "
            export DISPLAY=:1 HOME=/config XDG_RUNTIME_DIR=/config/.XDG
            S=\$(pgrep -x xfce4-session | head -1)
            [ -n \"\$S\" ] && export DBUS_SESSION_BUS_ADDRESS=\$(tr \"\\0\" \"\\n\" < /proc/\$S/environ 2>/dev/null | grep DBUS_SESSION | cut -d= -f2-)
            pkill -x xfce4-panel 2>/dev/null; sleep 2
            setsid xfce4-panel >/dev/null 2>&1 < /dev/null &
        " && say "xfce4-panel 已重启"
    else
        say "面板配置已是最新"
    fi
fi
