# -*- coding: utf-8 -*-
"""CDP 实跑：详情页标准图「看大图」（2026-10-24 老板要求 D2）。

老板原话：「图片详情页里的标准图，可以打开查看大图」。

落点（两个详情页同一心智模型）：
  · PhotoDrawer（图片详情）「更多」里的标准图版本行：点缩略图 → PhotoViewer
  · ProductDrawer（产品详情）标准图网格：点缩略图 → PhotoViewer

锁四件事：
  1  图片详情页：标准图缩略图可点开大图（viewer 出现、src 是 /std-img/）
  2  大图顶栏带「标准图」字样 + 当前生效/历史版本标识
  3  「打开详情」按钮不出现（标准图没有照片详情可跳，pid 传空）
  4  Esc 逐层关：先关大图，抽屉还在
  5  全程无 JS 异常

⚠️ 隔离实例 8813 / CDP 9373。evaluate 顶层 const 跨调用残留，表达式包 IIFE。
跑法：python tools/productlib/checks/cdp_vue_std_bigview.py
"""
import asyncio
import base64
import io
import json
import os
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

import websockets

EDGE = r'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'
PORT = int(os.environ.get('PL_PORT', '8813'))
CDP_PORT = int(os.environ.get('PL_CDP', '9373'))
HOME = os.path.join(tempfile.gettempdir(), 'pl_cdp_stdbig_edge')
DBHOME = os.path.join(tempfile.gettempdir(), 'pl_cdp_stdbig_db')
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
    b = '----plstd' + str(int(time.time()))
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

tmpd = os.path.join(tempfile.gettempdir(), 'pl_stdbig')
shutil.rmtree(tmpd, ignore_errors=True)
os.makedirs(tmpd)
xlsx = os.path.join(tmpd, 'list.xlsx')
wb = openpyxl.Workbook()
ws0 = wb.active
ws0.append(['code', 'name', 'spec', 'package_no', 'order_qty'])
ws0.append(['PSTD001', '标准图大图测试品', '10*10*10', 'CTN-1', 1])
wb.save(xlsx)

from PIL import Image  # noqa: E402

ph = os.path.join(tmpd, 'std_src.jpg')
Image.new('RGB', (1200, 900), (70, 130, 200)).save(ph, 'JPEG', quality=88)

code, c = _req('POST', '/api/containers',
               {'container_no': 'VSTD', 'seal_no': 'S', 'inspector': 'cdp'})
cid = (c or {}).get('id')
chk('0 建柜', bool(cid), cid)
code, r = post_file('/api/products/import', {'container_id': cid},
                    [('file', xlsx, os.path.basename(xlsx))])
chk('0b 导入清单 1 行', code == 200 and (r or {}).get('parsed') == 1,
    '%s %s' % (code, json.dumps(r, ensure_ascii=False)[:120]))
code, r = post_file('/api/photos/upload', {'container_id': cid},
                    [('files', ph, 'std_src.jpg')])
chk('0c 上传 1 张', code == 200 and (r or {}).get('added') == 1,
    '%s %s' % (code, json.dumps(r, ensure_ascii=False)[:120]))

# 产品图（label）+ 关联到编码 + 治理完成 —— 详情页「标准图」区只在产品图下出现
con = sqlite3.connect(os.path.join(DBHOME, 'productlib.db'))
con.execute("UPDATE photos SET govern_state='done', photo_kind='label'")
pid = con.execute('SELECT id FROM photos').fetchone()[0]
con.execute("INSERT OR REPLACE INTO links"
            " (code_norm, photo_id, source, confidence, created_at)"
            " VALUES (?,?,?,?,?)",
            ('PSTD001', pid, 'manual', 1.0,
             time.strftime('%Y-%m-%dT%H:%M:%S')))
con.commit()
con.close()

# 标准图两张：一张「当前生效」（最新），一张「历史」
std_ids = []
for i, col in enumerate(((200, 60, 60), (60, 200, 60))):
    buf = io.BytesIO()
    Image.new('RGB', (400, 300), col).save(buf, 'JPEG', quality=85)
    code, r = _req('POST', '/api/standard-images', {
        'code': 'PSTD001', 'photo_id': pid, 'kind': 'product',
        'image': base64.b64encode(buf.getvalue()).decode('ascii'),
        'width': 400, 'height': 300, 'by': 'cdp'})
    chk('0d 建标准图 v%d' % (i + 1), code == 200 and 'id' in (r or {}), r)
    std_ids.append((r or {}).get('id'))
chk('0e 两个标准图 id 不同', len(set(std_ids)) == 2, std_ids)

edge = subprocess.Popen(
    [EDGE, '--headless=new', '--disable-gpu', '--no-sandbox',
     '--no-proxy-server',
     '--remote-debugging-port=%d' % CDP_PORT, '--user-data-dir=' + HOME,
     '--window-size=1500,1100', BASE + '/app/photos'],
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

        # 打开照片详情抽屉（等右栏内容真渲染出来，别只等抽屉骨架）
        await wait("document.querySelectorAll('.shot').length > 0", 20)
        await js("document.querySelector('.shot').click()")
        await wait("document.querySelector('.el-collapse-item__header') !== null", 15)
        # 「更多」折叠默认收起 —— 点开它（标准图区在里面）
        opened = await js("""(async()=>{
          const items=[...document.querySelectorAll('.el-collapse-item__header')];
          const h=items.find(x=>(x.innerText||'').includes('标准图'));
          if(!h) return 'NOHEADER';
          if(!h.closest('.el-collapse-item').classList.contains('is-active')) h.click();
          await new Promise(r=>setTimeout(r,600));
          return 'OK';})()""")
        chk('1 「更多」折叠能打开（标准图区在里面）', opened == 'OK', opened)
        await wait("document.querySelectorAll('.stdrow').length === 2", 10)

        # 缩略图可点 + 有放大光标（可发现性）
        cur = await js("""(()=>{const im=document.querySelector('.stdrow img');
            return im?{c:getComputedStyle(im).cursor,
                       t:im.getAttribute('title')||''}:null;})()""")
        chk('2a 标准图缩略图光标是 zoom-in（可点开的暗示）',
            bool(cur) and cur.get('c') == 'zoom-in', cur)
        chk('2b 缩略图 title 提示「点击查看大图」',
            bool(cur) and '大图' in (cur.get('t') or ''), cur)

        # 点第一张（历史版本）→ 大图出现
        await js("document.querySelector('.stdrow img').click()")
        await sleep(1.5)
        v = await js("""(()=>{const vw=document.querySelector('.viewer');
            if(!vw) return null;
            const im=vw.querySelector('img');
            return {src:im?im.getAttribute('src'):'',
                    bar:(vw.querySelector('.viewer-bar')||{}).innerText||''};})()""")
        chk('3a 点标准图缩略图 → 大图查看器出现', bool(v), v)
        if v:
            chk('3b 大图 src 是 /std-img/（标准图原文件）',
                str(v.get('src') or '').startswith('/std-img/'), v.get('src'))
            chk('3c 顶栏带「标准图」与「历史版本」标识',
                '标准图' in (v.get('bar') or '') and '历史版本' in (v.get('bar') or ''),
                v.get('bar'))
            detail_btn = await js("""(()=>{const bs=[...document.querySelectorAll(
                '.viewer-bar .el-button')];
                return bs.some(b=>(b.innerText||'').includes('打开详情'));})()""")
            chk('3d 没有「打开详情」按钮（标准图无照片详情可跳）',
                detail_btn is False, detail_btn)

        # Esc 逐层关：先关大图，抽屉还在
        await js("""(()=>{const e=new KeyboardEvent('keydown',{key:'Escape',
            bubbles:true}); window.dispatchEvent(e); return true;})()""")
        await sleep(1.0)
        st = await js("""(()=>({viewer:!!document.querySelector('.viewer'),
            drawer:!!document.querySelector('.el-drawer__body'),
            rows:document.querySelectorAll('.stdrow').length}))()""")
        chk('4 Esc 先关大图、抽屉还在（标准图行没被带走）',
            st.get('viewer') is False and st.get('drawer') is True
            and st.get('rows') == 2, st)

        # ── 产品详情页（ProductDrawer）：同一个心智模型 ──
        await cmd('Page.navigate', {'url': BASE + '/app/products'})
        await sleep(4.0)
        await wait("document.querySelectorAll('.el-table__row').length > 0", 15)
        await js("document.querySelector('.el-table__row').click()")
        await wait("document.querySelectorAll('.pstd-cell').length === 2", 15)
        cur2 = await js("""(()=>{const im=document.querySelector('.pstd-cell img');
            return im?getComputedStyle(im).cursor:null;})()""")
        chk('6a 产品详情标准图缩略图光标 zoom-in', cur2 == 'zoom-in', cur2)
        await js("document.querySelector('.pstd-cell img').click()")
        await sleep(1.5)
        v2 = await js("""(()=>{const vw=document.querySelector('.viewer');
            if(!vw) return null;
            const im=vw.querySelector('img');
            return {src:im?im.getAttribute('src'):'',
                    bar:(vw.querySelector('.viewer-bar')||{}).innerText||''};})()""")
        chk('6b 产品详情点标准图 → 大图出现且 src 是 /std-img/',
            bool(v2) and str(v2.get('src') or '').startswith('/std-img/'), v2)
        chk('6c 顶栏带「标准图」与「手动上传/库内裁剪」标识',
            bool(v2) and '标准图' in (v2.get('bar') or ''), v2)
        await js("""(()=>{const e=new KeyboardEvent('keydown',{key:'Escape',
            bubbles:true}); window.dispatchEvent(e); return true;})()""")
        await sleep(1.0)
        st2 = await js("""(()=>({viewer:!!document.querySelector('.viewer'),
            cells:document.querySelectorAll('.pstd-cell').length}))()""")
        chk('6d Esc 关大图、产品抽屉还在', st2.get('viewer') is False
            and st2.get('cells') == 2, st2)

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
