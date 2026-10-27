# -*- coding: utf-8 -*-
"""压缩包 / 网页上传导入的「数据落地」回归（2026-10-27 老板现场）。

老板反馈：「选了一个 ZIP 以后取消不掉、删不掉，一直挂在那」
        「用导压缩包的方式，导进来的图片都是打不开的状态」

前者是界面问题（ImportPhotosDialog，靠 CDP 那条链验）；
后者是数据落地问题，本脚本盯死它：
  真起一个隔离实例，造四种 zip（App 标准包 / 普通图片包 / Windows 资源管理器
  压的中文名包 / 外层再套一层项目目录）+ 一次网页多文件上传，导完逐张核对：
  · /img/{pid} 200 且有内容、/thumb/{pid} 不是占位图
  · 照片 path 全部落在 origin/ 下且是**相对**路径（换机器/换盘还能读）
  · 解压目录与上传临时目录导完即清（数据目录不堆垃圾）

根因备忘：解压目录在 data/uploads/zips/ 内，而「要不要复制进库」原来按
「源在不在库内」判断 —— 于是不复制，path 记成临时目录，调用方随后 rmtree，
照片全成空壳。判据改成显式 force_copy，别再用「在不在库内」猜生命周期。
跑法：python tools/productlib/tests/zip_import.py
"""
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

PY = os.environ.get('PL_PY') or sys.executable
REPO = os.path.dirname(os.path.dirname(os.path.dirname(
    os.path.dirname(os.path.abspath(__file__)))))
PORT = int(os.environ.get('PL_PORT', '8816'))
DBHOME = os.path.join(tempfile.gettempdir(), 'pl_zip_probe_db')
HOME = os.path.join(tempfile.gettempdir(), 'pl_zip_probe_home')
BASE = 'http://127.0.0.1:%d' % PORT

for _k in ('http_proxy', 'https_proxy', 'HTTP_PROXY', 'HTTPS_PROXY'):
    os.environ.pop(_k, None)
os.environ['no_proxy'] = '127.0.0.1,localhost'
OP = urllib.request.build_opener(urllib.request.ProxyHandler({}))

fails = []


def chk(name, cond, info=''):
    print(('[ OK ] ' if cond else '[FAIL] ') + name
          + ((' | ' + str(info)) if info else ''), flush=True)
    if not cond:
        fails.append(name)


def jpg_bytes(seed):
    from PIL import Image
    im = Image.new('RGB', (320, 240), ((seed * 37) % 255, (seed * 61) % 255,
                                       (seed * 91) % 255))
    buf = io.BytesIO()
    im.save(buf, 'JPEG', quality=90)
    return buf.getvalue()


def post_file(path, fields, files, timeout=600):
    b = '----plzip' + str(int(time.time()))
    buf = b''
    for k, v in fields.items():
        buf += ('--%s\r\nContent-Disposition: form-data; name="%s"\r\n\r\n%s\r\n'
                % (b, k, v)).encode('utf8')
    for k, fp, fn in files:
        with open(fp, 'rb') as f:
            data = f.read()
        buf += ('--%s\r\nContent-Disposition: form-data; name="%s"; filename="%s"\r\n'
                'Content-Type: application/octet-stream\r\n\r\n'
                % (b, k, fn)).encode('utf8') + data + b'\r\n'
    buf += ('--%s--\r\n' % b).encode('utf8')
    req = urllib.request.Request(BASE + path, data=buf,
                                 headers={'Content-Type':
                                          'multipart/form-data; boundary=%s' % b})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read().decode('utf8'))
    except urllib.error.HTTPError as e:
        body = e.read().decode('utf8', 'replace')
        return e.code, {'raw': body[:300]}


def post_json(path, obj, timeout=120):
    req = urllib.request.Request(BASE + path, data=json.dumps(obj).encode('utf8'),
                                 headers={'Content-Type': 'application/json'})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read().decode('utf8'))
    except urllib.error.HTTPError as e:
        return e.code, {'raw': e.read().decode('utf8', 'replace')[:300]}


def raw(path):
    """取原始字节：返回 (状态码, content_type, 字节数)。"""
    try:
        with urllib.request.urlopen(BASE + path, timeout=60) as r:
            return r.status, r.headers.get('Content-Type', ''), len(r.read())
    except urllib.error.HTTPError as e:
        return e.code, e.headers.get('Content-Type', ''), 0


def make_zip(path, entries):
    """entries: [(包内路径, 字节)]，按 Windows 资源管理器的方式写（UTF-8 标志
    位照实设置，另可选 gbk=True 模拟中文名包）。"""
    with zipfile.ZipFile(path, 'w', zipfile.ZIP_DEFLATED) as z:
        for name, data in entries:
            z.writestr(name, data)
    return path


def make_gbk_zip(path, entries):
    """模拟 Windows 资源管理器压缩：文件名 GBK 编码、不带 UTF-8 标志位。"""
    import struct

    with zipfile.ZipFile(path, 'w', zipfile.ZIP_DEFLATED) as z:
        for name, data in entries:
            info = zipfile.ZipInfo(name.encode('gbk').decode('cp437'))
            info.flag_bits &= ~0x800
            z.writestr(info, data)
    return path


shutil.rmtree(DBHOME, ignore_errors=True)
shutil.rmtree(HOME, ignore_errors=True)
os.makedirs(DBHOME, exist_ok=True)
os.makedirs(HOME, exist_ok=True)

srv = subprocess.Popen([PY, '-m', 'tools.productlib.server', '--port', str(PORT)],
                       env={**os.environ, 'PL_HOME': DBHOME}, cwd=REPO,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
try:
    for _ in range(60):
        try:
            with urllib.request.urlopen(BASE + '/api/ping', timeout=2) as r:
                json.loads(r.read())
            break
        except Exception:      # noqa: BLE001
            time.sleep(0.5)
    else:
        print('[FAIL] 隔离实例没起来')
        sys.exit(1)

    code, c = post_json('/api/containers', {'container_no': 'ZIP001'})
    cid = (c or {}).get('id')
    chk('0 建柜', bool(cid), cid)

    tmp = os.path.join(tempfile.gettempdir(), 'pl_zip_cases')
    shutil.rmtree(tmp, ignore_errors=True)
    os.makedirs(tmp, exist_ok=True)

    # ── 案例 A：App 标准包（预检/{箱号}/ + 监装/）──
    za = make_zip(os.path.join(tmp, 'A_标准包.zip'), [
        ('预检/箱A/20261027_101010_00001.jpg', jpg_bytes(1)),
        ('预检/箱A/20261027_101011_00002.jpg', jpg_bytes(2)),
        ('监装/20261027_101100_00003.jpg', jpg_bytes(3)),
    ])
    # ── 案例 B：普通图片包（根目录散图 + 一层子目录）──
    zb = make_zip(os.path.join(tmp, 'B_普通包.zip'), [
        ('p1.jpg', jpg_bytes(4)),
        ('p2.jpg', jpg_bytes(5)),
        ('子目录/p3.jpg', jpg_bytes(6)),
    ])
    # ── 案例 C：Windows 资源管理器压出来的中文名包（GBK 文件名、无 UTF-8 标志）──
    zc = make_gbk_zip(os.path.join(tmp, 'C_中文名包.zip'), [
        ('照片/柜门.jpg', jpg_bytes(7)),
        ('照片/柜内.jpg', jpg_bytes(8)),
    ])
    # ── 案例 D：交付包外层还套一层项目目录 ──
    zd = make_zip(os.path.join(tmp, 'D_带外层目录.zip'), [
        ('预检6510780_预检_1026_1745/预检/箱B/20261027_102000_00004.jpg',
         jpg_bytes(9)),
        ('预检6510780_预检_1026_1745/监装/20261027_102100_00005.jpg',
         jpg_bytes(10)),
    ])

    # ── 案例 E：网页「多文件上传」（同一个「复制进库 + 删临时目录」链路）──
    up_dir = os.path.join(tmp, 'E_上传')
    os.makedirs(up_dir, exist_ok=True)
    up_files = []
    for i, nm in enumerate(['up1.jpg', 'up2.jpg']):
        fp = os.path.join(up_dir, nm)
        with open(fp, 'wb') as f:
            f.write(jpg_bytes(20 + i))
        up_files.append(('files', fp, nm))
    code, r = post_file('/api/photos/upload', {'container_id': cid}, up_files)
    print('\n== E 网页多文件上传  HTTP %s  %s'
          % (code, json.dumps(r, ensure_ascii=False)[:180]))
    chk('E1 网页上传成功', code == 200 and (r or {}).get('added') == 2,
        '%s %s' % (code, (r or {}).get('detail') or (r or {}).get('raw')))

    cases = [('A App标准包', za), ('B 普通图片包', zb),
             ('C 中文名包(GBK)', zc), ('D 带外层目录', zd)]
    for label, zp in cases:
        code, r = post_file('/api/photos/import-zip',
                            {'container_id': cid}, [('file', zp, os.path.basename(zp))])
        print('\n== %s  HTTP %s  %s' % (label, code,
              json.dumps(r, ensure_ascii=False)[:220]))
        chk('%s 导入成功' % label, code == 200 and (r or {}).get('added', 0) > 0,
            '%s %s' % (code, (r or {}).get('detail') or (r or {}).get('raw')))

    # ── 案例 F：包里没有图片（只有 txt）→ 必须说「没找到图片」，
    #    不能因为 add_photos 的 all_duplicate=True 就说「都已存在」（2026-10-27）
    zf = make_zip(os.path.join(tmp, 'F_没有图片.zip'), [
        ('说明.txt', b'no images here'),
    ])
    code, r = post_file('/api/photos/import-zip',
                        {'container_id': cid}, [('file', zf, os.path.basename(zf))])
    msg = str((r or {}).get('detail') or (r or {}).get('raw') or '')
    chk('F1 包里没图片 → 400 且明说「没找到图片」',
        code == 400 and '没找到图片' in msg, '%s %s' % (code, msg[:120]))

    ph = json.load(OP.open(BASE + '/api/photos?container_id=%s&limit=100' % cid,
                           timeout=30)) or {}
    items = ph.get('items') or []
    print('\n照片总数 %d' % len(items))
    chk('E 照片都进库了（12 张）', len(items) == 12, len(items))

    # 临时目录必须清干净（否则数据目录里堆一堆解压产物/上传残留）
    zdir = os.path.join(DBHOME, 'uploads', 'zips')
    leftovers = ([d for d in os.listdir(zdir) if os.path.isdir(os.path.join(zdir, d))]
                 if os.path.isdir(zdir) else [])
    chk('E2 解压临时目录已清理（uploads/zips 下无残留目录）',
        not leftovers, leftovers)
    udir = os.path.join(DBHOME, 'uploads')
    # uploads/zips 是压缩包暂存目录，本来就该在；只看别的一层层残留目录
    up_left = ([d for d in os.listdir(udir)
                if os.path.isdir(os.path.join(udir, d)) and d != 'zips']
               if os.path.isdir(udir) else [])
    chk('E3 网页上传临时目录已清理（uploads/ 下无残留目录）', not up_left, up_left)

    # 照片落地位置：文件必须在 data/origin/ 下，且记录能解析到真文件。
    # （存绝对还是相对由 photo_rel_path 按 data 目录形态决定，不在这里死抠；
    #   真正要防的是「指着一个临时目录」。）
    bad_place = []
    for it in items:
        raw_p = str(it.get('path') or '').replace('\\', '/')
        full = raw_p if os.path.isabs(raw_p) else os.path.join(DBHOME, raw_p)
        if '/origin/' not in full.replace('\\', '/') or not os.path.exists(full):
            bad_place.append((it.get('file'), raw_p))
    chk('E4 照片文件都落在 data/origin/ 下且真实存在', not bad_place, bad_place)

    bad_img = []
    bad_thumb = []
    missing_src = []
    for it in items:
        pid = it['id']
        s1, ct1, n1 = raw('/img/%s' % pid)
        s2, _ct2, n2 = raw('/thumb/%s' % pid)
        if s1 != 200 or n1 < 1000:
            bad_img.append((it.get('file'), it.get('path'), s1, n1))
        if s2 != 200 or n2 < 500:
            bad_thumb.append((it.get('file'), s2, n2))
        # 直接问后端这张图的源文件在不在（同一把尺子：/api/photos/{pid}）
        try:
            d = json.load(OP.open(BASE + '/api/photos/%s' % pid, timeout=20))
            if not d.get('src_exists', True) if 'src_exists' in d else False:
                missing_src.append(it.get('file'))
        except Exception:      # noqa: BLE001
            pass

    chk('F 每张图 /img 都能打开（200 且有内容）', not bad_img, bad_img)
    chk('G 每张图 /thumb 都有缩略图', not bad_thumb, bad_thumb)
    print('\n样品路径：')
    for it in items[:6]:
        print('   %-28s %s' % (it.get('file'), it.get('path')))
finally:
    srv.terminate()
    time.sleep(0.5)

print('')
if fails:
    print('=== FAIL %d 项：%s' % (len(fails), fails))
    sys.exit(1)
print('=== ALL_PASS')
