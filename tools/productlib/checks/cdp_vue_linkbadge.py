# -*- coding: utf-8 -*-
"""CDP 实跑：照片缩略图「已关联 / 未关联」徽标（2026-10-24 老板要求 D3）。

老板原话：「要在③照片和照片库的图片缩略图上显示已关联和未关联徽标，
标识关联状态。」

落点：PhotoCard.vue —— ③（StepPhotos）与照片库（Photos.vue）共用同一张
卡片，口径与待关联队列同源（LINKABLE_KINDS 白名单 + usage<>'监装' +
非忽略 + 非无效，与 _cand_filter_sql / _UNLINKED_SQL 同一把筛子）。

锁七件事：
  1  ③ 照片页：产品图按关联状态出徽标（已关联=绿 / 未关联=琥珀）
  2  非产品照 / 监装照 / 已忽略照**不挂**「未关联」（不进队列就不误导）
  3  无效照片不挂关联徽标（无效章照旧，整卡仍降透明）
  4  「未关联 + 待确认」同卡不叠字（右侧竖排栈，几何断言）
  5  照片库页与 ③ 逐张一致（三个数据源字段同源）
  6  产品详情页（ProductDrawer）已关联照片也显示「已关联」
     —— 钉 product_photos 补的 nlink，缺它全部误显「未关联」
  7  全程无 JS 运行时异常

⚠️ 隔离实例 8814 / CDP 9374。evaluate 顶层 const 跨调用残留，表达式包 IIFE。
⚠️ harness 三条防假绿/防崩铁律（2026-10-24 连崩两次后立）：
  · profile 目录带 pid —— 固定目录 + 上次崩溃残留的 Edge（terminate 只杀
    launcher，浏览器子进程留着）会让 rmtree 静默失败、会话恢复把旧页面带回
    来，/json/list 抓到旧实例页面（旧库 photo id），新 PIDS 全部 NOCARD；
  · 页面必须按本次 cid 匹配，只匹配 '/app/' 会串到任何历史页面；
  · badge_of 统一返回 dict（NOCARD/异常/无徽标都进 err 键）—— 不让
    'str' object has no attribute 'get' 把整场测试炸飞。
跑法：python tools/productlib/checks/cdp_vue_linkbadge.py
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
PORT = int(os.environ.get('PL_PORT', '8814'))
CDP_PORT = int(os.environ.get('PL_CDP', '9374'))
# ⚠️ profile 目录带 pid：每次运行独立 profile，从根上断掉「残留 Edge 占用
#    固定 profile → rmtree 静默失败 → 会话恢复旧页面」这条链。
HOME = os.path.join(tempfile.gettempdir(),
                    'pl_cdp_linkbadge_edge_%d' % os.getpid())
DBHOME = os.path.join(tempfile.gettempdir(), 'pl_cdp_linkbadge_db')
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
    b = '----pllb' + str(int(time.time()))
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


def _kill_port(port):
    """杀掉占用测试端口的残留进程（端口是本测试私有，误伤无害）。

    上次崩溃后残留的服务/浏览器会让本次「ping 通但连的是旧库」——假绿 +
    NOCARD 崩溃的根源之一。启动前先清场。
    """
    try:
        # ⚠️ 不能 text=True：中文 Windows 的 netstat 表头是 GBK 字节，utf-8
        #    解码只在 reader 线程里炸 UnicodeDecodeError（主线程不抛、只刷
        #    traceback），清场被静默跳过 —— 按字节收，容错解码。
        out = subprocess.run(['netstat', '-ano'], capture_output=True,
                             timeout=20).stdout or b''
        txt = out.decode('utf-8', 'replace')
    except Exception:  # noqa: BLE001
        return
    for line in txt.splitlines():
        if (':%d ' % port) in line and 'LISTENING' in line:
            pid = line.strip().split()[-1]
            if pid.isdigit() and int(pid) > 0:
                subprocess.run(['taskkill', '/PID', pid, '/F', '/T'],
                               capture_output=True)


def _kill_tree(proc):
    """terminate + taskkill /T：连浏览器子进程一起收，不留 profile 占用。"""
    try:
        proc.terminate()
    except Exception:  # noqa: BLE001
        pass
    try:
        subprocess.run(['taskkill', '/PID', str(proc.pid), '/F', '/T'],
                       capture_output=True)
    except Exception:  # noqa: BLE001
        pass


shutil.rmtree(HOME, ignore_errors=True)
shutil.rmtree(DBHOME, ignore_errors=True)
os.makedirs(HOME, exist_ok=True)
os.makedirs(DBHOME, exist_ok=True)

for _p in (PORT, CDP_PORT):
    _kill_port(_p)
    time.sleep(0.3)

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
if srv.poll() is not None:
    print('[FAIL] 服务进程已退出（端口 %d 被占？）—— 刚才 ping 通的是旧实例，'
          '此时继续跑等于在旧库上自说自话' % PORT)
    sys.exit(1)

# ── 清单（真 Excel，两个编码：PBADGE01 给已关联/未关联两张，
#    PBADGE02 给无效照片挂关联——验证「无效不挂徽标」）──
import openpyxl  # noqa: E402

tmpd = os.path.join(tempfile.gettempdir(), 'pl_linkbadge')
shutil.rmtree(tmpd, ignore_errors=True)
os.makedirs(tmpd)
xlsx = os.path.join(tmpd, 'list.xlsx')
wb = openpyxl.Workbook()
ws0 = wb.active
ws0.append(['code', 'name', 'spec', 'package_no', 'order_qty'])
ws0.append(['PBADGE01', '徽标测试品甲', '10*10*10', 'CTN-1', 1])
ws0.append(['PBADGE02', '徽标测试品乙', '20*20*20', 'CTN-1', 1])
wb.save(xlsx)

from PIL import Image  # noqa: E402


def jpg(name, col):
    p = os.path.join(tmpd, name)
    Image.new('RGB', (1200, 900), col).save(p, 'JPEG', quality=88)
    return p


code, c = _req('POST', '/api/containers',
               {'container_no': 'VPBL', 'seal_no': 'S', 'inspector': 'cdp'})
cid = (c or {}).get('id')
chk('0 建柜', bool(cid), cid)
code, r = post_file('/api/products/import', {'container_id': cid},
                    [('file', xlsx, os.path.basename(xlsx))])
chk('0b 导入清单 2 行', code == 200 and (r or {}).get('parsed') == 2,
    '%s %s' % (code, json.dumps(r, ensure_ascii=False)[:120]))

# 六张照片，六种颜色（MD5 去重，同色只进一张）
#   link_ok  产品图 + 已关联 PBADGE01      → 已关联
#   link_no  产品图 + 未关联 + 读出 PBADGE01 → 未关联（且带「待确认」角标）
#   scene    场景照                          → 不挂
#   sup      产品图但用途=监装                → 不挂
#   ign      产品图但本次忽略                 → 不挂
#   inval    产品图 + 已关联 PBADGE02 + 无效  → 不挂（无效章照旧）
files = [('files', jpg('link_ok.jpg', (200, 60, 60)), 'link_ok.jpg'),
         ('files', jpg('link_no.jpg', (60, 200, 60)), 'link_no.jpg'),
         ('files', jpg('scene.jpg', (60, 60, 200)), 'scene.jpg'),
         ('files', jpg('sup.jpg', (200, 200, 60)), 'sup.jpg'),
         ('files', jpg('ign.jpg', (200, 60, 200)), 'ign.jpg'),
         ('files', jpg('inval.jpg', (60, 200, 200)), 'inval.jpg')]
code, r = post_file('/api/photos/upload', {'container_id': cid}, files)
chk('0c 上传 6 张', code == 200 and (r or {}).get('added') == 6,
    '%s %s' % (code, json.dumps(r, ensure_ascii=False)[:120]))

# ── 改库造场景 ──
# ⚠️ 不等治理流水线：它只由 POST /api/govern 显式启动（routes/govern.py），
#    上传不会自动触发 —— 等「pending 清零」永远等不到，而且没有后台任务
#    在写库，这里的 sqlite 直改没有竞态（与 picks_groups  fixture 同口径）。
import time as _t  # noqa: E402
_t.sleep(1.5)   # 让上传自身的入账写完

con = sqlite3.connect(os.path.join(DBHOME, 'productlib.db'))
by_name = {os.path.basename(f): i for i, f in
           con.execute('SELECT id, file FROM photos').fetchall()}
chk('0d 六张都在库里', len(by_name) == 6, sorted(by_name))

con.execute("UPDATE photos SET govern_state='done'")
con.execute("UPDATE photos SET photo_kind='label'"
            " WHERE file IN ('link_ok.jpg','link_no.jpg','sup.jpg',"
            "'ign.jpg','inval.jpg')")
con.execute("UPDATE photos SET photo_kind='scene' WHERE file='scene.jpg'")
con.execute("UPDATE photos SET photo_usage='监装' WHERE file='sup.jpg'")
con.execute("UPDATE photos SET photo_ignored=1 WHERE file='ign.jpg'")
con.execute("UPDATE photos SET is_invalid=1 WHERE file='inval.jpg'")
con.execute("UPDATE photos SET vision_codes=? WHERE file='link_no.jpg'",
            (json.dumps(['PBADGE01']),))
_now = time.strftime('%Y-%m-%dT%H:%M:%S')
for code_n, nm in (('PBADGE01', 'link_ok.jpg'), ('PBADGE02', 'inval.jpg')):
    con.execute("INSERT OR REPLACE INTO links"
                " (code_norm, photo_id, source, confidence, created_at)"
                " VALUES (?,?,?,?,?)",
                (code_n, by_name[nm], 'manual', 1.0, _now))
con.commit()
con.close()

# ── 后端真值（UI 断言的对照）：/api/photos 扁平列表的字段 ──
# ignored=all：已忽略的照片默认被列表排除（api_photos 的 ignored 默认 'hide'），
# 不带这个参数拿不到 ign.jpg，六张就只回五张。
flat = http_json('/api/photos?container_id=%s&invalid=all&ignored=all&limit=50'
                 % cid) or {}
truth = {}
for it in (flat.get('items') or []):
    fn = os.path.basename(it.get('file') or '')
    truth[fn] = {'nlink': it.get('nlink'), 'kind': it.get('photo_kind'),
                 'usage': it.get('photo_usage'),
                 'ignored': it.get('photo_ignored'),
                 'invalid': it.get('is_invalid')}
chk('1 后端真值：六张字段齐（nlink/kind/usage/ignored/invalid）',
    len(truth) == 6 and all(
        all(k in v for k in ('nlink', 'kind', 'usage', 'ignored', 'invalid'))
        for v in truth.values()),
    {k: v for k, v in sorted(truth.items())})
chk('1b 后端真值：link_ok 已关联 1、link_no 未关联 0',
    (truth.get('link_ok.jpg') or {}).get('nlink') == 1
    and (truth.get('link_no.jpg') or {}).get('nlink') == 0,
    {k: v['nlink'] for k, v in sorted(truth.items())})

PIDS = {nm: by_name[nm] for nm in by_name}

edge = subprocess.Popen(
    [EDGE, '--headless=new', '--disable-gpu', '--no-sandbox',
     '--no-proxy-server', '--no-first-run', '--no-default-browser-check',
     '--disable-extensions',
     '--remote-debugging-port=%d' % CDP_PORT, '--user-data-dir=' + HOME,
     '--window-size=1500,1100', BASE + '/app/containers/%s/photos' % cid],
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


async def main():
    if not http_json('/json/version', port=CDP_PORT, retries=40, timeout=3):
        print('[FAIL] 调试端口未就绪'); return False
    # ⚠️ 必须按本次的 cid 找页面：只匹配 '/app/' 会抓到上一次崩溃残留的
    #    旧页面（旧库的 photo id），之后所有徽标断言全部 NOCARD。
    want_url = '/app/containers/%s/' % cid
    page = None
    for _ in range(40):
        page = next((t for t in (http_json('/json/list', port=CDP_PORT,
                                           retries=2, timeout=3) or [])
                     if t.get('type') == 'page'
                     and want_url in (t.get('url') or '')), None)
        if page:
            break
        await asyncio.sleep(0.5)
    if not page:
        print('[FAIL] 找不到 %s 的 page（本次 cid=%s）；现有 targets: %s'
              % (want_url, cid, [t.get('url') for t in
                                 (http_json('/json/list', port=CDP_PORT,
                                            retries=2, timeout=3) or [])]))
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

        def badge_expr(pid):
            return ("""(()=>{const c=document.querySelector('.shot[data-id="%s"]');
                if(!c) return 'NOCARD';
                const lb=c.querySelector('.lbadge');
                if(!lb) return null;
                return {txt:lb.textContent.trim(),
                        cls:lb.className.replace('lbadge','').trim(),
                        bg:getComputedStyle(lb).backgroundColor,
                        title:lb.getAttribute('title')||''};})()""" % pid)

        async def badge_of(pid):
            # 统一返回 dict：NOCARD / 表达式异常 / 无徽标 都进 err 键。
            # 2026-10-24：连崩两次就是 badge_of 把 'NOCARD' 字符串直接吐进
            # chk 的参数表达式，'str' object has no attribute 'get' 把整场
            # 测试炸飞，真正想看的断言一个都没跑。
            v = await js(badge_expr(pid))
            if isinstance(v, dict):
                v.setdefault('err', None)
                return v
            err = 'EXC' if isinstance(v, str) and v.startswith('EXC') else (
                'NOCARD' if v == 'NOCARD' else 'NOBADGE')
            return {'txt': None, 'cls': None, 'bg': None, 'title': None,
                    'err': err}

        # ════ ③ 照片页 ═══
        # 默认视图 4 张：inval 被「排除无效」挡、ign 被 ignored=hide 挡
        # （api_photos 两个开关的默认值，不是前端漏渲染）。
        n0 = await wait(
            "(()=>{const n=document.querySelectorAll('.shot').length;"
            "return n===4?n:0;})()", 25)
        chk('1c ③ 照片页默认视图渲染 4 张卡', n0 == 4, n0)
        _diag = await js(
            "(()=>({url:location.pathname,"
            "ids:[...document.querySelectorAll('.shot')].map(c=>c.dataset.id),"
            "api:performance.getEntriesByType('resource')"
            ".filter(r=>r.name.includes('/api/photos'))"
            ".map(r=>r.responseStatus)}))()")
        print('DIAG ' + json.dumps(_diag, ensure_ascii=False)[:400])
        _ids = _diag.get('ids') if isinstance(_diag, dict) else []
        chk('1d 四张卡的 data-id 就是本 fixture 的 photo id（防串旧实例页面）',
            set(map(str, _ids)) >= set(
                str(PIDS[n]) for n in ('link_ok.jpg', 'link_no.jpg',
                                       'scene.jpg', 'sup.jpg')),
            {'ids': _ids,
             'want': {n: PIDS[n] for n in ('link_ok.jpg', 'link_no.jpg',
                                           'scene.jpg', 'sup.jpg')}})
        b_ok = await badge_of(PIDS['link_ok.jpg'])
        chk('2 ③ link_ok（产品图+已关联）→「已关联」绿徽标',
            b_ok.get('txt') == '已关联'
            and b_ok.get('cls') == 'linked'
            and b_ok.get('bg') == 'rgb(22, 163, 74)', b_ok)
        chk('2b ③ 已关联徽标提示「已关联 1 个产品编码」',
            '已关联 1 个产品编码' in (b_ok.get('title') or ''),
            b_ok.get('title'))
        b_no = await badge_of(PIDS['link_no.jpg'])
        chk('3 ③ link_no（产品图+未关联）→「未关联」琥珀徽标',
            b_no.get('txt') == '未关联'
            and b_no.get('cls') == 'unlinked'
            and b_no.get('bg') == 'rgb(217, 119, 6)', b_no)
        chk('3b ③ 未关联徽标提示指向待关联队列',
            '待关联' in (b_no.get('title') or ''), b_no.get('title'))
        # ⚠️ ign.jpg 不在默认视图里（api_photos 的 ignored 默认 'hide'，
        #    见 1c 注释）—— 对它来说 NOCARD 同样满足「不挂徽标」；
        #    「渲染出来但没徽标」的场景由 6b 的已忽略档单独锁。
        for nm, why, ok in (('scene.jpg', '场景照非产品图', ('NOBADGE',)),
                            ('sup.jpg', '监装用途不关联产品', ('NOBADGE',)),
                            ('ign.jpg', '已忽略退队（默认视图已被排除）',
                             ('NOBADGE', 'NOCARD'))):
            bb = await badge_of(PIDS[nm])
            chk('4 %s → 不挂徽标' % why, bb.get('err') in ok, bb)

        # 「未关联 + 待确认」同卡：等 flags 异步回来，再验几何不叠字
        got_cand = await wait(
            "document.querySelector('.shot[data-id=\"%s\"] .fbadge.cand') !== null"
            % PIDS['link_no.jpg'], 15)
        chk('5a link_no 同时带「待确认」角标（叠加场景成立）',
            bool(got_cand), got_cand)
        geo = await js("""(()=>{const c=document.querySelector('.shot[data-id="%s"]');
            const a=c.querySelector('.lbadge'), b=c.querySelector('.fbadge');
            if(!a||!b) return 'MISSING';
            const ra=a.getBoundingClientRect(), rb=b.getBoundingClientRect();
            const rc=c.getBoundingClientRect();
            const ov=!(ra.bottom<=rb.top||rb.bottom<=ra.top||
                       ra.right<=rb.left||rb.right<=ra.left);
            const inside=ra.top>=rc.top-1&&rb.bottom<=rc.bottom+1&&
                         ra.right<=rc.right+1&&rb.right<=rc.right+1;
            return {lb:[Math.round(ra.top),Math.round(ra.bottom)],
                    fb:[Math.round(rb.top),Math.round(rb.bottom)],
                    overlap:ov, inside:inside};})()""" % PIDS['link_no.jpg'])
        chk('5b 两个角标不重叠（右侧竖排栈）',
            isinstance(geo, dict) and geo.get('overlap') is False, geo)
        chk('5c 关联徽标在上、待确认在下（信息优先级）',
            isinstance(geo, dict) and geo['lb'][1] <= geo['fb'][0], geo)
        chk('5d 两个角标都在卡片范围内（不溢出）',
            isinstance(geo, dict) and geo.get('inside') is True, geo)

        # 无效档：那张有无效章、无关联徽标
        await js("""(()=>{const t=[...document.querySelectorAll('.el-tabs__item')][4];
            if(t) t.click();})()""")
        n_inv = await wait("document.querySelectorAll('.shot').length === 1", 10)
        st_inv = await js("""(()=>{const c=document.querySelector('.shot');
            if(!c) return null;
            return {invalb:!!c.querySelector('.invalb'),
                    lbadge:!!c.querySelector('.lbadge'),
                    inval:c.classList.contains('inval')};})()""")
        chk('6 ③ 无效档：1 张，有无效章、无关联徽标、整卡降透明',
            n_inv == 1 and isinstance(st_inv, dict) and st_inv.get('invalb')
            and not st_inv.get('lbadge') and st_inv.get('inval'), st_inv)

        # 已忽略档：不挂「未关联」（已退出待关联队列）
        await js("""(()=>{const t=[...document.querySelectorAll('.el-tabs__item')][3];
            if(t) t.click();})()""")
        n_ign = await wait("document.querySelectorAll('.shot').length === 1", 10)
        b_ign = await badge_of(PIDS['ign.jpg'])
        chk('6b ③ 已忽略档：能看到那张，但不挂「未关联」',
            n_ign == 1 and b_ign.get('err') == 'NOBADGE', b_ign)
        await js("""(()=>{const t=[...document.querySelectorAll('.el-tabs__item')][0];
            if(t) t.click();})()""")
        await wait("document.querySelectorAll('.shot').length === 4", 10)

        # ════ 照片库页：同一份数据、同一个 PhotoCard → 状态逐张一致 ═══
        # 同样默认 4 张（无效藏 + 忽略排除，与 ③ 同一把筛子）
        await cmd('Page.navigate', {'url': BASE + '/app/photos'})
        await wait("document.querySelectorAll('.shot').length === 4", 25)
        b_ok2 = await badge_of(PIDS['link_ok.jpg'])
        b_no2 = await badge_of(PIDS['link_no.jpg'])
        b_sc2 = await badge_of(PIDS['scene.jpg'])
        chk('7 照片库与 ③ 同源：link_ok 已关联 / link_no 未关联 / 场景照不挂',
            b_ok2.get('txt') == '已关联'
            and b_no2.get('txt') == '未关联'
            and b_sc2.get('err') == 'NOBADGE',
            {'ok': b_ok2, 'no': b_no2, 'scene': b_sc2})
        # ⚠️ 照片库的五档选项卡**只在「关联」视图下渲染**
        #    （Photos.vue: v-if="view === 'link'"，默认视图是「详情」）——
        #    不先切视图的话 .el-tabs__item 不存在，[4].click() 点到
        #    undefined 静默无操作，等 1 张永远等不到（2026-10-24 翻车点）。
        await js("""(()=>{const r=[...document.querySelectorAll('.el-radio-button')]
            .find(x=>(x.innerText||'').trim()==='关联'); if(r) r.click();})()""")
        got_tabs = await wait(
            "document.querySelectorAll('.el-tabs__item').length === 5", 10)
        chk('7a 切到「关联」视图后五档选项卡出现', bool(got_tabs), got_tabs)
        await wait("document.querySelectorAll('.shot').length === 4", 10)
        await js("""(()=>{const t=[...document.querySelectorAll('.el-tabs__item')][4];
            if(t) t.click();})()""")
        n_inv2 = await wait("document.querySelectorAll('.shot').length === 1", 10)
        st_inv2 = await js("""(()=>{const c=document.querySelector('.shot');
            return c?{invalb:!!c.querySelector('.invalb'),
                      lbadge:!!c.querySelector('.lbadge')}:null;})()""")
        chk('7b 照片库无效档：无效章在、关联徽标不在',
            n_inv2 == 1 and isinstance(st_inv2, dict) and st_inv2.get('invalb')
            and not st_inv2.get('lbadge'), st_inv2)

        # ════ 产品详情页：ProductDrawer 的已关联照片也要显示「已关联」═══
        #    （钉 product_photos 补的 nlink —— 缺它时这里全部误显「未关联」）
        await cmd('Page.navigate', {'url': BASE + '/app/products'})
        await wait("document.querySelectorAll('.el-table__row').length > 0", 20)
        await js("""(()=>{const r=[...document.querySelectorAll('.el-table__row')]
            .find(x=>(x.innerText||'').includes('PBADGE01')); if(r) r.click();})()""")
        await wait("document.querySelector('.el-drawer .shot') !== null", 15)
        b_pd = await badge_of(PIDS['link_ok.jpg'])
        chk('8 产品详情页（ProductDrawer）：已关联照片显示「已关联」',
            b_pd.get('txt') == '已关联' and b_pd.get('cls') == 'linked', b_pd)

        chk('9 全程无 JS 运行时异常', not excs, excs[:3])
    return True


if __name__ == '__main__':
    try:
        asyncio.run(main())
    finally:
        _kill_tree(edge)
        _kill_tree(srv)
    print('\n失败 %d 项：%s' % (len(fails), fails) if fails else '\n全部通过')
    sys.exit(1 if fails else 0)
