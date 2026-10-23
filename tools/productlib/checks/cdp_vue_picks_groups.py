# -*- coding: utf-8 -*-
"""CDP 实跑：④选图「当前柜 / 标准图 / 历史柜」分档（2026-10-24 老板要求）。

老板原话：「④选图时，将每个码命中的照片，按当前柜，标准图，历史柜区分开」。

覆盖点：
  · 每个码命中的照片渲染出三档分组标签（当前柜 / 标准图 / 历史柜）
  · 每档张数与后端 report_lookup 的 grp 派生同源（fixture 精确控数）
  · 档位顺序：当前柜 → 标准图 → 历史柜
  · 头部概览一行（本柜 N / 标准图 N / 历史柜 N）
  · 分档不破坏原有交互：点图仍是采用/取消
  · 全程无 JS 异常

fixture（一个编码 PGRP001，5 张照片跨两个柜）：
  CTN-A（当前柜）  cur1 / cur2            普通      → 当前柜 2 张
  CTN-A（当前柜）  cur_std                做了标准图 → 当前柜 3 张（当前柜优先）
  CTN-B（历史柜）  his1                   普通      → 历史柜 1 张
  CTN-B（历史柜）  std1                   做了标准图 → 标准图 1 张

⚠️ 隔离实例 8812 / CDP 9372。evaluate 顶层 const 跨调用残留，表达式包 IIFE。
跑法：python tools/productlib/checks/cdp_vue_picks_groups.py
"""
import asyncio
import base64
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

import websockets

EDGE = r'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'
PORT = int(os.environ.get('PL_PORT', '8812'))
CDP_PORT = int(os.environ.get('PL_CDP', '9372'))
HOME = os.path.join(tempfile.gettempdir(), 'pl_cdp_picksgrp_edge')
DBHOME = os.path.join(tempfile.gettempdir(), 'pl_cdp_picksgrp_db')
BASE = 'http://127.0.0.1:%d' % PORT
PY = os.environ.get('PL_PY') or sys.executable
REPO = os.path.dirname(os.path.dirname(os.path.dirname(
    os.path.dirname(os.path.abspath(__file__)))))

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
    req = urllib.request.Request(BASE + path, data=data, method=method,
                                 headers={'Content-Type': 'application/json'})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read().decode('utf-8'))
    except urllib.error.HTTPError as e:
        return e.code, {'raw': e.read().decode('utf8', 'replace')[:300]}


def post_file(path, fields, files, timeout=600):
    b = '----plgrp' + str(int(time.time()))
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
    req = urllib.request.Request(BASE + path, data=buf,
                                 headers={'Content-Type':
                                          'multipart/form-data; boundary=%s' % b})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read().decode('utf-8'))
    except urllib.error.HTTPError as e:
        return e.code, {'raw': e.read().decode('utf8', 'replace')[:300]}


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
        with urllib.request.urlopen(BASE + '/api/ping', timeout=2) as r:
            json.loads(r.read()); break
    except Exception:  # noqa: BLE001
        time.sleep(0.5)
else:
    print('[FAIL] 隔离实例没起来')
    sys.exit(1)

# ── 清单（真 Excel，一个编码）──
import openpyxl  # noqa: E402

tmpd = os.path.join(tempfile.gettempdir(), 'pl_picksgrp')
shutil.rmtree(tmpd, ignore_errors=True)
os.makedirs(tmpd)
xlsx = os.path.join(tmpd, 'list.xlsx')
wb = openpyxl.Workbook()
ws0 = wb.active
ws0.append(['code', 'name', 'spec', 'package_no', 'order_qty'])
ws0.append(['PGRP001', '分档测试品', '10*10*10', 'CTN-1', 1])
wb.save(xlsx)

# ── 照片（真 jpg）──
from PIL import Image  # noqa: E402


def jpg(name, seed):
    p = os.path.join(tmpd, name)
    Image.new('RGB', (1200, 900), (seed, 120, 190)).save(p, 'JPEG', quality=88)
    return p


# 当前柜 CTN-A：cur1 / cur2 / cur_std（cur_std 另外做标准图）
code, c = _req('POST', '/api/containers',
               {'container_no': 'VPGA', 'seal_no': 'S', 'inspector': 'cdp'})
cidA = (c or {}).get('id')
chk('0 建当前柜 CTN-A', bool(cidA), cidA)
code, r = post_file('/api/products/import', {'container_id': cidA},
                    [('file', xlsx, os.path.basename(xlsx))])
chk('0b 导入清单 1 行', code == 200 and (r or {}).get('parsed') == 1,
    '%s %s' % (code, json.dumps(r, ensure_ascii=False)[:120]))
filesA = [('files', jpg('cur1.jpg', 30), 'cur1.jpg'),
          ('files', jpg('cur2.jpg', 60), 'cur2.jpg'),
          ('files', jpg('cur_std.jpg', 90), 'cur_std.jpg')]
code, r = post_file('/api/photos/upload', {'container_id': cidA}, filesA)
chk('0c 当前柜上传 3 张', code == 200 and (r or {}).get('added') == 3,
    '%s %s' % (code, json.dumps(r, ensure_ascii=False)[:120]))

# 历史柜 CTN-B：his1 / std1（std1 另外做标准图）
code, c = _req('POST', '/api/containers',
               {'container_no': 'VPGB', 'seal_no': 'S', 'inspector': 'cdp'})
cidB = (c or {}).get('id')
chk('0d 建历史柜 CTN-B', bool(cidB), cidB)
filesB = [('files', jpg('his1.jpg', 120), 'his1.jpg'),
          ('files', jpg('std1.jpg', 150), 'std1.jpg')]
code, r = post_file('/api/photos/upload', {'container_id': cidB}, filesB)
chk('0e 历史柜上传 2 张', code == 200 and (r or {}).get('added') == 2,
    '%s %s' % (code, json.dumps(r, ensure_ascii=False)[:120]))

# ── 全部关联到同一编码 + 治理完成（与 wizard34 fixture 同口径）──
import sqlite3  # noqa: E402

con = sqlite3.connect(os.path.join(DBHOME, 'productlib.db'))
con.execute("UPDATE photos SET govern_state='done'")
rows = con.execute('SELECT id, file FROM photos ORDER BY file').fetchall()
by_name = {os.path.basename(f): i for i, f in rows}
assert len(rows) == 5, rows
for nm in ('cur1.jpg', 'cur2.jpg', 'cur_std.jpg', 'his1.jpg', 'std1.jpg'):
    con.execute("INSERT OR REPLACE INTO links"
                " (code_norm, photo_id, source, confidence, created_at)"
                " VALUES (?,?,?,?,?)",
                ('PGRP001', by_name[nm], 'manual', 1.0,
                 time.strftime('%Y-%m-%dT%H:%M:%S')))
con.commit()
con.close()

# 标准图：his1 不做（→历史柜），std1 做（→标准图）；cur_std 也做但应仍归当前柜
for nm in ('cur_std.jpg', 'std1.jpg'):
    buf = io.BytesIO()
    Image.new('RGB', (400, 300), (200, 60, 60)).save(buf, 'JPEG', quality=85)
    code, r = _req('POST', '/api/standard-images', {
        'code': 'PGRP001', 'photo_id': by_name[nm], 'kind': 'product',
        'image': base64.b64encode(buf.getvalue()).decode('ascii'),
        'width': 400, 'height': 300, 'by': 'cdp'})
    chk('0f %s 建标准图' % nm, code == 200 and (r or {}).get('ok', True), r)

# ── 后端口径预演：report_lookup 的 grp 派生（UI 断言的对照真值）──
lk = _req('POST', '/api/report/lookup', {'codes': ['PGRP001'],
                                         'container_id': cidA})[1] or {}
photos = ((lk.get('items') or [{}])[0] or {}).get('photos') or []
grp_n = {}
for p in photos:
    grp_n[p['grp']] = grp_n.get(p['grp'], 0) + 1
chk('1 后端分档：当前柜 3 / 标准图 1 / 历史柜 1',
    grp_n == {'cur': 3, 'std': 1, 'his': 1}, grp_n)

edge = subprocess.Popen(
    [EDGE, '--headless=new', '--disable-gpu', '--no-sandbox',
     '--no-proxy-server',
     '--remote-debugging-port=%d' % CDP_PORT, '--user-data-dir=' + HOME,
     '--window-size=1500,1100', BASE + '/app/containers/%s/picks' % cidA],
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


async def main():
    if not http_json('/json/version', port=CDP_PORT, retries=40, timeout=3):
        print('[FAIL] 调试端口未就绪'); return False
    page = next((t for t in (http_json('/json/list', port=CDP_PORT) or [])
                 if t.get('type') == 'page'
                 and '/app/' in (t.get('url') or '')), None)
    if not page:
        print('[FAIL] 找不到 /app/ 的 page'); return False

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
                    m = json.loads(await asyncio.wait_for(ws.recv(), 0.3))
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

        async def wait(expr, t=20.0):
            v = None
            for _ in range(int(t / 0.4)):
                v = await js(expr)
                if v:
                    return v
                await asyncio.sleep(0.4)
                await drain()
            return v

        await cmd('Runtime.enable')
        await cmd('Page.enable')
        await cmd('Emulation.setDeviceMetricsOverride',
                  {'width': 1500, 'height': 1100, 'deviceScaleFactor': 1, 'mobile': False})

        # 等检索自动跑完（进④自动 lookup，无需点按钮）
        n = await wait("document.querySelectorAll('.wpane-pre .wcai-item').length", 20)
        chk('2 ④预检 pane 渲染出编码项', bool(n), n)
        await wait("document.querySelectorAll('.wpane-pre .wcai-grp-tag').length >= 3", 15)

        # ── 三档分组标签 ──
        tags = await js("""(()=>{const out=[];
            document.querySelectorAll('.wpane-pre .wcai-item').forEach(it=>{
              it.querySelectorAll('.wcai-grp').forEach(g=>{
                const t=g.querySelector('.wcai-grp-tag');
                out.push({txt:(t?t.innerText:'').replace(/\\s+/g,' ').trim(),
                          shots:g.querySelectorAll('.wcai-shot').length});});});
            return JSON.stringify(out);})()""")
        tl = json.loads(tags) if str(tags).startswith('[') else []
        by_label = {x['txt'].split(' · ')[0]: x for x in tl}
        chk('3a 三档标签齐全（当前柜/标准图/历史柜）',
            set(by_label) == {'当前柜', '标准图', '历史柜'}, tl)
        chk('3b 当前柜 3 张（含 cur_std：当前柜优先于标准图）',
            by_label.get('当前柜', {}).get('shots') == 3, tl)
        chk('3c 标准图 1 张（历史柜做过标准图的那张）',
            by_label.get('标准图', {}).get('shots') == 1, tl)
        chk('3d 历史柜 1 张', by_label.get('历史柜', {}).get('shots') == 1, tl)
        chk('3e 档位顺序 = 当前柜 → 标准图 → 历史柜',
            [x['txt'].split(' · ')[0] for x in tl] == ['当前柜', '标准图', '历史柜'], tl)

        # ── 头部概览 ──
        head = await js("""(()=>{const it=document.querySelector(
            '.wpane-pre .wcai-item .wcai-head');
            return it?(it.innerText||'').replace(/\\s+/g,' ').trim():'';})()""")
        chk('4 头部概览含「5 张可用（本柜 3 / 标准图 1 / 历史柜 1）」',
            '本柜 3' in head and '标准图 1' in head and '历史柜 1' in head, head)

        # ── 分档不破坏采用交互：点第一张 → pick ──
        await js("document.querySelector('.wpane-pre .wcai-shot').click()")
        await sleep(1.2)
        picked = await js("""(()=>{const it=document.querySelector(
            '.wpane-pre .wcai-item');
            return it?it.querySelectorAll('.wcai-shot.pick').length:-1;})()""")
        chk('5 点图仍能采用（分档没破坏原交互）', picked == 1, picked)
        # 再点一次取消，恢复干净状态
        await js("document.querySelector('.wpane-pre .wcai-shot.pick').click()")
        await sleep(1.0)

        # ── 看大图角标还在（⤢）──
        zoom = await js("document.querySelectorAll('.wpane-pre .wcai-zoom').length")
        chk('6 看大图角标仍在（每张一个）', zoom == 5, zoom)

        chk('7 全程无 JS 运行时异常', not excs, excs[:3])
    return True


if __name__ == '__main__':
    try:
        asyncio.get_event_loop().run_until_complete(main())
    finally:
        try:
            edge.terminate()
        except Exception:
            pass
        try:
            srv.terminate()
        except Exception:
            pass
    print('\n失败 %d 项：%s' % (len(fails), fails) if fails else '\n全部通过')
    sys.exit(1 if fails else 0)
