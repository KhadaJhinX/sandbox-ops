# sandbox-ops · 把受限容器做成准云服务器

在一台 **4 核 / 8 GiB / 无 swap / overlayfs / 无公网 IP** 的受限容器里，长期跑 6 个站点 + 两套 RAG 服务，
并做到：**重启能活、被杀能起、数据能回、失联能被告知。**

> 这不是一堆"运维脚本合集"——它回答的是一个问题：
> **当平台随时可能因为「无会话」回收你的容器，你怎么让它看起来像一台真的云服务器？**

---

## 2026-12-11 起的架构：六站落地自建服务器

六站已从「Cloudflare 隧道回源」改为「自建云服务器 + frp 回源」，CF 降为 DNS 与缓存层：

```
浏览器 ─→ Cloudflare（橙云 / 缓存）
            ↓ A 记录
        自建 VPS nginx(443, LE 泛域名) ─→ frps:7000
                                             ↑ frp 隧道
                                    沙箱内 frpc（唯一常驻）
                                             ↓
                                    172.x:8001..8006 六个站点容器
```

变化的意义：**延迟可预期、证书自己签、服务器可随时换、可随时退回隧道**。
换机只要两条命令（见 [docs/server-migration.md](docs/server-migration.md)），
因为所有脚本都从 `/opt/frp2/vps.env` 取地址，没有一个写死 IP。

> 下面"四道防线"仍然成立——只是"判死"的位置从 Cloudflare Worker 扩展到了容器外的 cron + 一台真服务器。

---

## 四道防线

```
               ┌──────────── 容器外 ────────────┐
               │  Cloudflare Worker  wb-watch   │  */15 判死：lastPull>90min 或 left<12h → 发信
               │  Cloudflare Worker  wb-keeper  │  /beat */3 · /ping * * * * * · /pull */20
               └───────────────▲────────────────┘
                               │ HTTPS（无公网入口，只靠 cron 驱动）
┌──────────────────────────────┴───────────────────────────┐
│  容器内                                                   │
│  ① 保活    devtop-keepalive.sh  */2  补二进制/配置、拉起隧道 │
│           selfkeep/run.sh       */3  续登录态、滚动 token   │
│  ② 巡检    healthcheck.sh       */10 70 项判定，flock 防重入│
│  ③ 兜底    mem-guard.sh         */2  oom_score_adj + 两档回收│
│           host-watchdog.sh           宿主侧看门狗           │
│  ④ 数据    kj-backup.sh         22:00 全量 + sha256 + .done │
│           kj-resume.sh          整点 断点续传 / 残包重打     │
│           manifest-check.sh     06:00 6733 文件基线校验      │
└──────────────────────────────────────────────────────────┘
```

**设计要点**：内环只能"尽力保活"，真正判定死亡必须在容器外。
容器自己都发不出消息的时候，还指望它报警是不现实的——所以判死逻辑放在 Cloudflare Worker 上。

---

## 实测量化

| 维度 | 数字 |
|---|---|
| 定时任务 | 17 条，按分钟分档错峰（`0,10,20…` 与 `5,15,25…` 两条车道，避免写同一文件互覆盖） |
| 巡检 | **1060 行脚本 / 70 项判定**（69 OK + 1 SKIP 是正常态），每 10 分钟一轮，`flock` 单实例 |
| 备份 | 每日 22:00 全量，单份 **14G**，保留 **7 天**，本地 + OneDrive 双存，带 `.sha256` |
| 完整性 | **6733 个文件** 基线（12-11 刷新），少一个即 FAIL |
| 内存护栏 | 2 分钟一次；`oom_score_adj` **四档**（隧道 -950 / 底座 -700 / DSH -300 / 桌面 +600）+ 两档水位回收 |
| 隧道 | 三路并存：cloudflared / cpolar / frp |
| 保活层数 | **三层**：cron 内环 → 哨兵容器（restart:always）→ Cloudflare Worker 判死 |
| 容器内编排 | 8 个脚本 / 585 行：镜像、主进程监督、环境自举、Chromium 治理、凭据校验、换镜像回滚 |
| 单轮同步耗时 | memory-sync 7.3s + docs-sync 16.2s ≈ 23s |

---

## 目录

```
scripts/
  bootstrap.sh          一键自举：容器重建后一条命令恢复全部
  sentinel.sh           哨兵容器（restart:always）每 60s 拉起 devtop
  ensure-host-cron.sh   重建宿主 /etc/cron.d，让 cron 在容器重建后仍在
  devtop-keepalive.sh   内环保活：补二进制、补配置、拉起隧道
  cpolar-up.sh / frpc-up.sh / cpolar-ssh-up.sh  三路隧道拉起
  cpolar-backup-on.sh / cpolar-backup-off.sh   备用隧道开关（主隧道坏了才开，避免并发被掐）
  sb-tunnel-clear.sh    清理僵死的隧道会话
  selfkeep/             登录态续期与 token 滚动
  healthcheck.sh        巡检：容器 / 隧道 / 磁盘 / 内存 / 完整性 / 凭据
  mem-guard.sh          OOM 护栏：四档 oom_score_adj + 两档水位回收
  host-watchdog.sh      宿主侧看门狗
  backup/kj-backup.sh   每日全量（tgz + sha256 + .done）
  backup/kj-resume.sh   整点自愈：断点续传 / 残包重打
  backup/kj-restore.sh  一条命令还原任意一天（本地/云端任选，只列完整的）
  backup/kj-upload.sh   上传远端 + 逐份校验
  devtop-apply.sh       容器重建后一键把 devtop 配置打回去
  devtop-init-fix.sh    init 阶段重设凭据 + 恢复 crontab/sshd/nginx（每次启动都跑）
  manifest-check.sh     业务目录完整性基线（manifest-daily.sh 每周重建）
  verify-all.sh         129 行 / 27 项全量复验：把所有修复点重跑一遍
  hooks/                容器 init/profile 钩子（重建后自动恢复环境）
  server/               服务端出口：provision / migrate / cutover / cert-fanout / frp2-up / health
  sites-up.sh           站点拉起：幂等判断 + 内存/CPU 限额 + 反代挂载（示例已剔除商业站点）
  secret-scan.sh        明文凭据扫描（每 30 分钟；容器内可改写 + 宿主只读两层）
  secret-scan-host.py   宿主侧明文巡检（只读、只统计；凭据工作区单独计数不算泄露）
  tree-layout.py        六目录第一层白名单比对（只报不删，基线是文本清单）
  cf-watch.sh           读 Cloudflare KV 核对「沙箱外保活」真实状态（纯观测，独立 cron）
  log-trim.sh           日志轮转
  cert-guard.sh         ACME 证书续期守护
  ssh-autoban.sh        SSH 爆破自动封禁（nft/firewalld 双后端 + 动态白名单）
  server-expiry.sh      服务器到期提醒（分档发信，配置在 conf/ 下）
  domain-watch.py       域名/证书到期监控与告警
  crontab-watch.sh      crontab 漂移监控
  biz.sh                业务自动化调度 wrapper
workers/                Cloudflare Workers 源码 + 绑定/部署/写预算说明（wb-keeper / wb-watch，见 workers/README.md）
dsh/                    容器内远景：镜像 + 主进程监督 + 内存自限 + Chromium 治理（配 dsh/README.md）
docs/                   十篇设计文档（迁移审计报告含环境细节，不随仓库公开）
RESTORE.md              恢复手册：从零到可用
deploy/                 容器编排：docker-compose.example.yml + 为什么"全目录挂载"能救卡死
configs/                示例配置（值全部是占位符）
```

---

## 设计文档

| 文档 | 讲什么 |
|---|---|
| [docs/keepalive.md](docs/keepalive.md) | 双环保活：内环 cron + 外环 Worker 判死，token 滚动与 401 排查 |
| [docs/backup.md](docs/backup.md) | `.tgz + .sha256 + .done` 三件套与整点自愈，RPO 怎么保证 |
| [docs/integrity.md](docs/integrity.md) | 6733 文件基线：哪些该排除，为什么假阳性会演变成死锁 |
| [docs/oom.md](docs/oom.md) | 无 swap 下怎么不被 OOM 杀：预算、阈值、`oom_score_adj` 分级 |
| [docs/tunnel.md](docs/tunnel.md) | cpolar / frp / CF Tunnel / Tailscale 四路对比与适用边界 |
| [docs/gotchas.md](docs/gotchas.md) | 七个真踩过的坑（TZ、overlayfs、hairpin NAT、随机容器泄漏…） |
| [docs/detectors.md](docs/detectors.md) | 70 项判定项逐条讲：查什么、判据怎么写、为什么加 |
| [docs/incidents.md](docs/incidents.md) | 六次事故复盘：一次 9 小时静默停摆、12 GB core、脱敏备份成了明文避难所 |
| [docs/server-migration.md](docs/server-migration.md) | 换一台服务器要几步：两条命令；证书为什么"一签三推" |
| [docs/desktop.md](docs/desktop.md) | Web 桌面暴露：TLS 端口、basic auth、WebSocket 超时、临时链接风险 |

---

## 快速开始

```bash
export KJ_ROOT=/workspace/<your-project>     # 所有脚本都读这个变量，默认 /workspace/KhadaJhin
bash scripts/healthcheck.sh                  # 先跑一轮巡检，只读、不动文件
```

> ⚠️ 这份代码来自真实生产环境，**没有任何凭据**：token、口令、域名、IP 全部是占位符（`<YOUR_...>`）。
> 用之前把 `configs/` 里的示例复制成真实配置，并确保它们在 `.gitignore` 里。

## 许可

MIT
