# dsh —— 单容器 DSH 编排

把「一个 Docker 容器里跑一套带登录门的开发环境」拆成 8 个各管一件事的脚本。
每一条注释背后的数字都是从故障现场捞出来的，不是估的。

## 为什么单独成目录

`scripts/` 管的是**容器外**（宿主侧）的保活；这里管的是**容器内**（DSH 本体）的启动与自限。
两者边界很清楚：宿主侧脚本挂了，容器还在；容器内脚本挂了，容器就成个空壳。

## 文件

| 文件 | 行数 | 职责 |
|---|---|---|
| `Dockerfile.example` | 106 | 镜像：Python 工具链（impacket/pwntools 等）+ RE 工具（jadx/apktool/wabt/adb）+ 阿里源加速 |
| `supervise.sh` | 176 | 容器主进程：起 web(127.0.0.1:19000) + gate(0.0.0.0:18000)，管内存、管 Chromium、管 core dump |
| `bootstrap-env.sh` | 123 | 容器重建后补系统环境（node:24-bookworm-slim 缺一堆东西） |
| `dsh-up.sh` | 66 | `docker run` 全参数：cgroup 上限、共享内存、网络、挂载 |
| `chromium-guard.sh` | 92 | Chromium 实例数上限 + 孤儿回收，默认留 3 个 |
| `credentials-guard.sh` | 55 | 启动时校验凭据文件存在且权限正确，缺了就拒绝起服务 |
| `patch-auto-continue.sh` | 25 | 给前端打补丁：长任务自动续跑（避免网关超时中断） |
| `apply-image.sh` | 22 | 换镜像后重建 + 健康探测，失败自动回滚到旧容器 |
| `verify-browser.cjs` | 26 | 无头 Chromium 冒烟测试（能否真的 launch 并截图） |

## 三处「用血换来的」参数

这三条是这份代码里最值钱的部分——每一个数字都对应一次真实的 OOM 或崩溃。

### ① V8 老年代上限 = 3072 MB，不是 8192

```bash
export NODE_OPTIONS="${NODE_OPTIONS_OVERRIDE:---max-old-space-size=3072}"
```

| 阶段 | 值 | 结果 |
|---|---|---|
| 最初 | 8192 | V8 被告知「你有 8G」，不肯积极 GC，一路涨到被内核 OOM 硬杀 |
| 11-22 | 2560 | 仍偏高：堆上限接近容器上限 → 启动爬升期直接撞 cgroup 硬限 |
| 11-27 | 1536 | 容器上限抬到 6g 后重算 |
| 11-30 定稿 | **3072** | DSH ≤3G + billion-context ~0.9G + Chromium(3 个) ≤1.5G，实测 `memory.peak 5255MB`，`oom_kill` 保持 0 |

**核心教训**：`--max-old-space-size` 不是「告诉 V8 有多少内存」，而是「告诉 V8 什么时候该 GC」。
设得比 cgroup 上限还大，等于让 V8 疏于回收，把杀进程的活交给内核。

### ② `ulimit -c 0`

```bash
ulimit -c 0 2>/dev/null || true
```

容器 CWD = `/opt/dsh` = 宿主 `/workspace/.../apps/dsh`，`ulimit -c` 默认 unlimited，
`core_pattern` 又是相对的 `core`。**任何进程崩一次就在宿主 /workspace 落一个 ~1.5G 的 `core.<pid>`。**
2026-11-14 07:55–08:14 攒了 8 个 core（名义 12G），就是这么来的。

### ③ Chromium 实例数上限 = 3

playwright/puppeteer 反复 `launch` 不 `close`，十几个实例能把 3 核吃满
（11-28 整机负载 228 的根因）。单实例护栏在 `chromium-nosandbox` 包装器里
（renderer 4 / V8 512MB），`chromium-guard.sh` 补的是**实例数**和**孤儿回收**。

## 用法

这些脚本在生产里是分散部署的（`/opt/dsh/` 容器内 + `keep/dsh/` 宿主侧），
这里按职责归类放一起，方便读。要真跑需要先改三处：

```bash
export KJ_ROOT=/your/project/root      # 默认 /workspace/KhadaJhin
export KJ_NET=your_docker_network      # 默认 kj_apps
# 容器内存上限在 dsh-up.sh 里，按你的实际池子调
```

## 与其他仓库的关系

| 仓库 | 管什么 |
|---|---|
| `sandbox-ops/scripts/` | 容器**外**：cpolar/frp 隧道、cron 编排、备份自愈、巡检、OOM 护栏 |
| `sandbox-ops/dsh/`（本目录） | 容器**内**：DSH 进程、内存自限、Chromium 治理、镜像与环境 |
| `sandbox-ops/workers/` | 容器**外**（Cloudflare）：反查容器是否还活着，超时发邮件 |
| `dsh-toolkit/` | DSH 的**门**：登录、邀请制、HTTPS 反代、会话 CLI |

三层保活的完整链路：`workers/wb-keeper` 从外部定时打容器 → 容器内 `supervise.sh` 维持进程 →
宿主 `scripts/devtop-keepalive.sh` 由 cron 每 2 分钟兜底 → `scripts/selfkeep/run.sh` 自铸 token。
**任何一层挂了，上一层都能把它拉回来**；只有「容器本身被删」这种，才需要最外面的 Cloudflare 报警。
