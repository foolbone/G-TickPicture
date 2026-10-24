# -*- coding: utf-8 -*-
"""CDP 实跑：新版柜作业③照片的页码分页 + 布局（2026-10-20 老板）。

柜作业深链 /app/containers/<cid>/photos（路由收敛后每步唯一地址）。
钉死：页码分页（无「加载更多」）、一屏装下不纵滚、翻页真的换内容、
      标题行「照片治理」按钮真的呼出抽屉（10-21 反馈「点了没反应」）。

🔴 2026-10-24 改成**自建隔离实例**（源码服务 + 临时库 + 自造 20 张照片）。
   原来默认打 8765 那台「已在跑的服务」，本机 8765 实际是**打包验证测试版**
   （旧 dist，里面还没有 /containers/:cid/:step 路由），深链被旧路由兜回柜
   列表 → 8 项一起红，而源码侧功能是好的。CDP 打到别人的进程，
   假绿和假红是同一个坑（项目记忆里 8765 打旧进程假绿已有先例）。

⚠️ 隔离 8816 / CDP 9416。evaluate 顶层 const 跨调用残留，表达式一律包 IIFE。
跑法：python tools/productlib/checks/cdp_vue_wiz_paging.py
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

# ⚠️ shell 可能设了 http_proxy，本机回环会被送去代理 → 502（老坑）
for _k in ('http_proxy', 'https_proxy', 'HTTP_PROXY', 'HTTPS_PROXY'):
    os.environ.pop(_k, None)
os.environ['no_proxy'] = '*'

EDGE = r'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'
PORT = int(os.environ.get('PL_PORT', '8816'))
CDP_PORT = int(os.environ.get('PL_CDP', '9416'))
# 🔴 profile 目录带 pid：固定目录 + 残留 Edge 会让 rmtree 静默失败、
#    会话恢复把旧页面带回来（/json/list 抓到旧实例页面 → 断言全落空）。
HOME = os.path.join(tempfile.gettempdir(), 'pl_cdp_wizpg_edge_%d' % os.getpid())
DBHOME = os.path.join(tempfile.gettempdir(), 'pl_cdp_wizpg_db_%d' % os.getpid())
BASE = 'http://127.0.0.1:%d' % PORT
PY = os.environ.get('PL_PY') or sys.executable
REPO = os.path.dirname(os.path.dirname(os.path.dirname(
    os.path.dirname(os.path.abspath(__file__)))))

N_PHOTOS = 24          # > 每页 18 张（StepPhotos 的 PAGE 常量，2026-10-24 老板定），保证有第 2 页

fails = []


def chk(name, cond, info=''):
    print(('[ OK ] ' if cond else '[FAIL] ') + name
          + ((' | ' + str(info)) if info else ''), flush=True)
    if not cond:
        fails.append(name)


def _kill_port(port):
    """清场：上次崩溃残留的进程占着端口，新实例起不来 / 连到旧实例上。"""
    try:
        raw = subprocess.run(['netstat', '-ano'], stdout=subprocess.PIPE,
                             stderr=subprocess.DEVNULL, timeout=20).stdout or b''
    except Exception:  # noqa: BLE001
        return
    # 🔴 别用 text=True：中文 Windows 表头是 GBK，reader 线程会 UnicodeDecodeError
    #    而主线程不抛 —— 清场被静默跳过（踩过）。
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


def _kill_tree(proc):
    try:
        proc.terminate()
        proc.wait(timeout=8)
    except Exception:  # noqa: BLE001
        pass
    # terminate 只杀 launcher，浏览器子进程还在（会污染下一次的 profile）
    subprocess.run(['taskkill', '/F', '/T', '/PID', str(proc.pid)],
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def _jm(path, port=PORT, timeout=10):
    with urllib.request.urlopen('http://127.0.0.1:%d%s' % (port, path),
                                timeout=timeout) as r:
        return json.loads(r.read().decode('utf-8'))


def _req(method, path, obj=None, timeout=120):
    data = json.dumps(obj).encode('utf8') if obj is not None else None
    req = urllib.request.Request(BASE + path, data=data, method=method,
                                 headers={'Content-Type': 'application/json'})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read().decode('utf-8'))
    except urllib.error.HTTPError as e:
        return e.code, {'raw': e.read().decode('utf8', 'replace')[:300]}


def post_files(path, fields, files, timeout=600):
    b = '----plwpg' + str(int(time.time()))
    buf = b''
    for k, v in fields.items():
        buf += ('--%s\r\nContent-Disposition: form-data; name="%s"\r\n\r\n%s\r\n'
                % (b, k, v)).encode('utf8')
    for fp in files:
        with open(fp, 'rb') as f:
            data = f.read()
        buf += ('--%s\r\nContent-Disposition: form-data; name="files";'
                ' filename="%s"\r\nContent-Type: application/octet-stream\r\n\r\n'
                % (b, os.path.basename(fp))).encode('utf8')
        buf += data + b'\r\n'
    buf += ('--%s--\r\n' % b).encode('utf8')
    req = urllib.request.Request(
        BASE + path, data=buf,
        headers={'Content-Type': 'multipart/form-data; boundary=%s' % b})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read().decode('utf-8'))
    except urllib.error.HTTPError as e:
        return e.code, {'raw': e.read().decode('utf8', 'replace')[:300]}


# ════════════ 造隔离环境 ════════════
_kill_port(PORT)
_kill_port(CDP_PORT)
shutil.rmtree(HOME, ignore_errors=True)
shutil.rmtree(DBHOME, ignore_errors=True)
os.makedirs(HOME, exist_ok=True)
os.makedirs(DBHOME, exist_ok=True)

def _boot():
    """清场 + 起服务 + 等 ping。返回 (proc, ok)。

    ⚠️ kill 完立刻 bind 有竞争（TIME_WAIT / 别的进程刚抢到），2026-10-24 串跑
    出现过一次「隔离实例没起来」而手工立刻又能起。所以给一次重试。
    """
    _kill_port(PORT)
    time.sleep(1.0)
    p = subprocess.Popen(
        [PY, '-m', 'tools.productlib.server', '--port', str(PORT)],
        env={**os.environ, 'PL_HOME': DBHOME}, cwd=REPO,
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    for _ in range(60):
        try:
            with urllib.request.urlopen(BASE + '/api/ping', timeout=2) as r:
                json.loads(r.read())
            return p, True
        except Exception:  # noqa: BLE001
            if p.poll() is not None:
                return p, False
            time.sleep(0.5)
    return p, False


srv, _ok = _boot()
if not _ok:
    try:
        srv.terminate()
        srv.wait(timeout=5)
    except Exception:  # noqa: BLE001
        pass
    srv, _ok = _boot()
if not _ok:
    print('[FAIL] 隔离实例没起来')
    sys.exit(1)
if srv.poll() is not None:
    print('[FAIL] 服务进程启动后立刻退出（uvicorn.run 无 reload，poll 可靠）')
    sys.exit(1)

code, c = _req('POST', '/api/containers',
               {'container_no': 'WPG1', 'inspector': 'cdp'})
CID = (c or {}).get('id')
chk('00 建柜并拿到 cid', bool(CID), '%s %s' % (code, CID))
if not CID:
    srv.terminate()
    sys.exit(1)

from PIL import Image  # noqa: E402

tmpd = os.path.join(tempfile.gettempdir(), 'pl_wizpg_pics_%d' % os.getpid())
shutil.rmtree(tmpd, ignore_errors=True)
os.makedirs(tmpd)
pics = []
for i in range(N_PHOTOS):
    p = os.path.join(tmpd, 'PG_%02d.jpg' % i)
    Image.new('RGB', (800, 600), (50 + (i * 9) % 180, 110, 170)).save(p)
    pics.append(p)
code, up = post_files('/api/photos/upload', {'container_id': CID}, pics)
chk('01 上传 %d 张照片' % N_PHOTOS,
    code == 200 and (up or {}).get('added') == N_PHOTOS,
    '%s %s' % (code, json.dumps(up, ensure_ascii=False)[:120]))

d = _jm('/api/photos?container_id=%s&limit=100' % CID) or {}
n_up = len(d.get('items') or [])
chk('02 库里确实有 %d 张' % N_PHOTOS, n_up == N_PHOTOS, n_up)
if not fails:
    print('[ OK ] 03 新架构地址：%s/app/containers/%s/photos' % (BASE, CID))

edge = subprocess.Popen(
    [EDGE, '--headless=new', '--disable-gpu', '--no-sandbox', '--no-proxy-server',
     '--no-first-run', '--no-default-browser-check', '--disable-extensions',
     '--remote-debugging-port=%d' % CDP_PORT, '--user-data-dir=' + HOME,
     '--window-size=1600,900', 'about:blank'],
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


async def main():
    page = None
    for _ in range(40):
        try:
            lst = _jm('/json/list', CDP_PORT, timeout=4)
        except Exception:  # noqa: BLE001
            lst = []
        lst = lst if isinstance(lst, list) else []
        page = next((t for t in lst if t.get('type') == 'page'), None)
        if page:
            break
        time.sleep(0.5)
    if not page:
        print('[FAIL] 找不到 page')
        return False

    url3 = '%s/app/containers/%s/photos' % (BASE, CID)
    async with websockets.connect(page['webSocketDebuggerUrl'], max_size=None) as ws:
        i = [0]

        async def cmd(m, p=None):
            i[0] += 1
            myid = i[0]
            await ws.send(json.dumps({'id': myid, 'method': m, 'params': p or {}}))
            while True:
                r = json.loads(await ws.recv())
                if r.get('id') == myid:
                    return r.get('result', {})

        async def js(e):
            r = await cmd('Runtime.evaluate', {'expression': e, 'returnByValue': True,
                                               'awaitPromise': True})
            if r.get('exceptionDetails'):
                return 'EXC: ' + str(r['exceptionDetails'])[:200]
            return (r.get('result') or {}).get('value')

        excs = []

        async def drain():
            try:
                while True:
                    m = json.loads(await asyncio.wait_for(ws.recv(), 0.3))
                    if m.get('method') == 'Runtime.exceptionThrown':
                        excs.append(m['params'])
            except asyncio.TimeoutError:
                pass

        async def wait(fn, val=None, tries=40, gap=0.5):
            v = None
            for _ in range(tries):
                await asyncio.sleep(gap)
                v = await js(fn)
                if v == val:
                    return v
            return v

        await cmd('Runtime.enable')
        await cmd('Page.enable')
        await cmd('Network.enable')
        await cmd('Network.setCacheDisabled', {'cacheDisabled': True})
        await cmd('Emulation.setDeviceMetricsOverride',
                  {'width': 1600, 'height': 900, 'deviceScaleFactor': 1, 'mobile': False})

        await cmd('Page.navigate', {'url': url3})
        # ⚠️ 新版是懒加载：progress/树/网格分层回来，等不够会把「还没渲染」
        #    误判成功能坏（踩过）。先等卡片出来，再给足 6s 收尾。
        got = await wait("document.querySelectorAll('.shot, .gcard').length > 0",
                         True, tries=50, gap=0.6)
        await asyncio.sleep(6.0)
        await drain()

        p3 = await js("""(()=>{
          const pg=document.querySelector('.el-pagination');
          const btns=[...document.querySelectorAll('button')].map(b=>b.innerText.trim());
          const cards=document.querySelectorAll('.shot, .gcard').length;
          return JSON.stringify({
            url: location.pathname,
            cards: cards,
            pageSize: pg? 15 : 0,
            hasPager: !!pg,
            pagerTxt: pg? pg.innerText.replace(/\\s+/g,' ').slice(0,80):'',
            moreBtn: btns.filter(t=>t==='加载更多').length,
            docSh: document.documentElement.scrollHeight,
            vh: innerHeight});})()""")
        pd = json.loads(p3) if isinstance(p3, str) and p3.startswith('{') else {}
        chk('0 ③页面打开（深链 /containers/<cid>/photos）',
            bool(pd) and (pd.get('cards') or 0) > 0, p3 if not pd else pd.get('cards'))
        chk('0b 落在与柜绑定的规范地址',
            str(pd.get('url') or '') == '/app/containers/%s/photos' % CID,
            pd.get('url'))
        chk('1 🔴 ③没有「加载更多」', (pd.get('moreBtn') or 0) == 0, pd.get('moreBtn'))
        chk('2 🔴 ③是页码分页', pd.get('hasPager') is True, pd.get('pagerTxt'))
        chk('2b 第 1 页正好 18 张（PAGE 常量，2026-10-24 老板指定）',
            (pd.get('cards') or 0) == 18, pd.get('cards'))
        chk('3 🔴 页面不纵滚（一屏装下）',
            (pd.get('docSh') or 0) <= (pd.get('vh') or 0) + 8,
            'sh=%s vh=%s' % (pd.get('docSh'), pd.get('vh')))

        first = await js("""(()=>{const e=document.querySelector('.shot,.gcard');
            return e? (e.dataset.id||e.innerText.trim().slice(0,24)) : '';})()""")
        ok = await js("""(()=>{const ls=document.querySelectorAll('.el-pager li');
            for(const li of ls){ if(li.innerText.trim()==='2'){ li.click(); return 1; } }
            return 0;})()""")
        await asyncio.sleep(5.0)
        await drain()
        second = await js("""(()=>{const e=document.querySelector('.shot,.gcard');
            return e? (e.dataset.id||e.innerText.trim().slice(0,24)) : '';})()""")
        chk('4 翻到第 2 页内容变了', bool(ok) and first != second,
            '%s -> %s' % (first, second))

        onp = await js("""(()=>{const ls=[...document.querySelectorAll('.el-pager li')]
            .filter(x=>/^\\d+$/.test(x.innerText.trim()));
            const c=ls.find(x=>x.classList.contains('is-active'));
            const e=document.querySelector('.shot,.gcard');
            return JSON.stringify({cur:c?c.innerText.trim():'',
              first:e?(e.dataset.id||''):'',
              docSh: document.documentElement.scrollHeight,
              n: document.querySelectorAll('.shot,.gcard').length});})()""")
        od = json.loads(onp) if isinstance(onp, str) and onp.startswith('{') else {}
        chk('5 页码高亮 = 2', od.get('cur') == '2', onp)
        chk('5b 第 2 页是剩下的 %d 张' % (N_PHOTOS - 18), od.get('n') == N_PHOTOS - 18, od.get('n'))
        chk('5c 第 2 页也不纵滚',
            (od.get('docSh') or 0) <= (pd.get('vh') or 0) + 8,
            'sh=%s vh=%s' % (od.get('docSh'), pd.get('vh')))

        # ── 详情抽屉跨页翻张（2026-10-24 老板：详情页的上一页/下一页要能翻页）──
        #  判据不只是「按钮在」，而是：本页最后一张时「下一张」仍可用 → 点了真的
        #  换到第 2 页第 1 张 → 再点「上一张」回到第 1 页第 18 张。
        await js("""(()=>{const ls=[...document.querySelectorAll('.el-pager li')];
            const l=ls.find(x=>x.innerText.trim()==='1'); if(l) l.click();})()""")
        await asyncio.sleep(4.5)
        await drain()
        await js("""(()=>{const cs=document.querySelectorAll('.shot');
            if(cs.length) cs[cs.length-1].click();})()""")
        await wait("!!document.querySelector('.dw-head')", True, 30)
        await asyncio.sleep(1.5)

        async def dpos():
            raw = await js("""(()=>{const b=[...document.querySelectorAll('.dw-head button')];
                const p=b.find(x=>(x.innerText||'').includes('上一张'));
                const n=b.find(x=>(x.innerText||'').includes('下一张'));
                const t=(document.querySelector('.dw-head .dw-pos')||{}).innerText||'';
                return JSON.stringify({pos:t.replace(/\\s+/g,' ').trim(),
                  prev:p?!p.disabled:null, next:n?!n.disabled:null});})()""")
            return json.loads(raw) if isinstance(raw, str) and raw.startswith('{') else {}

        d1 = await dpos()
        chk('5d 本页最后一张：位置显示 18 / 18 · 第 1 页，且「下一张」仍可用',
            '18 / 18' in str(d1.get('pos')) and d1.get('next') is True, d1)
        await js("""(()=>{const b=[...document.querySelectorAll('.dw-head button')]
            .find(x=>(x.innerText||'').includes('下一张')); if(b) b.click();})()""")
        await asyncio.sleep(3.5)
        await drain()
        d2 = await dpos()
        cur2 = await js("""(()=>{const c=document.querySelector('.el-pager li.is-active');
            return c?c.innerText.trim():'';})()""")
        chk('5e 🔴 点「下一张」跨到第 2 页第 1 张（抽屉不关）',
            str(d2.get('pos','')).startswith('1 / ') and '第 2' in str(d2.get('pos'))
            and str(cur2) == '2', '%s | pager=%s' % (d2, cur2))
        await js("""(()=>{const b=[...document.querySelectorAll('.dw-head button')]
            .find(x=>(x.innerText||'').includes('上一张')); if(b) b.click();})()""")
        await asyncio.sleep(3.5)
        await drain()
        d3 = await dpos()
        cur3 = await js("""(()=>{const c=document.querySelector('.el-pager li.is-active');
            return c?c.innerText.trim():'';})()""")
        chk('5f 🔴 点「上一张」跨回第 1 页第 18 张',
            '18 / 18' in str(d3.get('pos')) and str(cur3) == '1',
            '%s | pager=%s' % (d3, cur3))
        # 关抽屉，后面的治理断言按整页状态走
        await js("""(()=>{const b=[...document.querySelectorAll('.dw-head button')]
            .find(x=>(x.innerText||'').trim()==='关闭'); if(b) b.click();})()""")
        await wait("!!document.querySelector('.dw-head')", False, 20)

        # ── 治理抽屉（2026-10-20 老板需求4 + 10-21 反馈「点了没反应」）──
        gov = await js("""(()=>{
          const btns=[...document.querySelectorAll('button')];
          const t = btns.find(b=>b.innerText.trim().indexOf('照片治理')>=0);
          if(!t) return JSON.stringify({hasBtn:false,
                                        btns:btns.map(b=>b.innerText.trim()).slice(0,12)});
          const before = !!document.querySelector('.el-drawer');
          t.click();
          return JSON.stringify({hasBtn:true, before:before});})()""")
        await asyncio.sleep(3.5)
        await drain()
        gov2 = await js("""(()=>{
          const d=[...document.querySelectorAll('.el-drawer')];
          const vis=d.filter(x=>{const r=x.getBoundingClientRect(); return r.width>0 && r.height>0;});
          return JSON.stringify({nDrawer:d.length, nVisible:vis.length,
            w: vis[0]? Math.round(vis[0].getBoundingClientRect().width):0,
            txt: vis[0]? vis[0].innerText.replace(/\\s+/g,' ').slice(0,60):''});})()""")
        gd = json.loads(gov2) if isinstance(gov2, str) and gov2.startswith('{') else {}
        chk('7a ③标题行有「照片治理」按钮', 'hasBtn":true' in (gov or ''), (gov or '')[:140])
        chk('7b 🔴 点治理按钮真的弹出抽屉（宽高 > 0）',
            gd.get('nVisible') == 1 and (gd.get('w') or 0) > 100, gov2)

        await drain()
        bad = [e for e in excs if 'favicon' not in json.dumps(e, ensure_ascii=False)]
        chk('6 全程无 JS 异常', not bad,
            (json.dumps(bad[:2], ensure_ascii=False)[:200] if bad else ''))
    return not fails


try:
    asyncio.run(main())
finally:
    try:
        _kill_tree(edge)
    except Exception:  # noqa: BLE001
        pass
    time.sleep(1)
    shutil.rmtree(HOME, ignore_errors=True)
    shutil.rmtree(tmpd, ignore_errors=True)
    try:
        srv.terminate()
        srv.wait(timeout=8)
    except Exception:  # noqa: BLE001
        pass
    shutil.rmtree(DBHOME, ignore_errors=True)

print('----')
print('FAIL %d' % len(fails))
for f in fails:
    print('  - ' + f)
sys.exit(1 if fails else 0)
