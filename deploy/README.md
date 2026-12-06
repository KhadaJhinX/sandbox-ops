# 容器编排：为什么"全部目录挂载"能救回启动卡死

`docker-compose.example.yml` 是这套环境里**唯一一个容器**的定义文件。
它很短，但每一行都对应一次事故。

---

## 关键设计

### 1. 全部目录挂载，不做单文件挂载

```yaml
volumes:
  - ./config:/config
  - /workspace:/workspace
  - /var/run/docker.sock:/var/run/docker.sock
  - ./config/cont-init:/custom-cont-init.d
```

早期用单文件挂载（`- ./config/xxx.sh:/custom-cont-init.d/xxx.sh`），沙箱休眠恢复时
**宿主上的文件尚未就绪，容器初始化脚本读到空文件直接卡死**，表现为"容器起不来但也没报错"。

改成整目录挂载后，初始化脚本读的是目录里"当下存在"的内容——**文件没准备好就是没准备好，不会读到半截**。

> 一条通用经验：容器里挂配置文件，**能挂目录就别挂单文件**。单文件挂载在宿主机上
> 表现为 inode 绑定，任何"重写文件"的操作（sed -i、编辑器保存、原子替换）都会让容器里看到旧内容或空内容。

### 2. `shm_size: 5gb`

`/dev/shm` 默认 64MB。Chromium 一开就崩，且崩得很隐蔽（页面白屏、无日志）。
给到 5GB 之后，"浏览器在容器里跑不稳"这类问题基本消失。

### 3. `docker.sock` 挂进容器

容器里能 `docker ps / inspect / start`，这是**哨兵与自愈**的前提：
`sentinel.sh` 靠它在桌面容器被停掉时重新拉起，`healthcheck.sh` 靠它发现清单外的长期残留容器。

代价是容器权限变大，所以在受控的个人环境里用；生产环境应换成受限的 socket 代理。

### 4. 日志上限

```yaml
logging:
  driver: json-file
  options: { max-size: "10m", max-file: "3" }
```

没有上限时，`json-file` 会把日志无限堆在宿主的 `/var/lib/docker`，
**OOM 还没来，磁盘先满**。这条和 `log-trim.sh` 是配套的：一个管道内、一个管道外。

### 5. `restart: unless-stopped`

配合 `sentinel.sh` 形成两层：compose 层自己重启，哨兵层在"被手动 stop"时再拉一把。

---

## 用到哪些外部变量

只列名字，值全部来自 `.env`（不在仓库里）：

| 变量 | 用途 |
|---|---|
| `CUSTOM_USER` | 自定义登录用户名 |
| `PASSWORD` | Web 登录口令 |
| `SSH_PASSWORD` | 容器内 SSH 口令（`keep/devtop-keepalive.sh` 也接受别名 `SSH_PASS`） |

> 这个文件里**没有一行明文口令**。之前把口令写在注释里（"登录：xxx / yyy"）的习惯已经清掉了——
> 注释也是仓库内容，一样会泄露。

> ⚠️ **两个变量名的来历**：compose 走 `SSH_PASSWORD`（官方镜像的约定），cron 里更习惯写
> `SSH_PASS`。`devtop-keepalive.sh` 两个都认，顺序是 `SSH_PASS` → `SSH_PASSWORD`。
> 两者都没设时它**不会静默跳过**，而是往 `keepalive.log` 写一行 `WARN 未设 SSH_PASS/SSH_PASSWORD` —— 
> 这条日志就是「root 口令没同步」的唯一线索，巡检时值得看。
