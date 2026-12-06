# 容器内 GUI → 浏览器：把「没有显示器的容器」变成能看见的桌面

容器里没显卡、没 X server、没声卡。要在浏览器里看到并操作一个真实 GUI（浏览器、编辑器、桌面），
需要把「虚拟显示 → 帧缓冲 → VNC → WebSocket → 浏览器」这四段串起来。

这套流水线在需要**跑带界面的程序**时特别有用：图形化工具、需要人眼确认的自动化、给远程同事看现场。

---

## 五段流水线

```
Xvfb :99（虚拟显示，无显卡）            ── 提供 DISPLAY=:99
    ↓
chromium / 桌面（--display=:99）        ── 真正跑 GUI 的程序
    ↓
x11vnc（-rfbport 5900 -rfbauth）         ── 把帧缓冲转成 VNC 协议
    ↓
websockify（6080 → 127.0.0.1:5900）     ── VNC 套进 WebSocket
    ↓
noVNC（/usr/share/novnc）               ── 浏览器里的 Canvas
    ↓
cloudflared tunnel                      ── 固定域名 + HTTPS
```

每一段都能单独替换，但**顺序不能变**。

---

## 六个真会踩到的点

**① `x11vnc` 必须加 `-localhost`**

不加就是 5900 端口裸奔在容器网络上。加了之后只有 websockify 能连它，
对外只剩 6080 一个 WebSocket 入口，攻击面小一个数量级。

**② 弱网下的三个参数**

```bash
x11vnc -forever -shared -repeat -wait 15 -defer 15 -ncache 0
```

- `-repeat`：按住方向键能连续滚，否则桌面"按一下动一下"；
- `-wait 15 -defer 15`：把轮询从默认 20ms 放宽到 15ms 级，**省 CPU**（4C8G 上很关键）；
- `-ncache 0`：关掉客户端缓存。开着省带宽，但滚动时会出现**画面撕裂/残影**，远程排障时容易误判。

**③ 等就绪，不要 `sleep` 固定秒数**

chromium 从冷启动到 DevTools 端口可用可能要 30 秒以上。用轮询：

```bash
for i in $(seq 1 24); do
  sleep 5
  curl -s -m 3 "http://127.0.0.1:$PORT/json/version" >/dev/null 2>&1 && break
done
```

`curl /json/version` 是 DevTools 的健康检查端点，**能返回就说明浏览器真的起来了**，
比 `pgrep chromium` 靠谱（进程在但没起来的情况太常见）。

**④ 容器重建会丢依赖**

`Xvfb`、`x11vnc`、`websockify`、`noVNC`、中文字体（`fonts-noto-cjk`）都不是基础镜像自带的。
启动脚本第一段应该是**自检 + 自动装**，否则每次容器重建都要人工救一次。
中文字体尤其容易漏：不装，浏览器里所有中文都是方块。

**⑤ 密码不要硬编码在脚本里**

`x11vnc -storepasswd` 的密码会写进 `~/.vnc/passwd`。脚本里出现明文密码 = 泄露。
正确做法：密码从环境变量或独立文件读，文件权限 600。

**⑥ 下载目录要显式设置**

CDP 连上后调一次：

```js
await c.send('Browser.setDownloadBehavior', {
  behavior: 'allow', downloadPath: '/root/Downloads', eventsEnabled: true
});
```

不设置的话，远程点"下载"会静默失败——**文件下到容器的默认目录，用户在浏览器里什么也看不到**。
这是远程桌面最容易被抱怨"点了没反应"的原因。

---

## 什么时候值得上这套

| 场景 | 值不值 |
|---|---|
| 需要人眼确认的自动化（登录、验证、图形化工具） | ✅ 值 |
| 给非技术同事看"机器上现在是什么状态" | ✅ 值 |
| 纯命令行任务 | ❌ 不值，SSH 就够 |
| 长期挂着给多人用 | ⚠️ 必须配鉴权 + 独立域名，别和业务站同域 |

> 一句话：**它解决的是「看不见」的问题，不是「连不上」的问题。**
> 能 SSH 解决的事，别上桌面。
