# -*- coding: utf-8 -*-
"""CDP 实跑回归：验证 JS 拆分成 13 个 ES module 后功能全部正常。

覆盖:
  A. 模块加载 —— 13 个 js 全部 200，无 404，无 console error / pageerror
  B. 六页切换 —— 每页都能渲染出内容
  C. 既有功能 —— 抽屉、放大镜、分类配色、紧凑/详情视图、批次抽屉、流程条已移除
"""
import asyncio, json, os, shutil, subprocess, tempfile, time
import urllib.request
import websockets

EDGE = r'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'
URL = 'http://127.0.0.1:8765/'
PORT = 9337
TMP = os.path.join(tempfile.gettempdir(), 'pl_cdp4')
MODULES = ['core', 'main', 'home', 'products', 'drawer', 'photos', 'batches',
           'review', 'settings', 'discover', 'merge', 'report', 'standard']

fails = []


def chk(name, cond, info=''):
    print(('[ OK ] ' if cond else '[FAIL] ') + name + ((' | ' + str(info)) if info else ''))
    if not cond:
        fails.append(name)


shutil.rmtree(TMP, ignore_errors=True)
os.makedirs(TMP, exist_ok=True)
proc = subprocess.Popen([EDGE, '--headless=new', '--disable-gpu', '--no-sandbox',
                         '--remote-debugging-port=%d' % PORT, '--user-data-dir=' + TMP,
                         '--window-size=1440,1400', URL],
                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def http_json(path, retries=40):
    for _ in range(retries):
        try:
            with urllib.request.urlopen('http://127.0.0.1:%d%s' % (PORT, path), timeout=3) as r:
                return json.loads(r.read().decode('utf-8'))
        except Exception:
            time.sleep(0.5)
    return None


async def main():
    if not http_json('/json/version'):
        print('[FAIL] 调试端口未就绪')
        return False
    page = next((t for t in http_json('/json/list') if t.get('type') == 'page'), None)
    if not page:
        print('[FAIL] 找不到 page')
        return False

    events = []
    async with websockets.connect(page['webSocketDebuggerUrl'], max_size=None) as ws:
        _id = [0]

        async def call(method, params=None):
            _id[0] += 1
            i = _id[0]
            await ws.send(json.dumps({'id': i, 'method': method, 'params': params or {}}))
            while True:
                msg = json.loads(await asyncio.wait_for(ws.recv(), 60))
                if msg.get('id') == i:
                    if 'error' in msg:
                        raise RuntimeError('%s: %s' % (method, msg['error']))
                    return msg.get('result', {})
                events.append(msg)

        await call('Log.enable')
        await call('Runtime.enable')
        await call('Page.enable')
        await call('Network.enable')

        async def ev(expr):
            r = await call('Runtime.evaluate',
                           {'expression': expr, 'awaitPromise': True, 'returnByValue': True})
            v = r.get('result', {})
            if v.get('subtype') == 'error' or 'exceptionDetails' in r:
                return {'__err__': str(v.get('description') or r.get('exceptionDetails'))}
            return v.get('value')

        async def wait(s):
            await asyncio.sleep(s)
            try:
                while True:
                    events.append(json.loads(await asyncio.wait_for(ws.recv(), 0.05)))
            except Exception:
                pass

        await call('Emulation.setDeviceMetricsOverride',
                   {'width': 1440, 'height': 1400, 'deviceScaleFactor': 1, 'mobile': False})
        await wait(3.5)

        # ══ A. 模块加载 ══
        print('== A. 模块加载 ==')
        res = await ev("""performance.getEntriesByType('resource')
            .filter(r=>r.name.endsWith('.js')||r.name.endsWith('.css'))
            .map(r=>[r.name.split('/').pop(), Math.round(r.transferSize||r.decodedBodySize||0)])""")
        got = dict(res) if isinstance(res, list) else {}
        for m in MODULES:
            chk('模块 %s.js 已加载' % m, (m + '.js') in got, got.get(m + '.js'))
        chk('app.css 已加载', 'app.css' in got, got.get('app.css'))

        bad_req = [e for e in events
                   if e.get('method') == 'Network.responseReceived'
                   and e['params']['response']['status'] >= 400]
        chk('无 4xx/5xx 请求', not bad_req,
            [e['params']['response']['url'] for e in bad_req][:5])

        errs = [e for e in events if e.get('method') in ('Log.entryAdded',)
                and e['params'].get('entry', {}).get('level') == 'error']
        chk('无 console error', not errs,
            [e['params']['entry'].get('text', '')[:90] for e in errs][:5])

        # 模块求值期抛的错（Duplicate export / 顶层 TypeError）不会进 Log.error，
        # 只在 Runtime.exceptionThrown 里 —— 不监听就会「看起来全绿但页面是死的」
        exc = [e for e in events if e.get('method') == 'Runtime.exceptionThrown']
        chk('无未捕获运行时异常', not exc,
            [str(e['params'].get('exceptionDetails', {}).get('exception', {}).get('description', ''))[:120]
             for e in exc][:5])

        jserr = await ev("(window.__jserr||[]).length")
        chk('页面无未捕获异常', jserr == 0, jserr)

        chk('核心 API 已挂载 window',
            await ev("typeof go === 'function' && typeof window.PL === 'object'") is True)

        # ══ B. 六页切换 ══
        print('== B. 六页切换 ==')
        tabs = [('home', '概览'), ('batches', '预检照片入库'), ('review', '人工标注确认'),
                ('products', '标准产品库'), ('report', '预检照片检索'), ('set', '设置')]
        for t, label in tabs:
            await ev("go('%s')" % t)
            await wait(1.2)
            vis = await ev("""(()=>{const s=document.querySelector('#tab-%s');
                return s? (s.classList.contains('on') && s.innerText.trim().length>20) : false;})()""" % t)
            chk('切到「%s」并渲染出内容' % label, vis is True)
            n404 = len([e for e in events
                        if e.get('method') == 'Network.responseReceived'
                        and e['params']['response']['status'] >= 400
                        and e['params']['response']['url'].startswith('http://127.0.0.1:8765/api')])
            chk('  ├ 无 API 报错', n404 == 0, n404)

        # ══ C. 既有功能 ══
        print('== C. 既有功能回归 ==')
        chk('流程步骤条已移除', await ev("!document.querySelector('#stepper')") is True)

        # 回到预检照片入库
        await ev("go('batches')")
        await wait(1.5)
        shots = await ev("document.querySelectorAll('.shot').length")
        chk('照片网格已渲染', isinstance(shots, int) and shots > 0, shots)

        # 抽屉
        await ev("document.querySelector('.shot') && document.querySelector('.shot').click()")
        await wait(1.2)
        dw = await ev("""(()=>{const d=document.querySelector('#drawer');
            return d? d.classList.contains('on') : null;})()""")
        chk('照片抽屉可打开', dw is True, dw)
        await ev("document.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true}))")
        await wait(0.6)

        # 分类配色（颜色写在 background 上）
        await ev("go('batches')")
        await wait(1.0)
        colors = await ev("""(()=>{const s=new Set();
            document.querySelectorAll('#shots .shot .badge').forEach(b=>{
              const c=getComputedStyle(b).backgroundColor;
              if(c && c!=='rgba(0, 0, 0, 0)') s.add(c);});
            return [...s];})()""")
        chk('分类角标有多种颜色', isinstance(colors, list) and len(colors) >= 2, colors)

        # 视图切换（走 window.PL 出口，模块作用域外才调得到）
        await ev("PL.setShotView('compact')")
        await wait(0.8)
        cp = await ev("document.body.classList.contains('v-compact')")
        chk('紧凑模式生效', cp is True, cp)
        await ev("PL.setShotView('full')")
        await wait(0.6)
        dt = await ev("!(document.body.classList.contains('v-compact'))")
        chk('详情模式可切回', dt is True, dt)

        # 批次抽屉（入口按钮 #bOpen）
        await ev("go('batches')")
        await wait(1.2)
        btn = await ev("!!document.querySelector('#bOpen')")
        chk('批次抽屉入口存在', btn is True, btn)
        closed0 = await ev("""(()=>{const d=document.querySelector('#bDrawer');
            return d? d.classList.contains('on') : null;})()""")
        chk('  初始为收起态', closed0 is False, closed0)
        await ev("PL.openBatches()")
        await wait(1.0)
        bd = await ev("""(()=>{const d=document.querySelector('#bDrawer');
            return d? d.classList.contains('on') : null;})()""")
        chk('批次抽屉可打开', bd is True, bd)
        rows = await ev("document.querySelectorAll('#bDrawer tbody tr').length")
        chk('批次表有数据行', isinstance(rows, int) and rows > 0, rows)
        await ev("PL.closeBatches()")
        await wait(0.6)
        bc = await ev("""(()=>{const d=document.querySelector('#bDrawer');
            return d? d.classList.contains('on') : null;})()""")
        chk('批次抽屉可关闭', bc is False, bc)

        # 标准图编辑器（放大镜）
        await ev("go('products')")
        await wait(1.5)
        zoom = await ev("!!document.querySelector('#stdZoom')")
        chk('标准图放大镜元素存在', zoom is True, zoom)

        # 抽屉 ←/→ 相邻切换
        await ev("go('batches')")
        await wait(1.2)
        await ev("document.querySelector('#shots .shot').click()")
        await wait(1.0)
        chk('抽屉打开',
            await ev("document.querySelector('#drawer').classList.contains('on')") is True)
        pos0 = await ev("document.querySelector('#dwPos').textContent")
        # 真实派发 ArrowRight（CDP 的 Input 更真，这里重点是别用 JS 直接调函数跳过绑定）
        await ev("document.dispatchEvent(new KeyboardEvent('keydown',{key:'ArrowRight',bubbles:true}))")
        await wait(0.9)
        pos1 = await ev("document.querySelector('#dwPos').textContent")
        chk('→ 键真的切到了下一张', bool(pos0) and bool(pos1) and pos0 != pos1,
            '%s -> %s' % (pos0, pos1))
        await ev("document.dispatchEvent(new KeyboardEvent('keydown',{key:'ArrowLeft',bubbles:true}))")
        await wait(0.9)
        pos2 = await ev("document.querySelector('#dwPos').textContent")
        chk('← 键切回上一张', pos2 == pos0, '%s -> %s' % (pos1, pos2))
        await ev("PL.openDrawer && document.querySelector('#dwNext').click()")
        await wait(0.9)
        pos3 = await ev("document.querySelector('#dwPos').textContent")
        chk('「下一张」按钮可用', pos3 != pos2, '%s -> %s' % (pos2, pos3))

        print('----')
        print('PASS / FAIL: %d 项失败' % len(fails))
        if fails:
            for f in fails:
                print('  - ' + f)
        return len(fails) == 0


ok = False
try:
    ok = asyncio.run(main())
finally:
    proc.terminate()
    try:
        proc.wait(timeout=5)
    except Exception:
        proc.kill()
    shutil.rmtree(TMP, ignore_errors=True)
print('==== RESULT: %s ====' % ('ALL PASS' if ok else 'HAS FAILURE'))

