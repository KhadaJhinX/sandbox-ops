# 换一台服务器要几步：两条命令

> 2026-12-11 起，六个站从「Cloudflare 隧道回源」改成「自建云服务器 + frp 回源」。
> 这一篇只回答一个问题：**这台服务器一个月后到期，怎么在不停服的前提下换掉。**

---

## 一、为什么要有这一篇

原来六站靠 Cloudflare Tunnel：没有公网 IP、不用备案、开箱即用——代价是**延迟由 CF 边缘和隧道共同决定**，
而且一旦隧道断，六个站同时 404。

改成自建服务器之后，多了一台要维护的机器：它有 IP、有证书、有 frps 进程，也会到期。
所以真正要解决的不是"怎么搬一次"，而是**"每次到期都能搬"**。

答案是把服务器上的所有状态，压缩成**一个 env 文件 + 一个安装脚本**：

```
/opt/frp2/vps.env          VPS_IP / VPS_SSH_PORT / VPS_SSHK / FRPS_PORT   ← 唯一事实来源
provision-server.sh        在全新 Debian/Ubuntu 上装齐整套出口
migrate-frp-server.sh      调 provision → 改 frpc.toml → 重启 → 验证 → 更新 vps.env
```

---

## 二、换机：两条命令

```bash
# ① 新机开好（只要 root 密码），装 + 切 + 验证一步到位
bash /opt/dsh/bin/migrate-frp-server.sh <新IP> '<root密码>'

# ② 六站 DNS 指过去（自动 purge 缓存，1 分钟内生效）
bash /opt/dsh/bin/cf-cutover.sh to-server <新IP>
```

`migrate-frp-server.sh` 内部顺序：

```
provision-server.sh            装 nginx + frps + 六站 vhost + dsh 反代 + 证书挂载点
  ↓
改 /opt/frp2/frpc.toml 的 serverAddr
  ↓
重启 frpc（幂等）
  ↓
验证：10001 端口 + 六个域名逐个 curl
  ↓
回写 /opt/frp2/vps.env（下一轮 health.sh / cert-fanout.sh / cf-cutover.sh 自动读新 IP）
```

**关键设计：所有脚本都从 `vps.env` 取 IP，没有一个脚本写死地址。**
所以换机不需要改任何脚本，也不存在"漏改一处"的问题。

---

## 三、随时能退回去

自建服务器不是单行道。`cf-cutover.sh` 让六站 DNS 在两条链路之间秒切：

```bash
bash /opt/dsh/bin/cf-cutover.sh to-cf                    # 退回 CF 隧道
bash /opt/dsh/bin/cf-cutover.sh to-server <IP>           # 再切回自建
```

切换包含 `purge_everything`，避免把旧链路的结果挂在边缘。隧道 id 固定在脚本里，不需要记。

---

## 四、证书为什么要"一签三推"

Let's Encrypt 签发端放在沙箱（`acme.sh` + `dns_cf` DNS-01，泛域名 `*.domain + domain`），
续期后由 `cert-fanout.sh` 一次推到**三个不同的 TLS 终结端**：

| 位置 | 终结什么 | 缺了会怎样 |
|---|---|---|
| `dsh-tls` 容器（宿主 `conf/certs`） | `:5633` 的 TLS 在这里断 | 浏览器直接报证书过期 |
| 云服务器 `/etc/nginx/certs` | 六站 `443` 的 TLS 在这里断 | 六个站全线 HTTPS 告警 |
| gate（`/opt/dsh/tls`） | `dsh-tls → gate:8000` 这一跳 | 功能仍可用（`proxy_ssl_verify off`），但内部留着过期证书 |

**三个不是同一份文件的三个副本，是三个独立的终结端。** 少推一处，那一处就单独过期——这就是为什么必须一次跑完。

签发端只留一处：云服务器上的 `acme.sh` 与它的 cron 已经删除（避免两个签发端抢同一张证书）。

---

## 五、守护放在容器外

被守护的东西在容器里，守护它的进程就不能也在容器里：

```
workbuddy-devtop:/etc/cron.d/dsh-frp2
  */5   docker exec dsh bash /opt/dsh/bin/frp2-up.sh   # 没跑就拉起（幂等）
  */10  docker exec dsh bash /opt/dsh/bin/health.sh    # frpc / gate / 证书三方一致 / 服务器可达
```

沙箱容器内**只有 frpc 一个常驻进程**，没有任何守护脚本、没有 cron。
容器重建、镜像更换、进程被杀，都不会把守护一起带走。

实测（kill 后自动拉回）：

| cron 间隔 | 恢复耗时 |
|---|---|
| `*/1` | 45 秒 |
| `*/5` | 105 秒 |
| `*/5` + 清缓存 | 4 分 11 秒（含 purge） |

---

## 六、性能口径要分清"从哪测"

| 视角 | 六站响应 |
|---|---|
| 经 Cloudflare，香港边缘 | **63–325 ms**，全部 `cf-cache-status: HIT` |
| 强制 MISS 回源 | 97–152 ms |
| 直连源站绕开 CF | 15–96 ms |

> 在沙箱容器里 curl 这六个站会看到 1.5–2.7 s——那是**容器出网到 CF 边缘**慢，不是源站慢。
> 同一容器访问 `dsh:5633` 只要 0.27 s。测性能先确认"你站在哪测"。

另一个真问题：改前 40 次采样有 4 次 5 秒尖刺，全部卡在 `time_namelookup`——容器内 DNS 配的 `8.8.8.8` 在境内不通，
每次解析等满超时。换成 `223.5.5.5` + `timeout:1 attempts:2` 之后，40 次采样零尖刺。

---

## 七、这套方案的取舍

| 得到 | 失去 |
|---|---|
| 延迟可预期（不再受隧道抖动影响） | 多一台机器要维护、要续费 |
| 证书由自己签发，不依赖平台 | 一次续期要推三个终结端（已自动化） |
| 服务器可随时换、可随时退回 CF | 1C1G 的机器在多人长会话时是瓶颈 |
| 六个站与 dsh 流量彻底分开 | frpc 挂了最长 5 分钟才恢复（cron 间隔决定） |
