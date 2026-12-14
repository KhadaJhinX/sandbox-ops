# 七个真踩过的坑

按"踩到时的损失"排序。每条都写清现象、根因、改法。

---

## 1. cron 不继承时区，日志时间差 8 小时

**现象**：脚本里 `date` 打出来是 UTC，日志时间比实际晚 8 小时，跨零点算日期直接错一天。

**根因**：`/etc/localtime` 是 `Etc/UTC`；只有交互式 shell 靠容器 ENV 的 `TZ` 显示北京时间。
cron 起作业时**不继承 daemon 的 TZ**。

**改法**：在 crontab 文件头部显式写 `TZ=Asia/Shanghai`，等价于老机器的 `CRON_TZ`。
这一行会影响后面所有作业，是最省事的修法。

---

## 2. 备份"文件在"但只有半份

**现象**：容器重启，`tar` 被杀，留下 14G 的残包；`ls` 看起来一切正常，直到真要恢复。

**改法**：`.done` 完成标记 + `.sha256` 校验 + 整点自愈（见 [backup.md](backup.md)）。

---

## 3. 两条任务同时写同一个文件

**现象**：偶发丢节，难以复现。

**根因**：`memory-sync` 写「云端事实」节，`memory-merge` 整份重建，两者都挂 `*/10`，同分钟启动。

**改法**：分车道 `0,10,20…` 与 `5,15,25…`；**任何两个会写同一文件的作业都不许同分钟**
（见 dsh-memory-sync 仓库的 `docs/failure-modes.md`）。

---

## 4. OOM 杀掉 sshd，彻底失联

**现象**：容器还在，SSH 连不上，只能等平台重置。

**改法**：`oom_score_adj` 压成四档（隧道 -950 / 底座 -700 / DSH -300 / 桌面 +600）+ 两档水位分级回收（见 [oom.md](oom.md)）。

---

## 5. `docker run --rm` 的临时容器泄漏

**现象**：`docker ps` 里一堆随机名字的容器，活了几小时，悄悄吃内存。

**易错点**：MCP 后端**本来就是长活容器**，按 1 小时判"泄漏"必然误报。
识别要同时看 `Entrypoint` 和 `Cmd`，不能只看 `Cmd`。

**改法**：白名单 + 只看清单外容器 + 超过 1 小时才告警（见 `healthcheck.sh` 的 `container:stray`）。

---

## 6. 完整性检查的假阳性变成死锁

**现象**：每天 FAIL，人工确认没删东西，但基线永远不更新，越查越乱。

**根因**：把日志、SQLite 瞬时文件算进了基线；轮转/checkpoint 一发生就 FAIL，
而 FAIL 又阻止基线更新。

**改法**：排除 OS 垃圾 / `*.log` / `*-wal|shm|journal`；先 check 后 gen（见 [integrity.md](integrity.md)）。

---

## 7. `/root` 由宿主持久挂载，但你以为它会被重置

**现象**：以为容器重启会清空 `/root`，把重要数据放别处；或者反过来，把临时文件放在会持久化的目录里，越堆越多。

**改法**：动手前先确认哪些路径是 bind mount：
- `/root` → 宿主 bind mount（**持久**）
- `/config` → 只存在于特定容器（cron 恢复源）
- 其余目录多为 overlayfs，重启即丢

**在容器里做运维，第一条永远是：先搞清哪块盘会丢、哪块不会。**

---

## 2026-12-13/14 新增

1. **pnpm install 会先删 modules 再解析依赖**。`ERR_PNPM_NO_MATCHING_VERSION` 报出来时目录已经空了。
   执行前必须有 pnpm store（`/opt/dsh/.pnpm-store`，1.1 GB）或备份兜底。

2. **插件豁免是安全网，不是消警告工具**。`engines.dsh` 明确排除当前版本的插件，加豁免强行加载
   会让它在不认识的运行时里跑——实测 `dsh-ops@0.5.7` 豁免后 `publication/registrar.js` 抛
   `AggregateError`，新建会话直接失败。正确姿势：让 DSH 跳过它，等上游适配。

3. **日志是追加写的，`tail` 验证是假的**。`dsh-web.log` 由 supervise 追加，重启后 `tail -60`
   拿到的多是上一轮记录。验证改没生效：把日志 mv 走再重启，看新文件。

4. **DSH 插件错误分类在 Windows 上有缺陷**：gh 缺失时 Linux 走 `GhMissingError` → 友好文案；
   Windows 的 cmd.exe 多行参数抛其他异常 → 落到 `unavailable` 显示原始堆栈。不是云端有特殊配置。

5. **本机测量不可信时的三件套**：`https_proxy` 指向 WorkBuddy sandbox-cli（端口每会话都变）、
   Clash Verge 系统代理 7897、`atguigu` 隧道网卡（RouteMetric 1，MTU 1480）接管默认路由。
   可信测法：`curl --noproxy '*'` ＋ 临时禁用隧道网卡，或**从沙箱侧反向 curl 公网验证**（最可靠）。

6. **「多个不相干站点同时 502」= 本机网络**。这是 12-14 最大的教训，判据和处置见 tunnel.md。
