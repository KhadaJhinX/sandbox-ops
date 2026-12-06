// 验证无头浏览器栈：puppeteer-core + 容器内 chromium 渲染中文并截图
const PROFILE = '/opt/dsh/home/profiles/web/node_modules/';
const puppeteer = require(PROFILE + 'puppeteer-core');
const fs = require('node:fs');

const exe = process.env.PUPPETEER_EXECUTABLE_PATH || '/usr/local/bin/chromium-nosandbox';

(async () => {
  const b = await puppeteer.launch({
    executablePath: exe,
    headless: true,
    args: ['--disable-gpu', '--hide-scrollbars'],
  });
  const p = await b.newPage();
  await p.setViewport({ width: 720, height: 220 });
  await p.setContent(
    '<html><body style="margin:0;padding:24px;font:36px sans-serif">无头浏览器 中文渲染 OK 156</body></html>'
  );
  await p.screenshot({ path: '/tmp/vr-test.png', fullPage: true });
  await b.close();
  const st = fs.statSync('/tmp/vr-test.png');
  console.log('SCREENSHOT_OK bytes=' + st.size + ' exe=' + exe);
})().catch((e) => {
  console.log('FAIL ' + (e && e.message ? e.message : String(e)));
  process.exit(1);
});
