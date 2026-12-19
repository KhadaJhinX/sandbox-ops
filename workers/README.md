# Cloudflare Workers（沙箱外保活）· 源码与运维说明

两个 Worker 部署在账号级；沙箱 `keep/cloudflare/` 里存的是**部署版**，与本目录源码只差真实 ID / 域名 / 邮箱（这里全部是占位符）。

| Worker | 职责 | cron |
|---|---|---|
| `wb-keeper` | 沙箱外保活（命脉）：`/beat` 每 3 分钟、`/ping` 每分钟、`/pull` 每 20 分钟 | `* * * * *` + `*/3 * * * *` + `*/20 * * * *` |
| `wb-watch` | 旁路看门狗：`lastPull` 超 90 分钟 / `left < 12 小时` → 发邮件告警（同类告警 6 小时内只发一次） | `*/15 * * * *` |

KV 命名空间 `WB = <KV_NAMESPACE_ID>`；`workers.dev` 路由未开，两个脚本只靠 cron 跑，**无 HTTP 入口**。

## 绑定

`wb-keeper`：

| 名称 | 类型 | 值 |
|---|---|---|
| `WB` | kv_namespace | `<KV_NAMESPACE_ID>` |
| `WB_HOST` | plain_text | `<SANDBOX_HOST>` |
| `GW_URL` | plain_text | `<WEBVIEW_URL_WITH_SANDBOX_ID>` |
| `WB_TOKEN` | secret_text | 种子 token（KV 里的 `token` 才是实际使用值，`/pull` 每 20 分钟滚动） |
| `GW_BASIC` | secret_text | `<GATE_USER>:<WEB 登录口令>` |

`wb-watch`：`ALERT`（send_email，发信目标与发件域是代码顶部常量）、`WB`（kv_namespace）。

> **2026-12-10 安全修正（wb-keeper）**：`GW_BASIC` 必须由 secret_text 绑定提供，缺失直接返回 `GW_BASIC binding missing`；
> 不再有 `env.GW_BASIC || '硬编码口令'` 兜底——兜底值会把口令写进已部署到 Cloudflare 的 Worker 源码（账号内可读回）。
> 2026-12-19 已把该修正补部署到线上（此前线上仍是 11-18 旧版）。

## KV 写预算（免费额度 1,000 写/天）

- 12-18 实测 ~522–532 写/天（52%）→ 触发 Cloudflare 的 50% 用量告警邮件。构成：`wb-watch` 的 `watch` 每次运行写 1 次 = 96/天；`wb-keeper` 整点写（beat / ping 各 48）/天；`pull` 的 `lastPull` 72/天 + `left` 24/天；另有 beat / ping 状态抖动时反复写 2 键。
- 12-19 优化（已上线）：
  - `wb-keeper` beat / ping：整点必写；**非整点**状态变化需距上次写入 ≥ 30 分钟才落盘（防状态抖动翻倍写）。
  - `wb-watch`：正常态 `watch` 只在整点写（96 → 24/天）；异常 / 恢复仍立即写。
  - 预计 ~520 → ~220 写/天（约 22%），低于 50% 告警线。

## 部署 / 更新要点（踩过的坑）

1. 上传模块 Worker：`PUT /accounts/{account_id}/workers/scripts/{script_name}`，`multipart/form-data`：
   - `metadata` JSON 放 `main_module: "worker.js"` + `compatibility_date` + `bindings`；
     **不要放 `body_part`**（那是 service-worker 语法入口，放了会被按 classic 解析 → `10021 Unexpected token 'export'`）。
   - `worker.js` 这个 part 的 Content-Type 必须是 `application/javascript+module`（`application/javascript` 也会按 classic 解析）。
2. 重传脚本必须把 **bindings 全量**给出；其中 `secret_text` 必须带明文值，否则会被清空（`WB_TOKEN` / `GW_BASIC`）。
3. 改绑定用 `PATCH .../settings` + `multipart/form-data`，且必须有名为 `settings` 的 part；curl 用 `--data-binary @-`。
   settings PATCH 会触发一次重新部署，紧接着的那次 cron 可能 522，下一轮即恢复。
4. 定时触发器独立于脚本版本：重传脚本不影响已有 cron，可用 `GET .../schedules` 核对。

## 读 KV 的注意点

- `lastBeat` / `lastPing` 不是每次心跳都变：worker 有写预算，**状态没变时只在整点写**——看到停在 `HH:00` 是正常的。
- 真正灵敏的存活信号是 `lastPull`（每 20 分钟无条件写）；`wb-watch` 的 90 分钟判死就看它。
- `left` 是 token 剩余小时数，随读取时刻实时计算，不是写入值。
