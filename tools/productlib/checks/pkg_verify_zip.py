# -*- coding: utf-8 -*-
"""打包版实测：压缩包导入（/api/photos/import-zip）在 exe 里能不能用。

为什么单开一支：2026-10-27 老板报的「压缩包导进来的图全打不开」是**路径
落地**问题，源码单测全绿也完全可能因为环境不同（打包后 CWD、data 目录形态
都变了）而复发。发版前必须在真 exe 上把这条路走一遍。

黑盒验：造一个标准包 zip → POST 导入 → 照片进库 → /img 返回真图片（不是
占位图）→ 文件落在 data/origin/ 下 → 临时目录已清。

用法：python tools/productlib/checks/pkg_verify_zip.py [exe路径]
"""
import glob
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

REPO = r'D:\G-TickPicture'


def _latest_exe():
    hits = sorted(glob.glob(os.path.join(
        REPO, 'dist', '*', '集刻产品库', '集刻产品库.exe')))
    return hits[-1] if hits else ''


EXE = (sys.argv[1] if len(sys.argv) > 1
       else os.environ.get('PL_PKG_EXE') or _latest_exe())
PORT = int(os.environ.get('PL_PKG_PORT') or 8797)
DBHOME = os.path.join(tempfile.gettempdir(), 'pl_pkg_zip_db')
BASE = 'http://127.0.0.1:%d' % PORT

# 中文目录跑 exe 会报「Could not load embedded PKG archive」，复制到 ASCII 目录；
# 本机 http_proxy 会把 127.0.0.1 也代理掉，必须 bypass（两条老坑，见脚本头）。
for _k in ('http_proxy', 'https_proxy', 'HTTP_PROXY', 'HTTPS_PROXY'):
    os.environ.pop(_k, None)
os.environ['no_proxy'] = os.environ['NO_PROXY'] = '127.0.0.1,localhost'
OP = urllib.request.build_opener(urllib.request.ProxyHandler({}))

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

RUN_DIR = os.path.dirname(EXE)
if any(ord(ch) > 127 for ch in os.path.abspath(RUN_DIR)):
    ascii_home = os.path.join(tempfile.gettempdir(), 'pl_pkg_zip_app')
    shutil.rmtree(ascii_home, ignore_errors=True)
    shutil.copytree(RUN_DIR, ascii_home)
    EXE = os.path.join(ascii_home, os.path.basename(EXE))
    print('   中文目录，已复制到 ASCII 路径再跑：%s' % ascii_home, flush=True)

shutil.rmtree(DBHOME, ignore_errors=True)
os.makedirs(DBHOME, exist_ok=True)
_err = open(os.path.join(tempfile.gettempdir(), 'pl_pkg_zip_exe.log'), 'wb')
srv = subprocess.Popen([EXE, '--port', str(PORT)],
                       env={**os.environ, 'PL_HOME': DBHOME}, cwd=RUN_DIR,
                       stdout=_err, stderr=subprocess.STDOUT)


def http_json(path, retries=60, timeout=15):
    for _ in range(retries):
        try:
            with OP.open(BASE + path, timeout=timeout) as r:
                return json.loads(r.read().decode('utf8'))
        except urllib.error.HTTPError:
            return None
        except Exception:      # noqa: BLE001
            time.sleep(0.5)
    return None


def post_json(path, obj, timeout=120):
    req = urllib.request.Request(BASE + path, data=json.dumps(obj).encode('utf8'),
                                 headers={'Content-Type': 'application/json'})
    try:
        with OP.open(req, timeout=timeout) as r:
            return r.status, json.loads(r.read().decode('utf8'))
    except urllib.error.HTTPError as e:
        return e.code, {'raw': e.read().decode('utf8', 'replace')[:200]}


def post_file(path, fields, files, timeout=900):
    b = '----plpkgz' + str(int(time.time()))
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
        with OP.open(req, timeout=timeout) as r:
            return r.status, json.loads(r.read().decode('utf8'))
    except urllib.error.HTTPError as e:
        return e.code, {'raw': e.read().decode('utf8', 'replace')[:300]}


try:
    ping = http_json('/api/ping') or {}
    chk('1 打包版起来了', bool(ping.get('app')), ping.get('version'))
    chk('2 mode=frozen', ping.get('mode') == 'frozen', ping.get('mode'))

    code, c = post_json('/api/containers', {'container_no': 'PKGZIP'})
    cid = (c or {}).get('id')
    chk('3 建柜', bool(cid), cid)

    # 造一个标准包 zip（预检/箱A + 监装），与老板手上的交付包同形
    tmp = os.path.join(tempfile.gettempdir(), 'pl_pkg_zip_case')
    shutil.rmtree(tmp, ignore_errors=True)
    os.makedirs(tmp, exist_ok=True)
    from PIL import Image
    zp = os.path.join(tmp, '打包版测试包.zip')

    def _jpg(seed):
        im = Image.new('RGB', (360, 270), ((seed * 41) % 255, (seed * 71) % 255,
                                           (seed * 23) % 255))
        buf = io.BytesIO()
        im.save(buf, 'JPEG', quality=90)
        return buf.getvalue()

    with zipfile.ZipFile(zp, 'w', zipfile.ZIP_DEFLATED) as z:
        z.writestr('预检/箱A/20261027_160001_00001.jpg', _jpg(3))
        z.writestr('监装/20261027_160100_00002.jpg', _jpg(4))

    code, r = post_file('/api/photos/import-zip', {'container_id': cid},
                        [('file', zp, os.path.basename(zp))])
    chk('4 压缩包导入成功', code == 200 and (r or {}).get('added') == 2,
        '%s %s' % (code, json.dumps(r, ensure_ascii=False)[:200]))

    ph = http_json('/api/photos?container_id=%s&limit=20' % cid) or {}
    items = ph.get('items') or []
    chk('5 照片进库 2 张', len(items) == 2, len(items))

    bad = []
    for it in items:
        try:
            with OP.open(BASE + '/img/%s' % it['id'], timeout=30) as rr:
                if rr.status != 200 or len(rr.read()) < 1000:
                    bad.append(it.get('file'))
        except Exception:      # noqa: BLE001
            bad.append(it.get('file'))
    chk('6 🔴 每张图 /img 都能打开（不是打不开的空壳）', not bad, bad)

    bad_place = []
    for it in items:
        p = str(it.get('path') or '').replace('\\', '/')
        full = p if os.path.isabs(p) else os.path.join(DBHOME, p)
        if '/origin/' not in full.replace('\\', '/') or not os.path.exists(full):
            bad_place.append((it.get('file'), p))
    chk('7 照片文件落在 data/origin/ 下且真实存在', not bad_place, bad_place)

    zdir = os.path.join(DBHOME, 'uploads', 'zips')
    left = ([d for d in os.listdir(zdir) if os.path.isdir(os.path.join(zdir, d))]
            if os.path.isdir(zdir) else [])
    chk('8 解压临时目录已清理', not left, left)
finally:
    srv.terminate()
    try:
        _err.flush()
        _err.close()
    except Exception:          # noqa: BLE001
        pass
    time.sleep(0.5)

print('')
if fails:
    print('=== FAIL %d 项：%s' % (len(fails), fails))
    sys.exit(1)
print('=== ALL_PASS')
