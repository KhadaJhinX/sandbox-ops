/**
 * wb-watch —— 沙箱"是否还活着"的沙箱外看门狗（Cloudflare Workers）
 *
 * 为什么需要它：沙箱内任何脚本在沙箱被彻底回收后都不可能发信。
 * 只有跑在 Cloudflare 上的 Worker 还活着，所以"判死"必须放在这里。
 *
 * 判据（全部来自 wb-keeper 写进 KV 的字段）：
 *   lastPull  —— 每 20 分钟写一次，是最灵敏的存活信号
 *   left      —— token 剩余小时数，掉到 12 以下说明 selfkeep 重铸失败
 *
 * 独立于 wb-keeper 部署，互不影响：wb-keeper 是命脉，这个只是旁路观察者。
 *
 * 绑定：
 *   KV         WB      （与 wb-keeper 同一个命名空间）
 *   send_email ALERT   （Cloudflare Email Routing，只能发到已验证的收件地址）
 *
 * 手动自检：往 KV 写 forceAlert=1，下一次 cron 就会发一封测试信并自动清除该标记。
 */

const DEST = env.ALERT_EMAIL || '<YOUR_EMAIL>';
const FROM = 'alert@<YOUR_DOMAIN>';
const STALE_MIN = 90;          // lastPull 超过 90 分钟没更新 → 判定失联
const LOW_LEFT = 12;           // token 剩余低于 12 小时 → 判定保活失效
const REPEAT_MS = 6 * 3600 * 1000;  // 同类告警 6 小时内只发一次

function fmt(d) {
  const p = (n) => String(n).padStart(2, '0');
  return `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())} ${p(d.getHours())}:${p(d.getMinutes())}:${p(d.getSeconds())}`;
}

async function watch(env) {
  const now = Date.now();
  const lastPull = await env.WB.get('lastPull');
  const leftRaw = await env.WB.get('left');
  const left = leftRaw === null ? -1 : parseInt(leftRaw, 10);
  const ageMin = lastPull ? Math.round((now - Date.parse(lastPull)) / 60000) : -1;
  const force = await env.WB.get('forceAlert');

  const found = [];

  if (force === '1') {
    found.push({
      key: 'forced',
      title: '看门狗自检（手动触发）',
      detail: '这是一封手动触发的测试邮件，说明 Cloudflare 侧到 QQ 邮箱的告警通道可用。\n'
            + '收到后无需任何操作。',
    });
  }

  if (ageMin < 0 || ageMin > STALE_MIN) {
    found.push({
      key: 'stale',
      title: ageMin < 0 ? '沙箱已失联（KV 无 lastPull 记录）' : `沙箱已失联 ${ageMin} 分钟`,
      detail: `wb-keeper 每 20 分钟会更新一次 lastPull，现在最后一次是：\n`
            + `  ${lastPull || '(无记录)'}\n`
            + `已经 ${ageMin < 0 ? '无法判断' : ageMin + ' 分钟'}没有更新，超过阈值 ${STALE_MIN} 分钟。\n\n`
            + `可能原因：\n`
            + `  1. 沙箱被平台回收 / 删除（最坏情况）\n`
            + `  2. 沙箱还在，但 wb-keeper 的 token 已彻底失效且无法重铸\n`
            + `  3. Cloudflare 到沙箱网关的链路中断\n\n`
            + `请尽快登录 WorkBuddy 控制台确认沙箱是否还存在。`,
    });
  } else if (left >= 0 && left < LOW_LEFT) {
    found.push({
      key: 'lowleft',
      title: `沙箱 token 仅剩 ${left} 小时`,
      detail: `lastPull 正常（${ageMin} 分钟前），但 token 剩余 ${left} 小时，\n`
            + `低于阈值 ${LOW_LEFT} 小时。说明 selfkeep 的重铸一直没成功，\n`
            + `一旦归零，wb-keeper 就再也拉不到新 token，沙箱会很快被判定闲置。\n\n`
            + `请登录沙箱检查：keep/selfkeep/selfkeep.log 与 wb-alert.log。`,
    });
  }

  // KV 写预算：原实现每次运行写 4 个键（384 次写/天）→ 合并成 1 个 'watch' JSON 键（96 次/天）；
  // 2026-12-19 二次压到整点才写（24 次/天），异常/恢复仍立即写，避免挤占免费额度（1000 写/天）。
  let prevWatch = {};
  try { prevWatch = JSON.parse((await env.WB.get('watch')) || '{}'); } catch (_) {}
  const minute0 = new Date(now).getMinutes() === 0;
  const stamp = (obj) => env.WB.put('watch', JSON.stringify(
    Object.assign({ t: new Date(now).toISOString(), age: ageMin, left }, obj)));

  if (!found.length) {
    // 正常态：整点写一次；若上一轮是异常态（res !== ok）则立即写恢复
    if (minute0 || prevWatch.res !== 'ok') await stamp({ res: 'ok' });
    return { ok: true, ageMin, left, sent: 0 };
  }

  let sentMap = {};
  try { sentMap = JSON.parse((await env.WB.get('alertSent')) || '{}'); } catch (_) { sentMap = {}; }

  const todo = found.filter((f) => {
    const last = Number(sentMap[f.key] || 0);
    return now - last >= REPEAT_MS;
  });

  if (!todo.length) {
    await stamp({ res: 'suppressed' });
    return { ok: true, ageMin, left, found: found.map((f) => f.key), sent: 0, note: '静默期内' };
  }

  const lines = [
    '沙箱看门狗告警',
    '='.repeat(42),
    `触发时间：${fmt(new Date(now))}（北京时间）`,
    '',
  ];
  for (const f of todo) {
    lines.push(`[${f.title}]`, f.detail, '');
  }
  lines.push(
    '-'.repeat(42),
    `KV 快照：lastPull=${lastPull || '(无)'}  left=${leftRaw || '(无)'}  ageMin=${ageMin}`,
    '本邮件由 Cloudflare Worker wb-watch 发出，不依赖沙箱内任何进程。',
  );

  const subject = `【沙箱告警】${todo[0].title}` + (todo.length > 1 ? `（共 ${todo.length} 项）` : '');

  try {
    await env.ALERT.send({
      to: DEST,
      from: FROM,
      subject,
      text: lines.join('\n'),
    });
  } catch (e) {
    await stamp({ res: 'send-failed: ' + String(e).slice(0, 200) });
    return { ok: false, err: String(e).slice(0, 300) };
  }

  for (const f of todo) sentMap[f.key] = now;
  await env.WB.put('alertSent', JSON.stringify(sentMap));
  await stamp({ res: 'sent' });
  await env.WB.put('lastAlertAt', new Date(now).toISOString());

  if (force === '1') await env.WB.delete('forceAlert');

  return { ok: true, ageMin, left, sent: todo.length, keys: todo.map((f) => f.key) };
}

export default {
  async scheduled(event, env, ctx) {
    return ctx.waitUntil(watch(env));
  },
  async fetch(req, env) {
    const p = new URL(req.url).pathname;
    if (p === '/watch') return new Response(JSON.stringify(await watch(env)), { headers: { 'content-type': 'application/json' } });
    return new Response(JSON.stringify({
      lastPull: await env.WB.get('lastPull'),
      left: await env.WB.get('left'),
      watch: await env.WB.get('watch'),
      lastAlertAt: await env.WB.get('lastAlertAt'),
      alertSent: await env.WB.get('alertSent'),
    }), { headers: { 'content-type': 'application/json' } });
  },
};
