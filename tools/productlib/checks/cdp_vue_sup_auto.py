# -*- coding: utf-8 -*-
"""CDP 实跑：④ 每槽一张 + ⑦ 固定叙事顺序（2026-10-27 老板口径）。

老板原话：「选图中的监装图片，分为两部分，报告里的第④章，固定为
空柜/柜侧/封条/锁门四个，每个只选一张。报告最后第⑦张，则为车头1张/
有柜号的侧面1张/两个侧面/空柜照片三张/装柜过程（张数不一定）/锁门一张，
并按这个顺序进行生成，其中装柜过程按照片时间顺序排列。」

覆盖点：
  · ④ 只渲染 4 个柜况槽，每槽自动选一张（最新那张），点别的=替换、
    点已选=这一类留空（报告④该格空着，不回落自动）
  · ⑦ 按槽位顺序渲染 7 档（车头/带柜号/其他侧面/空柜/装柜过程/其他/锁门），
    每档张数上限由后端下发：车头 1、带柜号 1、其他侧面 2、空柜 3、
    装柜过程不限、锁门 3
  · 满员再点新的 = 挤掉同档最早加的那张（勾新的自动替换旧的）
  · 落盘：conds 每槽 ≤1；trucks 顺序 = 槽位顺序 + 槽内拍摄时间升序
  · 刷新恢复、恢复自动、全程无 JS 异常

fixture（柜 VSUP，清单 1 行只为准入），21 张监装照，时间刻意错开：
  ④/⑦ 共用：seal_a 12:00 seal_b 11:00（封条）
            emp1 08:30 emp2 08:40 emp3 08:50 emp4 09:00（空柜，④取最新=emp4）
            sno1 09:10 sno2 09:20（柜侧·带柜号）
            sot0 09:05 sot1 09:30 sot2 09:40（柜侧·其他侧面，④取最新=sot2，
              ⑦ 只取最早两张 sot0/sot1 —— 老板口径「带柜号 1 张 + 其他侧面 2 张」）
            lk2 17:40 lk3 17:50 lk1 18:00（锁门，2026-12-12 老板：要 3 张进报告）
  ⑦ 专有：t1 12:00 t2 11:00 t3 10:00（车头，取最早=t3）
          ld1 14:00 ld3 14:10 ld2 14:20（装柜过程，按时间序）
          ot1 16:00（其他）

⚠️ 隔离实例 8814 / CDP 9374（与 picks_groups 的 8812/9372 错开）。
   evaluate 顶层 const 跨调用残留，表达式包 IIFE。
跑法：python tools/productlib/checks/cdp_vue_sup_auto.py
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
PORT = int(os.environ.get('PL_PORT', '8814'))
CDP_PORT = int(os.environ.get('PL_CDP', '9374'))
HOME = os.path.join(tempfile.gettempdir(), 'pl_cdp_supauto_edge')
DBHOME = os.path.join(tempfile.gettempdir(), 'pl_cdp_supauto_db')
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
    b = '----plsup' + str(int(time.time()))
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


def split_blocks(blocks):
    """把 sup 面板的 .wcai-item 快照拆成 (④ 四槽, ⑦ 若干档)。
    判据是头部那句 hint（'报告④ · …' / '报告⑦ 第 N 档 …'）——
    DOM 里没有别的稳定标记，按文字分最省事且不依赖顺序。"""
    cond = [b for b in blocks if '报告④' in (b.get('hint') or '')]
    truck = [b for b in blocks if '报告⑦' in (b.get('hint') or '')]
    return cond, truck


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

# ── 清单（真 Excel，1 行；预检不上传 —— 本 e2e 只测监装 tab）──
import openpyxl  # noqa: E402
from PIL import Image  # noqa: E402
import sqlite3  # noqa: E402

tmpd = os.path.join(tempfile.gettempdir(), 'pl_supauto')
shutil.rmtree(tmpd, ignore_errors=True)
os.makedirs(tmpd)
xlsx = os.path.join(tmpd, 'list.xlsx')
wb = openpyxl.Workbook()
ws0 = wb.active
ws0.append(['code', 'name', 'spec', 'package_no', 'order_qty'])
ws0.append(['S001', '监装自动选测试品', '10*10*10', 'CTN-1', 1])
wb.save(xlsx)


def jpg(name, seed):
    """随机像素真 jpg —— 纯色图 quality 88 会把相近的种子压成同一串字节，
    入库按内容 hash 去重后只留 1 张（2026-10-27 本脚本踩过：19 张只进 3 张，
    候选全空、断言连环假红）。"""
    import random
    p = os.path.join(tmpd, name)
    rnd = random.Random(seed)
    im = Image.new('RGB', (240, 180))
    im.putdata([(rnd.randrange(256), rnd.randrange(256), rnd.randrange(256))
                for _ in range(240 * 180)])
    im.save(p, 'JPEG', quality=88)
    return p


# ── fixture：21 张监装照（时间刻意错开，⑦ 的档内顺序/上限才测得出）──
PLAN = [
    ('seal_a.jpg', '2026-10-01T12:00:00', 'container_seal'),
    ('seal_b.jpg', '2026-10-01T11:00:00', 'container_seal'),
    ('t1.jpg', '2026-10-01T12:00:00', 'truck_head'),
    ('t2.jpg', '2026-10-01T11:00:00', 'truck_head'),
    ('t3.jpg', '2026-10-01T10:00:00', 'truck_head'),
    ('sno1.jpg', '2026-10-01T09:10:00', 'container_side_no'),
    ('sno2.jpg', '2026-10-01T09:20:00', 'container_side_no'),
    ('sot0.jpg', '2026-10-01T09:05:00', 'container_side_other'),
    ('sot1.jpg', '2026-10-01T09:30:00', 'container_side_other'),
    ('sot2.jpg', '2026-10-01T09:40:00', 'container_side_other'),
    ('emp1.jpg', '2026-10-01T08:30:00', 'empty_container'),
    ('emp2.jpg', '2026-10-01T08:40:00', 'empty_container'),
    ('emp3.jpg', '2026-10-01T08:50:00', 'empty_container'),
    ('emp4.jpg', '2026-10-01T09:00:00', 'empty_container'),
    ('ld1.jpg', '2026-10-01T14:00:00', 'loading_process'),
    ('ld3.jpg', '2026-10-01T14:10:00', 'loading_process'),
    ('ld2.jpg', '2026-10-01T14:20:00', 'loading_process'),
    ('ot1.jpg', '2026-10-01T16:00:00', 'other'),
    ('lk2.jpg', '2026-10-01T17:40:00', 'container_lock'),
    ('lk3.jpg', '2026-10-01T17:50:00', 'container_lock'),
    ('lk1.jpg', '2026-10-01T18:00:00', 'container_lock'),
]

code, c = _req('POST', '/api/containers',
               {'container_no': 'VSUP', 'seal_no': 'S', 'inspector': 'cdp'})
cid = (c or {}).get('id')
chk('0 建柜 VSUP', bool(cid), cid)
code, r = post_file('/api/products/import', {'container_id': cid},
                    [('file', xlsx, os.path.basename(xlsx))])
chk('0b 导入清单 1 行', code == 200 and (r or {}).get('parsed') == 1,
    '%s %s' % (code, json.dumps(r, ensure_ascii=False)[:120]))

# ⚠️ 缩略图纯色 + 不同 seed：md5 互异，不会被内容 hash 去重（老坑）
files = [('files', jpg(n, hash(n) % 9973), n) for n, _ts, _k in PLAN]
code, r = post_file('/api/photos/upload', {'container_id': cid}, files)
chk('0c 上传 %d 张监装照' % len(PLAN),
    code == 200 and (r or {}).get('added') == len(PLAN),
    '%s %s' % (code, json.dumps(r, ensure_ascii=False)[:120]))

con = sqlite3.connect(os.path.join(DBHOME, 'productlib.db'))
rows = con.execute('SELECT id, file FROM photos').fetchall()
by_name = {os.path.basename(f): i for i, f in rows}
if len(rows) != len(PLAN):
    print('[FAIL] 照片数不符：%d != %d' % (len(rows), len(PLAN)))
    sys.exit(1)
for nm, ts, _k in PLAN:
    con.execute('UPDATE photos SET photo_usage=?, taken_at=? WHERE id=?',
                ('监装', ts, by_name[nm]))
for nm, _ts, k in PLAN:
    con.execute('UPDATE photos SET supervision_tag=?, sup_tag_confirmed=1'
                ' WHERE id=?', (k, by_name[nm]))
con.commit()
con.close()

# ── 后端口径预演（UI 断言的对照真值）──
sp = _req('GET', '/api/containers/%s/supervision-photos' % cid)[1] or {}
sl = {s['key']: s for s in (sp.get('slots') or [])}
cond_keys = [s['key'] for s in (sp.get('slots') or []) if s['section'] == 'cond']
truck_keys = [s['key'] for s in (sp.get('slots') or []) if s['section'] == 'truck']
chk('1 后端槽位：④ 四槽 + ⑦ 七档，顺序固定',
    cond_keys == ['empty_container', 'container_side', 'container_seal',
                  'container_lock']
    and truck_keys == ['truck_head', 'side_no', 'side_other',
                       'empty_container', 'loading_process', 'other',
                       'container_lock'],
    (cond_keys, truck_keys))
chk('1b 候选数与上限：空柜4/车头3/带柜号2/其他侧面5（3 原生 + 2 张'
    '「标成带柜号」的兜底指认候选）/锁门3；车头 cap1、其他侧面 cap2、'
    '空柜 cap3、锁门 cap3、装柜过程不限',
    len(sl['empty_container']['items']) == 4
    and len(sl['truck_head']['items']) == 3
    and len(sl['side_no']['items']) == 2
    and len(sl['side_other']['items']) == 5
    and sum(1 for p in sl['side_other']['items']
            if p.get('auto') is False) == 2
    and len(sl['container_lock']['items']) == 3
    and sl['truck_head']['cap'] == 1 and sl['side_other']['cap'] == 2
    and sl['empty_container']['cap'] == 3
    and sl['container_lock']['cap'] == 3
    and sl['loading_process']['cap'] is None,
    {k: (len(v['items']), v['cap']) for k, v in sl.items()})

# ── 第 2 柜：3 张「未分侧」的柜侧老照片（2026-10-28 老板现场 M 柜同款）──
# 老板：这 3 张要「有柜号的侧面 1 张 + 其他侧面 2 张」，可它们只标了
# container_side（未分哪一侧）。系统不猜 —— 「带柜号」档给位置让老板点，
# 点了 = 人工确认细分。这一柜专门验这条链路。
code, c2 = _req('POST', '/api/containers', {'container_no': 'VSUP2'})
cid2 = (c2 or {}).get('id')
chk('0d 建柜 VSUP2（未分侧侧面照场景）', bool(cid2), cid2)
PLAN2 = [('sd1.jpg', '2026-10-02T09:00:00'),
         ('sd2.jpg', '2026-10-02T09:10:00'),
         ('sd3.jpg', '2026-10-02T09:20:00')]
code, r = post_file('/api/photos/upload', {'container_id': cid2},
                    [('files', jpg(n, hash('v2' + n) % 9973), n)
                     for n, _ts in PLAN2])
chk('0e 上传 3 张未分侧侧面照', code == 200 and (r or {}).get('added') == 3,
    '%s %s' % (code, json.dumps(r, ensure_ascii=False)[:120]))
con = sqlite3.connect(os.path.join(DBHOME, 'productlib.db'))
by2 = {os.path.basename(f): i for i, f in con.execute(
    'SELECT p.id, p.file FROM photos p JOIN batches b ON b.id=p.batch_id'
    ' WHERE b.container_id=?', (cid2,))}
for nm, ts in PLAN2:
    con.execute('UPDATE photos SET photo_usage=?, taken_at=?, supervision_tag=?,'
                ' sup_tag_confirmed=1 WHERE id=?',
                ('监装', ts, 'container_side', by2[nm]))
con.commit()
con.close()
sp2 = _req('GET', '/api/containers/%s/supervision-photos' % cid2)[1] or {}
sl2 = {s['key']: s for s in (sp2.get('slots') or [])}
chk('0f 后端：3 张未分侧照片都成「带柜号」档的兜底候选（auto=False）',
    {p['photo_id'] for p in sl2['side_no']['items']} == set(by2.values())
    and all(p.get('auto') is False for p in sl2['side_no']['items']),
    [(p['photo_id'], p.get('auto')) for p in sl2['side_no']['items']])
chk('0g 后端：同一批在「其他侧面」档是原生候选（auto=True、cap 2）',
    {p['photo_id'] for p in sl2['side_other']['items']} == set(by2.values())
    and all(p.get('auto') is True for p in sl2['side_other']['items'])
    and sl2['side_other']['cap'] == 2,
    [(p['photo_id'], p.get('auto')) for p in sl2['side_other']['items']])
sn_first = sl2['side_no']['items'][0]['photo_id']    # UI 里点的是第 1 张

edge = subprocess.Popen(
    [EDGE, '--headless=new', '--disable-gpu', '--no-sandbox',
     '--no-proxy-server',
     '--remote-debugging-port=%d' % CDP_PORT, '--user-data-dir=' + HOME,
     '--window-size=1500,1100', BASE + '/app/containers/%s/picks' % cid],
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

        # sup tab 快照：每块 {label, hint, shots:[{rec,pick,off}]}
        # hint 取**全部** .faint 拼接 —— 档头可能有两段说明（槽位张数 + 未分侧提示）
        SNAP = """(()=>{const out=[];
          document.querySelectorAll('.wpane-sup .wcai-item').forEach(it=>{
            const hint=[...it.querySelectorAll('.wcai-head .faint')]
              .map(x=>x.innerText||'').join(' ');
            const g={label:(it.querySelector('.code')||{}).innerText||'',
                     hint:hint.trim(), shots:[]};
            it.querySelectorAll('.wcai-shot').forEach(s=>{
              const r=s.querySelector('.rec');
              g.shots.push({rec:r?(r.innerText||'').trim():'',
                            pick:s.classList.contains('pick'),
                            off:s.classList.contains('off')});});
            out.push(g);});
          return JSON.stringify(out);})()"""

        async def snap():
            s = await js(SNAP)
            return json.loads(s) if str(s).startswith('[') else []

        def blk(arr, i):
            """取第 i 块；缺失时给空壳 —— 缺块本身由别的断言报，别在这里
            IndexError 崩掉后面所有用例（2026-10-27 踩过：一次崩掉 6 条）。"""
            return arr[i] if i < len(arr) else {'label': '?', 'hint': '',
                                                'shots': []}

        def click_shot(block_i, shot_i):
            return ("document.querySelectorAll('.wpane-sup .wcai-item')[%d]"
                    ".querySelectorAll('.wcai-shot')[%d].click()"
                    % (block_i, shot_i))

        await cmd('Runtime.enable')
        await cmd('Page.enable')
        await cmd('Emulation.setDeviceMetricsOverride',
                  {'width': 1500, 'height': 1100, 'deviceScaleFactor': 1,
                   'mobile': False})

        # 切到监装 tab（radio 第二个）
        await wait("document.querySelectorAll('.ptab-seg .el-radio-button').length >= 2", 15)
        await js("document.querySelectorAll('.ptab-seg .el-radio-button')[1].click()")
        n = await wait("document.querySelectorAll('.wpane-sup .wcai-item').length >= 10", 25)
        chk('2 监装 tab 渲染出 11 块（④4 + ⑦7）', bool(n), n)

        s1 = await snap()
        cond, truck = split_blocks(s1)
        chk('2b ④ 四块 / ⑦ 七块，顺序 = 空柜/柜侧/封条/锁门 → 车头…锁门',
            len(cond) == 4 and len(truck) == 7
            and [b['label'] for b in cond] == ['空柜', '柜侧', '封条', '锁门']
            and truck[0]['label'] == '卡车头'
            and truck[6]['label'] == '锁门',
            [b['label'] for b in s1])

        # ── 3 自动值：④ 每槽一张（最新）、⑦ 按档位上限与顺序 ──
        chk('3a ④ 每槽恰好一张已选，且标「自动」',
            all(sum(1 for x in b['shots'] if x['pick']) == 1
                and any(x['rec'] == '自动' for x in b['shots']) for b in cond),
            [(b['label'], sum(1 for x in b['shots'] if x['pick'])) for b in cond])
        chk('3b ④ 空柜选的是最新那张 emp4（候选升序 → 最后一张）',
            blk(cond, 0)['shots'] and blk(cond, 0)['shots'][-1]['pick']
            and blk(cond, 0)['shots'][-1]['rec'] == '自动',
            cond[0]['shots'])
        chk('3c ④ 柜侧池子三档合并（5 张候选），取最新 sot2（最后一张）',
            blk(cond, 1)['shots'] and blk(cond, 1)['shots'][-1]['pick']
            and len(blk(cond, 1)['shots']) == 5,
            cond[1]['shots'])
        picks_per = [sum(1 for x in b['shots'] if x['pick']) for b in truck]
        chk('3d ⑦ 各档已选张数 = 1/1/2/3/3/1/3', picks_per == [1, 1, 2, 3, 3, 1, 3],
            picks_per)
        chk('3e ⑦ 全部已选的都标「自动」',
            all(x['rec'] == '自动' for b in truck for x in b['shots'] if x['pick']),
            [(b['label'], [x['rec'] for x in b['shots']]) for b in truck])

        # ── 4 ④ 单选：点第 2 张 → 替换；再点它 → 留空 ──
        # 封条槽是第 3 块（索引 2），两张候选按**时间升序**：
        # shot0=seal_b(11:00)、shot1=seal_a(12:00，自动选的最新那张)。
        # 点没被自动选的那张（shot0）才是「替换」；点 shot1 等于取消。
        await js(click_shot(2, 0))
        await sleep(0.8)
        s2 = await snap()
        cond2, _ = split_blocks(s2)
        seal = blk(cond2, 2)['shots']
        chk('4a ④ 点另一张 → 只选它（✓④），原来的自动那张变「已取消」',
            sum(1 for x in seal if x['pick']) == 1
            and seal[0]['pick'] and seal[0]['rec'] == '✓④'
            and seal[1]['rec'] == '已取消' and seal[1]['off'], seal)
        await js(click_shot(2, 0))
        await sleep(0.8)
        s3 = await snap()
        cond3, _ = split_blocks(s3)
        seal3 = blk(cond3, 2)['shots']
        chk('4b ④ 再点已选那张 → 这一类留空（0 张已选，报告④该格空着）',
            sum(1 for x in seal3 if x['pick']) == 0, seal3)

        # ── 5 ⑦ 满员再点 = 挤掉一张（空柜 cap 3，4 张候选）──
        # .wcai-item 总索引：④ 占 0..3，⑦ 从 4 起（车头4/带柜号5/另一侧6/
        # 空柜7/装柜过程8/其他9/锁门10）。
        # 空柜块 DOM 按**时间升序**：shot0=emp1(08:30)/shot1=emp2/shot2=emp3/
        # shot3=emp4(09:00)。自动选的是最早三张 —— 点 **shot3（没选的第 4 张）**
        # 才是「满员再点新的」；点已选的那张等于再取消一次（2026-10-27 踩过）。
        await js(click_shot(7, 3))
        await sleep(0.8)
        s4 = await snap()
        _, truck4 = split_blocks(s4)
        emp = blk(truck4, 3)['shots']
        chk('5 ⑦ 空柜已满 3 张再点第 4 张 → 仍是 3 张（挤掉一张）',
            sum(1 for x in emp if x['pick']) == 3, emp)
        chk('5b 新点的 emp4 进去了（✓⑦）、被挤掉的那张标「已取消」',
            emp[3]['pick'] and emp[3]['rec'] == '✓⑦'
            and emp[0]['rec'] == '已取消' and emp[0]['off'], emp)

        # ── 6 ⑦ 车头 cap 1：点第 2 张 → 只剩它 ──
        await js(click_shot(4, 1))
        await sleep(0.8)
        s5 = await snap()
        _, truck5 = split_blocks(s5)
        head = blk(truck5, 0)['shots']
        chk('6 ⑦ 车头点第 2 张 → 只选它（cap=1 自动替换）',
            sum(1 for x in head if x['pick']) == 1
            and head[1]['pick'] and head[1]['rec'] == '✓⑦', head)

        # ── 7 落盘：conds 每槽 ≤1；trucks 顺序 = 槽位顺序 + 档内时间升序 ──
        ls = await js("""(()=>{const k=Object.keys(localStorage)
            .find(x=>x.indexOf('wizPicksSup:')===0);
            return k?k+'='+localStorage.getItem(k):'';})()""")
        chk('7 真动过 → localStorage 键落盘', 'wizPicksSup:' in str(ls),
            str(ls)[:120])
        try:
            payload = json.loads(str(ls).split('=', 1)[1])
        except Exception:  # noqa: BLE001
            payload = {}
        x_tr = payload.get('trucks') or []
        x_cond = payload.get('conds') or {}
        chk('7b 落盘 conds 每槽 ≤1 张',
            all(len(v or []) <= 1 for v in x_cond.values()), x_cond)
        chk('7c 落盘 trucks 顺序 = 槽位顺序（车头→带柜号→…→锁门）',
            x_tr[:2] == [by_name['t2.jpg'], by_name['sno1.jpg']]
            and x_tr[-1] == by_name['lk1.jpg'], x_tr)
        chk('7d 装柜过程按时间升序（ld1 14:00 → ld3 14:10 → ld2 14:20）',
            [i for i in x_tr if i in (by_name['ld1.jpg'], by_name['ld2.jpg'],
                                      by_name['ld3.jpg'])]
            == [by_name['ld1.jpg'], by_name['ld3.jpg'], by_name['ld2.jpg']], x_tr)

        # ── 8 刷新恢复 ──
        await cmd('Page.reload')
        await wait("document.querySelectorAll('.ptab-seg .el-radio-button').length >= 2", 25)
        await js("document.querySelectorAll('.ptab-seg .el-radio-button')[1].click()")
        await wait("document.querySelectorAll('.wpane-sup .wcai-item').length >= 10", 25)
        s6 = await snap()
        cond6, truck6 = split_blocks(s6)
        chk('8 刷新后人工改动还原（封条槽 0 张已选 / 车头第 2 张 ✓⑦）',
            sum(1 for x in blk(cond6, 2)['shots'] if x['pick']) == 0
            and len(blk(truck6, 0)['shots']) > 1
            and blk(truck6, 0)['shots'][1]['pick'],
            (blk(cond6, 2)['shots'], blk(truck6, 0)['shots']))

        # ── 9 恢复自动 ──
        await js("""(()=>{const b=[...document.querySelectorAll(
            '.wpane-sup .wd-h .el-button')].find(x=>/恢复自动/.test(x.innerText));
            if(b){b.click();return 1}return 0})()""")
        await sleep(0.8)
        box = await js("document.querySelectorAll('.el-message-box').length")
        if box:
            await js("""(()=>{const b=[...document.querySelectorAll(
                '.el-message-box__btns .el-button')].pop();
                if(b){b.click();return 1}return 0})()""")
            await sleep(1.2)
        s7 = await snap()
        cond7, truck7 = split_blocks(s7)
        chk('9a 恢复自动 → ④ 四槽各回一张自动、⑦ 各档张数回基线',
            all(sum(1 for x in b['shots'] if x['pick']) == 1 for b in cond7)
            and [sum(1 for x in b['shots'] if x['pick']) for b in truck7]
            == [1, 1, 2, 3, 3, 1, 3],
            ([sum(1 for x in b['shots'] if x['pick']) for b in cond7],
             [sum(1 for x in b['shots'] if x['pick']) for b in truck7]))
        ls2 = await js("""(()=>{const k=Object.keys(localStorage)
            .find(x=>x.indexOf('wizPicksSup:')===0);
            return k?k:'';})()""")
        chk('9b 恢复自动 → localStorage 键消失', ls2 == '', ls2)

        # ── 11 未分侧老照片：点「带柜号」档那张 = 人工确认细分（2026-10-28）──
        await cmd('Page.navigate',
                  {'url': BASE + '/app/containers/%s/picks' % cid2})
        await wait("document.querySelectorAll('.ptab-seg .el-radio-button')"
                   ".length >= 2", 30)
        await js("document.querySelectorAll('.ptab-seg .el-radio-button')[1].click()")
        await wait("document.querySelectorAll('.wpane-sup .wcai-item').length >= 2", 25)
        s8 = await snap()
        b_no = next((b for b in s8 if '带柜号' in b['label']), None)
        b_ot = next((b for b in s8 if '其他侧面' in b['label']), None)
        chk('11a 未分侧的 3 张让「带柜号」档首次出现（以前整档不出现），'
            '且都标「未分侧」、都没被自动选中',
            b_no is not None and len(b_no['shots']) == 3
            and all(x['rec'] == '未分侧' for x in b_no['shots'])
            and sum(1 for x in b_no['shots'] if x['pick']) == 0, b_no)
        chk('11b 其他侧面档照旧：3 张候选、自动选 2 张',
            b_ot is not None and len(b_ot['shots']) == 3
            and sum(1 for x in b_ot['shots'] if x['pick']) == 2, b_ot)
        chk('11c 档头写明「点一张 = 确认它属于本档」',
            b_no is not None and '确认它属于本档' in (b_no['hint'] or ''),
            (b_no or {}).get('hint'))

        i_no = next((i for i, b in enumerate(s8) if '带柜号' in b['label']), -1)
        await js(click_shot(i_no, 0))
        await sleep(2.0)          # 写细分 + 重新拉候选
        con = sqlite3.connect(os.path.join(DBHOME, 'productlib.db'))
        t_now = con.execute('SELECT supervision_tag FROM photos WHERE id=?',
                            (sn_first,)).fetchone()
        con.close()
        chk('11d 点它 = 人工确认细分（写 container_side_no，不是系统猜的）',
            bool(t_now) and t_now[0] == 'container_side_no', t_now)

        s9 = await snap()
        b_no9 = next((b for b in s9 if '带柜号' in b['label']), None)
        b_ot9 = next((b for b in s9 if '其他侧面' in b['label']), None)
        chk('11e 它进了「带柜号」档并标「自动」，另外 2 张仍是未分侧兜底',
            b_no9 is not None
            and sum(1 for x in b_no9['shots'] if x['pick']) == 1
            and any(x['rec'] == '自动' for x in b_no9['shots'])
            and sum(1 for x in b_no9['shots'] if x['rec'] == '未分侧') == 2,
            b_no9)
        chk('11f 其他侧面档自动补满 2 张、不含它（它只剩下兜底身份）→ '
            '侧面照合计 1+2 = 3 张',
            b_ot9 is not None and len(b_ot9['shots']) == 3
            and sum(1 for x in b_ot9['shots'] if x['pick']) == 2
            and sum(1 for x in b_ot9['shots'] if x['rec'] == '待指认') == 1,
            b_ot9)
        sp3 = _req('GET', '/api/containers/%s/supervision-photos' % cid2)[1] or {}
        sl3 = {s['key']: s for s in (sp3.get('slots') or [])}
        chk('11g 后端复核：带柜号档自动池就它一张、其他侧面池 2 原生 + 1 兜底',
            [p['photo_id'] for p in sl3['side_no']['items']
             if p.get('auto') is not False] == [sn_first]
            and len(sl3['side_other']['items']) == 3
            and [p['photo_id'] for p in sl3['side_other']['items']
                 if p.get('auto') is False] == [sn_first],
            ([p['photo_id'] for p in sl3['side_no']['items']
              if p.get('auto') is not False],
             [(p['photo_id'], p.get('auto'))
              for p in sl3['side_other']['items']]))

        # ── 12 反方向：「其他侧面」档也能把标成带柜号的照片指认成另一面
        #     （2026-10-28 老板：MRSU2065286 4 张全标带柜号，其他侧面选不了）──
        hit = await js("""(()=>{const it=[...document.querySelectorAll(
            '.wpane-sup .wcai-item')].find(x=>/其他侧面/.test(
              ((x.querySelector('.code')||{}).innerText)||''));
            if(!it) return 'no-block';
            const sh=[...it.querySelectorAll('.wcai-shot')]
              .find(s=>s.querySelector('.rec.undecided'));
            if(!sh) return 'no-shot';
            const m=/\\/thumb\\/([^?"']+)/.exec(
              (sh.querySelector('img')||{}).src||'');
            sh.click();
            return m ? m[1] : 'no-id';})()""")
        await sleep(2.2)
        chk('12a 其他侧面档里出现「待指认」候选（以前整档没有可选照片）',
            hit not in ('no-block', 'no-shot', 'no-id'), hit)
        con = sqlite3.connect(os.path.join(DBHOME, 'productlib.db'))
        t_ot = con.execute('SELECT supervision_tag FROM photos WHERE id=?',
                           (hit,)).fetchone()
        con.close()
        chk('12b 点它 = 人工确认它是「另一面」（写 container_side_other）',
            bool(t_ot) and t_ot[0] == 'container_side_other', t_ot)
        sp4 = _req('GET', '/api/containers/%s/supervision-photos' % cid2)[1] or {}
        sl4 = {s['key']: s for s in (sp4.get('slots') or [])}
        chk('12c 后端：它挪出带柜号档（一张图不会同时占两档），'
            '其他侧面自动池里是它',
            all(p['photo_id'] != hit for p in sl4['side_no']['items']
                if p.get('auto') is not False)
            and any(p['photo_id'] == hit and p.get('auto') is not False
                    for p in sl4['side_other']['items']),
            ([(p['photo_id'], p.get('auto')) for p in sl4['side_no']['items']],
             [(p['photo_id'], p.get('auto')) for p in sl4['side_other']['items']]))

        # ── 13 图片详情：「监装细分」下拉必须能选到两个新细分
        #     （2026-10-28 老板：详情里显示成原文 container_side_no、下拉里没有）
        await cmd('Page.navigate', {'url': BASE + '/app/photos'})
        await wait("document.querySelectorAll('.shot').length >= 1", 30)
        await js("document.querySelector('.shot').click()")
        await wait("!!document.querySelector('.dw-right')", True)
        opened = await js("""(()=>{const rows=[...document.querySelectorAll(
            '.dw-right .kv')];
            const row=rows.find(r=>((r.querySelector('.k')||{}).innerText||'')
              .trim()==='监装细分');
            if(!row) return 'no-row';
            const inp=row.querySelector('input');
            if(!inp) return 'no-input';
            inp.click(); return 'opened';})()""")
        await sleep(1.0)
        opts = await js("""[...document.querySelectorAll('.el-select-dropdown__item')]
            .filter(x=>x.offsetParent!==null).map(x=>x.textContent.trim())""")
        chk('13a 详情「监装细分」下拉打开', opened == 'opened', opened)
        chk('13b 下拉含「柜侧·带柜号 / 柜侧·其他侧面」（以前只有老的 7 项，'
            '这两个选了也存不上）',
            isinstance(opts, list) and '柜侧·带柜号' in opts
            and '柜侧·其他侧面' in opts, opts)
        picked = await js("""(()=>{const o=[...document.querySelectorAll(
            '.el-select-dropdown__item')].filter(x=>x.offsetParent!==null)
            .find(x=>x.textContent.trim()==='柜侧·其他侧面');
            if(!o) return 'missing'; o.click(); return 'clicked';})()""")
        await sleep(2.5)
        shown = await js("""(()=>{const rows=[...document.querySelectorAll(
            '.dw-right .kv')];
            const row=rows.find(r=>((r.querySelector('.k')||{}).innerText||'')
              .trim()==='监装细分');
            if(!row) return 'no-row';
            const txt=(row.innerText||'').replace(/\\s+/g,'');
            if(txt.indexOf('柜侧·其他侧面')>=0) return '柜侧·其他侧面';
            return txt.slice(0, 40);})()""")
        chk('13c 选了就回显「柜侧·其他侧面」（不再显示原文键名）',
            picked == 'clicked' and shown == '柜侧·其他侧面', (picked, shown))

        chk('10 全程无 JS 运行时异常', not excs, excs[:3])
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
