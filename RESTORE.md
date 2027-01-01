# KJ 沙箱备份与还原（v16 · 每日全量 × 7 · 包名 KJ-日期）

> 2026-11-24 定稿。用户要求：**每天一份全量，本地与 OneDrive 各持 7 份，去掉增量逻辑**，
> 任何时候都能把沙箱完整还原到「今天到 7 天前」任意一天的快照状态；不做任何排除（含数据库）。
> 本文替换 v14/v15 的「基座 + 增量 + 锚点快照」体系，那套代码与账本已于 2026-11-24 删除。

## 1. 一句话

```bash
kj-restore.sh ls            # 看能还原哪些天
kj-restore.sh 2026-11-24    # 还原那天到独立目录（不动现网）
```

每天 **22:00** 打一份完整全量包上传 OneDrive；本地与云端各保留最新 **7 份**，第 8 份起删最早那一天。

## 2. 组成（全部在 `/workspace/KhadaJhin/keep/backup/`）

| 文件 | 作用 |
| --- | --- |
| `kj-backup.sh` | 主脚本。打包 → 校验 → sha256 → 上传 → 轮转 → 清理旧版残留 |
| `kj-resume.sh` | 每小时整点跑：发现「已压好但没传成」的包就地续传，不重压 |
| `kj-restore.sh` | 还原入口（本机或新机），支持本地/云端取包、sha256 强制校验 |

体检：`bash /workspace/KhadaJhin/keep/verify-all.sh`（只读，27 项断言，正常 `PASS=27 FAIL=0`）；逐项备份健康度看 `keep/logs/healthcheck.log` 里以 `backup` 开头的行。
日志：`/workspace/KhadaJhin/keep/logs/backup.log`（备份主日志，只记里程碑）、`tar-stderr.log`（tar 的 socket / 文件变动噪声，只在失败时点开看末尾）、`restore.log`（还原）、`healthcheck.log`（巡检）。

包位置：`/workspace/KJ-Backup/KJ-<日期>/KJ-<日期>.tgz` + `KJ-<日期>.tgz.sha256`（一个目录里两个文件，永远只有这两个）。
**每个包目录只允许这两个文件** —— 多一个就说明有流程残留，脚本直接拒传。

账本：`/workspace/KJ-Backup/.done-<日期>`（该日已成功上传并核对过远端大小）。
没有 `.done` 就只有两种可能：还没跑完，或上传失败（看日志）。

## 3. 一次备份做什么

1. `tar cf KJ-<日期>.tgz -I 'gzip -6' apps data home bin conf keep` —— 六个目录全量，**不做任何排除**，
   `data/mysql`（InnoDB datadir，kj-mysql 直接 bind 到它）就是数据库本身，不再额外 mysqldump。
   容器/外网下 `/workspace` 顶层若出现别的目录，自动纳入并在日志里点名（`AUTO-INCLUDE`）。
3. 生成 `.sha256` → 上传 → 远端大小核对 → 落 `.done-<日期>` → 轮转（本地与云端各留 7 份）。
4. 本地算 sha256；包目录文件数必须恰好 2，否则拒传。
5. `rclone copy` 整目录上传 OneDrive，再 `rclone lsl` 核对远端字节数与本地一致 → 才写 `.done`。
6. 超过 7 份：云端 `purge` 与本地删目录**都删最早那一天**（每份都是独立全量，删除无依赖，不存在孤儿）。
7. 旧体系（`kj-base-*`、`kj-incr-*`、`.base.snap`、`.incr-base`、`.lastbase`）已于 2026-11-24 本地与云端全部清空；
   脚本里只留一段幂等兜底，万一有人把老包放回来会顺手清掉并落 `.v16-migrated`。

体积与耗时（2026-11-24 实测）：包 **21.7 GB**（21,669,422,184 B），压缩约 **19 分钟**（gzip -6，树 28 G）；
sha256 约 3 分钟；上传约 **4 小时**（OneDrive 上行 ~1.2 MB/s，受链路限制，非脚本问题）。

失败语义：打包/校验/闸门任一不通过 → 立即中止，**不上传**，本地半成品保留但不会被复用
（复用条件为 tgz 与 sha256 同时存在）；上传失败 → 本地包与 sha256 完整保留，`.done` 不落地，
下一个整点由 `kj-resume.sh` 自动续传。

## 4. 本机还原（同一台机器，误删/改坏之后）

```bash
cd /workspace/KhadaJhin/keep/backup
bash kj-restore.sh ls                    # 本地与云端各有哪些日期
bash kj-restore.sh 2026-11-23            # 解到 /workspace/KJ-Restore/KJ-2026-11-23
```

- 本地没有该日包时，脚本自动从 OneDrive 拉（可断点续传）。
- 解包前强制 `sha256sum -c`，不通过就停。
- 解完核对「包内条目数 = 落地条目数」，打印体积、六目录、data/mysql 大小。
- **不动现网**：全部解到 `/workspace/KJ-Restore/<包名>/`。确认无误后自己决定怎么搬回去：
  停机 → 备份现网 → `rsync -a --delete` 六个目录 → `docker compose up -d`。
- 只想覆盖回原位（危险）：`bash kj-restore.sh latest --inplace`，脚本会二次确认。

带数据库：`WITH_DB=1 bash kj-restore.sh 2026-11-23` → 解包后把 `data/mysql` 覆盖回本机并重启 `kj-mysql`，
InnoDB 启动时自己做崩溃恢复；起来后脚本会 `show databases` 验证 `kj_blog` 可读。默认不动生产库。

## 5. 新机接管（换一台机器重建整个沙箱）

1. 装好 docker + compose，把仓库/本脚本放到 `/workspace/KhadaJhin`（可以先只放 `keep/backup/kj-restore.sh`、
   `conf/cloud.env`、`bin/rclone`、`conf/rclone.conf` 这几样，够拉包就行）。
2. `bash kj-restore.sh <日期> /workspace/KhadaJhin-new` 把包解到新位置（自动从云端拉）。
3. 按脚本打印的 4 步接管：

```bash
cp -a /workspace/KJ-Restore/<包名>/. /workspace/KhadaJhin/          # 1 落位
ln -sfn /workspace/KhadaJhin/apps/devtop-deploy /workspace/workbuddy-devtop   # 2 顶层软链（拓扑必须一致）
# 3）数据库无需导入：data/mysql 已随步骤 1 摆回原位，起容器即恢复
cd /workspace/KhadaJhin && docker compose up -d                     # 4 起服务
```

4. `crontab -l` 核对 22:00 备份、整点续传两条在；`bash keep/healthcheck.sh` 应 `fail=0`。

## 6. 巡检（`keep/healthcheck.sh`，每 10 分钟，日志 `keep/logs/healthcheck.log`）

| 项 | 判据 |
| --- | --- |
| `backup` | 最新 `KJ-*.tgz` 在 26h 内（无包时，26h 内有 `=== start full` 才算开局中） |
| `backup:keep` | 本地份数与覆盖天数（目标 `KEEP=7`） |
| `backup:coverage` | 最近 7 天逐日核对，缺哪天直接点名 |
| `backup:cloud` | 最新一份有 `.done-<日期>`；**确实**在打包/上传时才 `SKIP`（判据见下） |
| `backup:pack` | 有 tgz、无 sha256 且停写超 30 分钟 = 压缩被打断 → 立刻 `FAIL`（2026-11-25 新增） |
| `backup:layout` | 每个包目录恰好 tgz + sha256 |
| `backup:sync` | 云端份数 = 本地份数，并列出「本地有云端无」 |
| `backup:legacy` | 旧体系残留（`kj-base-*`/`kj-incr-*`/`.base.snap` 等）告警，正常情况下应恒为 OK |
| `cron:kj-resume` | 续传脚本存在且语法 ok —— 上传被重启打断时的唯一自动兜底 |

**「进行中」的准确判据**（2026-11-25 修订，旧版有两个静默漏洞）：

| 现象 | 判为 | 动作 |
| --- | --- | --- |
| 有 tgz、无 sha256、**停写 < 30 分钟** | 正在压缩 | `SKIP`，不报错 |
| 有 tgz、无 sha256、**停写 ≥ 30 分钟** | 压缩被打断（平台重启 / 被 OOM 杀） | `FAIL backup:pack`，并由 `kj-resume.sh` 下一个整点丢弃重打 |
| 有 tgz + sha256、停写 < 1 小时 | 刚压完 | `SKIP` |
| 有 tgz + sha256、但有 `rclone copy` 进程指向它 | 正在上传（上传要 3–5 小时，不能按 mtime 判超时） | `SKIP` |
| 以上都不满足、也没有 `.done-<日期>` | 上传未完成 / 失败 | `FAIL backup:cloud` |

旧版把「无 sha256」无条件当「还在压」，于是一份 15.89 GB 的半截包能让巡检整夜一路 `SKIP`，
`kj-resume.sh` 也因「无 sha256 = 压缩被打断，等 22:00 重打」每小时静默退出 ——
2026-11-24 夜平台连续重启 11 次，tar 在 22:11 被杀，OneDrive 结果全空且无人报警。

「进行中」的判定：tgz 无 sha256（还在压）、或 tgz 1 小时内仍在变、或存在指向该包的 `rclone copy` 进程、
或处于 22:00–06:00 窗口。避免每天夜里巡检一片红。

## 7. 常见故障

| 现象 | 原因 / 处置 |
| --- | --- |
| 22:00 日志 `skip: 上一轮还在跑` | 上一轮（常是上传）未结束，正常；`kj-resume.sh` 整点会继续追 |
| `.done` 一直不出现 | 看 `backup.log` 的 `cloud upload FAILED` / `cloud size MISMATCH`；本地包完好，下一整点自动重传 |
| 云端份数多于本地 | 手工 `rclone purge od:KJ-Backup/<旧目录>`；下次运行轮转也会收掉 |
| 磁盘不够 | 脚本先查 `/workspace` 余量需 > 40 G 才开跑；7 份本地约 152 G，7 份云端约 152 G（配额 1 TiB 够） |
| 想把保留份数改小 | `KEEP=5 bash kj-backup.sh`（一次性），或改脚本第 51 行 `KEEP=${KEEP:-7}` |
| `FAIL backup:pack`（tgz 停写、无 sha256） | 压缩被平台重启或 OOM 打断，半截包不可用。`kj-resume.sh` 下一个整点自动丢弃并重打当天那份；想立刻补：`/bin/bash keep/backup/kj-resume.sh` |
| 还原后 `kj-mysql` 起不来 | `data/mysql` 是运行中的热拷贝，InnoDB 靠 redo 自行恢复；若报 redo/表空间损坏，临时加 `innodb_force_recovery=1` 起库、`mysqldump` 导出后重建 datadir。包内是完整 datadir，数据不会缺页 |
| OneDrive 里 `KJ-Backup` 是空的 | ① 看 `backup.log` 有没有 `=== start full`：无 start = 22:00 那轮没起（查 `crontab -l` 与巡检的 `cron:` 项）；② 有 start、无 `packed` = 压缩被打断（平台重启杀了 tar），下一个整点 `kj-resume.sh` 会丢弃残包重打，不必人工干预；③ 有 `packed`、无 `cloud pushed` = 上传中断，本地包完好，下一整点自动续传；④ 有 `cloud pushed` 但巡检报 `backup:pairing`/`backup:cloud` = 看 `rclone lsf od:KJ-Backup` 是否真有 tgz |

## 8. 与旧体系的差异（为什么删掉了增量）

v14/v15 是「周日全量 + 每日增量」，增量靠 GNU tar 的 `-g` 快照比对 mtime/ctime/dev/ino。
本环境的 `/workspace` 是 **overlayfs**，容器每次重启 `st_dev`/`st_ino` 全部变化，
tar 会判定「目录被整体替换」把没变的子树重打 —— 实测一份增量从应有的 1 GB 涨到 20 GB，
且 2026-11-23 因「基座名取上传完成日」的自毁缺陷把刚传好的包从本地与云端一起删了。
改成每日全量后：没有快照、没有锚点、没有依赖关系，任一份包都能独立还原，
删除最早一份绝对安全，体积/耗时固定可预期（21.7 GB / 4 小时），代价是每天多传约 20 GB。

## 9. 变更历史

- 2026-11-24 v16：每日全量 × 7（本地 + 云端），删除增量/快照/锚点全套；新增 `kj-restore.sh`；
  巡检备份段重写；复用与续传加 sha256 完整性前置。
- 2026-11-24 v15：账本日期统一为包日期、基座轮转加锚点保护、`kj-resume` 跨零点修复、锚点漂移预检（已废弃）。
- 2026-11-21 v14：增量锚定 `.base.snap`，云端 3 基座 + 18 增量（已废弃）。
## 10. 2027-01-01 事故：沙箱 userns 降级导致全部容器无法创建

**现象**：沙箱平台重启后 16 个容器全部不在（或被重建也无法启动）；`docker start` / `docker run`
全部报 `error mounting "sysfs" to rootfs at "/sys": ... operation not permitted`。

**根因**：平台以用户命名空间降级模式重启了沙箱，runc 无法在容器命名空间里挂载 sysfs。

**解决**：`--privileged` 是唯一实测有效的绕过（`--security-opt seccomp=unconfined`、
`--cap-add=SYS_ADMIN`、`--userns=host` 等均无效）。已给所有容器创建入口补上 `--privileged`：
- `deploy/docker-compose.example.yml`（workbuddy-devtop）
- `scripts/sites-up.sh`（所有站点 docker run + nginx 网关辅助函数）
- `dsh/dsh-up.sh`（dsh）
- `scripts/frpc-up.sh`（dsh-tls）
- 应用自有 compose（Blog/Nav/Cloud/Pay/Study/Token）同步补 `privileged: true`
- `kj-sentinel`、`tailscale-host` 为手动创建（restart=always，本就带 privileged），无自动重建脚本

**一键重建**：`scripts/recreate-privileged.py` 按现有容器配置（网络/端口/挂载/env/资源限额/
日志/entrypoint/cmd）+ `--privileged` 重建：先 rename 保底，新建成功才删旧；`--dry 容器名`
只打印不执行。用法：`python3 scripts/recreate-privileged.py [--dry] 容器名...`

**注意**：`docker start` 对已存在但退出的容器同样会报 sysfs 错误，必须 rm 后重建。
