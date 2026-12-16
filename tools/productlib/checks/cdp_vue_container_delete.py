# -*- coding: utf-8 -*-
"""CDP 实跑：柜页「删除柜」（2026-12-16 老板：误建 / 重复建的柜删不掉）。

真浏览器走一遍 UI 链路：
  1 列表每行有「删除」按钮（未分柜那行没有）
  2 点删除 → 确认弹窗写明「永久删除柜 XXX」+ 将删的照片/清单张数
  3 点取消 → 柜还在（不误删）
  4 点永久删除（带 2 张照片的柜）→ 走后端后台任务 → 行消失、接口里也没了
  5 全程无 JS 异常

⚠️ 隔离实例 8811 / CDP 9371，不碰 8765。
跑法：python tools/productlib/checks/cdp_vue_container_delete.py
"""
import asyncio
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
PORT = int(os.environ.get('PL_PORT', '8811'))
CDP_PORT = int(os.environ.get('PL_CDP', '9371'))
HOME = os.path.join(tempfile.gettempdir(), 'pl_cdp_ctdel_edge')
DBHOME = os.path.join(tempfile.gettempdir(), 'pl_cdp_ctdel_db')
BASE = 'http://127.0.0.1:%d' % PORT
URL = BASE + '/app/containers'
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
        return e.code, {'raw': e.read().decode('utf8', 'replace')[:200]}


def post_file(path, fields, files, timeout=600):
    b = '----plctdel' + str(int(time.time()))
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
        with urllib.request.urlopen(BASE + '/api/ping', timeout=2) as r:
            json.loads(r.read()); break
    except Exception:  # noqa: BLE001
        time.sleep(0.5)
else:
    print('[FAIL] 隔离实例没起来')
    sys.exit(1)

# ── 造数据：DELME（带 2 张照片，要删）/ KEEPME（空柜，点取消保留）──
from PIL import Image  # noqa: E402

tmpd = os.path.join(tempfile.gettempdir(), 'pl_vue_ctdel')
shutil.rmtree(tmpd, ignore_errors=True)
os.makedirs(tmpd)

_, c1 = _req('POST', '/api/containers', {'container_no': 'DELME'})
_, c2 = _req('POST', '/api/containers', {'container_no': 'KEEPME'})
cid_del = (c1 or {}).get('id')
chk('0 建柜 DELME / KEEPME', bool(cid_del and (c2 or {}).get('id')))
files = []
for i in range(2):
    p = os.path.join(tmpd, 'p%d.jpg' % i)
    Image.new('RGB', (800, 600), (80 + i * 30, 140, 170)).save(p)
    files.append(('files', p, os.path.basename(p)))
code, r = post_file('/api/photos/upload', {'container_id': cid_del}, files)
chk('0b DELME 上传 2 张', code == 200 and (r or {}).get('added') == 2, code)

edge = subprocess.Popen(
    [EDGE, '--headless=new', '--disable-gpu', '--no-sandbox', '--no-proxy-server',
     '--remote-debugging-port=%d' % CDP_PORT, '--user-data-dir=' + HOME,
     '--window-size=1500,1200', URL],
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

        await cmd('Runtime.enable')
        await cmd('Page.enable')
        await cmd('Page.navigate', {'url': URL})
        await asyncio.sleep(7.5)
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

        async def click_row_btn(kw, label):
            return await js("""(()=>{const rs=[...document.querySelectorAll(
                '.ct-page .el-table__body-wrapper tr')];
                for(const r of rs){ if(!r.innerText.includes(%s)) continue;
                    const b=[...r.querySelectorAll('button')]
                      .find(x=>(x.innerText||'').trim()===%s);
                    if(b){b.click(); return true;}}
                return false;})()""" % (json.dumps(kw), json.dumps(label)))

        # 1 每行都有「删除」按钮
        chk('1 两行都渲染出来了',
            await js("document.querySelectorAll('.ct-page .el-table__body-wrapper tbody tr').length") == 2,
            await js("document.querySelectorAll('.ct-page .el-table__body-wrapper tbody tr').length"))
        chk('1b 每行有「删除」按钮',
            await js("""(()=>{const rs=[...document.querySelectorAll('.ct-page .el-table__body-wrapper tbody tr')];
               return rs.filter(r=>[...r.querySelectorAll('button')].some(b=>(b.innerText||'').trim()==='删除')).length;})()""") == 2)

        # 2 点 KEEPME 的删除 → 弹窗 → 取消
        ok = await click_row_btn('KEEPME', '删除')
        chk('2 点删除弹出确认框', ok is True, repr(ok))
        await asyncio.sleep(0.8)
        box = await js("(()=>{const b=document.querySelector('.el-message-box'); return b?b.innerText:'';})()")
        chk('2b 弹窗写明柜号与不可恢复', ('永久删除柜' in str(box)) and ('KEEPME' in str(box))
            and ('不可恢复' in str(box)), str(box)[:120])
        chk('2c 弹窗说明将删的内容', ('照片' in str(box)) and ('清单' in str(box))
            and ('报告' in str(box)), str(box)[:160])
        await js("""(()=>{const b=document.querySelector('.el-message-box__btns');
            const x=[...b.querySelectorAll('button')].find(e=>(e.innerText||'').trim()==='取消');
            if(x) x.click();})()""")
        await asyncio.sleep(1.2)
        _, cts = _req('GET', '/api/containers')
        nos = [x['container_no'] for x in (cts.get('items') or [])]
        chk('3 点取消 → KEEPME 还在', 'KEEPME' in nos, nos)

        # 4 点 DELME 的删除 → 永久删除 → 后台任务 → 行消失
        ok = await click_row_btn('DELME', '删除')
        chk('4 点 DELME 删除弹窗', ok is True)
        await asyncio.sleep(0.8)
        box2 = await js("(()=>{const b=document.querySelector('.el-message-box'); return b?b.innerText:'';})()")
        chk('4b 弹窗写照片 2 张', '照片 2 张' in str(box2), str(box2)[:160])
        await js("""(()=>{const b=document.querySelector('.el-message-box__btns');
            const x=[...b.querySelectorAll('button')].find(e=>(e.innerText||'').trim()==='永久删除');
            if(x) x.click();})()""")
        gone = False
        t0 = time.time()
        while time.time() - t0 < 25:
            await asyncio.sleep(1.2)
            await drain()
            rows = await js("document.querySelectorAll('.ct-page .el-table__body-wrapper tbody tr').length")
            if rows == 1:
                gone = True
                break
        chk('4c 删完列表只剩 1 行（DELME 消失）', gone, rows)
        _, cts = _req('GET', '/api/containers')
        nos = [x['container_no'] for x in (cts.get('items') or [])]
        chk('4d 接口里 DELME 也没了', 'DELME' not in nos and 'KEEPME' in nos, nos)
        chk('4e 没有 JS 异常', not excs, len(excs))

    return not fails


try:
    ok = asyncio.run(main())
finally:
    edge.terminate()
    try:
        edge.wait(timeout=10)
    except Exception:  # noqa: BLE001
        edge.kill()
    srv.terminate()
    try:
        srv.wait(timeout=10)
    except Exception:  # noqa: BLE001
        srv.kill()

print()
if fails:
    print('[FAIL] %d 项未过：%s' % (len(fails), fails))
    sys.exit(1)
print('PASS')
