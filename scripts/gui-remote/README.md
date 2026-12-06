# gui-remote · 四件套（设计说明见 `docs/gui-remote.md`）

把「容器里没有显示器的 GUI」变成浏览器能看能点的桌面。四个文件各管一段：

| 文件 | 作用 | 关键点 |
|---|---|---|
| `start.sh` | 按需拉起整条流水线 | 依赖自检 + 自动安装；等待用 `curl /json/version` 而不是 `sleep` |
| `keep-app.sh` | 保活 GUI 进程 | 持久 profile；崩溃自动重启；CDP 端口探测 |
| `gate.js` | 统一入口（8091） | noVNC 静态 + WebSocket 代理 + 文件上传下载 + token 鉴权 |
| `stop.sh` | 只杀本栈进程 | 按命令行特征匹配，不误伤宿主其他服务 |

## 用法

```bash
export VNC_PASS='<自己设一个>'          # 不要写在脚本里
export CF_TUNNEL_TOKEN='<隧道 token>'   # 可选，不用隧道就不设
export APP_CMD='chromium --no-sandbox --display=:99'

bash start.sh        # 拉起全部
bash stop.sh         # 全部关闭
```

浏览器打开 `https://<你的域名>/vnc.html?autoconnect=1&resize=scale`；
传文件走 `/upload`（`gate.js` 提供）。

## 设计取舍

**为什么单独做一个 gate，而不是让隧道直接指 websockify**

隧道只能指向一个端口。noVNC 的静态文件、WebSocket 升级、文件上传三件事需要同一个入口，
而且都要鉴权。`gate.js` 做的就是「把三件事缝在一个端口上，用一个 token 统一管」。

**为什么 token 支持 `?k=` 和 cookie 两种**

浏览器里通过 cookie 走（一次登录后续免验）；命令行/脚本用 `?k=`（不依赖 302 与 cookie jar）。
两套都留，是因为自动化脚本用 cookie 常常调不通。

**为什么 kill 靠命令行特征而不是 pid 文件**

容器重启后 pid 全部失效，pid 文件反而成为陷阱。按 `ps -o args=` 里的特征串匹配，
**进程换了 pid 也能找对**，重启后无需重建状态。

## 注意

- `x11vnc` 必须带 `-localhost`，否则 5900 直接暴露在容器网络；
- VNC 密码通过 `VNC_PASS` 注入，本仓库**不含任何明文口令**；
- 这套是「看见」用的，不是「连上」用的——能 SSH 解决的事别上桌面。
