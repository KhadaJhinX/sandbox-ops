/**
 * WorkBuddy 沙箱保活 Worker（Cloudflare Workers，免费版可用）
 *
 * 三个职责：
 *   /beat   —— 每 3 分钟：调 Filesystem.ListDir，让沙箱算"有活动"，防止被平台回收
 *   /ping   —— 每 1 分钟：打桌面网关，压住 workbuddy-devtop 容器不被"无会话"重启
 *   /pull   —— 每 20 分钟：从沙箱读最新 token（沙箱每 6h 自己铸），存进 KV
 *
 * 需要的绑定：
 *   KV 命名空间  WB        （存 token / 最近状态）
 *   Secret       WB_TOKEN  （首次部署时的种子 token，之后由 /pull 自动滚动）
 *   Var          WB_HOST   （默认 <SANDBOX_HOST>）
 *   Var          GW_URL    （桌面网关地址）
 */

const DEFAULT_HOST = '<SANDBOX_HOST>';
const DEFAULT_GW = '<WEBVIEW_URL_WITH_SANDBOX_ID>';   // 形如 https://webview.<vendor>/?x-cs-sandbox-id=<ID>&x-cs-sandbox-port=3000
const TOKEN_PATH = (env.KV_SEED_PATH || '');   // 仅本地调试用；线上走 env.WB_TOKEN / KV

/* ---------- Connect 协议：帧 = 0x00 + 4字节大端长度 + JSON ---------- */
function frame(obj) {
  const body = new TextEncoder().encode(JSON.stringify(obj));
  const out = new Uint8Array(5 + body.length);
  out[0] = 0;
  new DataView(out.buffer).setUint32(1, body.length, false);
  out.set(body, 5);
  return out;
}

function* frames(buf) {
  let off = 0;
  while (off + 5 <= buf.length) {
    const flags = buf[off];
    const len = new DataView(buf.buffer, buf.byteOffset + off + 1, 4).getUint32(0, false);
    if (off + 5 + len > buf.length) return;
    const payload = buf.subarray(off + 5, off + 5 + len);
    off += 5 + len;
    if (flags & 0x02) continue; // end-of-stream trailer
    try { yield JSON.parse(new TextDecoder().decode(payload)); } catch (_) {}
  }
}

async function getToken(env) {
  return (await env.WB.get('token')) || env.WB_TOKEN || '';
}

function jwtLeft(token) {
  try {
    const p = token.split('.')[1].replace(/-/g, '+').replace(/_/g, '/');
    const pad = p + '='.repeat((4 - (p.length % 4)) % 4);
    const claims = JSON.parse(atob(pad));
    return Math.round((claims.exp * 1000 - Date.now()) / 3600000);
  } catch (_) { return -1; }
}

/* ---------- 1) 心跳 ---------- */
async function beat(env) {
  const host = env.WB_HOST || DEFAULT_HOST;
  const token = await getToken(env);
  if (!token) return json({ ok: false, err: 'no-token' });

  const r = await fetch(`https://${host}/filesystem.Filesystem/ListDir`, {
    method: 'POST',
    headers: {
      'x-access-token': token,
      'content-type': 'application/json',
      'connect-protocol-version': '1',
    },
    body: JSON.stringify({ path: '/workspace', depth: 1 }),
  });
  const left = jwtLeft(token);
  // KV 写预算：只在「状态变化」或「整点」时写。
  // 原逻辑是"失败就写"——沙箱一挂，每 3 分钟写 2 个键 = 960 次/天，一次长故障就能把
  // 免费额度（1000 写/天）冲爆，进而让 lastPull 停止更新、看门狗误报"沙箱失联"。
  // 改成"状态没变就不写"后，故障期只多写 2 次（刚进入 + 每小时整点）。
  // 2026-12-19 写预算加固：状态偶发抖动（偶发非 200 又恢复）按原逻辑每次翻 2 键；
  // 非整点变更需距上次写入 >=30 分钟才落盘（整点仍必写），最坏被压到 <=2 次/小时。
  const hourly = new Date().getMinutes() === 0;
  const prevCode = await env.WB.get('lastBeatCode');
  const lastBeatMs = Date.parse((await env.WB.get('lastBeat')) || '');
  const canWriteBeat = !(Date.now() - lastBeatMs < 30 * 60 * 1000);
  if (hourly || (String(r.status) !== prevCode && canWriteBeat)) {
    await env.WB.put('lastBeat', new Date().toISOString());
    await env.WB.put('lastBeatCode', String(r.status));
  }
  return json({ ok: r.status === 200, code: r.status, left });
}

/* ---------- 2) 桌面网关 ping ---------- */
async function ping(env) {
  const url = env.GW_URL || DEFAULT_GW;
  // 桌面网关需要 HTTP Basic，否则返回 401（口令由 GW_BASIC 绑定提供）
  // 2026-12-10 安全修改：原为 env.GW_BASIC || 硬编码口令兜底 —— 兜底值会把口令写进
  // 已部署到 Cloudflare 的 Worker 源码（账号内可读回）。现在必须由 secret_text 绑定提供，
  // 缺失直接报错，不再静默回退。
  if (!env.GW_BASIC) { return json({ ok: false, code: 0, error: 'GW_BASIC binding missing' }); }
  const auth = 'Basic ' + btoa(env.GW_BASIC);
  const r1 = await fetch(url, { redirect: 'manual', headers: { authorization: auth } });
  const cookies = (r1.headers.getSetCookie ? r1.headers.getSetCookie() : [])
    .map((c) => c.split(';')[0])
    .join('; ');
  let code2 = 0;
  if (r1.status >= 300 && r1.status < 400) {
    const loc = new URL(r1.headers.get('location') || '/', url).toString();
    const r2 = await fetch(loc, { headers: Object.assign(cookies ? { cookie: cookies } : {}, { authorization: auth }) });
    code2 = r2.status;
  }
  // 同 beat：整点必写；非整点状态变化须距上次写入 >=30 分钟才落盘（2026-12-19 加固）
  const codeNow = String(code2 || r1.status);
  const prevPing = await env.WB.get('lastPingCode');
  const lastPingMs = Date.parse((await env.WB.get('lastPing')) || '');
  const canWritePing = !(Date.now() - lastPingMs < 30 * 60 * 1000);
  if (new Date().getMinutes() === 0 || (codeNow !== prevPing && canWritePing)) {
    await env.WB.put('lastPing', new Date().toISOString());
    await env.WB.put('lastPingCode', codeNow);
  }
  return json({ ok: true, code1: r1.status, code2 });
}

/* ---------- 3) 拉 token ---------- */
async function pull(env) {
  const host = env.WB_HOST || DEFAULT_HOST;
  const token = await getToken(env);
  if (!token) return json({ ok: false, err: 'no-token' });

  const r = await fetch(`https://${host}/process.Process/Start`, {
    method: 'POST',
    headers: {
      'x-access-token': token,
      'content-type': 'application/connect+json',
      'connect-protocol-version': '1',
    },
    body: frame({
      process: { cmd: '/bin/cat', args: [TOKEN_PATH], envs: {}, cwd: '/' },
      tty: false,
    }),
  });
  if (r.status !== 200) return json({ ok: false, code: r.status });

  const buf = new Uint8Array(await r.arrayBuffer());
  let out = '';
  for (const msg of frames(buf)) {
    const d = msg.event && msg.event.data;
    if (d && d.stdout) out += atob(d.stdout);
  }
  const next = out.replace(/\s+/g, '');
  if (!next.startsWith('ey')) return json({ ok: false, err: 'bad-token' });
  const left = jwtLeft(next);
  if (left < 60) return json({ ok: false, err: 'expiring', left });

  // KV 写预算优化：token 6 小时才滚一次、left 按整点变，只有真的变了才写；
  // lastPull 必须每次写（wb-watch 用 90 分钟阈值判沙箱是否失联）
  if ((await env.WB.get('token')) !== next) await env.WB.put('token', next);
  await env.WB.put('lastPull', new Date().toISOString());
  if ((await env.WB.get('left')) !== String(left)) await env.WB.put('left', String(left));
  return json({ ok: true, left });
}

function json(o) {
  return new Response(JSON.stringify(o), { headers: { 'content-type': 'application/json' } });
}

export default {
  async scheduled(event, env, ctx) {
    const c = event.cron;
    if (c === '* * * * *') return ctx.waitUntil(ping(env));
    if (c === '*/3 * * * *') return ctx.waitUntil(beat(env));
    if (c === '*/20 * * * *') return ctx.waitUntil(pull(env));
  },
  async fetch(req, env) {
    const p = new URL(req.url).pathname;
    if (p === '/beat') return beat(env);
    if (p === '/ping') return ping(env);
    if (p === '/pull') return pull(env);
    const st = {
      left: await env.WB.get('left'),
      lastBeat: await env.WB.get('lastBeat'),
      lastBeatCode: await env.WB.get('lastBeatCode'),
      lastPing: await env.WB.get('lastPing'),
      lastPull: await env.WB.get('lastPull'),
    };
    return json(st);
  },
};
