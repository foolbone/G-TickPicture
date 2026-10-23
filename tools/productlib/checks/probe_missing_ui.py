# -*- coding: utf-8 -*-
"""探查「源文件缺失」按钮在真实运行实例里到底有没有渲染。

只读：不改库、不造数据、不点任何写操作。用法：

    python tools/productlib/checks/probe_missing_ui.py http://127.0.0.1:8765

为什么要单独写这个：单元测试和 e2e 都在**自己造的隔离库**里跑，全绿。
但老板打开自己的库说「没看到功能」—— 必须能对**正在跑的那个实例**取证：
前端产物版本、接口返回、DOM 里按钮在不在、有没有 JS 报错、截图。
"""
import asyncio
import json
import os
import shutil
import subprocess
import sys
import tempfile
import urllib.request

import websockets

URL = (sys.argv[1] if len(sys.argv) > 1 else 'http://127.0.0.1:8765').rstrip('/')
CDP_PORT = 9333
SHOT = os.environ.get('PL_SHOT', '')

EDGE = next((p for p in [
    r'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe',
    r'C:\Program Files\Microsoft\Edge\Application\msedge.exe',
    r'C:\Program Files\Google\Chrome\Application\chrome.exe',
] if os.path.isfile(p)), None)

OP = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def http_json(path, port=None, retries=1, timeout=5):
    host = 'http://127.0.0.1:%d' % port if port else URL
    for _ in range(retries):
        try:
            with OP.open(host + path, timeout=timeout) as r:
                return json.loads(r.read().decode('utf-8'))
        except Exception:
            pass
    return None


async def main():
    home = tempfile.mkdtemp(prefix='probe_miss_')
    proc = None
    ok = 0
    bad = 0

    def chk(name, cond, info=''):
        nonlocal ok, bad
        if cond:
            ok += 1
            print('[ OK ] %s' % name)
        else:
            bad += 1
            print('[FAIL] %s   %s' % (name, str(info)[:400]))

    # ── 先看接口（不依赖浏览器）─────────────────────────────────
    ping = http_json('/api/ping') or {}
    chk('服务可达 %s' % URL, bool(ping.get('version')), ping)
    print('       version=%s mode=%s data_dir=%s'
          % (ping.get('version'), ping.get('mode'), ping.get('data_dir')))

    snap = http_json('/api/photos/missing?refresh=1', timeout=60) or {}
    print('       missing=%s total=%s needs_copy=%s repairable=%s'
          % (snap.get('missing'), snap.get('total'),
             snap.get('needs_copy'), snap.get('repairable')))

    if not EDGE:
        print('[FAIL] 找不到 Edge/Chrome')
        return 1

    proc = subprocess.Popen(
        [EDGE, '--headless=new', '--disable-gpu', '--no-sandbox', '--no-proxy-server',
         '--remote-debugging-port=%d' % CDP_PORT, '--user-data-dir=' + home,
         '--window-size=1500,940', URL],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    for _ in range(60):
        if http_json('/json/version', port=CDP_PORT, timeout=3):
            break
        await asyncio.sleep(0.5)
    else:
        print('[FAIL] 调试端口未就绪')
        return 1

    # 取第一个 page 就行 —— 启动时还停在根路径，此时按 '/app/' 匹配必然落空，
    # 真正的页面跳转在下面 Page.navigate 里做。
    page = next((t for t in (http_json('/json/list', port=CDP_PORT) or [])
                 if t.get('type') == 'page'), None)
    if not page:
        print('[FAIL] 找不到 page')
        return 1

    async with websockets.connect(page['webSocketDebuggerUrl'], max_size=None) as ws:
        _id = [0]

        async def cmd(method, params=None):
            _id[0] += 1
            await ws.send(json.dumps({'id': _id[0], 'method': method,
                                      'params': params or {}}))
            while True:
                m = json.loads(await ws.recv())
                if m.get('id') == _id[0]:
                    return m.get('result', {})

        excs = []

        async def drain():
            try:
                while True:
                    m = json.loads(await asyncio.wait_for(ws.recv(), 0.25))
                    if m.get('method') == 'Runtime.exceptionThrown':
                        excs.append(m['params'])
            except asyncio.TimeoutError:
                pass

        await cmd('Runtime.enable')
        await cmd('Page.enable')
        await cmd('Network.enable')
        await cmd('Page.navigate', {'url': URL + '/app/photos'})
        await asyncio.sleep(6.0)
        await drain()

        async def js(expr):
            r = await cmd('Runtime.evaluate', {'expression': expr,
                                               'returnByValue': True,
                                               'awaitPromise': True})
            ex = r.get('exceptionDetails')
            if ex:
                return 'EXC: ' + str((ex.get('exception') or {}).get('description')
                                     or ex.get('text'))[:300]
            return (r.get('result') or {}).get('value')

        async def wait(fn, pred, tries=40):
            v = None
            for _ in range(tries):
                await asyncio.sleep(0.4)
                v = await fn()
                if pred(v):
                    return v
            return v

        # ① 实际加载的 js 文件名（对照安装目录里的产物）
        loaded = await js(
            "Array.from(document.querySelectorAll('script[src]'))"
            ".map(s=>s.getAttribute('src')).join(',')")
        print('       loaded scripts: %s' % loaded)

        # ② 等页面渲染出标题栏
        head = await wait(lambda: js(
            "document.querySelector('.phead') ? document.querySelector('.phead').innerText : ''"),
            lambda v: isinstance(v, str) and v.strip() != '')
        print('       .phead -> %r' % (str(head)[:300],))

        # ③ 按钮是否在 DOM 里
        btn = await js(
            "Array.from(document.querySelectorAll('.phead button'))"
            ".map(b=>b.innerText.trim()).join(' | ')")
        print('       标题栏按钮: %s' % btn)

        has_btn = isinstance(btn, str) and ('源文件缺失' in btn or '照片体检' in btn)
        chk('标题栏有「照片体检 / 缺失补拷」入口', has_btn, btn)
        # 入口是常驻的（0 缺失也得在），但两种状态的文案必须不一样：
        # 有缺失必须把张数亮出来，0 缺失不能还挂着「缺失 0 张」吓人。
        want = int(snap.get('missing') or 0)
        if want > 0:
            chk('有缺失 → 按钮亮出 %d 张' % want, str(want) in (btn or ''), btn)
        elif want == 0 and snap.get('total'):
            chk('无缺失 → 按钮退成「照片体检」', '照片体检' in (btn or ''), btn)

        # ④ 前端拿到的快照（从页面里直接问一次接口，绕开渲染）
        live = await js(
            "fetch('/api/photos/missing').then(r=>r.json())"
            ".then(j=>JSON.stringify({m:j.missing,n:j.needs_copy}))"
            ".catch(e=>'ERR '+e.message)")
        print('       页面内 fetch 快照: %s' % live)

        chk('页面内能取到缺失快照', isinstance(live, str) and '"m":' in live, live)

        # ⑤ 点开对话框（只读动作：打开不等于写库）
        if has_btn:
            # 两种文案都要能点：有缺失是「⚠ 源文件缺失 N 张」，健康时是「照片体检」
            await js("""(()=>{const b=Array.from(document.querySelectorAll('.phead button'))
                       .find(x=>{const t=x.innerText||'';
                                 return t.includes('源文件缺失')||t.includes('照片体检')});
                       if(b){b.click();return 1}return 0})()""")
            await asyncio.sleep(2.5)
            await drain()
            dlg = await js(
                "(()=>{const d=document.querySelector('.el-dialog');"
                "return d?d.innerText.replace(/\\s+/g,' ').slice(0,500):''})()")
            print('       对话框 -> %r' % (str(dlg)[:400],))
            chk('对话框打开并显示内容', isinstance(dlg, str) and len(dlg) > 30, dlg)

        # ⑥ JS 异常
        msgs = []
        for e in excs:
            d = ((e.get('exception') or {}).get('description')
                 or (e.get('exception') or {}).get('value') or e.get('text') or '')
            msgs.append(str(d)[:200])
        chk('无未捕获 JS 异常', not msgs, msgs[:3])

        if SHOT:
            r = await cmd('Page.captureScreenshot', {'format': 'png'})
            import base64
            with open(SHOT, 'wb') as f:
                f.write(base64.b64decode(r['data']))
            print('       截图 -> %s' % SHOT)

    print('\n== probe: %d OK, %d FAIL ==' % (ok, bad))
    return 0 if bad == 0 else 1


try:
    rc = asyncio.run(main())
finally:
    pass
sys.exit(rc)
