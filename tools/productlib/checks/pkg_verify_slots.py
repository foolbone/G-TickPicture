# -*- coding: utf-8 -*-
"""打包版实测：报告 ④「每槽一张」+ ⑦「固定叙事顺序」。

为什么单开一支：源码全绿 ≠ 打包版里是新代码。0.18.20 那版同时改了
schema / store / report_gen 和一个新前端 bundle，任何一处没进包，
界面照样打开、报告照样生成，只是口径悄悄回到旧的。

黑盒验证（隔离 PL_HOME + 独立端口起 exe）：
  1. /api/ping version == server.py 的 APP_VERSION + mode=frozen
  2. /api/containers 带 cond_slots / truck_slots —— 老包没有这两个键
  3. /api/containers/{cid}/supervision-photos 按槽位下发（老包是按 tag 分组）
  4. 出报告后解 docx：
     ④ 恰好 4 张（四槽各一，空柜格取**最新**那张）
     ⑦ 恰好 12 张，且**图片在文档里的先后 = 槽位顺序**
        （车头 → 带柜号侧面1 → 其他侧面2 → 空柜取**最早**3张 → 装柜过程
          → 锁门3 张，2026-12-12 老板口径）

fixture 每个槽位一种高区分度纯色，靠 word/media 的平均色认图 ——
「报告到底出了哪几张、按什么顺序」这句话只有这样才是硬证据。
⚠️ 颜色别取太近：JPEG quality 88 会把相近纯色压成同一串字节，
   入库 md5 去重后 17 张只进 3 张（2026-10-27 e2e 栽过）。

用法：python checks/pkg_verify_slots.py [exe路径]
默认取 dist/ 下最新的那个包。
"""
import glob
import io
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
import zipfile

REPO = r'D:\G-TickPicture'


def _latest_exe():
    hits = sorted(glob.glob(os.path.join(
        REPO, 'dist', '*', '集刻产品库', '集刻产品库.exe')))
    return hits[-1] if hits else ''


EXE = (sys.argv[1] if len(sys.argv) > 1
       else os.environ.get('PL_PKG_EXE') or _latest_exe())
PORT = int(os.environ.get('PL_PKG_PORT') or 8796)
DBHOME = os.environ.get('PL_PKG_DB') or os.path.join(
    tempfile.gettempdir(), 'pl_pkg_slots_db')
BASE = 'http://127.0.0.1:%d' % PORT

def _src_version():
    """期望版本直接读 server.py 的 APP_VERSION —— 每发一版不必回来改常量，
    也不会出现「脚本写着一版、服务器是另一版」的假绿。"""
    try:
        with open(os.path.join(REPO, 'tools', 'productlib', 'server.py'),
                  encoding='utf8') as f:
            m = re.search(r"APP_VERSION\s*=\s*'([^']+)'", f.read())
        return m.group(1) if m else ''
    except Exception:
        return ''


WANT_VER = os.environ.get('PL_WANT_VER') or _src_version()

# 🔴 两个环境坑（2026-10-27 实测，与本产品无关但每次都会撞）：
#  ① `dist/.../集刻产品库/` 这种**中文目录**下直接跑 exe，PyInstaller 引导器报
#     「Could not load PyInstaller's embedded PKG archive」（路径里的中文
#     被按 ANSI 代码页写成 ????）。复制到纯 ASCII 目录即可正常启动 ——
#     老包也一样，所以这是 shell 代码页的事，不是打包坏了。
#  ② 本机 http_proxy 指向 127.0.0.1:9752，urllib 会把 localhost 也走代理，
#     表现是全套请求 502「目标计算机积极拒绝」。必须绕过代理。
for _k in ('http_proxy', 'https_proxy', 'HTTP_PROXY', 'HTTPS_PROXY'):
    os.environ.pop(_k, None)
os.environ['no_proxy'] = os.environ['NO_PROXY'] = '127.0.0.1,localhost'
_OPENER = urllib.request.build_opener(
    urllib.request.ProxyHandler({}))
urllib.request.install_opener(_OPENER)

fails = []


def chk(name, cond, info=''):
    print(('[ OK ] ' if cond else '[FAIL] ') + name
          + ((' | ' + str(info)) if info else ''), flush=True)
    if not cond:
        fails.append(name)


if not EXE or not os.path.exists(EXE):
    print('[FAIL] 找不到打包版 exe：%r' % EXE)
    sys.exit(1)
print('EXE = %s' % EXE, flush=True)

# 中文目录 → ASCII 临时目录（见文件头两条环境坑）
RUN_DIR = os.path.dirname(EXE)
if any(ord(ch) > 127 for ch in os.path.abspath(RUN_DIR)):
    ascii_home = os.path.join(tempfile.gettempdir(), 'pl_pkg_slots_app')
    shutil.rmtree(ascii_home, ignore_errors=True)
    shutil.copytree(RUN_DIR, ascii_home)
    EXE = os.path.join(ascii_home, os.path.basename(EXE))
    print('   中文目录，已复制到 ASCII 路径再跑：%s' % ascii_home, flush=True)

shutil.rmtree(DBHOME, ignore_errors=True)
os.makedirs(DBHOME, exist_ok=True)

_errlog = open(os.path.join(tempfile.gettempdir(),
                            'pl_pkg_slots_exe.log'), 'wb')
srv = subprocess.Popen([EXE, '--port', str(PORT)],
                       env={**os.environ, 'PL_HOME': DBHOME},
                       cwd=RUN_DIR,
                       stdout=_errlog, stderr=subprocess.STDOUT)


def http_json(path, retries=60, timeout=15):
    for _ in range(retries):
        try:
            with urllib.request.urlopen(BASE + path, timeout=timeout) as r:
                return json.loads(r.read().decode('utf8'))
        except urllib.error.HTTPError:
            return None
        except Exception:
            time.sleep(0.5)
    return None


def post_json(path, obj, timeout=600):
    req = urllib.request.Request(BASE + path,
                                data=json.dumps(obj).encode('utf8'),
                                headers={'Content-Type': 'application/json'})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read().decode('utf8'))
    except urllib.error.HTTPError as e:
        body = e.read().decode('utf8', 'replace')
        try:
            return e.code, json.loads(body or '{}')
        except Exception:
            return e.code, {'raw': body[:300]}


def patch_json(path, obj, timeout=60):
    req = urllib.request.Request(BASE + path,
                                 data=json.dumps(obj).encode('utf8'),
                                 headers={'Content-Type': 'application/json'},
                                 method='PATCH')
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read().decode('utf8'))
    except urllib.error.HTTPError as e:
        body = e.read().decode('utf8', 'replace')
        try:
            return e.code, json.loads(body or '{}')
        except Exception:
            return e.code, {'raw': body[:300]}


def post_file(path, fields, files, timeout=900):
    b = '----plslot' + str(int(time.time()))
    buf = b''
    for k, v in fields.items():
        buf += ('--%s\r\nContent-Disposition: form-data; name="%s"\r\n\r\n%s\r\n'
                % (b, k, v)).encode('utf8')
    for k, fp, fn in files:
        with open(fp, 'rb') as f:
            data = f.read()
        buf += ('--%s\r\nContent-Disposition: form-data; name="%s"; filename="%s"\r\n'
                'Content-Type: application/octet-stream\r\n\r\n'
                % (b, k, fn)).encode('utf8')
        buf += data + b'\r\n'
    buf += ('--%s--\r\n' % b).encode('utf8')
    req = urllib.request.Request(BASE + path, data=buf,
                                 headers={'Content-Type':
                                          'multipart/form-data; boundary=%s' % b})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read().decode('utf8'))
    except urllib.error.HTTPError as e:
        body = e.read().decode('utf8', 'replace')
        try:
            return e.code, json.loads(body or '{}')
        except Exception:
            return e.code, {'raw': body[:300]}


# (文件名时间戳, 纯色, 细分标签, 说明) —— taken_at 取文件名（App 命名口径），
# 文件序号决定「同档内谁早谁晚」。
FIXTURES = [
    ('20261027_090001_00001', (250, 10, 10), 'truck_head', '红 = 车头'),
    ('20261027_090002_00002', (10, 250, 10), 'container_side_no', '绿 = 带柜号侧面'),
    ('20261027_090003_00003', (10, 10, 250), 'container_side_other', '蓝 = 其他侧面1'),
    ('20261027_090004_00004', (10, 180, 250), 'container_side_other', '天蓝 = 其他侧面2'),
    ('20261027_090005_00005', (240, 200, 20), 'container_side_other', '金 = 其他侧面3（被cap截掉）'),
    ('20261027_090006_00006', (250, 250, 10), 'empty_container', '黄 = 空柜1（最早）'),
    ('20261027_090007_00007', (10, 250, 250), 'empty_container', '青 = 空柜2'),
    ('20261027_090008_00008', (250, 10, 250), 'empty_container', '洋红 = 空柜3'),
    ('20261027_090009_00009', (120, 120, 10), 'empty_container', '橄榄 = 空柜4（最新）'),
    ('20261027_090010_00010', (120, 10, 120), 'loading_process', '紫 = 装柜1'),
    ('20261027_090011_00011', (10, 120, 120), 'loading_process', '青绿 = 装柜2'),
    ('20261027_090012_00012', (250, 130, 10), 'container_seal', '橙 = 封条'),
    ('20261027_090013_00013', (60, 60, 60), 'container_lock', '深灰 = 锁门1'),
    # 锁门 3 张（2026-12-12 老板）：后两张只是时间更晚，cap=3 全进报告
    ('20261027_090014_00014', (139, 69, 19), 'container_lock', '棕 = 锁门2'),
    ('20261027_090015_00015', (250, 150, 200), 'container_lock', '粉 = 锁门3'),
]
COLOR_OF = {name: rgb for name, rgb, _t, _d in FIXTURES}


def near(a, b, tol=26):
    return all(abs(int(x) - int(y)) <= tol for x, y in zip(a, b))


def color_name(rgb):
    """把媒体平均色映射回 fixture 名字（认不出来就报原色）。"""
    for name, ref in COLOR_OF.items():
        if near(rgb, ref):
            for nm, rgb2, _t, desc in FIXTURES:
                if nm == name:
                    return desc.split(' ')[0]
    return 'RGB%s' % (tuple(int(v) for v in rgb),)


try:
    ping = http_json('/api/ping') or {}
    chk('1 打包版起来了 /api/ping', bool(ping.get('app')), ping)
    chk('2 version=%s（不是旧包）' % WANT_VER,
        ping.get('version') == WANT_VER, ping.get('version'))
    chk('3 mode=frozen（PyInstaller 模式）',
        ping.get('mode') == 'frozen', ping.get('mode'))

    code, c = post_json('/api/containers',
                        {'container_no': 'SLOT001', 'seal_no': 'SEAL9',
                         'inspector': 'pkg'})
    cid = (c or {}).get('id')
    chk('4 建柜', bool(cid), cid)

    # 2) 槽位定义随柜列表下发（老包没有这两个键 = 旧代码）
    cl = http_json('/api/containers') or {}
    cond_slots = cl.get('cond_slots') or []
    truck_slots = cl.get('truck_slots') or []
    chk('5 /api/containers 带 cond_slots（④四槽）',
        [s.get('key') for s in cond_slots]
        == ['empty_container', 'container_side', 'container_seal',
            'container_lock'],
        [s.get('key') for s in cond_slots])
    chk('6 /api/containers 带 truck_slots（⑦七档，顺序固定）',
        [s.get('key') for s in truck_slots]
        == ['truck_head', 'side_no', 'side_other', 'empty_container',
            'loading_process', 'other', 'container_lock'],
        [s.get('key') for s in truck_slots])
    chk('7 ⑦ 张数上限 = 1/1/2/3/不限/不限/3（带柜号1 + 其他侧面2 + 锁门3）',
        [s.get('cap') for s in truck_slots] == [1, 1, 2, 3, None, None, 3],
        [s.get('cap') for s in truck_slots])

    # 3) fixture 入库 + 打监装细分
    tmpd = os.path.join(tempfile.gettempdir(), 'pl_pkg_slots_photos')
    shutil.rmtree(tmpd, ignore_errors=True)
    os.makedirs(tmpd, exist_ok=True)
    from PIL import Image
    files = []
    for stem, rgb, _tag, _d in FIXTURES:
        p = os.path.join(tmpd, stem + '.jpg')
        Image.new('RGB', (900, 675), rgb).save(p, quality=92)
        files.append(('files', p, os.path.basename(p)))
    code, up = post_file('/api/photos/upload', {'container_id': cid}, files)
    chk('8 上传 %d 张 fixture' % len(FIXTURES),
        code == 200 and (up or {}).get('added') == len(FIXTURES),
        '%s %s' % (code, json.dumps(up, ensure_ascii=False)[:200]))

    ph = http_json('/api/photos?container_id=%s&limit=50' % cid) or {}
    items = ph.get('items') or []
    chk('9 库里读到 %d 张' % len(FIXTURES), len(items) == len(FIXTURES),
        len(items))
    by_file = {os.path.basename(it['file']): it for it in items}
    for stem, _rgb, tag, _d in FIXTURES:
        it = by_file.get(stem + '.jpg')
        if not it:
            chk('9b 找不到 %s.jpg' % stem, False, sorted(by_file))
            continue
        patch_json('/api/photos/%s/usage' % it['id'],
                   {'usage': '监装', 'by': 'pkg'})
        code, tr = post_json('/api/photos/supervision-tag',
                             {'photo_ids': [it['id']], 'tag': tag,
                              'by': 'pkg'}, timeout=60)
        if code != 200:
            chk('9c 打细分失败 %s' % tag, False, '%s %s' % (code, tr))

    # 4) ④/⑦ 候选按槽位下发（老包返回的是按 tag 分组的字典）
    sp = http_json('/api/containers/%s/supervision-photos' % cid) or {}
    slots = sp.get('slots') or []
    chk('10 supervision-photos 按槽位下发（老包是 tag 分组）',
        isinstance(slots, list) and len(slots) == 11, len(slots))
    cond = [s for s in slots if s.get('section') == 'cond']
    truck = [s for s in slots if s.get('section') == 'truck']
    chk('11 ④ 四个槽位、每槽 cap=1', len(cond) == 4
        and all(s.get('cap') == 1 for s in cond),
        [(s.get('key'), s.get('cap')) for s in cond])
    side = next((s for s in cond if s.get('key') == 'container_side'), {})
    chk('12 ④ 柜侧槽 = 带柜号 + 其他侧面 两档并集（4 张）',
        len(side.get('items') or []) == 4,
        [i.get('tag') for i in (side.get('items') or [])])
    emp = next((s for s in truck if s.get('key') == 'empty_container'), {})
    chk('13 ⑦ 空柜档候选 4 张、cap=3',
        len(emp.get('items') or []) == 4 and emp.get('cap') == 3,
        '%s cap=%s' % (len(emp.get('items') or []), emp.get('cap')))
    chk('14 ⑦ 七个档都在（含新拆的两档柜侧）',
        [s.get('key') for s in truck]
        == ['truck_head', 'side_no', 'side_other', 'empty_container',
            'loading_process', 'other', 'container_lock'],
        [s.get('key') for s in truck])

    # 5) 出报告（picks=None = 走自动值），解 docx 验图
    #    报告要求先有清单（没清单 = 没有 Packing list 区块，直接 400）。
    #    fixture 自带 3 行，不依赖仓库外的真实客户清单（那份不随包分发，
    #    缺了也不该让 ④/⑦ 的验证跑不起来）。
    try:
        from openpyxl import Workbook
        xlsx = os.path.join(tempfile.gettempdir(), 'pl_pkg_slots_list.xlsx')
        wb = Workbook()
        ws = wb.active
        ws.append(['Part Number', 'DESCRIPTION', 'Package Number',
                   'Order Qty', 'Loading Qty', 'Quantity Check result'])
        for i in range(3):
            ws.append(['2030BG0000%03d' % (91 + i), 'FIXTURE ITEM %d' % i,
                       str(i + 1), '10', '10', 'OK'])
        wb.save(xlsx)
        code, ir = post_file('/api/products/import', {'container_id': cid},
                             [('file', xlsx, os.path.basename(xlsx))])
        chk('14b 导入清单 fixture', code == 200
            and (ir or {}).get('snap_rows', 0) == 3,
            '%s %s' % (code, json.dumps(ir, ensure_ascii=False)[:150]))
    except Exception as e:      # pragma: no cover
        chk('14b 导入清单 fixture', False, e)

    code, rr = post_json('/api/report/loading-docx', {'container_id': cid})
    path = (rr or {}).get('path')
    chk('15 出报告成功', code == 200 and bool(path),
        (rr or {}).get('detail') if code != 200 else path)
    if code == 200 and path:
        docx = path if os.path.isabs(path) else os.path.join(DBHOME, path)
        chk('15b 报告文件存在', os.path.exists(docx), docx)
        with zipfile.ZipFile(docx) as z:
            xml = z.read('word/document.xml').decode('utf8')
            rels = z.read('word/_rels/document.xml.rels').decode('utf8')
            media = {}
            for nm in z.namelist():
                if nm.startswith('word/media/'):
                    media[nm.split('/')[-1]] = z.read(nm)

        # 文档里图片出现顺序 → 媒体文件名 → 平均色
        rid2img = dict(re.findall(r'Id="([^"]+)"[^>]*Target="media/([^"]+)"',
                                  rels))
        seq = []
        for pos, rid in [(m.start(), m.group(1))
                         for m in re.finditer(r'r:embed="([^"]+)"', xml)]:
            img = rid2img.get(rid)
            if not img or img not in media:
                continue
            im = Image.open(io.BytesIO(media[img])).convert('RGB')
            im = im.resize((1, 1))
            seq.append((pos, img, im.getpixel((0, 0))))

        i_gen = xml.find('General Information')
        i_plist = xml.find('Packing list data')
        i_truck = xml.find('Truck picture')
        sec4 = [s for s in seq if i_gen < s[0] < i_plist]
        sec7 = [s for s in seq if s[0] > i_truck]

        chk('16 ④ 恰好 4 张（四槽各一张，不多不少）',
            len(sec4) == 4, '%d 张' % len(sec4))
        chk('16b ④ 空柜格取**最新**那张（橄榄，不是最早的黄）',
            len(sec4) == 4 and color_name(sec4[0][2]) == '橄榄',
            [color_name(s[2]) for s in sec4])

        got = [color_name(s[2]) for s in sec7]
        want = ['红', '绿', '蓝', '天蓝', '黄', '青', '洋红',
                '紫', '青绿', '深灰', '棕', '粉']
        chk('17 ⑦ 恰好 12 张（其他侧面 cap=2 截掉金、空柜 cap=3 截掉橄榄、'
            '锁门 cap=3 三张全进）',
            len(sec7) == 12, '%d 张 %s' % (len(sec7), got))
        chk('18 🔴 ⑦ 媒体顺序 = 固定叙事顺序（车头→带柜号→另一侧→空柜3→'
            '装柜→锁门3）', got == want, '\n     got = %s\n     want= %s'
            % (got, want))
        chk('19 ⑦ 不含被封条占用的那张（封条只进④）',
            '橙' not in got, got)

    # 6) 前端也要是新版：exe 托管的就是包内那份 bundle，且与仓库构建一致。
    #    这次 ④/⑦ 的交互（单选、按槽位分组）全在前端，后端对了不代表
    #    老板看到的界面是对的（打包时忘了 npm run build 就会静默出旧界面）。
    try:
        import hashlib
        with urllib.request.urlopen(BASE + '/app/', timeout=20) as r:
            html = r.read().decode('utf8', 'replace')
        served = re.findall(r'assets/(index-[A-Za-z0-9_-]+\.js)', html)
        pkg_assets = os.path.join(RUN_DIR, '_internal', 'web-app-dist',
                                  'assets')
        if not os.path.isdir(pkg_assets):      # 复制到 ASCII 目录后按 EXE 定位
            pkg_assets = os.path.join(os.path.dirname(EXE), '_internal',
                                      'web-app-dist', 'assets')
        on_disk = sorted(os.listdir(pkg_assets)) if os.path.isdir(pkg_assets) else []
        js_on_disk = [x for x in on_disk if x.endswith('.js')]
        chk('20 前端入口指向包内那份 bundle',
            bool(served) and served[0] in on_disk, 'served=%s disk=%s'
            % (served[:1], js_on_disk))

        def _sha(p):
            with open(p, 'rb') as f:
                return hashlib.sha256(f.read()).hexdigest()

        repo_bundle = os.path.join(REPO, 'tools', 'productlib', 'web-app-dist',
                                   'assets', served[0] if served else '')
        pkg_bundle = os.path.join(pkg_assets, served[0]) if served else ''
        same = (served and os.path.exists(repo_bundle)
                and os.path.exists(pkg_bundle)
                and _sha(repo_bundle) == _sha(pkg_bundle))
        chk('21 包内前端 = 仓库构建产物（打包前没忘 npm run build）',
            bool(same), 'repo=%s pkg=%s'
            % (os.path.basename(repo_bundle or ''),
               os.path.basename(pkg_bundle or '')))
    except Exception as e:      # pragma: no cover
        chk('20 前端入口指向包内那份 bundle', False, e)
        chk('21 包内前端 = 仓库构建产物（打包前没忘 npm run build）',
            False, e)
finally:
    srv.terminate()
    try:
        _errlog.flush()
        _errlog.close()
    except Exception:
        pass
    time.sleep(0.5)

print('')
if fails:
    print('=== FAIL %d 项：%s' % (len(fails), fails))
    sys.exit(1)
print('=== ALL_PASS')
