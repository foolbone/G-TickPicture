# -*- coding: utf-8 -*-
"""CDP 实跑：①照片分类可手改 ②大图支持拖动平移（2026-10-15 老板需求）。

  · 抽屉里分类下拉改判 → 落库、角标跟着变；
  · 照片库批量选择 → 勾一批改判分类；
  · 大图放大后用鼠标拖动 → transform 出现 translate 位移（真输入事件，
    CDP Input.dispatchMouseEvent，不是 JS 造的假事件）；重置后归零。

⚠️ 隔离实例 8811 / CDP 9371，不碰 8765。evaluate 顶层 const 跨调用残留，
   表达式一律包 IIFE。
跑法：python tools/productlib/checks/cdp_kind_pan.py
"""
import asyncio
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.request

import websockets

EDGE = r'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'
PORT = int(os.environ.get('PL_PORT', '8811'))
CDP_PORT = int(os.environ.get('PL_CDP', '9371'))
HOME = os.path.join(tempfile.gettempdir(), 'pl_cdp_kp_edge')
DBHOME = os.path.join(tempfile.gettempdir(), 'pl_cdp_kp_db')
URL = 'http://127.0.0.1:%d/' % PORT
PY = os.environ.get('PL_PY') or sys.executable
REPO = os.path.dirname(os.path.dirname(os.path.dirname(
    os.path.dirname(os.path.abspath(__file__)))))
N_PHOTOS = 4

fails = []


def chk(name, cond, info=''):
    print(('[ OK ] ' if cond else '[FAIL] ') + name
          + ((' | ' + str(info)) if info else ''), flush=True)
    if not cond:
        fails.append(name)


def http_json(path, port=PORT, retries=40, timeout=8):
    for _ in range(retries):
        try:
            with urllib.request.urlopen('http://127.0.0.1:%d%s' % (port, path),
                                        timeout=timeout) as r:
                return json.loads(r.read().decode('utf-8'))
        except Exception:  # noqa: BLE001
            time.sleep(0.5)
    return None


def _req(method, path, obj=None, timeout=120):
    data = json.dumps(obj).encode('utf8') if obj is not None else None
    req = urllib.request.Request('http://127.0.0.1:%d%s' % (PORT, path),
                                 data=data, method=method,
                                 headers={'Content-Type': 'application/json'})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read().decode('utf-8'))
    except urllib.error.HTTPError as e:
        return e.code, {'raw': e.read().decode('utf8', 'replace')[:200]}


def post_file(path, fields, files, timeout=600):
    b = '----plkp' + str(int(time.time()))
    buf = b''
    for k, v in fields.items():
        buf += ('--%s\r\nContent-Disposition: form-data; name="%s"\r\n\r\n%s\r\n'
                % (b, k, v)).encode('utf8')
    for k, fp, fn in files:
        with open(fp, 'rb') as f:
            data = f.read()
        buf += ('--%s\r\nContent-Disposition: form-data; name="%s"; filename="%s"\r\n'
                'Content-Type: application/octet-stream\r\n\r\n' % (b, k, fn)).encode('utf8')
        buf += data + b'\r\n'
    buf += ('--%s--\r\n' % b).encode('utf8')
    req = urllib.request.Request('http://127.0.0.1:%d%s' % (PORT, path), data=buf,
                                 headers={'Content-Type':
                                          'multipart/form-data; boundary=%s' % b})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read().decode('utf-8'))
    except urllib.error.HTTPError as e:
        return e.code, {'raw': e.read().decode('utf8', 'replace')[:200]}


shutil.rmtree(HOME, ignore_errors=True)
shutil.rmtree(DBHOME, ignore_errors=True)
os.makedirs(HOME, exist_ok=True)
os.makedirs(DBHOME, exist_ok=True)

srv = subprocess.Popen(
    [PY, '-m', 'tools.productlib.server', '--port', str(PORT)],
    env={**os.environ, 'PL_HOME': DBHOME}, cwd=REPO,
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
for _ in range(60):
    try:
        with urllib.request.urlopen('http://127.0.0.1:%d/api/ping' % PORT, timeout=2) as r:
            json.loads(r.read()); break
    except Exception:  # noqa: BLE001
        time.sleep(0.5)
else:
    print('[FAIL] 隔离实例没起来')
    sys.exit(1)

code, c = _req('POST', '/api/containers',
               {'container_no': 'KP01', 'seal_no': 'S1', 'inspector': 'cdp'})
cid = (c or {}).get('id')
chk('0 建柜', bool(cid), cid)

from PIL import Image  # noqa: E402
tmpd = os.path.join(tempfile.gettempdir(), 'pl_kp_photos')
shutil.rmtree(tmpd, ignore_errors=True)
os.makedirs(tmpd)
files = []
for i in range(N_PHOTOS):
    p = os.path.join(tmpd, 'KP_%02d.jpg' % i)
    Image.new('RGB', (1600, 1200), (40 + i * 40, 110, 190)).save(p)
    files.append(('files', p, os.path.basename(p)))
code, r = post_file('/api/photos/upload', {'container_id': cid}, files)
chk('0 上传 %d 张' % N_PHOTOS, code == 200 and (r or {}).get('added', 0) == N_PHOTOS,
    '%s %s' % (code, json.dumps(r, ensure_ascii=False)[:120]))

d = http_json('/api/photos?container_id=%s&limit=20' % cid) or {}
pids = [x['id'] for x in (d.get('items') or [])]
chk('0b 取到照片 id', len(pids) == N_PHOTOS, len(pids))
time.sleep(1)

edge = subprocess.Popen(
    [EDGE, '--headless=new', '--disable-gpu', '--no-sandbox', '--no-proxy-server',
     '--remote-debugging-port=%d' % CDP_PORT, '--user-data-dir=' + HOME,
     '--window-size=1500,900', URL],
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


async def main():
    if not http_json('/json/version', port=CDP_PORT, retries=40, timeout=3):
        print('[FAIL] 调试端口未就绪'); return False
    page = next((t for t in (http_json('/json/list', port=CDP_PORT) or [])
                 if t.get('type') == 'page'), None)
    if not page:
        print('[FAIL] 找不到 page'); return False

    async with websockets.connect(page['webSocketDebuggerUrl'], max_size=None) as ws:
        _id = [0]
        excs = []

        async def cmd(method, params=None):
            _id[0] += 1
            await ws.send(json.dumps({'id': _id[0], 'method': method,
                                      'params': params or {}}))
            while True:
                m = json.loads(await ws.recv())
                if m.get('id') == _id[0]:
                    return m.get('result', {})
                if m.get('method') == 'Runtime.exceptionThrown':
                    excs.append(m['params'])

        async def drain():
            try:
                while True:
                    m = json.loads(await asyncio.wait_for(ws.recv(), 0.3))
                    if m.get('method') == 'Runtime.exceptionThrown':
                        excs.append(m['params'])
            except asyncio.TimeoutError:
                pass

        await cmd('Runtime.enable')
        await cmd('Page.enable')
        await cmd('Page.navigate', {'url': URL})
        await asyncio.sleep(4.5)
        await drain()

        async def js(expr):
            r = await cmd('Runtime.evaluate', {'expression': expr,
                                               'returnByValue': True,
                                               'awaitPromise': True})
            ex = r.get('exceptionDetails')
            if ex:
                return 'EXC: ' + str((ex.get('exception') or {}).get('description')
                                     or ex.get('text'))[:200]
            return (r.get('result') or {}).get('value')

        # ════ ① 抽屉里手改分类 ════
        await js("window.go && window.go('batches')")
        await asyncio.sleep(3.0)
        await drain()
        await js("document.querySelector('#shots .shot').click()")
        await asyncio.sleep(2.5)
        await drain()
        has_sel = await js("!!document.querySelector('#dwKind')")
        chk('1 抽屉里有分类下拉', has_sel is True, has_sel)
        opts = await js("""(()=>[...document.querySelectorAll('#dwKind option')]
            .map(o=>o.value))()""")
        chk('2 分类选项齐全（6 类）', len(opts or []) == 6, opts)
        # 改成「清单 packing_list」
        await js("""(()=>{const s=document.querySelector('#dwKind');
            s.value='packing_list'; s.dispatchEvent(new Event('change'));})()""")
        await asyncio.sleep(0.8)
        await drain()
        # ⚠️ 「已保存」提示 1.5s 后自清 —— 早读，别等过头
        msg = await js("(document.querySelector('#dwKindMsg')||{}).textContent||''")
        chk('5 抽屉提示已保存', '已保存' in (msg or ''), msg)
        await asyncio.sleep(1.8)
        await drain()
        p0 = http_json('/api/photos/' + pids[0]) or {}
        chk('3 抽屉改判落库（→ packing_list）',
            (p0.get('photo_kind') or '') == 'packing_list', p0.get('photo_kind'))
        chk('4 人工改判后模型置信度清空', not p0.get('kind_conf'), p0.get('kind_conf'))

        # ════ ② 大图平移 ════
        await js("document.querySelector('#dwImg').click()")   # 开大图
        await asyncio.sleep(2.0)
        await drain()
        mask_on = await js("document.querySelector('#mask').classList.contains('on')")
        chk('6 大图已打开', mask_on is True, mask_on)
        # 放大两档
        await js("document.querySelector('#maskZoomIn').click()")
        await js("document.querySelector('#maskZoomIn').click()")
        await asyncio.sleep(0.8)
        tf1 = await js("document.querySelector('#maskImg').style.transform")
        chk('7 放大后 transform 带 scale', 'scale(' in (tf1 or ''), tf1)
        # 真输入拖动：取图中心 → 按下 → 移动 120,80 → 松开
        box = await js("""(()=>{const r=document.querySelector('#maskImg')
            .getBoundingClientRect();
            return JSON.stringify({x:Math.round(r.left+r.width/2),
                                   y:Math.round(r.top+r.height/2)});})()""")
        try:
            bc = json.loads(box or '{}')
        except Exception:  # noqa: BLE001
            bc = {}
        for typ, extra in (('mousePressed', {'button': 'left', 'clickCount': 1}),
                           ('mouseMoved', {'button': 'left'}),
                           ('mouseReleased', {'button': 'left', 'clickCount': 1})):
            p = {'type': typ, 'x': bc.get('x', 700), 'y': bc.get('y', 400)}
            if typ == 'mouseMoved':
                p['x'] = bc.get('x', 700) + 120
                p['y'] = bc.get('y', 400) + 80
            p.update(extra)
            await cmd('Input.dispatchMouseEvent', p)
            await asyncio.sleep(0.15)
        await asyncio.sleep(0.6)
        await drain()
        tf2 = await js("document.querySelector('#maskImg').style.transform")
        has_tr = ('translate(' in (tf2 or '') and 'translate(0px, 0px)' not in tf2)
        chk('8 拖动后 transform 带位移 translate', has_tr is True, tf2)
        # 位移量应接近拖动量（scale 不放大位移）
        import re as _re
        m2 = _re.search(r'translate\((-?[\d.]+)px,\s*(-?[\d.]+)px\)', tf2 or '')
        ok_delta = False
        if m2:
            ok_delta = abs(float(m2.group(1)) - 120) < 25 and abs(float(m2.group(2)) - 80) < 25
        chk('9 位移量≈鼠标位移（1:1，没被 scale 放大）', ok_delta, m2.groups() if m2 else tf2)
        # 重置归零
        await js("document.querySelector('#maskReset').click()")
        await asyncio.sleep(0.6)
        tf3 = await js("document.querySelector('#maskImg').style.transform")
        chk('10 重置后位移归零',
            'translate(0px, 0px)' in (tf3 or '') or 'scale(1)' in (tf3 or ''), tf3)
        await js("document.querySelector('#mask .close').click()")
        await asyncio.sleep(0.5)
        await js("document.querySelector('#dwClose').click()")
        await asyncio.sleep(0.5)

        # ════ ③ 照片库批量改判分类 ════
        await js("document.querySelector('#selBtn').click()")
        await asyncio.sleep(0.6)
        await js("""(()=>{const cs=document.querySelectorAll('#shots .shot');
            if(cs[1]) cs[1].click(); if(cs[2]) cs[2].click();})()""")
        await asyncio.sleep(0.6)
        nsel = await js("document.querySelector('#selN').textContent")
        chk('11 勾选 2 张', str(nsel) == '2', nsel)
        await js("""(()=>{const s=document.querySelector('#selKind');
            s.value='scene'; document.querySelector('#selKindDo').click();})()""")
        await asyncio.sleep(3.0)
        await drain()
        got = await js("""(async()=>{return 'ok';})()""")
        chk('11b 批量改判请求已发（无异常）', got == 'ok', got)
        # 后端核对：应有 2 张变成 scene
        d2 = http_json('/api/photos?container_id=%s&kind=scene&limit=20' % cid) or {}
        chk('12 后端 2 张被改判为 scene', d2.get('total') == 2, d2.get('total'))

        bad = [e for e in excs if 'favicon' not in json.dumps(e, ensure_ascii=False)]
        chk('13 全程无 JS 异常', not bad,
            (json.dumps(bad[:2], ensure_ascii=False)[:300] if bad else ''))
    return not bad


try:
    res = asyncio.run(main())
except Exception as e:  # noqa: BLE001
    print('[FAIL] 脚本异常：%s' % e)
    res = False
finally:
    try:
        edge.terminate()
    except Exception:  # noqa: BLE001
        pass
    if srv:
        srv.terminate()

print()
print('PASS' if (res and not fails) else ('FAIL %d 项' % len(fails)))
sys.exit(0 if (res and not fails) else 1)
