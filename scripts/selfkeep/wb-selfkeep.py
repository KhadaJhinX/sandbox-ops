#!/usr/bin/env python3
"""沙箱内自保活：自己续 token + 自己打 RPC 心跳。只用标准库。
用法: wb-selfkeep.py [--mint-only|--quiet]
"""
import json, os, sys, time, base64, urllib.request, urllib.error
from http.cookiejar import MozillaCookieJar

BASE   = os.environ.get('SK_DIR', '/config/selfkeep')
TOKF   = os.path.join(BASE, 'wb_token')
JARF   = os.path.join(BASE, 'wb_cookies.jar')
LOGF   = os.path.join(BASE, 'selfkeep.log')
CONV   = os.environ.get('SK_CONV', '2102236752460742656')
SESS   = f'https://www.workbuddy.cn/console/as/conversations/{CONV}/session'
HOST   = os.environ.get('SK_HOST', '<SANDBOX_HOST>')
UA     = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/158.0.0.0 Safari/537.36'

def log(msg):
    line = time.strftime('%Y-%m-%d %H:%M:%S ') + msg
    try:
        with open(LOGF, 'a') as f: f.write(line + '\n')
        if os.path.getsize(LOGF) > 200000:
            lines = open(LOGF).readlines()[-2000:]
            open(LOGF, 'w').writelines(lines)
    except Exception: pass
    if '--quiet' not in sys.argv: print(line, flush=True)

def jwt_left(tok):
    try:
        p = tok.split('.')[1]; p += '=' * (-len(p) % 4)
        d = json.loads(base64.urlsafe_b64decode(p))
        return (d['exp'] - time.time()) / 3600.0
    except Exception:
        return -1.0

def opener_with_cookies():
    cj = MozillaCookieJar(JARF)
    cj.load(ignore_discard=True, ignore_expires=True)
    op = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(cj))
    op.addheaders = [('User-Agent', UA), ('Accept', 'application/json')]
    return op, cj

def mint():
    try:
        op, cj = opener_with_cookies()
        try:
            r = op.open(SESS, timeout=25)
            body = r.read().decode('utf-8', 'replace')
        except urllib.error.HTTPError as he:
            log('MINT resync on HTTP %s' % he.code)
            try:
                op.open('https://www.workbuddy.cn/console/accounts', timeout=30).read()
            except Exception as e2:
                log('resync fail: %s' % str(e2)[:120])
            cj.save(ignore_discard=True, ignore_expires=True)
            r = op.open(SESS, timeout=25)
            body = r.read().decode('utf-8', 'replace')
        d = json.loads(body).get('data') or {}
        tok = d.get('token')
        if not tok:
            log('MINT fail: no token in resp ' + body[:160]); return None
        tmp = TOKF + '.tmp'
        with open(tmp, 'w') as f: f.write(tok)
        os.chmod(tmp, 0o600); os.replace(tmp, TOKF)
        cj.save(ignore_discard=True, ignore_expires=True)
        log('MINT ok left=%.2fh' % jwt_left(tok))
        return tok
    except Exception as e:
        log('MINT fail: %s' % str(e)[:160]); return None

def read_token():
    try: return open(TOKF).read().strip()
    except Exception: return ''

def beat(tok):
    req = urllib.request.Request(
        f'https://{HOST}/filesystem.Filesystem/ListDir',
        data=json.dumps({'path': '/workspace', 'depth': 1}).encode(),
        headers={'x-access-token': tok, 'content-type': 'application/json',
                 'connect-protocol-version': '1', 'User-Agent': UA})
    try:
        with urllib.request.urlopen(req, timeout=20) as r:
            return r.status, r.read()[:200].decode('utf-8', 'replace')
    except urllib.error.HTTPError as e:
        return e.code, e.read()[:200].decode('utf-8', 'replace')
    except Exception as e:
        return 0, str(e)[:160]

def main():
    tok = read_token()
    left = jwt_left(tok) if tok else -1
    if '--mint-only' in sys.argv:
        mint(); return 0
    if left < 66:  # 每 ~6 小时主动 mint 一次：滚动 Play session(7天) 并刷新 token
        tok = mint() or tok
        left = jwt_left(tok) if tok else -1
    code, body = beat(tok)
    if code in (401, 403):
        tok = mint()
        if tok: code, body = beat(tok); left = jwt_left(tok)
        log('MINT on-%s -> code=%s' % (body[:40], code))
    if code == 200:
        log('OK code=200 left=%.2fh' % left)
        return 0
    log('FAIL code=%s left=%.2fh body=%s' % (code, left, body[:160]))
    return 1

if __name__ == '__main__':
    sys.exit(main())
