# -*- coding: utf-8 -*-
"""CDP 实跑：Vue 3 版柜作业 ③照片 / ④选图（深链 /app/containers/:cid/:step）。

覆盖点：
  ③ · 五档选项卡 + 徽章（待关联只算产品图）
  ③ · 左侧树（含「待确认细分」待办维）与往返筛选
  ③ · 治理面板：待治理计数 / 多任务轮询面板在位 / 失败诊断面板可恢复
  ③ · 监装细分待确认：树上计数 + 卡片操作行（标为监装 / 选细分 / 采用建议）
  ③ · 箱号分组（与五档互斥、共用同一份筛选）
  ③ · 批量条：勾选 → 标记无效 → 退出默认列表；改判分类
  ③ · 「更多 ▾」两个低频工具能打开（清理 / 重复图端点通）
  ④ · 统计条数字与后端 stats 同源
  ④ · 自动载编码池 + 检索（/api/report/lookup）
  ④ · 采用标记：点图 → 已选 N 张 → 步骤条摘要跟着变
  ④ · 监装候选：柜况④多选 / 卡车⑦多选；「恢复自动」清键
  ⑤ · picks 三态语义（动过才带键）端到端落到报告生成
  · 全程无 JS 异常

⚠️ 隔离实例 8805 / CDP 9365。evaluate 顶层 const 跨调用残留，表达式包 IIFE。
跑法：python tools/productlib/checks/cdp_vue_wizard34.py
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
PORT = int(os.environ.get('PL_PORT', '8827'))
CDP_PORT = int(os.environ.get('PL_CDP', '9387'))
# 🔴 profile 目录带 pid：固定目录 + 上次崩溃残留的 Edge 会让 rmtree 静默失败、
#    会话恢复把旧页面带回来（/json/list 抓到旧实例页面 → 新 PIDS 全 NOCARD）。
HOME = os.path.join(tempfile.gettempdir(), 'pl_cdp_vue34_edge_%d' % os.getpid())
DBHOME = os.path.join(tempfile.gettempdir(), 'pl_cdp_vue34_db')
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
    b = '----pl34' + str(int(time.time()))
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


def _kill_port(port):
    """清掉占用端口的残留 uvicorn：上次崩溃留下的会让新实例绑不上，
    测试悄悄打到旧库上假绿。netstat 中文表头是 GBK —— 按字节收再替换解码。"""
    try:
        out = subprocess.run(['netstat', '-ano'], capture_output=True).stdout
        for line in out.decode('utf-8', 'replace').splitlines():
            if (':%d ' % port) in line and 'LISTENING' in line:
                for pid in line.split():
                    if pid.isdigit():
                        subprocess.run(['taskkill', '/F', '/PID', pid],
                                       capture_output=True)
    except Exception:  # noqa: BLE001
        pass


_kill_port(PORT)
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

# ── 清单（真 Excel）──
import openpyxl  # noqa: E402

tmpd = os.path.join(tempfile.gettempdir(), 'pl_vue34')
shutil.rmtree(tmpd, ignore_errors=True)
os.makedirs(tmpd)
xlsx = os.path.join(tmpd, '清单.xlsx')
wb = openpyxl.Workbook()
ws0 = wb.active
ws0.append(['code', 'name', 'spec', 'package_no', 'order_qty'])
for i in range(1, 4):
    ws0.append(['P34%03d' % i, '测试品%d' % i, '10*10*10', 'CTN-%d' % i, i])
wb.save(xlsx)

# ── 照片：3 监装 + 5 预检产品图 ──
from PIL import Image  # noqa: E402

files = []
N = 8
for i in range(N):
    p = os.path.join(tmpd, 'P_%02d.jpg' % i)
    Image.new('RGB', (1200, 900), (60 + i * 20, 120, 190)).save(p)
    files.append(('files', p, os.path.basename(p)))

code, c = _req('POST', '/api/containers',
               {'container_no': 'V34', 'seal_no': 'S', 'inspector': 'cdp'})
cid = (c or {}).get('id')
chk('0 建柜', bool(cid), cid)
code, r = post_file('/api/products/import', {'container_id': cid},
                    [('file', xlsx, os.path.basename(xlsx))])
chk('0b 导入清单 3 行', code == 200 and (r or {}).get('parsed') == 3,
    '%s %s' % (code, json.dumps(r, ensure_ascii=False)[:120]))
code, r = post_file('/api/photos/upload', {'container_id': cid}, files)
chk('0c 上传 8 张', code == 200 and (r or {}).get('added') == N,
    '%s %s' % (code, json.dumps(r, ensure_ascii=False)[:120]))

d = http_json('/api/photos?container_id=%s&limit=50' % cid) or {}
pids = [x['id'] for x in (d.get('items') or [])]
for pid in pids[:3]:
    _req('PATCH', '/api/photos/%s/usage' % pid, {'usage': '监装'})

import sqlite3  # noqa: E402

con = sqlite3.connect(os.path.join(DBHOME, 'productlib.db'))
con.execute("UPDATE photos SET govern_state='done'")
con.execute("UPDATE photos SET photo_kind='scene' WHERE photo_usage='监装'")
# 用途也要落：只改 kind 不改 usage → 树上算「未分类」，且 picks.stats 命中口径也是按预检算
con.execute("UPDATE photos SET photo_usage='预检' WHERE IFNULL(photo_usage,'')<>'监装'")
con.execute("UPDATE photos SET photo_kind='label' WHERE IFNULL(photo_usage,'')<>'监装'")
con.execute("UPDATE photos SET supervision_tag='container_side' WHERE photo_usage='监装'")
# 前三张监装照：两張给细分（container_seal / truck_head），一张不给（→ 待确认）
# 关键：待确认判定是 sup_tag_confirmed=0，光给 supervision_tag 不算「已确认」，
# 否则三张监装照会全进待办（fixture 口径必须与后端一致）。
con.execute("UPDATE photos SET supervision_tag='container_side' "
            "WHERE photo_usage='监装' AND id=?", (pids[0],))
con.execute("UPDATE photos SET supervision_tag='truck_head' "
            "WHERE photo_usage='监装' AND id=?", (pids[1],))
con.execute("UPDATE photos SET sup_tag_confirmed=1 WHERE id IN (?,?)",
            (pids[0], pids[1]))
con.execute("UPDATE photos SET supervision_tag=NULL, sup_tag_confirmed=0 "
            "WHERE photo_usage='监装' AND id=?", (pids[2],))
con.execute("UPDATE photos SET carton_no='CTN-1' WHERE id=?", (pids[3],))
con.execute("UPDATE photos SET carton_no='CTN-1' WHERE id=?", (pids[4],))
con.execute("UPDATE photos SET vision_codes=? WHERE id=?",
            (json.dumps(['P34001']), pids[3]))
con.execute("UPDATE photos SET vision_codes=? WHERE id=?",
            (json.dumps(['P34002']), pids[4]))
# ④「命中」的真口径是 links（关联），不是 vision_codes（识别线索）——
# stats.with_photo 与 report_lookup 的 found 都走 links，fixture 必须建关联。
import time as _t  # noqa: E402
for code_norm, pid in (('P34001', pids[3]), ('P34002', pids[4])):
    con.execute("INSERT OR REPLACE INTO links"
                " (code_norm, photo_id, source, confidence, created_at)"
                " VALUES (?,?,?,?,?)",
                (code_norm, pid, 'manual', 1.0,
                 _t.strftime('%Y-%m-%dT%H:%M:%S')))
con.commit()
con.close()

# 待确认细分：pids[2]（监装 + 无细分）应进待办
pend = http_json('/api/containers/%s/supervision-pending' % cid) or {}
chk('0d 待确认细分待办 = 1 张', len(pend.get('items') or []) == 1,
    json.dumps(pend, ensure_ascii=False)[:160])

# ③④ 端到端基线：待关联 = 5 张产品图 - 2 张已建关联 = 3
#（监装照不进待关联队列；vision_codes 只是识别线索，不算关联）
ls = http_json('/api/photos/linkstate?container_id=%s' % cid) or {}
chk('0e 待关联=3（只有产品图进队列，且已关联的不算）', ls.get('unlinked') == 3,
    ls.get('unlinked'))
# ④ 命中口径基线：stats.with_photo 必须等于 lookup 的命中数（同源铁律）
st0 = container_picks = ((http_json('/api/containers/%s/progress' % cid) or {})
                         .get('steps', {}).get('picks', {}).get('stats') or {})
chk('0g picks.stats 与命中同源（with_photo=2）', st0.get('with_photo') == 2,
    json.dumps(st0, ensure_ascii=False)[:160])

sup = http_json('/api/containers/%s/supervision-photos' % cid) or {}
# 2026-10-27 起按槽位下发（slots，key=槽位键；柜侧槽是三档并集）
sl34 = {s['key']: len(s['items']) for s in (sup.get('slots') or [])}
chk('0f 监装候选分组（柜况/卡车都有）',
    sl34.get('container_side') == 1 and sl34.get('truck_head') == 1, sl34)

# 柜作业深链：/app/containers/<cid>/<step>（路由收敛后每柜每步唯一地址，
# 深链自带 cid，不再需要 localStorage 锚点 + ?step= 的老式入口）
DEEP = lambda step: BASE + '/app/containers/%s/%s' % (cid, step)
edge = subprocess.Popen(
    [EDGE, '--headless=new', '--disable-gpu', '--no-sandbox',
     '--no-proxy-server',
     '--remote-debugging-port=%d' % CDP_PORT, '--user-data-dir=' + HOME,
     '--window-size=1500,1100', DEEP('photos')],
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


async def main():
    if not http_json('/json/version', port=CDP_PORT, retries=40, timeout=3):
        print('[FAIL] 调试端口未就绪'); return False
    # 🔴 必须按本次 cid 匹配页面：残留 Edge 会把旧实例页面带回来，
    #    抓到旧页面 → 新 PIDS 全 NOCARD（假绿/假红家族病）。
    page = None
    for _ in range(40):
        page = next((t for t in (http_json('/json/list', port=CDP_PORT) or [])
                     if t.get('type') == 'page'
                     and ('/app/containers/%s/' % cid) in (t.get('url') or '')), None)
        if page:
            break
        await asyncio.sleep(0.5)
    if not page:
        print('[FAIL] 找不到 /app/containers/%s/ 的 page' % cid); return False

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
        # 深链自带 cid（路由收敛后柜/步都由 URL 承载）—— Edge 启动时已经落在
        # 目标步上，不再需要写 localStorage['plCid'] 锚点再导航。
        await asyncio.sleep(7.0)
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

        async def wait(fn, val, tries=40):
            for _ in range(tries):
                await asyncio.sleep(0.4)
                v = await js(fn)
                if v == val:
                    return v
            return await js(fn)

        import re as _re

        async def step_count():
            """步骤条④的「已选 N 张」——数字随采用/取消变，断言用差值不用绝对值
            （④/⑦ 的自动值会呈现成已选，绝对值随 fixture 漂）。"""
            t = str(await js(
                "(document.querySelectorAll('.wstep')[3]||{}).innerText||''"))
            m = _re.search(r'已选 (\d+) 张', t)
            return int(m.group(1)) if m else -1

        async def click_text(sel, label, exact=False):
            await js("""(()=>{const b=[...document.querySelectorAll(%s)]
                .find(x=>x.innerText.trim().%s(%s));
                if(b) b.click();})()"""
                     % (json.dumps(sel),
                        'startsWith' if not exact else '===',
                        json.dumps(label)))

        # ════ ③ 首屏 ════
        print('[DBG] body=', str(await js('document.body.innerText'))[:600], flush=True)
        print('[DBG] path=', await js('location.pathname+location.search'), flush=True)
        # ⚠️ 治理面板 2026-10-21 起搬进了**抽屉**（Wizard 持有 el-drawer，
        #    GovPanel 是 v-if="govOpen"）—— 不开抽屉直接查 .gov 必然是 null
        #    （断言 1/4 曾因此长期假红）。先点「照片治理」开抽屉。
        await click_text('button', '照片治理')
        await wait("!!document.querySelector('.gov')", True)
        chk('1 ③面板已渲染（治理面板 + 照片树）',
            await js("!!document.querySelector('.gov')&&document.querySelectorAll('.ptree-i').length>0") is True)
        n = await wait("document.querySelectorAll('.w-photos .shot').length", N)
        chk('2 ③网格 8 张', n == N, n)
        tabs = await wait("document.querySelectorAll('.w-photos .el-tabs__item').length", 5)
        chk('3 五档选项卡', tabs == 5, tabs)
        # 徽章与 /api/photos/linkstate 同源（不写死数字：上面建了 2 条 links）
        ls0 = http_json('/api/photos/linkstate?container_id=%s' % cid) or {}
        want_badge = str(ls0.get('unlinked'))
        badge = await wait("""(()=>{const t=[...document.querySelectorAll('.w-photos .el-tabs__item')];
            const un=t[2].innerText.replace(/\\D/g,''); return un||'';})()""", want_badge)
        chk('3b 待关联档徽章与 linkstate 同源', badge == want_badge,
            '%s vs 接口 %s' % (badge, want_badge))
        chk('4 治理面板显示待治理计数',
            '待治理' in str(await js("document.querySelector('.gov').innerText")),
            await js("document.querySelector('.gov').innerText"))

        # ── 2026-10-23 老板：「照片治理里没有重新全部治理、重新对失败的进行治理」──
        #    后端 reset / retry_failed 一直支持，缺的只是入口。这里钉死三个入口
        #    都在，并且「重跑失败的」的数字与 /api/stats.failed 同源。
        async def gov_btns():
            t = await js("""(()=>{const g=document.querySelector('.gov'); if(!g) return '[]';
                return JSON.stringify([...g.querySelectorAll('.gov-bar button')]
                  .map(b=>({t:(b.innerText||'').trim().replace(/\\s+/g,''),
                            d:!!b.disabled})));})()""")
            try:
                return json.loads(t or '[]')
            except Exception:  # noqa: BLE001
                return []

        gb = await gov_btns()
        names = [x['t'] for x in gb]
        chk('4b 治理面板三个入口都在（开始治理 / 重跑失败的 / 全部重跑）',
            any(n.startswith('开始治理') for n in names)
            and any(n.startswith('重跑失败的') for n in names)
            and any(n.startswith('全部重跑') for n in names), names)
        fbtn = next((x for x in gb if x['t'].startswith('重跑失败的')), None)
        chk('4c 当前 0 张失败 → 「重跑失败的」置灰、不显示数字',
            fbtn is not None and fbtn['d'] is True and '（' not in fbtn['t'], fbtn)

        # 造 1 张 failed：数字与可用态必须跟着变（口径 is_dup=0，与重跑范围同源）
        # ⚠️ 必须用 drawer 的关闭按钮：点遮罩不一定关得掉，而抽屉没关 =
        #    GovPanel 不卸载 = loadStats 不重跑 = 面板还是旧数字（假红来源，踩过）。
        await js("""(()=>{const b=document.querySelector('.el-drawer__close-btn');
            b&&b.click();})()""")
        closed = await wait("!!document.querySelector('.gov')", False)
        chk('4c2 抽屉能关掉（否则面板不重建，数字永远是旧的）',
            closed is False, closed)
        cn = sqlite3.connect(os.path.join(DBHOME, 'productlib.db'), timeout=30)
        # ⚠️ 必须挑 is_dup=0：stats.failed 与重跑范围都带 `AND is_dup=0`，
        #    挑到重复图会造出「库里 failed=1、面板显示 0」的假红（踩过一次）。
        cn.execute("UPDATE photos SET govern_state='failed'"
                   " WHERE id=(SELECT id FROM photos WHERE is_dup=0"
                   " ORDER BY id LIMIT 1)")
        cn.commit()
        cn.close()
        await click_text('button', '照片治理')
        await wait("!!document.querySelector('.gov')", True)
        gb2 = await gov_btns()
        fbtn2 = next((x for x in gb2 if x['t'].startswith('重跑失败的')), None)
        _diag = await js("""(()=>{const h=document.querySelector('.gov-head');
            return JSON.stringify({head:h?h.innerText:null,
              html:h?h.outerHTML.slice(0,240):null});})()""")
        chk('4d 有 1 张失败 → 按钮可用且带「（1）」',
            fbtn2 is not None and fbtn2['d'] is False and '（1）' in fbtn2['t'],
            '%s | /api/stats.failed=%s | %s'
            % (fbtn2, (http_json('/api/stats') or {}).get('failed'), _diag))
        # ⚠️ 这里**不点**「重跑失败的」：真启动治理会改照片状态（分类/关联/计数），
        #    后面 6/8/9/20 那批「监装 N 张」「待确认 N 张」立刻全红 —— 自己把自己的
        #    测试数据搅了（2026-10-23 实测）。参数链 retry_failed 的范围由后端
        #    单测覆盖，UI 这边只钉「入口在、数字同源、可用态对」。
        # 关掉抽屉（点遮罩）—— 别挡住后面网格/树上的点击断言
        await js("""(()=>{const m=document.querySelector('.el-overlay');
            if(m) m.click();})()""")
        await wait("!!document.querySelector('.gov')", False)

        # ── 2026-10-24 老板：「导入照片，目录要可以选择」──
        #    原来只能手打目录路径；现在弹窗里有「选择…」→ 本机目录浏览（/api/browse）。
        # ⚠️ click_text 是 startsWith 匹配，而按钮文案是「＋ 导入照片」——
        #    写 '导入照片' 点不中（弹窗根本没开，5a 只能看到空数组）。
        await click_text('button', '＋ 导入照片')
        await wait("!!document.querySelector('.el-dialog')", True)
        _dlg = """(()=>{const d=[...document.querySelectorAll('.el-dialog')]
            .find(x=>(x.innerText||'').includes('导入照片')); return d;})()"""
        _dlgdiag = await js("""(()=>{const ds=[...document.querySelectorAll('.el-dialog')];
            return JSON.stringify(ds.map(d=>({t:(d.innerText||'').replace(/\\s+/g,' ').slice(0,60),
              btns:[...d.querySelectorAll('button')].map(b=>(b.innerText||'').trim())})));})()""")
        chk('4e 导入照片弹窗有「选择…」目录按钮',
            await js("""(()=>{const d=[...document.querySelectorAll('.el-dialog')]
                .find(x=>(x.innerText||'').includes('导入照片'));
                return !!(d && [...d.querySelectorAll('button')]
                  .find(b=>(b.innerText||'').trim()==='选择…'));})()""") is True, _dlgdiag)
        await js("""(()=>{const d=[...document.querySelectorAll('.el-dialog')]
            .find(x=>(x.innerText||'').includes('导入照片'));
            const b=d && [...d.querySelectorAll('button')]
              .find(x=>(x.innerText||'').trim()==='选择…'); if(b) b.click();})()""")
        chk('4f 点「选择…」弹出本机目录选择器（逐级浏览，不是系统对话框）',
            await wait("!!document.querySelector('.dplist')", True, 12) is True)
        # 收尾：两层弹窗都关掉，别挡住后面的网格/树断言
        await js("""(()=>{const bs=[...document.querySelectorAll('.el-dialog__footer button')]
            .filter(x=>(x.innerText||'').trim()==='取消'); const b=bs[bs.length-1];
            b&&b.click();})()""")
        await asyncio.sleep(0.9)
        await js("document.querySelectorAll('.el-dialog__headerbtn').forEach(x=>x.click())")
        await asyncio.sleep(0.9)

        # 树：用途计数 + 待确认细分维度
        usage_counts = await js("""(()=>{const out={};
            const secs=document.querySelectorAll('.w-photos .ptree-sec');
            secs[0].querySelectorAll('.ptree-i').forEach(b=>{
              out[b.querySelector('.ptree-l').textContent]=
                b.querySelector('.ptree-n').textContent;});
            return JSON.stringify(out);})()""")
        chk('5 树用途计数（监装3/预检5）',
            json.loads(usage_counts or '{}') == {'监装': '3', '预检': '5'}, usage_counts)
        pend_txt = await js("""(()=>{const b=[...document.querySelectorAll('.w-photos .ptree-i')]
            .find(x=>x.querySelector('.ptree-l').textContent==='待确认细分');
            return b?b.querySelector('.ptree-n').textContent:'';})()""")
        chk('5b 树上有「待确认细分」= 1', pend_txt == '1', pend_txt)

        # 点树「监装」→ 3 张
        await js("""(()=>{const b=[...document.querySelectorAll('.w-photos .ptree-i')]
            .find(x=>x.querySelector('.ptree-l').textContent==='监装'); if(b) b.click();})()""")
        n_sup = await wait("document.querySelectorAll('.w-photos .shot').length", 3)
        chk('6 点「监装」→ 3 张', n_sup == 3, n_sup)
        # 再点取消 → 回 8
        await js("""(()=>{const b=[...document.querySelectorAll('.w-photos .ptree-i')]
            .find(x=>x.querySelector('.ptree-l').textContent==='监装'); if(b) b.click();})()""")
        n_all = await wait("document.querySelectorAll('.w-photos .shot').length", N)
        chk('7 再点取消 → 8 张', n_all == N, n_all)

        # 待确认细分视图：卡片补操作行
        await js("""(()=>{const b=[...document.querySelectorAll('.w-photos .ptree-i')]
            .find(x=>x.querySelector('.ptree-l').textContent==='待确认细分'); if(b) b.click();})()""")
        n_pend = await wait("document.querySelectorAll('.w-photos .shot').length", 1)
        chk('8 点「待确认细分」→ 只出 1 张', n_pend == 1, n_pend)
        chk('8b 该卡片带细分操作行（下拉 + 采用）',
            await js("!!document.querySelector('.w-photos .supact .el-select')"
                     "&&document.body.innerText.includes('采用')") is True)
        # 给它确认细分 → 应退出待办视图
        await js("""(()=>{const sel=document.querySelector('.w-photos .supact .el-select input');
            if(sel) sel.click();})()""")
        await asyncio.sleep(0.8)
        await js("""(()=>{const o=[...document.querySelectorAll('.el-select-dropdown__item')]
            .find(x=>x.textContent.trim().startsWith('锁门')); if(o) o.click();})()""")
        await asyncio.sleep(3.0)
        await drain()
        gone = await wait("document.querySelectorAll('.w-photos .shot').length", 0)
        chk('9 确认细分后退出待确认视图', gone == 0, gone)
        nb = await js("""(()=>{const b=[...document.querySelectorAll('.w-photos .ptree-i')]
            .find(x=>x.querySelector('.ptree-l').textContent==='待确认细分');
            return b?b.querySelector('.ptree-n').textContent:'';})()""")
        chk('9b 树上待确认计数归零', nb == '0', nb)
        con2 = sqlite3.connect(os.path.join(DBHOME, 'productlib.db'))
        tag = con2.execute('SELECT supervision_tag FROM photos WHERE id=?',
                           (pids[2],)).fetchone()[0]
        con2.close()
        chk('9c 细分真落库（container_lock）', tag == 'container_lock', tag)
        # 回全部
        await js("""(()=>{const b=[...document.querySelectorAll('.w-photos .ptree-i')]
            .find(x=>x.querySelector('.ptree-l').textContent==='待确认细分'); if(b) b.click();})()""")
        await asyncio.sleep(2.0)

        # 箱号分组
        await click_text('.w-photos .wclbar button', '按箱号分组')
        n_g = await wait("document.querySelectorAll('.w-photos .el-collapse-item').length", 2)
        chk('10 按箱号分组 → 2 个箱号组（CTN-1 + 未标注）', n_g == 2, n_g)
        await click_text('.w-photos .wclbar button', '按箱号分组')
        n_back = await wait("document.querySelectorAll('.w-photos .shot').length", N)
        chk('11 关掉分组 → 回网格 8 张', n_back == N, n_back)

        # 批量：标记无效
        await click_text('.w-photos .wclbar button', '批量选择')
        chk('12 进入批量模式', await js("!!document.querySelector('.w-photos .selbar')") is True)
        await js("document.querySelector('.w-photos .shot').click()")
        await asyncio.sleep(0.8)
        chk('12b 勾选计数=1',
            await js("(document.querySelector('.w-photos .selbar b')||{}).textContent==='1'") is True)
        await click_text('.w-photos .selbar button', '标记无效')
        await asyncio.sleep(3.0)
        await drain()
        n_after = await js("document.querySelectorAll('.w-photos .shot').length")
        chk('13 标记无效 → 退出默认列表（8 → 7）', n_after == N - 1, n_after)
        await click_text('.w-photos .selbar button', '退出选择')
        await asyncio.sleep(1.0)

        # 批量改判分类
        await click_text('.w-photos .wclbar button', '批量选择')
        await js("document.querySelector('.w-photos .shot').click()")
        await asyncio.sleep(0.6)
        await js("""(()=>{const s=document.querySelector('.w-photos .selbar .el-select input');
            if(s) s.click();})()""")
        await asyncio.sleep(0.8)
        await js("""(()=>{const o=[...document.querySelectorAll('.el-select-dropdown__item')]
            .find(x=>x.textContent.trim()==='包装'); if(o) o.click();})()""")
        await asyncio.sleep(0.8)
        await click_text('.w-photos .selbar button', '应用改判')
        await asyncio.sleep(3.0)
        await drain()
        con3 = sqlite3.connect(os.path.join(DBHOME, 'productlib.db'))
        pk = con3.execute("SELECT COUNT(*) FROM photos WHERE photo_kind='packaging'"
                          ).fetchone()[0]
        con3.close()
        # 断言业务语义「有 1 张被改判为包装」，不写死是哪一张 ——
        # 前一步已把某张标记无效，网格顺序会变，写死 id 就是断言实现细节。
        chk('14 批量改判为「包装」落库', pk == 1, pk)
        await click_text('.w-photos .selbar button', '退出选择')
        await asyncio.sleep(1.0)

        # 更多 ▾：两个低频工具的端点都通
        await click_text('.w-photos .wclbar button', '更多')
        await asyncio.sleep(0.8)
        dups = http_json('/api/photos/dups?container_id=' + cid) or {}
        chk('15 重复图片端点通（本例无重复）',
            'groups' in dups, json.dumps(dups, ensure_ascii=False)[:100])
        ain = http_json('/api/photos/auto-invalid?container_id=' + cid) or {}
        chk('15b 清理清单/包装端点通',
            'total' in ain, json.dumps(ain, ensure_ascii=False)[:100])
        await js("document.body.click()")
        await asyncio.sleep(0.6)

        # ════ ④ 选图 ════
        await js("location.href='" + DEEP('picks') + "'")
        await asyncio.sleep(9.0)
        await drain()
        chk('16 ④两块选项卡',
            await js("document.querySelectorAll('.w-picks .ptab-seg .el-radio-button').length") == 2)
        chk('16b 两块面板都带可区分 class（v-show 隐藏块仍在 DOM）',
            await js("!!document.querySelector('.wpane-pre')&&"
                     "!!document.querySelector('.wpane-sup')") is True)
        stats_txt = await js("(document.querySelector('.w-picks .wpstat')||{}).innerText||''")
        chk('17 统计条显示清单编码 3 种', '3' in str(stats_txt) and '清单编码' in str(stats_txt),
            stats_txt)
        prog = http_json('/api/containers/%s/progress' % cid) or {}
        st = ((prog.get('steps') or {}).get('picks') or {}).get('stats') or {}
        chk('17b 统计条命中数与后端同源（不是 0）',
            str(st.get('with_photo')) in str(stats_txt)
            and st.get('with_photo') not in (0, None)
            and str(st.get('missing')) in str(stats_txt),
            (st.get('with_photo'), st.get('missing'), stats_txt))
        # 自动检索：两张预检照各带一个 vision_codes 编码（P34001/P34002）→ 命中 2
        n_item = await wait("document.querySelectorAll('.wpane-pre .wcai-item').length", 2, tries=40)
        chk('18 自动检索命中 2 个编码', n_item == 2, n_item)
        chk('18b 该编码有可用照片',
            await js("document.querySelectorAll('.wpane-pre .wcai-shot').length>0") is True)

        # 采用一张
        n0 = await step_count()
        await js("document.querySelector('.wpane-pre .wcai-shot').click()")
        await asyncio.sleep(1.5)
        n1 = await step_count()
        chk('19 点图 → 采用（出现 pick 态）',
            await js("!!document.querySelector('.wpane-pre .wcai-shot.pick')") is True)
        chk('19b 步骤条摘要「已选 N 张」随采用 +1',
            n1 == n0 + 1, (n0, n1))
        picks_key = await js("JSON.stringify(Object.keys(JSON.parse("
                             "localStorage.getItem('wizPicks:'+'"
                             + cid + "')||'{}')))")
        chk('19c 采用按柜落 localStorage', 'P3400' in str(picks_key),
            picks_key + ' | 全键=' + str(await js(
                "JSON.stringify(Object.keys(localStorage))")))

        # 切监装候选：④ 每槽一张 / ⑦ 按槽位分档（2026-10-27）
        await js("""(()=>{const b=[...document.querySelectorAll('.w-picks .ptab-seg .el-radio-button')]
            .find(x=>x.innerText.includes('监装'));
            if(b) b.querySelector('.el-radio-button__inner').click();})()""")
        await asyncio.sleep(3.0)
        await drain()
        await wait("document.querySelectorAll('.wpane-sup .wcai-item').length", 0, tries=2)
        # 期望块数按**当下**的接口数据现算 —— 上面的 sup 是浏览器流程开始前
        # 取的快照，③流程里细分确认会改标签（2026-10-27 实测：走到④时
        # 标签已变成 lock×2+head×1），拿旧快照算必然对不上。
        sup_now = http_json('/api/containers/%s/supervision-photos' % cid) or {}
        exp_sup = 4 + sum(1 for s in (sup_now.get('slots') or [])
                          if s['section'] == 'truck' and s['items'])
        n_sup_item = await wait(
            "document.querySelectorAll('.wpane-sup .wcai-item').length", exp_sup,
            tries=30)
        dom_labels = await js("""JSON.stringify([...document.querySelectorAll(
            '.wpane-sup .wcai-item .code')].map(x=>x.innerText))""")
        # 浏览器进程里再取一次同一接口：排除「Python 侧取数早于浏览器、
        # 中间数据被改」的时间差（2026-10-27 wizard34 块数对不上的排查口）
        browser_slots = await js("""fetch('/api/containers/%s/supervision-photos')
            .then(r=>r.json())
            .then(d=>JSON.stringify(d.slots.map(s=>[s.key, s.items.length])))
            .catch(e=>'EXC:'+e)""" % cid)
        chk('20 监装候选块数 = ④4 + ⑦有候选的档（按后端 slots 现算）',
            n_sup_item == exp_sup, (n_sup_item, exp_sup, dom_labels,
                                    browser_slots))
        n_sup0 = await step_count()
        await js("document.querySelector('.wpane-sup .wcai-shot').click()")
        await asyncio.sleep(1.5)
        n_sup1 = await step_count()
        # 这个 fixture 里每张候选都被自动值选中（未动过 → 自动值呈现成已选），
        # 所以第一下点上去是「取消」而不是「加选」—— 断言走取消方向：
        # off 态出现 + 步骤条计数 -1（加选方向由 cdp_vue_sup_auto 覆盖）。
        chk('20b ④ 点已选那张 → 取消（off 态 + 步骤条计数 -1）',
            await js("!!document.querySelector('.wpane-sup .wcai-shot.off')") is True
            and n_sup1 == n_sup0 - 1, (n_sup0, n_sup1))
        supkey = await js("localStorage.getItem('wizPicksSup:" + cid + "')")
        chk('20c 监装选图按柜落盘（键存在=动过）', bool(supkey), (supkey or '')[:120])

        # 恢复自动 → 键被清
        await click_text('.w-picks button', '恢复自动')
        await asyncio.sleep(1.0)
        await click_text('.el-message-box__btns button', '确定')
        await asyncio.sleep(2.0)
        chk('21 恢复自动 → sup 键清掉（⑤ 就不带 trucks/conds）',
            await js("!localStorage.getItem('wizPicksSup:" + cid + "')") is True)

        # ════ ⑤ 端到端：picks 生效 ════
        await js("location.href='" + DEEP('report') + "'")
        await asyncio.sleep(6.0)
        await drain()
        # 2026-10-23：「生成 docx」从页脚 wactions 挪进了⑤的「生成设置」卡
        #    （设置完就地生成，不用翻到页脚）。类名 gen-result 未变。
        await click_text('.gen-opts button', '生成 docx')
        gen = await wait("!!document.querySelector('.gen-result')", True, tries=90)
        chk('22 带采用标记生成报告成功', gen is True,
            await js("document.querySelector('.gen-result')?.innerText"))
        chk('22b 嵌入了照片（采用生效，不是 0 张）',
            '嵌入图片 0 张' not in str(await js("document.querySelector('.gen-result').innerText")),
            await js("document.querySelector('.gen-result').innerText"))

        # ════ 刷新 ════
        # 新架构：每一步唯一地址，刷新精确回到原柜原步（不是笼统的 /app/wizard）。
        await cmd('Page.navigate', {'url': DEEP('photos')})
        await asyncio.sleep(6.0)
        await drain()
        chk('23 刷新后仍落在 /app/containers/<cid>/photos',
            await js("location.pathname") == '/app/containers/%s/photos' % cid,
            await js("location.pathname"))
        chk('23b 步骤条仍在', await js("document.querySelectorAll('.wstep').length") == 5)

        # 过滤两类噪声：favicon 404 / **浏览器扩展脚本**（headless 也会加载本地
        # 扩展，异常栈里是 chrome-extension://…inject.js，与我们页面无关）。
        bad = [e for e in excs
               if 'favicon' not in json.dumps(e, ensure_ascii=False)
               and 'chrome-extension://' not in json.dumps(e, ensure_ascii=False)]
        chk('24 全程无 JS 异常', not bad,
            (json.dumps(bad[:2], ensure_ascii=False)[:400] if bad else ''))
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
    # 🔴 收尾必须删掉这个 pid 专属的 Edge profile：一份 400~900MB，
    #    连跑几轮回归就能把 C 盘写满（2026-10-24 真把盘写爆过 —— ENOSPC，
    #    连 echo 都失败）。开头清一份、结尾清一份，成对出现。
    try:
        edge.wait(timeout=8)
    except Exception:  # noqa: BLE001
        pass
    subprocess.run(['taskkill', '/F', '/T', '/PID', str(edge.pid)],
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    shutil.rmtree(HOME, ignore_errors=True)
    if srv:
        try:
            srv.terminate()
            srv.wait(timeout=8)
        except Exception:  # noqa: BLE001
            pass

print()
print('PASS' if (res and not fails) else ('FAIL %d 项' % len(fails)))
sys.exit(0 if (res and not fails) else 1)