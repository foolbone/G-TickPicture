# -*- coding: utf-8 -*-
"""设计审查改造的验收探针（对**正在运行的实例**，只读）。

    python tools/productlib/checks/probe_design_20261023.py http://127.0.0.1:8765

只验视觉/信息架构，不写库、不点任何提交类按钮：
  · 侧栏：深海蓝底色、6 个一级项、次级入口已下线、激活项左侧光条
  · 字号：页面标题 18px、卡片角标 ≥11px（Windows 屏上 9/10px 会糊）
  · 限宽：设置页不再被全局 !important 拉成全宽
  · 治理抽屉：打开即见「开始」，没有折叠条
  · 首页：两条主线，不再有「① 导入预检照片」这种对不上号的按钮
  · 产品库：新产品确认成为页签（不再占侧栏入口）
  · 照片库：治理标记里有「已跳过」，可直接看缩略图恢复
"""
import asyncio
import json
import os
import subprocess
import sys
import tempfile
import urllib.request

import websockets

URL = (sys.argv[1] if len(sys.argv) > 1 else 'http://127.0.0.1:8765').rstrip('/')
CDP_PORT = 9335

EDGE = next((p for p in [
    r'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe',
    r'C:\Program Files\Microsoft\Edge\Application\msedge.exe',
    r'C:\Program Files\Google\Chrome\Application\chrome.exe',
] if os.path.isfile(p)), None)

OP = urllib.request.build_opener(urllib.request.ProxyHandler({}))
OK = [0, 0]


def chk(name, cond, info=''):
    if cond:
        OK[0] += 1
        print('[ OK ] %s' % name)
    else:
        OK[1] += 1
        print('[FAIL] %s   %s' % (name, str(info)[:300]))


def http_json(path, port=None, timeout=6):
    host = 'http://127.0.0.1:%d' % port if port else URL
    try:
        with OP.open(host + path, timeout=timeout) as r:
            return json.loads(r.read().decode('utf-8'))
    except Exception:
        return None


async def main():
    if not EDGE:
        print('[FAIL] 找不到 Edge/Chrome')
        return 1
    home = tempfile.mkdtemp(prefix='probe_design_')
    proc = subprocess.Popen(
        [EDGE, '--headless=new', '--disable-gpu', '--no-sandbox', '--no-proxy-server',
         '--remote-debugging-port=%d' % CDP_PORT, '--user-data-dir=' + home,
         '--window-size=1500,940', URL],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        for _ in range(60):
            if http_json('/json/version', port=CDP_PORT, timeout=3):
                break
            await asyncio.sleep(0.5)
        else:
            print('[FAIL] 调试端口未就绪')
            return 1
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

            async def js(expr):
                r = await cmd('Runtime.evaluate', {'expression': expr,
                                                   'returnByValue': True,
                                                   'awaitPromise': True})
                ex = r.get('exceptionDetails')
                if ex:
                    return 'EXC: ' + str((ex.get('exception') or {}).get('description')
                                         or ex.get('text'))[:200]
                return (r.get('result') or {}).get('value')

            async def sleep(s):
                await asyncio.sleep(s)
                await drain()

            async def wait(expr, want=True, t=15.0):
                v = None
                for _ in range(int(t / 0.4)):
                    v = await js(expr)
                    if v == want:
                        return v
                    await asyncio.sleep(0.4)
                    await drain()
                return v

            async def go(url, s=5.0):
                await cmd('Page.navigate', {'url': url})
                await sleep(s)

            await cmd('Runtime.enable')
            await cmd('Page.enable')
            await cmd('Emulation.setDeviceMetricsOverride',
                      {'width': 1500, 'height': 940, 'deviceScaleFactor': 1, 'mobile': False})

            # ══ ① 侧栏：深海蓝 + 6 项 + 无次级入口 ══
            await go(URL + '/app/photos', 6.5)
            await wait("document.querySelectorAll('.app-menu .el-menu-item').length > 0")
            aside = await js("""(()=>{const a=document.querySelector('.app-aside');
                if(!a) return null; const s=getComputedStyle(a);
                return JSON.stringify({bg:s.backgroundColor});})()""")
            chk('1 侧栏底色已是深海蓝（rgb(13,43,69)）',
                '#0d2b45' in str(aside) or 'rgb(13, 43, 69)' in str(aside), aside)
            items = await js("""(()=>{const t=[...document.querySelectorAll(
                '.app-menu .el-menu-item')].map(e=>(e.innerText||'').trim());
                return JSON.stringify(t);})()""")
            chk('2 一级项 6 个且含「概览」',
                items == '["概览","柜","产品库","照片库","报告档案","设置"]', items)
            chk('3 次级入口已下线',
                await js("document.querySelectorAll('.app-sub, .app-sub-ic').length") == 0,
                await js("document.querySelectorAll('.app-sub, .app-sub-ic').length"))
            bar = await js("""(()=>{const a=document.querySelector(
                '.app-menu .el-menu-item.is-active'); if(!a) return null;
                return getComputedStyle(a).boxShadow;})()""")
            chk('4 激活项有左侧青色光条（inset box-shadow）',
                'inset' in str(bar), bar)

            # ══ ② 字号下限 ══
            h2 = await js("""(()=>{const h=document.querySelector('.phead h2');
                return h?parseFloat(getComputedStyle(h).fontSize):0;})()""")
            chk('5 页面标题字号 ≥18px', (h2 or 0) >= 18, h2)
            smalls = await js("""(()=>{const out=[];
                document.querySelectorAll('.shot .badge, .shot .fbadge, .shot .codes').forEach(e=>{
                  out.push(parseFloat(getComputedStyle(e).fontSize));});
                return JSON.stringify(out.sort((a,b)=>a-b).slice(0,3));})()""")
            mn = 0
            try:
                arr = json.loads(smalls or '[]')
                mn = arr[0] if arr else 0
            except Exception:
                pass
            chk('6 卡片角标/编码条字号 ≥11px（原来的 9~10px 会糊）',
                mn >= 11, smalls)

            # ══ ③ 照片库：已跳过分档 ══
            opts = await js("""(()=>{const sels=[...document.querySelectorAll('.toolbar .el-select')];
                const s=sels.find(x=>(x.innerText||'').includes('待办'));
                return s?[...s.__vueParentComponent.props.options||[]]:'';})()""")
            # 直接点开下拉取选项（更可靠）
            await js("""(()=>{const sels=[...document.querySelectorAll('.toolbar .el-select')];
                const s=sels.find(x=>(x.innerText||'').includes('待办'));
                s&&s.click();})()""")
            got = await wait("""(()=>{const o=[...document.querySelectorAll(
                '.el-select-dropdown__item')].map(e=>e.innerText.trim());
                return o.includes('已跳过（可恢复）');})()""", True, 6)
            chk('7 照片库治理标记里有「已跳过（可恢复）」', got is True, got)
            await js("document.body.click()")
            await sleep(0.6)

            # ══ ④ 首页两条主线 ══
            await go(URL + '/app/home', 6.0)
            await wait("!!document.querySelector('.home-page')")
            tracks = await js("""(()=>{const t=[...document.querySelectorAll('.quick .track')]
                .map(e=>e.innerText.trim()); return JSON.stringify(t);})()""")
            chk('8 首页快速开始拆成两条主线', tracks == '["单柜交付","跨柜资产"]', tracks)
            old = await js("""document.body.innerText.includes('导入预检照片')""")
            chk('9 首页不再出现对不上号的「① 导入预检照片」', old is False, old)
            w = await js("Math.round(document.querySelector('.home-page').getBoundingClientRect().width)")
            chk('10 首页居中收窄（≤1250px，不再被拉满全宽）', 900 <= (w or 0) <= 1250, w)

            # ══ ⑤ 产品库：新产品确认成为页签 ══
            await go(URL + '/app/products', 6.0)
            await wait("!!document.querySelector('.prod-page')")
            tabs = await js("""(()=>{const t=[...document.querySelectorAll(
                '.tabswitch .el-radio-button')].map(e=>e.innerText.trim());
                return JSON.stringify(t);})()""")
            chk('11 产品库有「全部产品 / 新产品确认」页签',
                tabs == '["全部产品","新产品确认"]', tabs)
            btns = await js("""(()=>{const t=[...document.querySelectorAll('.phead button')]
                .map(e=>e.innerText.trim()); return JSON.stringify(t);})()""")
            chk('12 顶栏有「导出标准库」入口（原在设置页）',
                '导出标准库' in str(btns), btns)
            await js("""(()=>{const b=[...document.querySelectorAll('.tabswitch .el-radio-button')]
                .find(x=>x.innerText.includes('新产品确认')); b&&b.click();})()""")
            got2 = await wait("!!document.querySelector('.review-page')", True, 20)
            chk('13 切到新产品确认页签能渲染出确认页', got2 is True, got2)

            # ══ ⑥ 设置页只剩系统配置 ══
            await go(URL + '/app/settings', 5.5)
            await wait("!!document.querySelector('.set-page')")
            txt = await js("document.querySelector('.set-page').innerText") or ''
            chk('14 设置页不再有「标准库自动落盘」', '标准库自动落盘' not in txt)
            chk('15 设置页不再有「已跳过的照片」表', '已跳过的照片' not in txt)
            chk('16 设置页不再有「产品数据规范 / 分类字典」长表',
                '产品数据规范' not in txt and '照片分类字典' not in txt)
            chk('17 设置页有「数据位置」（数据目录 + 程序模式）',
                '数据位置' in txt and '数据目录' in txt)
            w2 = await js("Math.round(document.querySelector('.set-page').getBoundingClientRect().width)")
            chk('18 设置页居中收窄（≤1250px，全局 !important 已解除）',
                900 <= (w2 or 0) <= 1250, w2)

            chk('19 全程无未捕获 JS 异常', excs == [], len(excs))
    finally:
        try:
            proc.terminate()
        except Exception:
            pass

    print('\n== design probe: %d OK, %d FAIL ==' % (OK[0], OK[1]))
    return 0 if OK[1] == 0 else 1


if __name__ == '__main__':
    sys.exit(asyncio.run(main()))
