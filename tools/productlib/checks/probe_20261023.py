# -*- coding: utf-8 -*-
"""探针（2026-10-23）：五项修复的实跑取证 —— 隔离实例 8812 / CDP 9372，不碰 8765。

对应修复：
  5.1 api.js 的 del 丢请求体 → DELETE /api/links 必报 422
      ① API 层：不带 body 的 DELETE /api/links = 422（钉住故障形态）
      ② API 层：带 body 的 DELETE /api/links = 200（钉住修复契约）
      ③ 前端层：PhotoDrawer 里点「解除」→ 关联真的被删（走前端封装，不是直接拼 fetch）
  5.2 StepPicks 大图 `:taken` → `:taken-at`（构建产物里属性名与 prop 能对上）
  5.3 .selbar 由 fixed left:216px 改容器内 sticky：侧栏**折叠前后**左边界都贴住内容区
  5.4 StepPhotos 分页常数 18 → 15（5 列 × 3 行）：18 张照片 = 2 页、首页 15 张
  ①  建柜弹窗唯一实现 + 严格 4 项预填（封条号/到离柜时间必须为空）

跑法：python -m tools.productlib.checks.probe_20261023
"""
import asyncio
import json
import os
import re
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
HOME = os.path.join(tempfile.gettempdir(), 'pl_probe1023_edge')
DBHOME = os.path.join(tempfile.gettempdir(), 'pl_probe1023_db')
BASE = 'http://127.0.0.1:%d' % PORT
PY = os.environ.get('PL_PY') or sys.executable
REPO = os.path.dirname(os.path.dirname(os.path.dirname(
    os.path.dirname(os.path.abspath(__file__)))))

CUST, INSP, LOC, PROD = '客户甲', '老王', '深圳仓', '产品X'
SEAL, ARR, DEP = 'SEAL-999', '2026-10-01 09:00', '2026-10-01 18:00'
N_PHOTOS = 18

fails = []


def chk(name, cond, info=''):
    print(('[ OK ] ' if cond else '[FAIL] ') + name
          + ((' | ' + str(info)) if info else ''), flush=True)
    if not cond:
        fails.append(name)


def http_json(path, port=PORT, retries=40, timeout=8):
    for _ in range(retries):
        try:
            with urllib.request.urlopen(BASE + path if port == PORT
                                        else 'http://127.0.0.1:%d%s' % (port, path),
                                        timeout=timeout) as r:
                return json.loads(r.read().decode('utf-8'))
        except Exception:  # noqa: BLE001
            time.sleep(0.5)
    return None


def _req(method, path, obj=None, raw=None, timeout=120):
    data = raw if raw is not None else (
        json.dumps(obj).encode('utf8') if obj is not None else None)
    req = urllib.request.Request(BASE + path, data=data, method=method,
                                 headers={'Content-Type': 'application/json'})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read().decode('utf-8'))
    except urllib.error.HTTPError as e:
        return e.code, {'raw': e.read().decode('utf8', 'replace')[:160]}


def post_file(path, fields, files, timeout=300):
    b = '----plprobe' + str(int(time.time()))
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
        return e.code, {'raw': e.read().decode('utf8', 'replace')[:160]}


# ── 隔离环境 ──
shutil.rmtree(HOME, ignore_errors=True)
shutil.rmtree(DBHOME, ignore_errors=True)
os.makedirs(HOME, exist_ok=True)
os.makedirs(DBHOME, exist_ok=True)

srv = subprocess.Popen(
    [PY, '-m', 'tools.productlib.server', '--port', str(PORT)],
    env={**os.environ, 'PL_HOME': DBHOME}, cwd=REPO,
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
for _ in range(60):
    if http_json('/api/ping', retries=1):
        break
    time.sleep(0.5)
else:
    print('[FAIL] 隔离实例没起来')
    sys.exit(1)

# ── 造数据：1 个「上次建柜」+ 1 个产品 + 18 张照片 ──
code, c = _req('POST', '/api/containers', {
    'container_no': 'K1', 'seal_no': SEAL, 'client_name': CUST, 'inspector': INSP,
    'location': LOC, 'product_name': PROD, 'arrival_at': ARR, 'departure_at': DEP,
})
cid = (c or {}).get('id')
chk('0 建上一个柜 K1（带封条/到离柜时间）', bool(cid), cid)
code, _ = _req('POST', '/api/products', {'code': 'PROBE-A1', 'name': '探针产品'})
chk('0b 建产品', code in (200, 201), code)

from PIL import Image  # noqa: E402

tmpd = os.path.join(tempfile.gettempdir(), 'pl_probe1023_img')
shutil.rmtree(tmpd, ignore_errors=True)
os.makedirs(tmpd)
files = []
for i in range(N_PHOTOS):
    p = os.path.join(tmpd, 'PR_%02d.jpg' % i)
    Image.new('RGB', (1200, 900), (40 + i * 8, 110, 200)).save(p)
    files.append(('files', p, os.path.basename(p)))
code, r = post_file('/api/photos/upload', {'container_id': cid}, files)
chk('0c 上传 %d 张' % N_PHOTOS,
    code == 200 and (r or {}).get('added', 0) == N_PHOTOS,
    '%s added=%s' % (code, (r or {}).get('added')))

d = http_json('/api/photos?container_id=%s&limit=50' % cid) or {}
pids = [x['id'] for x in (d.get('items') or [])]
chk('0d 取到照片 id', len(pids) == N_PHOTOS, len(pids))
first = pids[0] if pids else ''

# 前 3 张改成「监装 · 锁门」：④ 的监装候选组才有图可点（那组卡片上有 ⤢ 看大图，
# 是 5.2「放大后顶栏没有拍照时间」的最小复现路径）。
import sqlite3  # noqa: E402

_con = sqlite3.connect(os.path.join(DBHOME, 'productlib.db'))
for pid in pids[:3]:
    _con.execute("UPDATE photos SET photo_usage='监装', photo_kind='scene',"
                 " supervision_tag='container_lock', govern_state='done' WHERE id=?", (pid,))
_con.commit()
_con.close()

# ══ 5.1 API 层：DELETE /api/links 的 body 语义 ══
_req('POST', '/api/links', {'code': 'PROBE-A1', 'photo_id': first})
st_no, _ = _req('DELETE', '/api/links', raw=None)          # 无 body（旧前端行为）
chk('5.1a 不带 body 的 DELETE /api/links → 422（旧故障形态）', st_no == 422, st_no)
st_ok, rb = _req('DELETE', '/api/links', {'code': 'PROBE-A1', 'photo_id': first})
chk('5.1b 带 JSON body 的 DELETE /api/links → 200 且删掉 1 条',
    st_ok == 200 and (rb or {}).get('removed') == 1, '%s %s' % (st_ok, rb))

# ══ 5.2 构建产物：PhotoViewer 收到的属性名 ══
dist = os.path.join(REPO, 'tools', 'productlib', 'web-app-dist', 'assets')
js_files = [os.path.join(dist, f) for f in os.listdir(dist) if f.endswith('.js')]
src_js = ''
for f in js_files:
    with open(f, 'r', encoding='utf8', errors='replace') as fh:
        src_js += fh.read()
chk('5.2a 产物里 PhotoViewer 的 takenAt prop 仍在', 'takenAt' in src_js)
chk('5.2b 产物里 :taken-at 已编译成 takenAt 传参',
    src_js.count('takenAt') >= 2, src_js.count('takenAt'))
src_picks = os.path.join(REPO, 'tools', 'productlib', 'frontend', 'src',
                         'components', 'wizard', 'StepPicks.vue')
with open(src_picks, encoding='utf8') as fh:
    picks_src = fh.read()
chk('5.2c StepPicks 源码里不再有 :taken=（只留 :taken-at）',
    ':taken="' not in picks_src and ':taken-at="viewerTaken"' in picks_src)

edge = subprocess.Popen(
    [EDGE, '--headless=new', '--disable-gpu', '--no-sandbox', '--no-proxy-server',
     '--remote-debugging-port=%d' % CDP_PORT, '--user-data-dir=' + HOME,
     '--window-size=1500,900', BASE + '/app/containers'],
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


async def main():
    if not http_json('/json/version', port=CDP_PORT, retries=60, timeout=3):
        print('[FAIL] 调试端口未就绪')
        return False
    page = next((t for t in (http_json('/json/list', port=CDP_PORT) or [])
                 if t.get('type') == 'page' and '/app/' in (t.get('url') or '')), None)
    if not page:
        print('[FAIL] 找不到 /app/ page')
        return False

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

        await cmd('Runtime.enable')
        await cmd('Page.enable')

        async def js(expr):
            r = await cmd('Runtime.evaluate', {'expression': expr,
                                               'returnByValue': True,
                                               'awaitPromise': True})
            return (r.get('result') or {}).get('value')

        async def wait(expr, want=True, t=8.0):
            end = time.time() + t
            v = None
            while time.time() < end:
                v = await js(expr)
                await drain()
                if v == want:
                    return v
                await asyncio.sleep(0.3)
            return v

        async def go(url, sleep=5.0):
            await cmd('Page.navigate', {'url': url})
            await asyncio.sleep(sleep)
            await drain()

        # ══ ① 建柜弹窗：唯一实现 + 严格 4 项预填 ══
        chk('1 柜列表渲染（K1 一行）',
            await wait("document.querySelectorAll('.el-table__row').length", 1, 10) == 1)
        await js("""(()=>{const b=[...document.querySelectorAll('button')]
            .find(x=>(x.textContent||'').replace(/\\s/g,'')==='新建柜'); b&&b.click();})()""")
        chk('1b 新建柜弹窗打开', await wait("!!document.querySelector('.el-dialog')") is True)
        await asyncio.sleep(1.2)
        await drain()
        vals = await js("""(()=>{const out={};
            [...document.querySelectorAll('.el-dialog .el-form-item')].forEach(it=>{
              const lb=(it.querySelector('.el-form-item__label')||{}).textContent||'';
              const inp=it.querySelector('input');
              out[lb.trim()]= inp? inp.value : '';
            }); return out;})()""") or {}
        await js("""(()=>{const b=[...document.querySelectorAll('.el-dialog button')]
            .find(x=>(x.textContent||'').trim()==='取消'); b&&b.click();})()""")
        chk('1c 封条号**不预填**（上次 SEAL-999 不能带进来）', vals.get('封条号', '?') == '',
            vals.get('封条号'))
        chk('1d 到柜时间**不预填**', vals.get('到柜时间', '?') == '', vals.get('到柜时间'))
        chk('1e 离柜时间**不预填**', vals.get('离柜时间', '?') == '', vals.get('离柜时间'))
        chk('1f 客户预填上次取值', vals.get('客户') == CUST, vals.get('客户'))
        chk('1g Inspector 预填', vals.get('Inspector') == INSP, vals.get('Inspector'))
        chk('1h Location 预填', vals.get('Location') == LOC, vals.get('Location'))
        chk('1i Product 预填（第 4 项）', vals.get('Product') == PROD, vals.get('Product'))

        # 历史联想：客户框是 el-autocomplete，聚焦即出候选
        await js("""(()=>{const b=[...document.querySelectorAll('button')]
            .find(x=>(x.textContent||'').replace(/\\s/g,'')==='新建柜'); b&&b.click();})()""")
        await asyncio.sleep(1.2)
        await js("""(()=>{const it=[...document.querySelectorAll('.el-dialog .el-form-item')]
            .find(x=>((x.querySelector('.el-form-item__label')||{}).textContent||'').trim()==='客户');
            const inp=it&&it.querySelector('input'); inp&&inp.focus(); inp&&inp.click();})()""")
        await asyncio.sleep(0.8)
        await drain()
        n_sug = await js("""document.querySelectorAll('.el-autocomplete-suggestion li').length""")
        sug_txt = await js("""[...document.querySelectorAll('.el-autocomplete-suggestion li')]
            .map(x=>x.textContent.trim())""")
        chk('1j 客户有历史联想（聚焦出候选，含上次取值）',
            (n_sug or 0) >= 1 and CUST in (sug_txt or []), '%s %s' % (n_sug, sug_txt))
        chk('1k 弹窗只有一份（没有两套实现叠着）',
            await js("document.querySelectorAll('.el-dialog').length") == 1)
        await js("""(()=>{const b=[...document.querySelectorAll('.el-dialog button')]
            .find(x=>(x.textContent||'').trim()==='取消'); b&&b.click();})()""")

        # ══ 5.3 .selbar：侧栏折叠前后都贴住内容区左边界 ══
        await go(BASE + '/app/photos', 5.5)
        n_shots = await wait("document.querySelectorAll('.shot').length", N_PHOTOS, 15)
        # 照片库一页不是全量（默认一屏 12 张 + 分页），只断言「首页铺满了」
        chk('3 照片库渲染出网格（首页铺满）', (n_shots or 0) >= 12, n_shots)
        await js("""(()=>{const b=[...document.querySelectorAll('button')]
            .find(x=>(x.textContent||'').replace(/\\s/g,'')==='批量选择'); b&&b.click();})()""")
        chk('3b 进入选择模式（批量条出现）',
            await wait("!!document.querySelector('.selbar')") is True)

        RECT = """(()=>{const s=document.querySelector('.selbar');
            const p=document.querySelector('.photos-page');
            if(!s||!p) return null;
            const sr=s.getBoundingClientRect(), pr=p.getBoundingClientRect();
            return {left:Math.round(sr.left), right:Math.round(sr.right),
                    pl:Math.round(pr.left), pr:Math.round(pr.right),
                    pos:getComputedStyle(s).position};})()"""
        r1 = await js(RECT)
        await drain()
        chk('3c 批量条是容器内 sticky（不再是 fixed）',
            bool(r1) and r1['pos'] == 'sticky', r1 and r1['pos'])
        chk('3d 展开态：批量条左边界贴住内容区',
            bool(r1) and abs(r1['left'] - r1['pl']) <= 2, r1)

        await js("""(()=>{const b=document.querySelector('.fold-btn'); b&&b.click();})()""")
        await asyncio.sleep(1.0)
        await drain()
        r2 = await js(RECT)
        chk('3e 收起侧栏后内容区确实左移了 150px 以上',
            bool(r1 and r2) and (r1['pl'] - r2['pl']) >= 140,
            '%s -> %s' % (r1 and r1['pl'], r2 and r2['pl']))
        chk('3f 收起态：批量条左边界仍贴住内容区（不再悬空 140px）',
            bool(r2) and abs(r2['left'] - r2['pl']) <= 2, r2)
        chk('3g 收起态：批量条右边界贴住内容区',
            bool(r2) and abs(r2['right'] - r2['pr']) <= 2, r2)
        await js("""(()=>{const b=document.querySelector('.fold-btn'); b&&b.click();})()""")
        await asyncio.sleep(0.8)

        # ══ 5.1 前端层：抽屉里「解除」真的能删掉关联 ══
        # 给**所有**照片都关联同一编码：这样点开哪一张抽屉里都有关联行，
        # 不必先知道「第一张」的 pid（UI 点击顺序不可控）。
        for pid in pids:
            _req('POST', '/api/links', {'code': 'PROBE-A1', 'photo_id': pid})
        await go(BASE + '/app/photos', 5.5)
        await wait("document.querySelectorAll('.shot').length", N_PHOTOS, 12)
        await js("""(()=>{const s=document.querySelector('.shot'); s&&s.click();})()""")
        chk('4 抽屉打开', await wait("!!document.querySelector('.dw-right')") is True)
        n_link = await js("""document.querySelectorAll('.dw-right .linkrow').length""")
        chk('4b 抽屉里能看到关联行', (n_link or 0) >= 1, n_link)
        await js("""(()=>{const b=[...document.querySelectorAll('.dw-right button')]
            .find(x=>(x.textContent||'').trim()==='解除'); b&&b.click();})()""")
        await asyncio.sleep(2.2)
        await drain()
        n_link2 = await js("""document.querySelectorAll('.dw-right .linkrow').length""")
        chk('4c 点「解除」后关联行消失（del 带 body 生效，不再 422）',
            (n_link2 or 0) == 0, n_link2)
        # 关掉再打开同一张：数据重新从后端取，仍为空 = 真的删掉了（不是前端本地擦掉）
        await js("""(()=>{const b=[...document.querySelectorAll('button')]
            .find(x=>(x.textContent||'').trim()==='关闭'); b&&b.click();})()""")
        await asyncio.sleep(1.2)
        await js("""(()=>{const s=document.querySelector('.shot'); s&&s.click();})()""")
        await asyncio.sleep(2.0)
        await drain()
        n_link3 = await js("""document.querySelectorAll('.dw-right .linkrow').length""")
        chk('4d 重开抽屉仍无关联行（后端已落地，不是前端假象）', (n_link3 or 0) == 0, n_link3)

        # ══ 5.4 ③ 分页常数 15 ══
        await go(BASE + '/app/wizard', 6.0)
        await js("""(()=>{const w=[...document.querySelectorAll('.wstep')];
            if(w[2]) w[2].click();})()""")
        await asyncio.sleep(4.0)
        await drain()
        cards = await js("document.querySelectorAll('.shot').length")
        pages = await js("document.querySelectorAll('.el-pager li').length")
        chk('5 ③ 首页渲染 15 张（5 列 × 3 行）', cards == 15, cards)
        chk('5b 18 张照片 = 2 页（PAGE=15；旧的 18 会只有 1 页）', pages == 2, pages)

        # ══ 5.2 运行时：④ 放大照片，顶栏必须带拍照时间 ══
        # 监装候选组（柜况④）每张卡片上有 ⤢ 看大图 —— 就是用户报「顶栏永远没有时间」的那个入口。
        await js("""(()=>{const w=[...document.querySelectorAll('.wstep')];
            if(w[3]) w[3].click();})()""")
        await asyncio.sleep(5.0)
        await drain()
        sup = http_json('/api/containers/%s/supervision-photos' % cid) or {}
        chk('6 接口：监装候选有数据（前置条件）', (sup.get('total') or 0) >= 3, sup.get('total'))
        cur = await js("""(()=>{const e=document.querySelector('.wstep.cur .wt');
            return e? e.textContent.trim() : (document.querySelector('.wstep.cur')||{})
              .textContent;} )()""")
        chk('6a 已切到「④选图」步骤', cur == '选图', cur)
        # ④ 两块用 v-show 切换，默认在「预检照片」；监装候选要切到「监装照片」页签。
        await js("""(()=>{const b=[...document.querySelectorAll('.ptab-seg .el-radio-button')]
            .find(x=>(x.textContent||'').includes('监装照片'));
            b && b.querySelector('.el-radio-button__inner') &&
              b.querySelector('.el-radio-button__inner').click();})()""")
        await asyncio.sleep(2.5)
        await drain()
        has_zoom = await wait(
            "document.querySelectorAll('.wpane-sup .wcai-zoom').length > 0", True, 15)
        if not has_zoom:
            print('  [DBG] ④ 页面文本: ' + str(await js(
                "document.body.innerText.replace(/\\s+/g,' ').slice(0,320)")))
        chk('6b ④ 监装候选组渲染出看大图按钮（⤢）', has_zoom is True)
        await js("""(()=>{const z=document.querySelector('.wpane-sup .wcai-zoom');
            z&&z.click();})()""")
        chk('6c 大图打开', await wait("!!document.querySelector('.viewer-bar')") is True)
        await asyncio.sleep(0.6)
        bar = await js("""(()=>{const b=document.querySelector('.viewer-bar');
            return b? b.innerText.replace(/\\s+/g,' ').trim().slice(0,90):'';})()""") or ''
        chk('6d ④ 大图顶栏带拍照时间（:taken-at 生效）',
            bool(re.search(r'\d{2}:\d{2}', bar)) and bool(re.search(r'20\d{2}-', bar)), bar)
        await js("""(()=>{const b=[...document.querySelectorAll('.viewer-bar button')]
            .find(x=>(x.textContent||'').trim()==='关闭'); b&&b.click();})()""")
        await asyncio.sleep(0.5)

        desc = []
        for e in excs:
            ed = e.get('exceptionDetails') or {}
            d = (ed.get('exception') or {}).get('description') or ed.get('text') or ''
            desc.append(str(d)[:160])
        chk('9 全程无 JS 异常', excs == [], desc[:4])
        try:
            while True:
                m = json.loads(await asyncio.wait_for(ws.recv(), 0.2))
                if m.get('method') == 'Runtime.exceptionThrown':
                    excs.append(m['params'])
        except asyncio.TimeoutError:
            pass
        return not fails


ok = False
try:
    ok = asyncio.run(main())
finally:
    try:
        srv.terminate(); srv.wait(timeout=10)
    except Exception:  # noqa: BLE001
        pass
    try:
        edge.terminate(); edge.wait(timeout=10)
    except Exception:  # noqa: BLE001
        pass

if not ok:
    print('\nFAIL %d 项: %s' % (len(fails), ' / '.join(fails)))
    sys.exit(1)
print('\nPASS')
