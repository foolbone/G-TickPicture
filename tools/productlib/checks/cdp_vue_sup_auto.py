# -*- coding: utf-8 -*-
"""CDP 实跑：④选图监装「自动选的基础上手动改」（2026-10-25 老板新需求）。

老板原话：「选图里的监装照片，可以在自动选的基础上，手动修改，而不是
自动和手动二选一」。

覆盖点：
  · 进④监装 tab：自动值**呈现成已选**（④每类最新一张 / ⑦全部），
    不是「不动=看不见、一动=只剩手选的」二选一
  · 三层态角标：自动（自动来的还在）/ ✓④⑦（手动加的）/ 已取消（自动被撤）
  · 在自动值上增删：点自动的⑦ → 「已取消」；点没选的④ → ✓④
  · 落盘与刷新恢复：localStorage 键存在（真动过），刷新后状态还原
  · 「恢复自动」：清掉人工指定，回到全自动态，键消失
  · 全程无 JS 异常

fixture（柜 VSUP，清单 1 行只为准入）：
  cond  container_seal   seal_a 12:00（最新=自动）/ seal_b 11:00
  truck truck_head       t1 12:00 / t2 11:00 / t3 10:00（全部=自动）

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


def pair(s):
    """按 index 定位两个组：组序 = schema.CONTAINER_CONDITION_TAGS +
    TRUCK_PICTURE_TAGS（store.supervision_photos_of 的 groups 构建顺序），
    且空组被前端 filter —— fixture 只造一个 cond tag + 一个 truck tag，
    DOM 第一个 .wcai-item 必为 ④cond 组、第二个必为 ⑦truck 组。
    ⚠️ 不能按 label 文本匹配：DOM label 是 schema.SUPERVISION_TAGS 的中文
    显示名（封条（铅封及装在柜门上）/ 卡车头/车牌号），不是 tag key。
    组缺失或 shot 数不够时返回 None —— 调用方 `have and ...` 短路判 False，
    不 IndexError 崩掉后面的用例。⚠️ 不能用补位空 shot 兜底：会污染
    len()/all() 长度断言（2026-10-25 踩过：补位条让 3a/3c/4a/6/7a 全假红，
    真实 DOM 状态其实全对）。"""
    def safe(g, n):
        if not g or len(g.get('shots') or []) < n:
            return None
        return g
    return (safe(s[0] if len(s) > 0 else None, 2),
            safe(s[1] if len(s) > 1 else None, 3))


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
    p = os.path.join(tmpd, name)
    Image.new('RGB', (1200, 900), (seed, 120, 190)).save(p, 'JPEG', quality=88)
    return p


code, c = _req('POST', '/api/containers',
               {'container_no': 'VSUP', 'seal_no': 'S', 'inspector': 'cdp'})
cid = (c or {}).get('id')
chk('0 建柜 VSUP', bool(cid), cid)
code, r = post_file('/api/products/import', {'container_id': cid},
                    [('file', xlsx, os.path.basename(xlsx))])
chk('0b 导入清单 1 行', code == 200 and (r or {}).get('parsed') == 1,
    '%s %s' % (code, json.dumps(r, ensure_ascii=False)[:120]))

# 6 张监装照：cond container_seal 2 张 + truck truck_head 3 张
files = [('files', jpg('seal_a.jpg', 30), 'seal_a.jpg'),
         ('files', jpg('seal_b.jpg', 60), 'seal_b.jpg'),
         ('files', jpg('t1.jpg', 90), 't1.jpg'),
         ('files', jpg('t2.jpg', 120), 't2.jpg'),
         ('files', jpg('t3.jpg', 150), 't3.jpg')]
code, r = post_file('/api/photos/upload', {'container_id': cid}, files)
chk('0c 上传 5 张监装照', code == 200 and (r or {}).get('added') == 5,
    '%s %s' % (code, json.dumps(r, ensure_ascii=False)[:120]))

con = sqlite3.connect(os.path.join(DBHOME, 'productlib.db'))
rows = con.execute('SELECT id, file FROM photos').fetchall()
by_name = {os.path.basename(f): i for i, f in rows}
assert len(rows) == 5, rows
for nm, ts in (('seal_a.jpg', '2026-10-01T12:00:00'),
               ('seal_b.jpg', '2026-10-01T11:00:00'),
               ('t1.jpg', '2026-10-01T12:00:00'),
               ('t2.jpg', '2026-10-01T11:00:00'),
               ('t3.jpg', '2026-10-01T10:00:00')):
    con.execute('UPDATE photos SET photo_usage=?, taken_at=? WHERE id=?',
                ('监装', ts, by_name[nm]))
con.execute("UPDATE photos SET supervision_tag=?, sup_tag_confirmed=1 WHERE id=?",
            ('container_seal', by_name['seal_a.jpg']))
con.execute("UPDATE photos SET supervision_tag=?, sup_tag_confirmed=1 WHERE id=?",
            ('container_seal', by_name['seal_b.jpg']))
for nm in ('t1.jpg', 't2.jpg', 't3.jpg'):
    con.execute("UPDATE photos SET supervision_tag=?, sup_tag_confirmed=1 WHERE id=?",
                ('truck_head', by_name[nm]))
con.commit()
con.close()

# ── 后端口径预演（UI 断言的对照真值）：cond 每类最新一张 / truck 全量 ──
sp = _req('GET', '/api/containers/%s/supervision-photos' % cid)[1] or {}
gs = {g['tag']: g for g in (sp.get('groups') or [])}
chk('1 后端候选：seal 组 2 张（seal_a 最新在前）、truck_head 组 3 张',
    len((gs.get('container_seal') or {}).get('items') or []) == 2
    and len((gs.get('truck_head') or {}).get('items') or []) == 3
    and (gs.get('container_seal') or {}).get('items', [{}])[0].get('photo_id')
    == by_name['seal_a.jpg'],
    {k: [p['photo_id'] for p in v.get('items', [])]
     for k, v in gs.items() if v.get('items')})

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

        # sup tab 快照：每组 [ {角标文本或'', pick, off} per shot ]
        SNAP = """(()=>{const out=[];
          document.querySelectorAll('.wpane-sup .wcai-item').forEach(it=>{
            const g={label:(it.querySelector('.code')||{}).innerText||'',
                     shots:[]};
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

        await cmd('Runtime.enable')
        await cmd('Page.enable')
        await cmd('Emulation.setDeviceMetricsOverride',
                  {'width': 1500, 'height': 1100, 'deviceScaleFactor': 1, 'mobile': False})

        # 切到监装 tab（radio 第二个）
        await wait("document.querySelectorAll('.ptab-seg .el-radio-button').length >= 2", 15)
        await js("document.querySelectorAll('.ptab-seg .el-radio-button')[1].click()")
        n = await wait("document.querySelectorAll('.wpane-sup .wcai-item').length >= 2", 20)
        chk('2 监装 tab 渲染出两个组', bool(n), n)

        # ── 3 自动值呈现成已选（不再是二选一）──
        s1 = await snap()
        cond, truck = pair(s1)
        have = bool(cond and truck)
        chk('3a ④seal 组 2 张、⑦truck_head 组 3 张',
            have and len(cond['shots']) == 2
            and len(truck['shots']) == 3, s1)
        chk('3b ④每类最新一张 = 自动（seal_a 带「自动」角标、seal_b 无）',
            have and cond['shots'][0]['rec'] == '自动'
            and cond['shots'][1]['rec'] == '', s1)
        chk('3c ⑦全部 = 自动（三张全带「自动」角标且全 pick）',
            have and all(
                x['rec'] == '自动' and x['pick'] for x in truck['shots']),
            s1)

        # ── 4 在自动值上手动改：取消一张⑦（t1）+ 加一张④（seal_b）──
        await js("document.querySelectorAll('.wpane-sup .wcai-item')[1]"
                 ".querySelectorAll('.wcai-shot')[0].click()")
        await sleep(1.0)
        await js("document.querySelectorAll('.wpane-sup .wcai-item')[0]"
                 ".querySelectorAll('.wcai-shot')[1].click()")
        await sleep(1.0)
        s2 = await snap()
        cond, truck = pair(s2)
        have = bool(cond and truck)
        chk('4a 取消一张⑦ → 「已取消」半透明（其余⑦仍自动）',
            have and truck['shots'][0]['rec'] == '已取消'
            and truck['shots'][0]['off']
            and not truck['shots'][0]['pick']
            and all(x['rec'] == '自动' for x in truck['shots'][1:]), s2)
        chk('4b 加一张④ → ✓④ mine（seal_a 仍自动）',
            have and cond['shots'][1]['rec'] == '✓④'
            and cond['shots'][1]['pick']
            and cond['shots'][0]['rec'] == '自动', s2)

        # ── 5 落盘：localStorage 键存在（真动过），内容 = 改后的显式列表 ──
        # ⚠️ 值里还有 auto 基线快照（三态恢复的凭据），t1 的 id 会合法出现
        # 在 auto.trucks 里 —— 查「t1 不在显式 trucks」不能对整个 JSON 串
        # 做 not in，必须解析后查数组（2026-10-25 踩过）。
        ls = await js("""(()=>{const k=Object.keys(localStorage)
            .find(x=>x.indexOf('wizPicksSup:')===0);
            return k?k+'='+localStorage.getItem(k):'';})()""")
        chk('5 真动过 → localStorage 键落盘', 'wizPicksSup:' in str(ls), ls)
        try:
            payload = json.loads(str(ls).split('=', 1)[1])
            x_trucks = payload.get('trucks') or []
            x_conds = (payload.get('conds') or {}).get('container_seal') or []
            x_auto = payload.get('auto') or {}
        except Exception:  # noqa: BLE001
            x_trucks, x_conds, x_auto = [], [], {}
        chk('5b 落盘显式列表：trucks 已去掉 t1、conds[seal] 有 seal_b',
            by_name['t1.jpg'] not in x_trucks
            and by_name['seal_b.jpg'] in x_conds, str(ls)[:200])
        chk('5c 落盘 auto 基线：⑦全量 3 张、④只 seal_a（不表态时的自动值）',
            sorted(x_auto.get('trucks') or [])
            == sorted(by_name[n] for n in ('t1.jpg', 't2.jpg', 't3.jpg'))
            and (x_auto.get('conds') or {}).get('container_seal')
            == [by_name['seal_a.jpg']], str(ls)[:200])

        # ── 6 刷新恢复 ──
        await cmd('Page.reload')
        await wait("document.querySelectorAll('.ptab-seg .el-radio-button').length >= 2", 25)
        await js("document.querySelectorAll('.ptab-seg .el-radio-button')[1].click()")
        await wait("document.querySelectorAll('.wpane-sup .wcai-item').length >= 2", 20)
        s3 = await snap()
        cond, truck = pair(s3)
        have = bool(cond and truck)
        chk('6 刷新后人工改动还原（t1 已取消 / seal_b ✓④ / 其余自动）',
            have and truck['shots'][0]['rec'] == '已取消'
            and all(x['rec'] == '自动' for x in truck['shots'][1:])
            and cond['shots'][1]['rec'] == '✓④'
            and cond['shots'][0]['rec'] == '自动', s3)

        # ── 7 恢复自动：确认弹窗 → 全自动态、键消失 ──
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
        s4 = await snap()
        cond, truck = pair(s4)
        have = bool(cond and truck)
        chk('7a 恢复自动 → 回到全自动态（t1 回「自动」、seal_b 无角标）',
            have and cond['shots'][0]['rec'] == '自动'
            and cond['shots'][1]['rec'] == ''
            and all(x['rec'] == '自动' and x['pick']
                    for x in truck['shots']), s4)
        ls2 = await js("""(()=>{const k=Object.keys(localStorage)
            .find(x=>x.indexOf('wizPicksSup:')===0);
            return k?k:'';})()""")
        chk('7b 恢复自动 → localStorage 键消失', ls2 == '', ls2)

        chk('8 全程无 JS 运行时异常', not excs, excs[:3])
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
