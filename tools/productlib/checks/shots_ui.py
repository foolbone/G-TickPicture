# -*- coding: utf-8 -*-
"""对**正在运行的实例**取界面截图（只读，不改库、不点任何写操作）。

用法：

    python tools/productlib/checks/shots_ui.py http://127.0.0.1:8765 输出目录

为什么要这个：老板要看「改完长什么样」，而源码测试和隔离库 e2e 都在自己造的
环境里跑。这里直接驱动**他那台机器上正在跑的那个实例**，把四处改动的界面
逐张截下来 —— 图就是交付物，不用他自己点。

只做这些动作：navigate、点开「新建柜」弹窗（不提交）、切 ③/④ 步骤（纯 GET）、
进入批量选择模式（纯前端状态）、点侧栏折叠。绝不点创建/关联/治理/生成。
"""
import asyncio
import base64
import json
import os
import subprocess
import sys
import tempfile
import urllib.request

import websockets

URL = (sys.argv[1] if len(sys.argv) > 1 else 'http://127.0.0.1:8765').rstrip('/')
OUT = sys.argv[2] if len(sys.argv) > 2 else os.path.join('outputs', 'shots')
CDP_PORT = 9334

EDGE = next((p for p in [
    r'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe',
    r'C:\Program Files\Microsoft\Edge\Application\msedge.exe',
    r'C:\Program Files\Google\Chrome\Application\chrome.exe',
] if os.path.isfile(p)), None)

OP = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def http_json(path, port=None, timeout=5):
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
    os.makedirs(OUT, exist_ok=True)
    home = tempfile.mkdtemp(prefix='shots_ui_')
    proc = subprocess.Popen(
        [EDGE, '--headless=new', '--disable-gpu', '--no-sandbox', '--no-proxy-server',
         '--remote-debugging-port=%d' % CDP_PORT, '--user-data-dir=' + home,
         '--window-size=1500,940', '--force-device-scale-factor=1', URL],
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
                                         or ex.get('text'))[:300]
                return (r.get('result') or {}).get('value')

            async def sleep(s):
                await asyncio.sleep(s)
                await drain()

            async def wait(expr, want=True, t=12.0):
                v = None
                step = 0.4
                for _ in range(int(t / step)):
                    v = await js(expr)
                    if v == want:
                        return v
                    await asyncio.sleep(step)
                    await drain()
                return v

            async def shot(name):
                r = await cmd('Page.captureScreenshot', {'format': 'png',
                                                         'captureBeyondViewport': False})
                data = r.get('data') or ''
                p = os.path.join(OUT, name)
                with open(p, 'wb') as f:
                    f.write(base64.b64decode(data))
                print('[SHOT] %s  %d KB' % (p, len(data) * 3 // 4 // 1024))
                return p

            async def go(url, s=5.0):
                await cmd('Page.navigate', {'url': url})
                await sleep(s)

            await cmd('Runtime.enable')
            await cmd('Page.enable')
            await cmd('Emulation.setDeviceMetricsOverride',
                      {'width': 1500, 'height': 940, 'deviceScaleFactor': 1,
                       'mobile': False})

            # ══ ⓪ 三个「阅读/资产」页（改版后的观感：深海蓝侧栏 + 居中收窄）══
            await go(URL + '/app/home', 5.5)
            await wait("!!document.querySelector('.home-page')")
            await shot('00_概览.png')

            await go(URL + '/app/products', 5.5)
            await wait("!!document.querySelector('.prod-page')")
            await shot('00b_产品库_页签.png')

            await go(URL + '/app/settings', 4.5)
            await wait("!!document.querySelector('.set-page')")
            await shot('00c_设置_只剩系统配置.png')

            # ══ ① 柜列表 + 新建柜弹窗（预填口径）══
            await go(URL + '/app/containers', 6.5)
            await wait("document.querySelectorAll('.clink').length > 0")
            await shot('01_柜列表.png')

            await js("""(()=>{const b=[...document.querySelectorAll('button')]
                .find(x=>(x.textContent||'').replace(/\\s/g,'')==='新建柜'); b&&b.click();})()""")
            await wait("!!document.querySelector('.el-dialog')")
            await sleep(1.6)
            vals = await js("""(()=>{const d=document.querySelector('.el-dialog');
                if(!d) return null;
                const items=[...d.querySelectorAll('.el-form-item')];
                const o={};
                items.forEach(it=>{const lb=(it.querySelector('.el-form-item__label')||{}).innerText||'';
                  const inp=it.querySelector('input'); o[lb.replace(/\\s/g,'')]=inp?inp.value:'';});
                return JSON.stringify(o);})()""")
            print('       弹窗当前值: %s' % vals)
            await shot('02_新建柜弹窗.png')
            # 聚焦「客户」→ 历史联想下拉（证明 4 项带联想，不是纯手打）
            await js("""(()=>{const d=document.querySelector('.el-dialog');
                const it=[...d.querySelectorAll('.el-form-item')]
                  .find(x=>((x.querySelector('.el-form-item__label')||{}).innerText||'')
                    .replace(/\\s/g,'')==='客户');
                const inp=it&&it.querySelector('input'); if(inp){inp.focus();inp.click();}})()""")
            got_sugg = await wait(
                "document.querySelectorAll('.el-autocomplete-suggestion li').length > 0",
                True, 6)
            if got_sugg:
                await sleep(0.6)
                await shot('02b_客户历史联想.png')
            else:
                print('[INFO] 客户字段没有历史候选（该库从未填过客户）')
            await js("""(()=>{const d=document.querySelector('.el-dialog');
                const b=[...d.querySelectorAll('button')]
                .find(x=>(x.textContent||'').trim()==='取消'); b&&b.click();})()""")
            await sleep(1.2)

            # ══ ② 柜作业 ③ 照片分页（18 张/页，2026-10-24 老板指定）══
            await js("""(()=>{const a=document.querySelector('.clink'); a&&a.click();})()""")
            await wait("document.querySelectorAll('.wstep').length >= 4")
            await sleep(2.0)
            await js("""(()=>{const w=[...document.querySelectorAll('.wstep')]
                .find(x=>(x.innerText||'').includes('照片')); w&&w.click();})()""")
            await sleep(6.0)
            n_cards = await js("document.querySelectorAll('.shot').length")
            n_pages = await js("document.querySelectorAll('.el-pager li').length")
            print('       ③ 首屏卡片=%s 页码数=%s' % (n_cards, n_pages))
            await js("document.querySelector('.wz-body, .wiz-body, .wbody')"
                     "&&document.querySelector('.wz-body, .wiz-body, .wbody').scrollTo(0,0)")
            await shot('03_③每页18张.png')

            # 治理抽屉：打开即见「范围 + 开始」（原来里面还套一层默认折叠的展开▾）
            await js("""(()=>{const b=[...document.querySelectorAll('button')]
                .find(x=>(x.innerText||'').replace(/\\s/g,'')==='照片治理'); b&&b.click();})()""")
            got_drawer = await wait("!!document.querySelector('.el-drawer__body .gov')", True, 10)
            if got_drawer:
                await sleep(1.2)
                body = await js("""(()=>{const g=document.querySelector('.el-drawer__body .gov');
                    const b=g&&g.querySelector('.gov-body');
                    return JSON.stringify({bodyH: b?Math.round(b.getBoundingClientRect().height):0,
                      foldBtn: !!(g&&[...g.querySelectorAll('button')]
                        .find(x=>(x.innerText||'').includes('展开'))),
                      btns: g?[...g.querySelectorAll('.gov-bar button')]
                        .map(x=>(x.innerText||'').trim().replace(/\\s+/g,' ')):[]});})()""")
                print('       治理抽屉: %s' % body)
                await shot('03b_治理抽屉_打开即展开.png')
                await js("""(()=>{const b=document.querySelector('.el-drawer__close-btn');
                    b&&b.click();})()""")
                await sleep(1.0)
            else:
                print('[INFO] 治理抽屉没打开（可能该柜无治理入口）')

            # ══ 导入照片弹窗：目录现在可以点「选择…」逐级挑（2026-10-24 老板）══
            await js("""(()=>{const b=[...document.querySelectorAll('button')]
                .find(x=>(x.innerText||'').replace(/\\s/g,'').includes('导入照片')); b&&b.click();})()""")
            got_imp = await wait("!!document.querySelector('.el-dialog')", True, 10)
            if got_imp:
                await sleep(1.2)
                await shot('03d_导入照片_可选目录.png')
                await js("document.querySelectorAll('.el-dialog__headerbtn')"
                         ".forEach(x=>x.click())")
                await sleep(1.2)
            else:
                print('[WARN] 导入照片弹窗没打开')

            # ══ ③' 图片详情抽屉：同组连拍 / 全景图缩略图尺寸（老板 2026-10-23）══
            # ⚠️ 先确信治理抽屉关掉了：点遮罩在治理任务运行时关不掉，抽屉还在
            #    就会把「图片详情」这张截成治理面板（踩过）。用 close-btn + 等 .gov 消失。
            await js("""(()=>{const b=document.querySelector('.el-drawer__close-btn');
                b&&b.click();})()""")
            gone = await wait("!!document.querySelector('.gov')", False, 10)
            if gone is not False:
                print('[WARN] 治理抽屉没关掉，图片详情这张可能被挡')
            # 只点一张卡片（纯 GET 详情），不改任何数据。
            await js("""(()=>{const c=document.querySelector('.shot'); c&&c.click();})()""")
            got_dw = await wait("!!document.querySelector('.pano-item')", True, 15)
            if got_dw:
                await sleep(2.5)
                pano = await js("""(()=>{const im=document.querySelector('.pano-item img');
                    if(!im) return JSON.stringify({hasPano:false});
                    const r=im.getBoundingClientRect();
                    return JSON.stringify({hasPano:true, w:Math.round(r.width),
                      h:Math.round(r.height),
                      n:document.querySelectorAll('.pano-item').length});})()""")
                print('       图片详情·同组连拍: %s' % pano)
                await shot('03c_图片详情_同组连拍.png')
                await js("""(()=>{const b=document.querySelector(
                    '.drawer-close, .el-drawer__close-btn'); b&&b.click();})()""")
                await sleep(1.0)

            # ══ ③ ④ 选图大图（顶栏带拍照时间）══
            await js("""(()=>{const w=[...document.querySelectorAll('.wstep')]
                .find(x=>(x.innerText||'').includes('选图')); w&&w.click();})()""")
            await sleep(6.5)
            await shot('04_④选图.png')
            has_zoom = await wait("document.querySelectorAll('.wcai-zoom').length > 0", True, 15)
            if has_zoom:
                await js("document.querySelector('.wcai-zoom').click()")
                await wait("!!document.querySelector('.viewer-bar')")
                # 大图是 10MP 原图，解码要一会儿 —— 早截就是一片黑
                await sleep(3.5)
                bar = await js("""(()=>{const b=document.querySelector('.viewer-bar');
                    return b?b.innerText.replace(/\\s+/g,' ').trim():'';})()""")
                print('       ④ 大图顶栏: %s' % bar)
                await shot('05_④大图带拍照时间.png')
            else:
                print('[WARN] ④ 没有可放大图（该柜没有监装候选）')

            # ══ ⑤ 报告页排版（老板 2026-10-23：「⑤生成报告的页面排版存在问题」）══
            # 先关掉大图，再点步骤条第⑤颗 —— 不走深链（applyRoute 会按进度补步）。
            await js("""(()=>{const b=document.querySelector('.viewer-bar .close, .viewer-bar button');
                b&&b.click();})()""")
            await sleep(1.0)
            await js("""(()=>{const w=[...document.querySelectorAll('.wstep')]
                .find(x=>(x.innerText||'').includes('报告')); w&&w.click();})()""")
            got_rep = await wait("!!document.querySelector('.gen-opts')", True, 15)
            if got_rep:
                await sleep(1.5)
                await shot('05b_⑤报告页.png')
                geo = await js("""(()=>{const q=s=>document.querySelector(s);
                    const box=e=>{if(!e) return null; const r=e.getBoundingClientRect();
                      return {x:Math.round(r.x),y:Math.round(r.y),
                              w:Math.round(r.width),h:Math.round(r.height)};};
                    return JSON.stringify({whead:box(q('.whead')), opts:box(q('.gen-opts')),
                      result:box(q('.gen-result')), hist:box(q('.rep-list')),
                      acts:box(q('.wactions')),
                      docSh:document.documentElement.scrollHeight});})()""")
                print('       ⑤ 报告页版式: %s' % geo)
            else:
                print('[WARN] ⑤ 报告页没打开')

            # ══ ④ 照片库批量条：侧栏折叠后仍然贴住内容区 ══
            await go(URL + '/app/photos', 6.0)
            await wait("document.querySelectorAll('.shot').length > 0")
            await js("""(()=>{const b=[...document.querySelectorAll('button')]
                .find(x=>(x.textContent||'').replace(/\\s/g,'')==='批量选择'); b&&b.click();})()""")
            await wait("!!document.querySelector('.selbar')")
            await sleep(1.0)
            r1 = await js("""(()=>{const s=document.querySelector('.selbar');
                const p=document.querySelector('.photos-page'); if(!s||!p) return null;
                const a=s.getBoundingClientRect(), b=p.getBoundingClientRect();
                return JSON.stringify({pos:getComputedStyle(s).position,
                  left:Math.round(a.left), pageLeft:Math.round(b.left)});})()""")
            print('       批量条（侧栏展开）: %s' % r1)
            await shot('06_批量条_侧栏展开.png')

            await js("(()=>{const b=document.querySelector('.fold-btn'); b&&b.click();})()")
            await sleep(1.5)
            r2 = await js("""(()=>{const s=document.querySelector('.selbar');
                const p=document.querySelector('.photos-page'); if(!s||!p) return null;
                const a=s.getBoundingClientRect(), b=p.getBoundingClientRect();
                return JSON.stringify({pos:getComputedStyle(s).position,
                  left:Math.round(a.left), pageLeft:Math.round(b.left)});})()""")
            print('       批量条（侧栏收起）: %s' % r2)
            await shot('07_批量条_侧栏收起.png')

            print('       未捕获 JS 异常: %d' % len(excs))
            if excs:
                print('       %s' % json.dumps(excs[:2], ensure_ascii=False)[:400])
            return 0
    finally:
        try:
            proc.terminate()
        except Exception:
            pass


if __name__ == '__main__':
    sys.exit(asyncio.run(main()))
