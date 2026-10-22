# -*- coding: utf-8 -*-
"""量测：Vue3 柜作业 ①建柜 标题行（.whead）垂直居中 + 「柜信息」卡片已删除
（2026-10-22 老板两处标注的验收）。

直接打**实跑的 8766 frozen 实例**（库里 EMCU9914616 与老板截图同柜：
1003 行 / 1072 张 / 缺封条号·Inspector·客户·Location），不建隔离库。

断言：
  A. .sc-head（「柜信息」卡片）不存在 —— 标注②已删；
  B. .whead 全部子元素（编号/标题/已完成/说明/缺项标签）垂直中心一致
     （align-items:center + 显式 line-height:20px 后应完全同芯）；
  C. 说明文字不截断（scrollWidth <= clientWidth+1）；
  D. .sc-id / .sc-form / .sc-foot 仍在（表单喂报告 General Information，不能删）。
"""
import asyncio
import json
import os
import subprocess
import sys
import tempfile
import time
import urllib.request

import websockets

EDGE = r'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'
CDP_PORT = int(os.environ.get('PL_CDP', '9377'))
HOME = os.path.join(tempfile.gettempdir(), 'pl_whead_edge')
CID = '67ee5dd4bf8a'          # EMCU9914616 @ 8766
URL = 'http://127.0.0.1:8766/app/wizard'
WIN_W, WIN_H = 1358, 719          # 老板截图 2716x1438 = 1358x719 @ DPR2
DPR = 2


def http_json(path, port, retries=40, timeout=4):
    for _ in range(retries):
        try:
            with urllib.request.urlopen('http://127.0.0.1:%d%s' % (port, path),
                                        timeout=timeout) as r:
                return json.loads(r.read().decode('utf-8'))
        except Exception:  # noqa: BLE001
            time.sleep(0.4)
    return None


subprocess.run(['taskkill', '/F', '/IM', 'msedge.exe'],
               capture_output=True)  # 清掉可能占用 CDP 口的旧 Edge
import shutil  # noqa: E402
shutil.rmtree(HOME, ignore_errors=True)
os.makedirs(HOME, exist_ok=True)

edge = subprocess.Popen(
    [EDGE, '--headless=new', '--disable-gpu', '--no-sandbox',
     '--no-proxy-server',
     '--remote-debugging-port=%d' % CDP_PORT, '--user-data-dir=' + HOME,
     '--window-size=%d,%d' % (WIN_W, WIN_H), 'about:blank'],
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


async def run():
    page = None
    for _ in range(50):
        lst = http_json('/json/list', CDP_PORT, retries=1) or []
        page = next((t for t in lst if t.get('type') == 'page'), None)
        if page:
            break
        await asyncio.sleep(0.4)
    if not page:
        print('[FAIL] 找不到 page')
        return

    async with websockets.connect(page['webSocketDebuggerUrl'],
                                  max_size=None) as ws:
        _id = [0]

        async def cmd(method, params=None):
            _id[0] += 1
            await ws.send(json.dumps({'id': _id[0], 'method': method,
                                      'params': params or {}}))
            while True:
                m = json.loads(await ws.recv())
                if m.get('id') == _id[0]:
                    return m.get('result', {})

        async def js(expr):
            r = await cmd('Runtime.evaluate', {'expression': expr,
                                               'returnByValue': True,
                                               'awaitPromise': True})
            ex = r.get('exceptionDetails')
            if ex:
                return 'EXC: ' + str((ex.get('exception') or {}).get('description')
                                     or ex.get('text'))[:300]
            return (r.get('result') or {}).get('value')

        await cmd('Runtime.enable')
        await cmd('Page.enable')
        # 进页面前把锚点设成老板那个柜（与截图同柜）+ 侧栏折叠（与截图一致）
        await cmd('Page.addScriptToEvaluateOnNewDocument', {'source': (
            "try{localStorage.setItem('plCid',%r);"
            "localStorage.setItem('plStep','container');"
            "localStorage.setItem('plSideFold','1');}catch(e){}" % CID)})
        await cmd('Emulation.setDeviceMetricsOverride',
                  {'width': WIN_W, 'height': WIN_H, 'deviceScaleFactor': DPR,
                   'mobile': False})
        await cmd('Page.navigate', {'url': URL})
        for _ in range(60):
            await asyncio.sleep(0.5)
            if await js("!!document.querySelector('.whead') && "
                        "!!document.querySelector('.sc')"):
                break
        await asyncio.sleep(2.5)

        m = await js(r"""(()=>{
          const q = s => document.querySelector(s);
          const box = e => { if(!e) return null; const r=e.getBoundingClientRect();
            return {t:+r.top.toFixed(1), b:+r.bottom.toFixed(1),
                    h:+r.height.toFixed(1), w:+r.width.toFixed(1)}; };
          const head = q('.whead');
          const out = {vh: innerHeight, whead: box(head)};
          if (head) {
            const cs = getComputedStyle(head);
            out.align = cs.alignItems;
            out.kids = [];
            [...head.children].forEach(c=>{
              const r = c.getBoundingClientRect();
              out.kids.push({cls: (c.className || c.tagName).toString().slice(0,40),
                             t:+r.top.toFixed(1), h:+r.height.toFixed(1),
                             c:+(r.top + r.height/2).toFixed(1)});
            });
            if (out.kids.length) {
              const cs2 = out.kids.map(k=>k.c);
              out.centerSpread = +(Math.max(...cs2) - Math.min(...cs2)).toFixed(2);
            }
          }
          const d = q('.wdesc');
          if (d) {
            const dr = d.getBoundingClientRect();
            out.desc = {t:+dr.top.toFixed(1), h:+dr.height.toFixed(1),
                        trunc: d.scrollWidth > d.clientWidth + 1,
                        sw: d.scrollWidth, cw: d.clientWidth,
                        text: d.textContent.slice(0, 50)};
          }
          const st = q('.wstatus');
          if (st) {
            const sr = st.getBoundingClientRect();
            out.status = {t:+sr.top.toFixed(1), h:+sr.height.toFixed(1),
                          trunc: st.scrollWidth > st.clientWidth + 1};
          }
          out.scHead = box(q('.sc-head'));      // 标注②：应为 null（已删）
          out.scId = box(q('.sc-id'));
          out.scForm = box(q('.sc-form'));
          out.scFoot = box(q('.sc-foot'));
          return JSON.stringify(out);
        })()""")
        print('MEASURE:', m)

        # ── 断言 ──
        try:
            d = json.loads(m)
        except Exception:  # noqa: BLE001
            print('[FAIL] 量测返回值不是 JSON：', m)
            return
        fails = []
        if d.get('scHead') is not None:
            fails.append('A .sc-head 仍存在（柜信息卡片未删掉）')
        if d.get('align') != 'center':
            fails.append('B .whead align-items=%s 不是 center' % d.get('align'))
        spread = d.get('centerSpread')
        if spread is None or spread > 0.5:
            fails.append('B 子元素中心不一致，spread=%s' % spread)
        if (d.get('desc') or {}).get('trunc'):
            fails.append('C .wdesc 被截断')
        for k, nm in (('scId', '.sc-id'), ('scForm', '.sc-form'),
                      ('scFoot', '.sc-foot')):
            if not d.get(k):
                fails.append('D %s 不见了（表单/页脚不能删）' % nm)
        if fails:
            print('[FAIL] ' + ' | '.join(fails))
        else:
            print('[PASS] A 卡片已删；B 子元素中心一致 spread=%s；'
                  'C 说明未截断；D 身份卡/表单/页脚均在' % spread)

        # 截 .whead 一行 + ①建柜 内容区，留视觉证据
        for name, sel in (('whead', '.whead'), ('sccard', '.sc')):
            b = await js("""(function(){const e=document.querySelector(%r);
                if(!e) return null; const r=e.getBoundingClientRect();
                return JSON.stringify({x:Math.round(r.left), y:Math.round(r.top),
                    width:Math.round(r.width), height:Math.round(r.height)});})()"""
                         % sel)
            if not b or not isinstance(b, str):
                continue
            bb = json.loads(b)
            bb['x'] = max(0, bb['x'] - 8)
            bb['y'] = max(0, bb['y'] - 8)
            bb['width'] += 16
            bb['height'] += 16
            shot = await cmd('Page.captureScreenshot',
                             {'format': 'png', 'clip': {
                                 'x': bb['x'], 'y': bb['y'],
                                 'width': min(bb['width'], WIN_W),
                                 'height': min(bb['height'], WIN_H),
                                 'scale': 2}})
            import base64
            out = os.path.join(tempfile.gettempdir(), 'pl_whead_%s.png' % name)
            with open(out, 'wb') as f:
                f.write(base64.b64decode(shot['data']))
            print('SHOT %s -> %s' % (name, out))


asyncio.run(run())
edge.kill()
subprocess.run(['taskkill', '/F', '/IM', 'msedge.exe'], capture_output=True)
print('DONE')
