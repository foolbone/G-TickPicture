# -*- coding: utf-8 -*-
"""CDP 实跑回归：验证 JS 拆分成 13 个 ES module 后功能全部正常。

覆盖:
  A. 模块加载 —— 13 个 js 全部 200，无 404，无 console error / pageerror
  B. 六页切换 —— 每页都能渲染出内容
  C. 既有功能 —— 抽屉、放大镜、分类配色、紧凑/详情视图、批次抽屉、流程条已移除
"""
import asyncio, json, os, re, shutil, subprocess, tempfile, time
import urllib.request
import websockets

EDGE = r'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'
URL = 'http://127.0.0.1:8765/'
PORT = 9337
TMP = os.path.join(tempfile.gettempdir(), 'pl_cdp4')
# 真源 = web/static/js/main.js 实际 import 的那批（web_contract.py 的「模块闭包」同一份）。
# 旧清单里还挂着 review / merge —— 那两个已在 v5/v6 改造中失联（没有页面、没有 loader），
# 浏览器不会去请求，断言必然红。别再往回加。
MODULES = ['core', 'main', 'modal', 'dirpicker', 'wizard', 'home', 'containers',
           'batches', 'photos', 'products', 'drawer', 'standard', 'discover',
           'report', 'settings']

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

        # ══ D. 已关联 / 未关联 分组（10-07 新增）══
        print('== D. 关联分组视图 ==')
        await ev("go('batches')")
        await wait(1.2)
        await ev("PL.setShotView('link')")
        await wait(3.0)
        secs = await ev("""(()=>[...document.querySelectorAll('#shots .lsec')]
            .map(s=>[s.className, (s.querySelector('.lhead b')||{}).textContent||'',
                     (s.querySelector('.lhead .faint')||{}).textContent||'']))()""")
        chk('关联视图渲染出「已关联 / 未关联」两段',
            isinstance(secs, list) and len(secs) == 2
            and any('已关联' in s[1] for s in secs)
            and any('未关联' in s[1] for s in secs), secs)
        # 段头文案必须是「已显示 / 总数 张」，且已显示数 = 段内实际卡片数
        # （铁律 17：还没取完不许渲染成「共 N 张」的结论态）
        cardcnt = await ev("""(()=>{const o={};
            document.querySelectorAll('#shots .lsec').forEach(s=>{
              const k=s.querySelector('.lhead b').textContent;
              o[k]=[s.querySelectorAll('.shot').length,
                    s.querySelector('.lhead .faint').textContent];});
            return o;})()""")
        okcnt = isinstance(cardcnt, dict) and len(cardcnt) == 2 and all(
            re.match(r'^\d+ / \d+ 张$', v[1]) and int(v[1].split(' /')[0]) == v[0]
            for v in cardcnt.values())
        chk('两段组头都显示「已显示 / 总数」且与实际卡片数一致', okcnt, cardcnt)
        # 总数必须与后端 COUNT 同源（口径分叉比没有数字更伤信任）
        api_tot = await ev("""(async()=>{
            const base={container_id:document.querySelector('#fContainer').value, limit:'1'};
            const q=o=>new URLSearchParams(Object.assign({},base,o)).toString();
            const [a,b]=await Promise.all([
              fetch('/api/photos?'+q({linked:'1'})).then(r=>r.json()),
              fetch('/api/photos?'+q({unlinked:'1'})).then(r=>r.json())]);
            return [a.total,b.total];})()""")
        shown_tot = await ev("""(()=>{const m=document.querySelector('#fTotal').textContent.match(/已关联 (\\d+) · 未关联 (\\d+)/);
            return m?[+m[1],+m[2]]:null;})()""")
        chk('组头计数与后端 COUNT 一致（同源，不各写一份）',
            api_tot == shown_tot and isinstance(api_tot, list),
            'api=%s ui=%s' % (api_tot, shown_tot))
        # 每组独立的「加载更多」
        more_n = await ev("document.querySelectorAll('#shots [data-lmore]').length")
        chk('未取完的组各有自己的「加载更多」', more_n >= 1, more_n)
        chk('全局「加载更多」在分组视图下隐藏',
            await ev("document.querySelector('#moreBtn').style.display") == 'none')
        grew = await ev("""(async()=>{
            const b=document.querySelector('#shots [data-lmore]'); if(!b) return null;
            const k=b.dataset.lmore;
            const sec=document.querySelector('#shots .lsec-'+k);
            const n0=sec.querySelectorAll('.shot').length;
            b.click(); await new Promise(r=>setTimeout(r,2500));
            const n1=document.querySelector('#shots .lsec-'+k).querySelectorAll('.shot').length;
            return [k,n0,n1];})()""")
        chk('点该组的「加载更多」只涨这一组',
            isinstance(grew, list) and grew[2] > grew[1], grew)
        await ev("PL.setShotView('full')")
        await wait(1.5)
        chk('切回详情视图恢复正常网格',
            await ev("!!document.querySelector('#shots.grid') && !document.querySelector('#shots .lsec')") is True)

        # 向导③ 同一份分组实现
        # ⚠️ 全新 headless profile 里 localStorage.plCid 是空的 —— 没有当前柜时
        #    向导不渲染任何一步（这是设计，不是 bug）。所以必须先选柜再断言，
        #    否则这条永远红，看着像功能坏了。
        await ev("go('wizard')")
        await wait(1.5)
        picked = await ev("""(()=>{const s=document.querySelector('#globalCid');
            if(!s||s.options.length<2) return '';
            s.selectedIndex=1; s.dispatchEvent(new Event('change',{bubbles:true}));
            return s.value;})()""")
        chk('走查前提：先选一个当前柜（否则向导整页不渲染）',
            isinstance(picked, str) and len(picked) > 0, picked)
        await wait(3.0)
        await ev("""(()=>{const s=document.querySelector('#wizBar .wstep[data-step=photos]');
            if(s) s.click();})()""")
        await wait(3.0)
        has_sw = await ev("!!document.querySelector('#wShGroupLink')")
        chk('向导③有「按关联分组」开关', has_sw is True, has_sw)
        if has_sw:
            await ev("""(()=>{const c=document.querySelector('#wShGroupLink');
                c.checked=true; c.onchange && c.onchange();})()""")
            await wait(3.0)
            wsec = await ev("document.querySelectorAll('#wizShots .lsec').length")
            chk('向导③勾上后本柜照片也分两组', wsec == 2, wsec)
            # 踩过的坑：#wizShots 自带 .grid 时，两段 .lsec 被当成**两个并排的格子**，
            # 组头被压到几十 px 宽、文字竖排。宽度比 + 组头行高是它的直接证据。
            wgeo = await ev("""(()=>{const b=document.querySelector('#wizShots');
                const s=b.querySelector('.lsec'), h=b.querySelector('.lsec .lhead');
                return [Math.round(s.getBoundingClientRect().width),
                        Math.round(b.getBoundingClientRect().width),
                        Math.round(h.getBoundingClientRect().height)];})()""")
            chk('向导③两段各占满整行（没被当成并排格子）',
                isinstance(wgeo, list) and wgeo[1] > 0
                and wgeo[0] / wgeo[1] > 0.9, wgeo)
            chk('组头单行不竖排（高度正常）',
                isinstance(wgeo, list) and 10 < wgeo[2] < 40, wgeo)
            await ev("""(()=>{const c=document.querySelector('#wShGroupLink');
                c.checked=false; c.onchange && c.onchange();})()""")
            await wait(1.5)
            chk('取消后回到单列表格',
                await ev("document.querySelectorAll('#wizShots .lsec').length") == 0)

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

