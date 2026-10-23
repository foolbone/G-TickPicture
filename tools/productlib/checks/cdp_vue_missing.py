# -*- coding: utf-8 -*-
"""CDP 实跑：照片源文件缺失 · 一键补拷（2026-10-22）

把现场那条链原样走一遍：
  ① 标准格式导入 3 张（进库 = 文件确实被复制进 data/origin）
  ② 手工删掉其中 2 张的库内文件（模拟「换机器 / 目录被挪走」）
  ③ 打开 /app/photos → 标题栏必须出现「⚠ 源文件缺失 2 张」
  ④ 点开对话框 → 缺失快照数字、按目录聚合、自动统计「能找回 2 张」
  ⑤ 一键补拷 → 确认 → 两张回到原目录结构、对话框给出结果
  ⑥ 复检：缺失归零、按钮消失

⚠️ 隔离实例 8805 / CDP 9365，绝不碰 8765 与老板的真实 data。
跑法：python tools/productlib/checks/cdp_vue_missing.py
"""
import asyncio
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
PORT = int(os.environ.get('PL_PORT', '8826'))
CDP_PORT = int(os.environ.get('PL_CDP', '9386'))
HOME = os.path.join(tempfile.gettempdir(), 'pl_cdp_miss_edge')
DBHOME = os.path.join(tempfile.gettempdir(), 'pl_cdp_miss_db')
SRCDIR = os.path.join(tempfile.gettempdir(), 'pl_cdp_miss_src')
# 一个真实存在、但里面一张图片都没有的目录 —— 用来验「统计没命中时按钮不能变灰」
EMPTYDIR = os.path.join(tempfile.gettempdir(), 'pl_cdp_miss_empty')
SHOT = os.environ.get('PL_SHOT') or ''
URL = 'http://127.0.0.1:%d/app/photos' % PORT
PY = os.environ.get('PL_PY') or sys.executable
REPO = os.path.dirname(os.path.dirname(os.path.dirname(
    os.path.dirname(os.path.abspath(__file__)))))
N = 3
GONE = 2                    # 删掉几张

fails = []


def chk(name, cond, info=''):
    print(('[ OK ] ' if cond else '[FAIL] ') + name
          + ((' | ' + str(info)) if info else ''), flush=True)
    if not cond:
        fails.append(name)


def _kill_port(port):
    """清场：残留实例占着端口 → 新服务起不来，测试直接「隔离实例没起来」。

    2026-10-24：wizard34 与 missing 都用 8805，串跑时上一个的 uvicorn 还没退，
    missing 就整场跳过（假红）。与其它 cdp_vue_* 统一成「先清再起」。
    """
    try:
        raw = subprocess.run(['netstat', '-ano'], stdout=subprocess.PIPE,
                             stderr=subprocess.DEVNULL, timeout=20).stdout or b''
    except Exception:  # noqa: BLE001
        return
    pids = set()
    for line in raw.decode('utf-8', 'replace').splitlines():
        parts = line.split()
        if len(parts) < 5 or 'LISTENING' not in line:
            continue
        if parts[1].endswith(':%d' % port):
            pids.add(parts[-1])
    for pid in pids:
        if pid.isdigit() and int(pid) != os.getpid():
            subprocess.run(['taskkill', '/F', '/PID', pid],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def http_json(path, port=PORT, retries=40, timeout=8):
    for _ in range(retries):
        try:
            with urllib.request.urlopen('http://127.0.0.1:%d%s' % (port, path),
                                        timeout=timeout) as r:
                return json.loads(r.read().decode('utf-8'))
        except Exception:  # noqa: BLE001
            time.sleep(0.5)
    return None


def _req(method, path, obj=None, timeout=180):
    data = json.dumps(obj).encode('utf8') if obj is not None else None
    req = urllib.request.Request('http://127.0.0.1:%d%s' % (PORT, path),
                                 data=data, method=method,
                                 headers={'Content-Type': 'application/json'})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read().decode('utf-8'))
    except urllib.error.HTTPError as e:
        return e.code, {'raw': e.read().decode('utf8', 'replace')[:300]}


# ══ 准备 ═══════════════════════════════════════════════════════════
for d in (HOME, DBHOME, SRCDIR, EMPTYDIR):
    shutil.rmtree(d, ignore_errors=True)
    os.makedirs(d, exist_ok=True)

# 源目录：标准采集格式 .../预检/{箱号}/xxx.jpg
from PIL import Image  # noqa: E402
import random

for i in range(N):
    carton = 'BOX-A' if i < 2 else 'BOX-B'
    d = os.path.join(SRCDIR, '预检', carton)
    os.makedirs(d, exist_ok=True)
    rnd = random.Random(100 + i)
    im = Image.new('RGB', (320, 240))
    im.putdata([(rnd.randrange(256), rnd.randrange(256), rnd.randrange(256))
                for _ in range(320 * 240)])
    im.save(os.path.join(d, 'P_%02d.jpg' % i), 'JPEG', quality=85)

_kill_port(PORT)
_kill_port(CDP_PORT)
srv = subprocess.Popen(
    [PY, '-m', 'tools.productlib.server', '--port', str(PORT)],
    env={**os.environ, 'PL_HOME': DBHOME}, cwd=REPO,
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
if not http_json('/api/ping'):
    print('[FAIL] 隔离实例没起来')
    sys.exit(1)
if srv.poll() is not None:
    print('[FAIL] 服务进程启动后立刻退出（端口被占？）')
    sys.exit(1)

code, c = _req('POST', '/api/containers',
               {'container_no': 'MISS01', 'seal_no': 'S1', 'inspector': 'cdp'})
cid = (c or {}).get('id')
chk('0 建柜', bool(cid), cid)

code, r = _req('POST', '/api/photos/import-standard',
               {'folder': SRCDIR, 'container_id': cid})
chk('0b 标准格式导入 %d 张' % N,
    code == 200 and (r or {}).get('added', 0) == N, '%s %s' % (code, r))

_data = http_json('/api/photos?container_id=%s&limit=50' % cid) or {}
items = _data.get('items') or []
chk('0c 列表取到 %d 张' % N, len(items) == N, len(items))

# 导入必须真把文件复制进库（这是 0.18.9 修的 bug，顺带在这里钉住）
_db = os.path.join(DBHOME, 'productlib.db')
con = sqlite3.connect(_db)
paths = [x[0] for x in con.execute('SELECT path FROM photos ORDER BY file')]
con.close()
chk('0d path 是相对形态（跟着 data 走）',
    all(not os.path.isabs(p) for p in paths), paths)
abs_paths = [os.path.join(DBHOME, p.replace('/', os.sep)) for p in paths]
chk('0e 导入的文件真的落到 data 下',
    all(os.path.isfile(p) for p in abs_paths),
    [p for p in abs_paths if not os.path.isfile(p)])

# 删掉 2 张 → 制造「源文件缺失」
for p in abs_paths[:GONE]:
    os.remove(p)
chk('0f 已删掉 %d 个库内文件' % GONE,
    sum(1 for p in abs_paths if not os.path.isfile(p)) == GONE)

snap = http_json('/api/photos/missing?refresh=1') or {}
chk('0g 快照 missing=%d' % GONE, snap.get('missing') == GONE, snap.get('missing'))
chk('0h 快照 needs_copy=%d' % GONE, snap.get('needs_copy') == GONE, snap.get('needs_copy'))

# ══ 起浏览器 ═══════════════════════════════════════════════════════
edge = subprocess.Popen(
    [EDGE, '--headless=new', '--disable-gpu', '--no-sandbox',
     '--no-proxy-server',
     '--remote-debugging-port=%d' % CDP_PORT, '--user-data-dir=' + HOME,
     '--window-size=1500,940', URL],
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


async def main():
    if not http_json('/json/version', port=CDP_PORT, retries=40, timeout=3):
        print('[FAIL] 调试端口未就绪')
        return
    page = next((t for t in (http_json('/json/list', port=CDP_PORT) or [])
                 if t.get('type') == 'page' and '/app/' in (t.get('url') or '')), None)
    if not page:
        print('[FAIL] 找不到 /app/ 的 page')
        return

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
        await asyncio.sleep(5.0)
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

        async def wait(fn, pred, tries=40):
            v = None
            for _ in range(tries):
                await asyncio.sleep(0.35)
                v = await js(fn)
                if pred(v):
                    return v
            return v

        # ════ ① 标题栏告警入口 ════
        txt = await wait("document.querySelector('.phead')?.innerText || ''",
                         lambda v: isinstance(v, str) and '源文件缺失' in v)
        chk('1 标题栏出现「源文件缺失 %d 张」' % GONE,
            isinstance(txt, str) and ('源文件缺失 %d 张' % GONE) in txt,
            (txt or '')[:160].replace('\n', ' / '))

        # 卡片上应能看到「缺失」提示（不是一片空白）
        await js("""(()=>{const b=[...document.querySelectorAll('.phead button')]
            .find(x=>x.innerText.includes('源文件缺失')); if(b) b.click();})()""")
        ok_open = await wait("!!document.querySelector('.el-dialog')",
                             lambda v: v is True)
        chk('2 点开对话框', ok_open is True)
        await asyncio.sleep(1.2)

        # ════ ② 快照数字 ════
        kpi = await js("""(()=>{const o={};
            document.querySelectorAll('.el-dialog .k').forEach(x=>{
              o[x.querySelector('.kl').innerText.trim()]=
                x.querySelector('.kn').innerText.trim();});
            return JSON.stringify(o);})()""")
        try:
            kv = json.loads(kpi or '{}')
        except Exception:  # noqa: BLE001
            kv = {}
        chk('3 快照·照片总数=%d' % N, kv.get('照片总数') == str(N), kpi)
        chk('4 快照·源文件缺失=%d' % GONE, kv.get('源文件缺失') == str(GONE), kpi)
        chk('5 快照·要补文件=%d' % GONE, kv.get('要补文件') == str(GONE), kpi)

        # 按目录聚合表：必须列出 origin/<来源> 这一档
        dirs = await js("""(()=>[...document.querySelectorAll(
            '.el-dialog .el-table__body tr')].map(tr=>tr.innerText.replace(/\\s+/g,' ')))()""")
        chk('6 缺失目录表有内容（原照片目录能看出来）',
            bool(dirs) and any('origin' in str(x) for x in (dirs or [])), dirs)

        # ── 6b~6c：先拿一个**空目录**验「统计没命中也不许把按钮变灰」──
        # 2026-10-23 现场反馈「选择了目录，一键补拷按钮不能点击」：原来的禁用条件
        # 是 `srcDirty || !scan || !scan.name_hit`，扫描慢或没命中就永久灰着，
        # 用户没有任何办法推进。补拷本身不依赖这个统计（后端自己建索引核 md5）。
        await js("localStorage.setItem('plMissSrcDirs',%s)"
                 % json.dumps(json.dumps([EMPTYDIR])))
        await cmd('Page.navigate', {'url': URL})
        await asyncio.sleep(5.0)
        await drain()
        await wait("document.querySelector('.phead')?.innerText || ''",
                   lambda v: isinstance(v, str) and '源文件缺失' in v)
        await js("""(()=>{const b=[...document.querySelectorAll('.phead button')]
            .find(x=>x.innerText.includes('源文件缺失')); if(b) b.click();})()""")
        await asyncio.sleep(1.5)
        miss0 = await wait("""(()=>{const e=document.querySelector('.el-dialog .hintbox');
            return e? e.innerText.replace(/\\s+/g,' ').trim():'';})()""",
                          lambda v: isinstance(v, str) and '一张都没对上' in v)
        chk('6b 空目录：统计明说「一张都没对上」',
            isinstance(miss0, str) and '一张都没对上' in miss0, (miss0 or '')[:200])

        dis = await js("""(()=>{const b=[...document.querySelectorAll(
            '.el-dialog__footer button')]
            .find(x=>x.innerText.includes('一键补拷'));
            return b? !!b.disabled : 'NO_BTN';})()""")
        chk('6c 统计没命中时主按钮仍可点（现场灰按钮 bug）', dis is False, dis)

        # ════ ③ 注入真源目录 → 自动统计 ════
        # 现场是用 DirPicker 逐级点，这里直接写 localStorage（等价于「上次加过」），
        # 重进对话框即自动扫描 —— 走的是同一条 scan 链路。
        await js("localStorage.setItem('plMissSrcDirs',%s)"
                 % json.dumps(json.dumps([SRCDIR])))
        await js("document.querySelector('.el-dialog__headerbtn')?.click()")
        await asyncio.sleep(0.6)
        await js("""(()=>{const b=[...document.querySelectorAll('.phead button')]
            .find(x=>x.innerText.includes('源文件缺失')); if(b) b.click();})()""")
        await asyncio.sleep(0.8)
        await js("document.querySelector('.el-dialog__headerbtn')?.click()")
        await asyncio.sleep(0.5)
        # 重新加载页面，让组件按 localStorage 初始化并自动 scan
        await cmd('Page.navigate', {'url': URL})
        await asyncio.sleep(5.0)
        await drain()
        await wait("document.querySelector('.phead')?.innerText || ''",
                   lambda v: isinstance(v, str) and '源文件缺失' in v)
        await js("""(()=>{const b=[...document.querySelectorAll('.phead button')]
            .find(x=>x.innerText.includes('源文件缺失')); if(b) b.click();})()""")
        await asyncio.sleep(1.5)

        hit = await wait("""(()=>{const e=document.querySelector('.el-dialog .hintbox');
            return e? e.innerText.replace(/\\s+/g,' ').trim():'';})()""",
                         lambda v: isinstance(v, str) and v != '')
        chk('7 自动统计出「能对上 %d 张」' % GONE,
            isinstance(hit, str) and ('能对上 %d' % GONE) in hit, (hit or '')[:200])

        btn = await js("""(()=>{const b=[...document.querySelectorAll(
            '.el-dialog__footer button')].map(x=>x.innerText.trim())
            .filter(t=>t.includes('一键补拷'));return b.join('|');})()""")
        chk('8 主按钮带数量「一键补拷 %d 张」' % GONE,
            isinstance(btn, str) and ('一键补拷 %d 张' % GONE) in btn, btn)

        if SHOT:
            await cmd('Emulation.setDeviceMetricsOverride',
                      {'width': 1500, 'height': 940, 'deviceScaleFactor': 1,
                       'mobile': False})
            s = await cmd('Page.captureScreenshot', {'format': 'png'})
            import base64
            with open(SHOT, 'wb') as f:
                f.write(base64.b64decode(s['data']))
            print('[SHOT] %s' % SHOT)

        # ════ ④ 一键补拷（含确认弹窗） ════
        await js("""(()=>{const b=[...document.querySelectorAll(
            '.el-dialog__footer button')]
            .find(x=>x.innerText.includes('一键补拷')); if(b) b.click();})()""")
        boxed = await wait("""(()=>{const e=document.querySelector('.el-message-box');
            return e? e.innerText.replace(/\\s+/g,' ').trim():'';})()""",
                           lambda v: isinstance(v, str) and v != '')
        chk('9 补拷前有确认（讲清 md5 校验与不覆盖）',
            isinstance(boxed, str) and 'md5' in boxed, (boxed or '')[:200])

        if SHOT:
            s = await cmd('Page.captureScreenshot', {'format': 'png'})
            with open(SHOT.replace('.png', '_confirm.png'), 'wb') as f:
                f.write(__import__('base64').b64decode(s['data']))

        await js("""(()=>{const b=[...document.querySelectorAll(
            '.el-message-box__btns button')]
            .find(x=>x.innerText.includes('开始补拷')); if(b) b.click();})()""")
        done = await wait("""(()=>{const e=document.querySelector('.el-dialog .res');
            return e? e.innerText.replace(/\\s+/g,' ').trim():'';})()""",
                          lambda v: isinstance(v, str) and '已补拷' in v, tries=60)
        chk('10 对话框给出结果（已补拷 %d）' % GONE,
            isinstance(done, str) and ('已补拷' in done), (done or '')[:220])

        if SHOT:
            s = await cmd('Page.captureScreenshot', {'format': 'png'})
            with open(SHOT.replace('.png', '_done.png'), 'wb') as f:
                f.write(__import__('base64').b64decode(s['data']))

        # ════ ⑤ 落到磁盘 + 库内路径回到原结构 ════
        con = sqlite3.connect(_db)
        after = [x[0] for x in con.execute('SELECT path FROM photos ORDER BY file')]
        con.close()
        chk('11 两张文件回到原目录结构',
            all(os.path.isfile(os.path.join(DBHOME, p.replace('/', os.sep)))
                for p in after),
            [p for p in after
             if not os.path.isfile(os.path.join(DBHOME, p.replace('/', os.sep)))])
        chk('12 落位保留了 预检/箱号 结构',
            any('预检/BOX-A' in p.replace('\\', '/') for p in after), after)

        # ════ ⑥ 复检：缺失归零，告警解除 ════
        s2 = http_json('/api/photos/missing?refresh=1') or {}
        chk('13 复检 missing=0', s2.get('missing') == 0, s2.get('missing'))
        await js("document.querySelector('.el-dialog__headerbtn')?.click()")
        await asyncio.sleep(0.6)
        await js("location.reload()")
        await asyncio.sleep(5.0)
        await drain()
        # ⚠️ 入口是**常驻**的（2026-10-23 老板反馈「没看到一键补拷功能」，
        #    根因是原来 v-if 只在真缺时才渲染，健康的机器上整个按钮不存在）。
        #    所以这里不能断言「按钮消失」，只能断言「不再报警 + 入口还在」。
        state = await wait("""(()=>{const bs=[...document.querySelectorAll('.phead button')]
            .map(x=>x.innerText.trim());
            return JSON.stringify({alert:bs.some(t=>t.includes('源文件缺失')),
                                   entry:bs.some(t=>t.includes('照片体检'))});})()""",
                          lambda v: isinstance(v, str) and '"alert":false' in v)
        st = {}
        try:
            st = json.loads(state) if isinstance(state, str) else {}
        except Exception:
            st = {}
        chk('14 缺失清零后不再报警，入口退成「照片体检」',
            st.get('alert') is False and st.get('entry') is True, state)

        if excs:
            chk('15 无 JS 运行时异常', False, excs[:2])
        else:
            chk('15 无 JS 运行时异常', True)


try:
    asyncio.run(main())
finally:
    try:
        edge.terminate()
    except Exception:  # noqa: BLE001
        pass
    try:
        srv.terminate()
    except Exception:  # noqa: BLE001
        pass

print()
print('=' * 50)
print('FAIL %d' % len(fails))
if fails:
    print('  - ' + '\n  - '.join(fails))
sys.exit(1 if fails else 0)
