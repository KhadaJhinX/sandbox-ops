# sandbox-ops · 把受限容器做成准云服务器

在一台 **4 核 / 8 GiB / 无 swap / overlayfs / 无公网 IP** 的受限容器里，长期跑 6 个站点 + 两套 RAG 服务，
并做到：**重启能活、被杀能起、数据能回、失联能被告知。**

> 这不是一堆"运维脚本合集"——它回答的是一个问题：
> **当平台随时可能因为「无会话」回收你的容器，你怎么让它看起来像一台真的云服务器？**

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
│  ② 巡检    healthcheck.sh       */10 60+ 项探测，flock 防重入│
│  ③ 兜底    mem-guard.sh         */2  oom_score_adj + 两档回收│
│           host-watchdog.sh           宿主侧看门狗           │
│  ④ 数据    kj-backup.sh         22:00 全量 + sha256 + .done │
│           kj-resume.sh          整点 断点续传 / 残包重打     │
│           manifest-check.sh     06:00 6753 文件基线校验      │
└──────────────────────────────────────────────────────────┘
```

**设计要点**：内环只能"尽力保活"，真正判定死亡必须在容器外。
容器自己都发不出消息的时候，还指望它报警是不现实的——所以判死逻辑放在 Cloudflare Worker 上。

---

## 实测量化

| 维度 | 数字 |
|---|---|
| 定时任务 | 17 条，按分钟分档错峰（`0,10,20…` 与 `5,15,25…` 两条车道，避免写同一文件互覆盖） |
| 巡检 | 674 行脚本 / 60+ 项探测，每 10 分钟一轮，`flock` 单实例 |
| 备份 | 每日 22:00 全量，单份 **14G**，保留 **7 天**，本地 + OneDrive 双存，带 `.sha256` |
| 完整性 | **6753 个文件** 基线，少一个即 FAIL |
| 内存护栏 | 触发 2 分钟一次，关键进程 `oom_score_adj=-900`，两档水位回收 |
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
  sb-tunnel-clear.sh    清理僵死的隧道会话
  selfkeep/             登录态续期与 token 滚动
  healthcheck.sh        巡检：容器 / 隧道 / 磁盘 / 内存 / 完整性 / 凭据
  mem-guard.sh          OOM 护栏：oom_score_adj + 两档分级回收
  host-watchdog.sh      宿主侧看门狗
  backup/kj-backup.sh   每日全量（tgz + sha256 + .done）
  backup/kj-resume.sh   整点自愈：断点续传 / 残包重打
  manifest-check.sh     业务目录完整性基线（manifest-daily.sh 每周重建）
  verify-all.sh         120 行全量确认：把所有修复点复验一遍
  hooks/                容器 init/profile 钩子（重建后自动恢复环境）
  gui-remote/           GUI 远程四件套：start / keep-app / gate.js / stop（配 docs/gui-remote.md）
  sites-up.sh           站点拉起：幂等判断 + 内存/CPU 限额 + 反代挂载（示例已剔除商业站点）
  secret-scan.sh        明文凭据扫描（每日 06:00）
  cf-watch.sh           读 Cloudflare KV 核对「沙箱外保活」真实状态（纯观测，独立 cron）
  log-trim.sh           日志轮转
  cert-guard.sh         ACME 证书续期守护
  ssh-autoban.sh        SSH 爆破自动封禁（nft/firewalld 双后端 + 动态白名单）
  server-expiry.sh      服务器到期提醒（分档发信，配置在 conf/ 下）
  domain-watch.py       域名/证书到期监控与告警
  crontab-watch.sh      crontab 漂移监控
  biz.sh                业务自动化调度 wrapper
workers/                Cloudflare Workers 源码（wb-keeper / wb-watch）
dsh/                    容器内远景：镜像 + 主进程监督 + 内存自限 + Chromium 治理（配 dsh/README.md）
docs/                   八篇设计文档 + reports/（4 份迁移与审计交付报告）
RESTORE.md              恢复手册：从零到可用
deploy/                 容器编排：docker-compose.example.yml + 为什么"全目录挂载"能救卡死
configs/                示例配置（值全部是占位符）
```

---

## 六篇文档

| 文档 | 讲什么 |
|---|---|
| [docs/keepalive.md](docs/keepalive.md) | 双环保活：内环 cron + 外环 Worker 判死，token 滚动与 401 排查 |
| [docs/backup.md](docs/backup.md) | `.tgz + .sha256 + .done` 三件套与整点自愈，RPO 怎么保证 |
| [docs/integrity.md](docs/integrity.md) | 6753 文件基线：哪些该排除，为什么假阳性会演变成死锁 |
| [docs/oom.md](docs/oom.md) | 无 swap 下怎么不被 OOM 杀：预算、阈值、`oom_score_adj` 分级 |
| [docs/tunnel.md](docs/tunnel.md) | cpolar / frp / CF Tunnel / Tailscale 四路对比与适用边界 |
| [docs/gotchas.md](docs/gotchas.md) | 七个真踩过的坑（TZ、overlayfs、hairpin NAT、随机容器泄漏…） |
| [docs/desktop.md](docs/desktop.md) | Web 桌面暴露：TLS 端口、basic auth、WebSocket 超时、临时链接风险 |
| [docs/gui-remote.md](docs/gui-remote.md) | 容器内 GUI → 浏览器：Xvfb / x11vnc / noVNC / WebSocket / 隧道 |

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
