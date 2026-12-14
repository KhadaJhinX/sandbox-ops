# nginx 配置示例（dsh-tls）

`dsh-tls.example.conf` 是沙箱 TLS 终止层容器的完整配置（2026-12-14 三修复后的版本），
对应线上 `/workspace/KhadaJhin/conf/dsh-tls.conf`（只读挂载进 `dsh-tls` 容器，`nginx -s reload` 零中断生效）。

## 三个修复点（为什么改）

1. **`Connection: upgrade` 矛盾头**：`proxy_set_header Connection "upgrade"` 写死后，
   HTTP/2 浏览器（无 Upgrade 头）会给上游发 `Upgrade: `（空）+ `Connection: upgrade` 的矛盾组合，
   Node parser 进入等待升级状态后把 socket 关掉 → `upstream prematurely closed connection`。
   修法：`map $http_upgrade $connection_upgrade` 按需置空（置空也是 upstream keepalive 复用的前提）。

2. **无 upstream keepalive**：gate 重启窗口（秒级）内每个请求都新建连接，必 502。
   修法：`upstream` + `keepalive 32` + `proxy_next_upstream`（error timeout，重试 3 次 / 8s）。

3. **`proxy_pass https://域名` 只在启动时解析一次**：dsh 容器 rm/run 重建后 IP 变化，
   nginx 永远连旧 IP → 502 不自愈。修法：`resolver 127.0.0.11`（Docker 内置 DNS）+
   `server dsh:8000 resolve`（nginx ≥1.27.3）。

另：`keepalive_timeout 30s` 与四层隧道空闲回收对齐；`keepalive_timeout 65s` 时会出现
"隧道先断、nginx 还以为连接在"的假活连接。

## 使用

- 域名占位符统一为 `YOUR_DOMAIN`（含 `desktop.YOUR_DOMAIN`），证书路径 `/etc/nginx/certs/`。
- 生效方式：改完 `nginx -t` 校验后 `docker exec dsh-tls nginx -s reload`，无需重启容器。
