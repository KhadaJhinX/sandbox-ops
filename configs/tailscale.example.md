# Tailscale 接入示例（管理面组网，不用于对公网开放业务）

```bash
curl -fsSL https://tailscale.com/install.sh | sh
tailscale up --authkey=<YOUR_AUTH_KEY> --hostname=<YOUR_NODE_NAME> --accept-routes
tailscale status
```

要点：
- `--accept-routes` 才能走通子网路由；只连点对点可不加。
- 认证密钥有有效期，长期节点用 `--authkey` + 可复用密钥，别用交互登录。
- 不要把业务端口绑到 tailscale 网卡上对外——它适合管理面。
