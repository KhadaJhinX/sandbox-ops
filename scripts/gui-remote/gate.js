// GUI 统一入口：noVNC 静态 + WebSocket 代理 + 文件上传/下载 + token 鉴权
// 监听 8091；cloudflared ingress 指向它
const http = require('http');
const net = require('net');
const fs = require('fs');
const path = require('path');
const url = require('url');

const PORT = Number(process.env.HUB_PORT || 8091);
const NOVNC = process.env.NOVNC_DIR || '/usr/share/novnc';
const UPLOADS = path.join(__dirname, 'uploads');
const WEBSCK = { host: '127.0.0.1', port: 6080 };
fs.mkdirSync(UPLOADS, { recursive: true });

const crypto = require('crypto');
const TK = path.join(__dirname, '.hub_token');
const TOKEN = process.env.HUB_TOKEN || (fs.existsSync(TK) ? fs.readFileSync(TK, 'utf8').trim()
  : (() => { const t = crypto.randomBytes(16).toString('hex'); fs.writeFileSync(TK, t, { mode: 0o600 }); return t; })());
const DL = process.env.DOWNLOAD_DIR || '/root/Downloads';

function authed(req, u) {
  const c = req.headers.cookie || '';
  if (u && u.query && u.query.k === TOKEN) return true;   // API 用 ?k= 直接放行，不靠 302
  const m = c.match(/hub_k=([0-9a-f]{32})/);
  return (m && m[1] === TOKEN) || u.query.k === TOKEN;
}
function deny(req, res, u) {
  if (String(u.pathname).startsWith('/api/')) {
    res.writeHead(401, { 'content-type': 'application/json' });
    return res.end('{"ok":false,"error":"unauthorized"}');
  }
  res.writeHead(401, { 'content-type': 'text/html; charset=utf-8' });
  res.end('<meta charset=utf-8><body style="background:#0b0d12;color:#e6eaf2;font:15px system-ui;padding:40px">'
    + '<h3>需要访问密钥</h3><p style="color:#8b95a8">请使用带 <code>?k=密钥</code> 的链接打开一次，之后本浏览器会记住。</p></body>');
}

const MIME = {
  '.html': 'text/html; charset=utf-8', '.js': 'text/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8', '.png': 'image/png', '.jpg': 'image/jpeg',
  '.svg': 'image/svg+xml', '.json': 'application/json', '.ico': 'image/x-icon',
  '.woff2': 'font/woff2', '.wasm': 'application/wasm', '.md': 'text/plain; charset=utf-8',
};

function safeJoin(base, p) {
  const full = path.normalize(path.join(base, p));
  return full.startsWith(base) ? full : null;
}

function sendFile(res, file) {
  fs.stat(file, (e, st) => {
    if (e || !st.isFile()) { res.writeHead(404, { 'content-type': 'text/plain' }); return res.end('not found'); }
    const ext = path.extname(file).toLowerCase();
    const head = { 'content-type': MIME[ext] || 'application/octet-stream', 'content-length': st.size, 'cache-control': 'no-store' };
    if (path.basename(path.dirname(file)) === 'uploads') {
      head['content-disposition'] = 'attachment; filename="' + encodeURIComponent(path.basename(file)) + '"';
    }
    res.writeHead(200, head);
    fs.createReadStream(file).pipe(res);
  });
}

const server = http.createServer((req, res) => {
  const u = url.parse(req.url, true);
  let p = decodeURIComponent(u.pathname);

  // 鉴权：首次带 ?k= 时种 cookie 并重定向
  if (req.method === 'GET' && u.query.k === TOKEN && !p.startsWith('/api/') && !(req.headers.cookie || '').includes('hub_k=' + TOKEN)) {
    const clean = req.url.replace(/([?&])k=[0-9a-f]{32}(&|$)/, '$1').replace(/[?&]$/, '');
    res.writeHead(302, { 'set-cookie': 'hub_k=' + TOKEN + '; Path=/; Max-Age=31536000; HttpOnly; SameSite=Lax', location: clean || '/' });
    return res.end();
  }
  if (!authed(req, u)) return deny(req, res, u);

  if (p === '/' ) { res.writeHead(302, { location: '/chat' }); return res.end(); }
  if (p === '/upload' || p === '/upload/') { return sendFile(res, path.join(__dirname, 'upload.html')); }


  if (p === '/chat' || p === '/chat/') { return sendFile(res, path.join(__dirname, 'chat.html')); }

  if (p === '/api/ask' && req.method === 'POST') {
    let body = '';
    req.on('data', c => { body += c; if (body.length > 200000) req.destroy(); });
    req.on('end', async () => {
      let text = '';
      try { text = (JSON.parse(body).text || '').trim(); } catch (e) {}
      if (!text) { res.writeHead(400, { 'content-type': 'application/json' }); return res.end('{"ok":false,"error":"empty"}'); }
      const task = busy.then(() => askGUI(text));
      busy = task.catch(() => {});
      try {
        const r = await task;
        res.writeHead(200, { 'content-type': 'application/json; charset=utf-8' });
        res.end(JSON.stringify({ ok: true, reply: r.reply }));
      } catch (e) {
        res.writeHead(500, { 'content-type': 'application/json; charset=utf-8' });
        res.end(JSON.stringify({ ok: false, error: e.message }));
      }
    });
    return;
  }

  if (p === '/api/files') {
    const list = fs.readdirSync(UPLOADS).map(n => {
      const s = fs.statSync(path.join(UPLOADS, n));
      return { name: n, size: s.size, mtime: s.mtimeMs };
    }).sort((a, b) => b.mtime - a.mtime);
    res.writeHead(200, { 'content-type': 'application/json' }); return res.end(JSON.stringify(list));
  }

  if (p === '/api/upload' && req.method === 'POST') {
    const rawName = u.query.name || 'file';
    const name = path.basename(String(rawName)).replace(/[^\w.\-\u4e00-\u9fa5]+/g, '_').slice(-120) || 'file';
    const dest = path.join(UPLOADS, Date.now() + '_' + name);
    const ws = fs.createWriteStream(dest);
    let bytes = 0;
    req.on('data', c => { bytes += c.length; if (bytes > 512 * 1024 * 1024) req.destroy(); });
    req.pipe(ws);
    ws.on('finish', () => {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ ok: true, name: path.basename(dest), size: bytes, download: '/files/' + encodeURIComponent(path.basename(dest)) }));
    });
    ws.on('error', e => { res.writeHead(500, { 'content-type': 'application/json' }); res.end(JSON.stringify({ ok: false, error: e.message })); });
    return;
  }

  if (p === '/api/cloudfiles') {
    let list = [];
    try {
      list = fs.readdirSync(DL).filter(n => !n.startsWith('.')).map(n => {
        const st = fs.statSync(path.join(DL, n));
        return { name: n, size: st.size, mtime: st.mtimeMs };
      }).filter(f => f.size > 0).sort((a, b) => b.mtime - a.mtime);
    } catch (e) {}
    res.writeHead(200, { 'content-type': 'application/json; charset=utf-8' });
    return res.end(JSON.stringify(list));
  }

  if (p.startsWith('/cloud/')) {
    const name = path.basename(decodeURIComponent(p.slice(7)));
    const f = path.join(DL, name);
    if (!f.startsWith(DL) || !fs.existsSync(f)) { res.writeHead(404); return res.end('not found'); }
    return sendFile(res, f);
  }

  if (p === '/vnc') {
    res.writeHead(302, { location: '/vnc.html?autoconnect=1&resize=scale&quality=5&compression=6&view_clip=1' });
    return res.end();
  }

  if (p === '/api/open' && req.method === 'POST') {
    const name = path.basename(String(u.query.name || ''));
    const f = safeJoin(UPLOADS, name);
    if (!f || !fs.existsSync(f)) { res.writeHead(404); return res.end('not found'); }
    // 在云端浏览器里打开下载链接（文件落到 ~/Downloads）
    (async () => {
      try {
        const puppeteer = require('puppeteer-core');
        const b = await puppeteer.connect({ browserURL: 'http://127.0.0.1:9224', defaultViewport: null, protocolTimeout: 30000 });
        const pg = await b.newPage();
        await pg.goto('http://127.0.0.1:' + PORT + '/files/' + encodeURIComponent(name), { waitUntil: 'domcontentloaded', timeout: 20000 }).catch(() => {});
        setTimeout(() => pg.close().catch(() => {}), 8000);
        await b.disconnect();
        res.writeHead(200, { 'content-type': 'application/json' }); res.end(JSON.stringify({ ok: true }));
      } catch (e) { res.writeHead(500, { 'content-type': 'application/json' }); res.end(JSON.stringify({ ok: false, error: e.message })); }
    })();
    return;
  }

  if (p.startsWith('/files/')) {
    const f = safeJoin(UPLOADS, p.slice(7));
    if (!f) { res.writeHead(403); return res.end('forbidden'); }
    return sendFile(res, f);
  }

  // 其余按 noVNC 静态资源
  const f = safeJoin(NOVNC, p === '/vnc.html' ? 'vnc.html' : p);
  if (!f) { res.writeHead(403); return res.end('forbidden'); }
  sendFile(res, f);
});


// ---------- 文字聊天桥：直接驱动云端浏览器里的 GUI，纯文本不卡 ----------
let busy = Promise.resolve();

async function askGUI(text) {
  const puppeteer = require('puppeteer-core');
  const b = await puppeteer.connect({ browserURL: 'http://127.0.0.1:9224', defaultViewport: null, protocolTimeout: 240000 });
  try {
    const pages = await b.pages();
    const pg = pages.find(x => /gui\.ai/.test(x.url()));
    if (!pg) throw new Error('GUI 标签页不存在，先启动 start-gui.sh');
    await pg.bringToFront();
    const snap = () => pg.evaluate(() => {
      const f = document.querySelector('[class*="chat-feed"]');
      return f ? f.innerText : document.body.innerText;
    });
    const before = await snap();

    const ok = await pg.evaluate((t) => {
      const ta = document.querySelector('textarea');
      if (!ta) return false;
      ta.focus();
      const setter = Object.getOwnPropertyDescriptor(window.HTMLTextAreaElement.prototype, 'value').set;
      setter.call(ta, t);
      ta.dispatchEvent(new Event('input', { bubbles: true }));
      return true;
    }, text);
    if (!ok) throw new Error('找不到输入框');
    await pg.keyboard.press('Enter');

    // 等 GUI 真正回完：body 不再含 "is working"，且文本连续两次不变
    let last = before, stable = 0, sawUser = false;
    for (let i = 0; i < 150; i++) {
      await new Promise(r => setTimeout(r, 2000));
      const st = await pg.evaluate(() => {
        const f = document.querySelector('[class*="chat-feed"]');
        const body = document.body.innerText;
        return { t: f ? f.innerText : body, working: /is working/i.test(body) };
      });
      if (st.t !== last) { last = st.t; stable = 0; } else { stable++; }
      if (st.t.length > before.length) sawUser = true;
      if (sawUser && !st.working && stable >= 2) break;
    }
    let delta = last.slice(before.length);
    // 去掉"时间\n你：\n\n<我发的话>"前缀，只留 GUI 的回复
    const idx = delta.lastIndexOf(text);
    if (idx >= 0) delta = delta.slice(idx + text.length);
    delta = delta.replace(/^[\s:：\n]+/, '').trim();
    if (!delta) throw new Error('GUI 未在时限内回复（可能仍在思考），请稍后重试');
    return { ok: true, reply: delta, full: last };
  } finally { await b.disconnect().catch(() => {}); }
}

// WebSocket（noVNC → websockify）
server.on('upgrade', (req, socket, head) => {
  if (!req.url.startsWith('/websockify')) { socket.destroy(); return; }
  const up = net.connect(WEBSCK.port, WEBSCK.host, () => {
    const lines = ['GET ' + req.url + ' HTTP/1.1'];
    for (let i = 0; i < req.rawHeaders.length; i += 2) lines.push(req.rawHeaders[i] + ': ' + req.rawHeaders[i + 1]);
    up.write(lines.join('\r\n') + '\r\n\r\n');
    if (head && head.length) up.write(head);
    up.pipe(socket); socket.pipe(up);
  });
  up.on('error', () => socket.destroy());
  socket.on('error', () => up.destroy());
});

server.listen(PORT, '0.0.0.0', () => console.log('webhub on', PORT));
