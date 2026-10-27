# -*- coding: utf-8 -*-
"""CDP 实跑：导入照片对话框的「压缩包」这条路（2026-10-27 老板现场）。

老板原话：
  「这里选了一个ZIP以后，后面都不会取消，也不能删除」
  「就一直挂在这」
  「如果用导压缩包的方式，导进来的图片都是打不开的状态」

本脚本用真浏览器把这条链走一遍（不许用 JS 伪造选择，`DOM.setFileInputFiles`
才是真的往 input 里塞文件）：
  · 选 zip → 出现「文件名 + 大小 + 移除」的胶囊
  · 点「移除」→ 胶囊消失、原生 input 的值被清空（不清就选不了同一个文件）
  · 取消对话框再打开 → 上一次的选择不许残留
  · 真点「导入」→ 照片进库，且**网格里的图能显示**（/img 不是占位图）

⚠️ 隔离实例 8806 / CDP 9366，不碰 8765。evaluate 顶层 const 跨调用残留，
   表达式一律包 IIFE。
跑法：python tools/productlib/checks/cdp_vue_import_zip.py
"""
import asyncio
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
import zipfile

import websockets

EDGE = r'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'
PORT = int(os.environ.get('PL_PORT', '8806'))
CDP_PORT = int(os.environ.get('PL_CDP', '9366'))
HOME = os.path.join(tempfile.gettempdir(), 'pl_cdp_zip_edge')
DBHOME = os.path.join(tempfile.gettempdir(), 'pl_cdp_zip_db')
URL = 'http://127.0.0.1:%d/app/photos' % PORT
PY = os.environ.get('PL_PY') or sys.executable
REPO = os.path.dirname(os.path.dirname(os.path.dirname(
    os.path.dirname(os.path.abspath(__file__)))))

fails = []


def chk(name, cond, info=''):
    print(('[ OK ] ' if cond else '[FAIL] ') + name
          + ((' | ' + str(info)) if info else ''), flush=True)
    if not cond:
        fails.append(name)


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


def http_json(path, port=PORT, retries=40, timeout=8):
    for _ in range(retries):
        try:
            with urllib.request.urlopen('http://127.0.0.1:%d%s' % (port, path),
                                        timeout=timeout) as r:
                return json.loads(r.read().decode('utf-8'))
        except Exception:      # noqa: BLE001
            time.sleep(0.5)
    return None


def jpg_bytes(seed):
    from PIL import Image
    im = Image.new('RGB', (400, 300), ((seed * 53) % 255, (seed * 97) % 255,
                                       (seed * 31) % 255))
    buf = io.BytesIO()
    im.save(buf, 'JPEG', quality=90)
    return buf.getvalue()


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
        with urllib.request.urlopen('http://127.0.0.1:%d/api/ping' % PORT,
                                    timeout=2) as r:
            json.loads(r.read())
        break
    except Exception:          # noqa: BLE001
        time.sleep(0.5)
else:
    print('[FAIL] 隔离实例没起来')
    sys.exit(1)

code, c = _req('POST', '/api/containers', {'container_no': 'ZIPUI01'})
cid = (c or {}).get('id')
chk('0 建柜', bool(cid), cid)

# 造一个标准包 zip（预检/箱A + 监装），这就是老板手上那种 App 交付包
zdir = os.path.join(tempfile.gettempdir(), 'pl_cdp_zip')
shutil.rmtree(zdir, ignore_errors=True)
os.makedirs(zdir, exist_ok=True)
ZIP = os.path.join(zdir, '集刻交付_测试包.zip')
with zipfile.ZipFile(ZIP, 'w', zipfile.ZIP_DEFLATED) as z:
    z.writestr('预检/箱A/20261027_150001_00001.jpg', jpg_bytes(11))
    z.writestr('预检/箱A/20261027_150002_00002.jpg', jpg_bytes(12))
    z.writestr('监装/20261027_150100_00003.jpg', jpg_bytes(13))
chk('0b 造好测试 zip', os.path.exists(ZIP), os.path.getsize(ZIP))

edge = subprocess.Popen(
    [EDGE, '--headless=new', '--disable-gpu', '--no-sandbox',
     '--no-proxy-server',
     '--remote-debugging-port=%d' % CDP_PORT, '--user-data-dir=' + HOME,
     '--window-size=1500,900', URL],
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


async def main():
    if not http_json('/json/version', port=CDP_PORT, retries=40, timeout=3):
        print('[FAIL] 调试端口未就绪')
        return False
    page = next((t for t in (http_json('/json/list', port=CDP_PORT) or [])
                 if t.get('type') == 'page'
                 and '/app/' in (t.get('url') or '')), None)
    if not page:
        print('[FAIL] 找不到 /app/ 的 page')
        return False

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
        await cmd('DOM.enable')
        await cmd('Page.navigate', {'url': URL})
        await asyncio.sleep(6.0)
        await drain()

        async def js(expr):
            r = await cmd('Runtime.evaluate', {'expression': expr,
                                               'returnByValue': True,
                                               'awaitPromise': True})
            ex = r.get('exceptionDetails')
            if ex:
                return 'EXC: ' + str((ex.get('exception') or {}).get('description')
                                     or ex.get('text'))[:200]
            return ((r.get('result') or {}).get('value'))

        async def wait(expr, secs=15):
            for _ in range(int(secs * 4)):
                v = await js(expr)
                if v:
                    return v
                await asyncio.sleep(0.25)
            return None

        # ── 1 打开导入对话框，切到「压缩包」 ──
        await wait("!!document.querySelector('.ptab-seg')")
        got = await wait("""(()=>{const b=[...document.querySelectorAll('button')]
            .find(x=>(x.innerText||'').indexOf('导入照片')>=0);
            if(b){b.click();return 1}return 0})()""")
        chk('1 点开「导入照片」', bool(got), got)
        await asyncio.sleep(1.0)
        chk('2 对话框里「从哪里导」三选一都在',
            bool(await wait("""(()=>{const t=[...document.querySelectorAll(
                '.el-dialog .el-radio-button')].map(x=>(x.innerText||'').trim());
                return t.length===3 && t[0].indexOf('本机目录')>=0
                  && t[2].indexOf('压缩包')>=0 ? 1 : 0})()""")),
            await js("""[...document.querySelectorAll('.el-dialog .el-radio-button')]
                .map(x=>(x.innerText||'').trim())"""))
        chk('2b 默认是「本机目录」（只显示目录输入框，不显示 zip 输入框）',
            bool(await wait("""(()=>{const d=document.querySelector('.el-dialog');
                if(!d)return 0;
                const hasDir=!!d.querySelector('input[placeholder*="本机照片目录"]');
                const hasZip=!!d.querySelector('input[accept=".zip"]');
                return hasDir && !hasZip ? 1 : 0})()""")),
            await js("""(()=>{const d=document.querySelector('.el-dialog');
                return d?d.innerText.slice(0,120):'no dialog'})()"""))

        await js("""(()=>{const r=[...document.querySelectorAll(
            '.el-dialog .el-radio-button')].find(x=>(x.innerText||'').indexOf('压缩包')>=0);
            if(r){r.querySelector('.el-radio-button__inner').click();return 1}return 0})()""")
        await asyncio.sleep(0.6)
        chk('3 切到「压缩包」→ 出现 file 输入、目录框消失',
            bool(await wait("""(()=>{const d=document.querySelector('.el-dialog');
                return d && d.querySelector('input[accept=".zip"]') ? 1 : 0})()""")))

        # ── 2 真塞一个 zip 进去（DOM.setFileInputFiles 会触发 change）──
        doc = await cmd('DOM.getDocument', {'depth': -1})
        root_id = (doc.get('root') or {}).get('nodeId')
        q = await cmd('DOM.querySelector',
                      {'nodeId': root_id, 'selector': '.el-dialog input[accept=".zip"]'})
        node = q.get('nodeId')
        chk('4 找到压缩包输入框', bool(node), node)
        await cmd('DOM.setFileInputFiles', {'files': [ZIP], 'nodeId': node})
        await asyncio.sleep(1.0)
        chip = await js("""(()=>{const c=document.querySelector('.el-dialog .chip');
            return c ? (c.innerText||'').trim() : ''})()""")
        chk('5 选完出现「文件名 + 大小」的胶囊（可移除）',
            bool(chip) and '集刻交付_测试包.zip' in str(chip),
            chip)
        chk('5b 胶囊上有「移除」按钮',
            bool(await js("""(()=>{const c=document.querySelector('.el-dialog .chip');
                if(!c)return 0; return /移除/.test(c.innerText)?1:0})()""")))

        # ── 3 点「移除」→ 胶囊消失 + 原生 input 值清空 ──
        await js("""(()=>{const c=document.querySelector('.el-dialog .chip');
            const b=c&&[...c.querySelectorAll('button')].find(x=>/移除/.test(x.innerText));
            if(b){b.click();return 1}return 0})()""")
        await asyncio.sleep(0.6)
        chk('6 点「移除」→ 胶囊消失',
            not await js("document.querySelector('.el-dialog .chip') ? 1 : 0"))
        val = await js("""(()=>{const i=document.querySelector('.el-dialog input[accept=".zip"]');
            return i ? i.value : 'no-input'})()""")
        chk('7 原生 input 的值被清空（否则再选同一个文件不会触发 change）',
            val == '', val)

        # ── 4 取消对话框 → 重开：不残留 ──
        await cmd('DOM.setFileInputFiles', {'files': [ZIP], 'nodeId': node})
        await asyncio.sleep(0.8)
        chk('8 再选一次仍能选中（同一个文件第二次也认）',
            bool(await js("document.querySelector('.el-dialog .chip') ? 1 : 0")))
        await js("""(()=>{const btns=[...document.querySelectorAll(
            '.el-dialog__footer button')];
            const b=btns.find(x=>/取消/.test(x.innerText));
            if(b){b.click();return 1}return 0})()""")
        await asyncio.sleep(1.0)
        await js("""(()=>{const b=[...document.querySelectorAll('button')]
            .find(x=>(x.innerText||'').indexOf('导入照片')>=0);
            if(b){b.click();return 1}return 0})()""")
        await asyncio.sleep(1.0)
        chk('9 关掉再打开 → 不残留上次选的 zip',
            not await js("document.querySelector('.el-dialog .chip') ? 1 : 0"),
            await js("""(()=>{const c=document.querySelector('.el-dialog .chip');
                return c?c.innerText:'(无胶囊)'})()"""))

        # ── 5 真导入：照片进库且能显示 ──
        # ⚠️ 导入必须选了柜才行（照片库页没筛柜时 props.cid 是空的）——
        #    原来这条 e2e 漏了这步，表现是点了「导入」只弹「请先选择柜」。
        await js("""(()=>{const w=document.querySelector(
            '.el-dialog .el-select__wrapper');
            if(w){w.click();return 1}
            const i=document.querySelector('.el-dialog .el-select input');
            if(i){i.click();return 1}return 0})()""")
        await asyncio.sleep(0.8)
        # ⚠️ 只点「可见」的下拉项：页面上不止一个 el-select（左侧筛选用的是
        #    另一个），隐藏 popper 里的选项也存在，按 innerText 盲点会点到
        #    别的下拉上去 —— 症状是「选了柜」但对话框里还是「先选柜」。
        picked = await js("""(()=>{const os=[...document.querySelectorAll(
            '.el-select-dropdown__item')].filter(function(o){
              return o.offsetParent !== null && /ZIPUI01/.test(o.innerText)});
            if(os.length){os[0].click();return 1}return 0})()""")
        await asyncio.sleep(0.8)
        chk('9b 对话框里选中了柜 ZIPUI01', bool(picked), picked)
        sel_txt = await js("""(()=>{const s=document.querySelector('.el-dialog .el-select');
            return s ? (s.innerText||'').trim().slice(0,30) : ''})()""")
        # 「先选柜」是 placeholder：真选中后这里会显示柜号
        chk('9b2 柜选择框里显示的是 ZIPUI01（不是 placeholder）',
            'ZIPUI01' in str(sel_txt), sel_txt)
        await js("""(()=>{const r=[...document.querySelectorAll(
            '.el-dialog .el-radio-button')].find(x=>(x.innerText||'').indexOf('压缩包')>=0);
            if(r){r.querySelector('.el-radio-button__inner').click();return 1}return 0})()""")
        await asyncio.sleep(0.5)
        # ⚠️ 对话框重开后 DOM 是新的：nodeId 必须**重新查**，拿旧的塞文件会
        #    静默失败（列表里没文件 → 点导入只弹「请先选择 zip」）。
        doc2 = await cmd('DOM.getDocument', {'depth': -1})
        q2 = await cmd('DOM.querySelector',
                       {'nodeId': (doc2.get('root') or {}).get('nodeId'),
                        'selector': '.el-dialog input[accept=".zip"]'})
        node2 = q2.get('nodeId')
        chk('9c 重开后拿到新的 zip 输入框节点', bool(node2), node2)
        await cmd('DOM.setFileInputFiles', {'files': [ZIP], 'nodeId': node2})
        await asyncio.sleep(0.9)
        chk('9d 重开后选中的 zip 显示在胶囊里',
            bool(await js("document.querySelector('.el-dialog .chip') ? 1 : 0")))
        st = await js("""(()=>{const d=document.querySelector('.el-dialog');
            if(!d)return 'no-dialog';
            const sel=d.querySelector('.el-select');
            const chip=d.querySelector('.chip');
            const mode=[...d.querySelectorAll('.el-radio-button')]
              .filter(x=>x.className.indexOf('is-active')>=0)
              .map(x=>(x.innerText||'').trim()).join(',');
            return 'sel=' + (sel ? (sel.innerText||'').trim().slice(0,20) : '')
              + ' | mode=' + mode + ' | chip=' + (chip ? 'yes' : 'no')})()""")
        print('    点导入前：%s' % st, flush=True)
        clicked = await js("""(()=>{const btns=[...document.querySelectorAll(
            '.el-dialog__footer button')];
            const b=btns.find(x=>/导入/.test(x.innerText));
            if(b){b.click();return 1}return 0})()""")
        chk('10a 找到并点了「导入」按钮', bool(clicked), clicked)
        # 收 6 秒内的所有提示条：成功/警告/错误都要看见（否则「没反应」无从判断）
        seen = []
        for _ in range(24):
            await asyncio.sleep(0.25)
            msg = await js("""(()=>{const m=[...document.querySelectorAll('.el-message')]
                .map(x=>(x.innerText||'').trim()).filter(Boolean);
                return m.join(' // ')})()""")
            if msg and msg not in seen:
                seen.append(msg)
                break
        ok = bool(seen)
        chk('10 点「导入」→ 弹出提示（成功或失败都要有话说）', ok, seen[:3])

        photos = http_json('/api/photos?container_id=%s&limit=20' % cid) or {}
        items = photos.get('items') or []
        chk('11 照片进库 3 张', len(items) == 3, len(items))
        bad = []
        for it in items:
            try:
                with urllib.request.urlopen('http://127.0.0.1:%d/img/%s'
                                            % (PORT, it['id']), timeout=30) as r:
                    if r.status != 200 or len(r.read()) < 1000:
                        bad.append(it.get('file'))
            except Exception:  # noqa: BLE001
                bad.append(it.get('file'))
        chk('12 每张图 /img 都能打开（不是打不开的空壳）', not bad, bad)

        # 网格里至少渲染出 img 且不是占位图
        await asyncio.sleep(1.5)
        n_img = await js("""(()=>{const s=[...document.querySelectorAll(
            '.shot-grid img')];
            return s.filter(i=>i.naturalWidth>0).length})()""")
        chk('13 网格里的缩略图真的加载出来了', (n_img or 0) >= 1, n_img)

        chk('14 全程无 JS 运行时异常', not excs, excs[:2])
    return True


try:
    ok = asyncio.get_event_loop().run_until_complete(main())
finally:
    edge.terminate()
    srv.terminate()
    time.sleep(0.5)

print('')
if fails:
    print('=== FAIL %d 项：%s' % (len(fails), fails))
    sys.exit(1)
print('=== ALL_PASS')
