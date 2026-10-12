# -*- coding: utf-8 -*-
"""打包版实测（pl-v0.9.0 发版铁律：源码全绿 != 打包版能跑）。

隔离 PL_HOME + 端口 8795 起 exe，验证：
  · /api/ping version=0.9.0 mode=frozen
  · 新端点 supervision-pending（本轮④功能，404 即旧代码）
  · 导 xlsx 清单 + 出报告 → docx pgSz=11909x16834（A4）
"""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.request

EXE = r'D:\G-TickPicture\dist\20261012_221624\集刻产品库\集刻产品库.exe'
PORT = 8795
DBHOME = os.path.join(tempfile.gettempdir(), 'pl_pkg90_db')
REPO = r'D:\G-TickPicture'
XLSX = os.path.join(REPO, '9.13 5x40HQ', 'MIEU2012616.xlsx')

fails = []


def chk(name, cond, info=''):
    print(('[ OK ] ' if cond else '[FAIL] ') + name
          + ((' | ' + str(info)) if info else ''), flush=True)
    if not cond:
        fails.append(name)


shutil.rmtree(DBHOME, ignore_errors=True)
os.makedirs(DBHOME, exist_ok=True)

srv = subprocess.Popen([EXE, '--port', str(PORT)],
                       env={**os.environ, 'PL_HOME': DBHOME},
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

BASE = 'http://127.0.0.1:%d' % PORT


def http_json(path, retries=60, timeout=8):
    for _ in range(retries):
        try:
            with urllib.request.urlopen(BASE + path, timeout=timeout) as r:
                return json.loads(r.read().decode('utf8'))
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


def post_file(path, fields, files, timeout=900):
    b = '----plpkg90' + str(int(time.time()))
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
            return r.status, json.loads(r.read().decode('utf8'))
    except urllib.error.HTTPError as e:
        body = e.read().decode('utf8', 'replace')
        try:
            return e.code, json.loads(body or '{}')
        except Exception:
            return e.code, {'raw': body[:300]}


try:
    ping = http_json('/api/ping')
    chk('1 打包版起来了 /api/ping', ping is not None, ping)
    chk('2 version=0.9.0', (ping or {}).get('version') == '0.9.0',
        (ping or {}).get('version'))
    chk('3 mode=frozen（PyInstaller 模式）', (ping or {}).get('mode') == 'frozen',
        (ping or {}).get('mode'))

    code, c = post_json('/api/containers',
                        {'container_no': 'PKG9001', 'seal_no': 'S9',
                         'inspector': 'pkg'})
    cid = (c or {}).get('id')
    chk('4 建柜', bool(cid), cid)

    code, r = post_file('/api/products/import', {'container_id': cid},
                        [('file', XLSX, os.path.basename(XLSX))])
    chk('5 导入真实清单', code == 200 and (r or {}).get('snap_rows', 0) > 20,
        (r or {}).get('snap_rows'))

    # 上传 2 张监装照并打细分（其中 1 张已确认 → 待办只剩另 1 类）
    from PIL import Image
    tmpd = os.path.join(tempfile.gettempdir(), 'pl_pkg90_photos')
    os.makedirs(tmpd, exist_ok=True)
    files = []
    for i in range(2):
        p = os.path.join(tmpd, 'PK_%02d.jpg' % i)
        Image.new('RGB', (1200, 900), (60 * i, 90, 200)).save(p)
        files.append(('files', p, os.path.basename(p)))
    code, r = post_file('/api/photos/upload', {'container_id': cid}, files)
    chk('6 上传 2 张照片', code == 200 and (r or {}).get('added', 0) == 2,
        (r or {}).get('added'))
    ph = http_json('/api/photos?container_id=%s&limit=20' % cid) or {}
    items = ph.get('items') or []
    for it, tg in zip(items, ['empty_container', 'truck_head']):
        req = urllib.request.Request(
            BASE + '/api/photos/%s/usage' % it['id'],
            data=json.dumps({'usage': '监装', 'by': 'pkg'}).encode('utf8'),
            headers={'Content-Type': 'application/json'}, method='PATCH')
        urllib.request.urlopen(req, timeout=30).read()
        post_json('/api/photos/supervision-tag',
                  {'photo_ids': [it['id']], 'tag': tg, 'by': 'pkg'}, timeout=30)

    # 本轮新端点：supervision-pending
    code, pend = post_json('/api/containers/%s/supervision-pending' % cid, {})
    # 上面是 POST；端点实际是 GET，改用 GET 再试一次
    try:
        req = urllib.request.Request(
            BASE + '/api/containers/%s/supervision-pending' % cid)
        pend = json.loads(urllib.request.urlopen(req, timeout=30).read())
        code = 200
    except urllib.error.HTTPError as e:
        code, pend = e.code, {}
    chk('7 新端点 supervision-pending 在打包版里存在（非404）', code == 200,
        code if code != 200 else pend.get('total'))

    # 出报告验 A4 纸型
    code, rr = post_json('/api/report/loading-docx', {'container_id': cid})
    path = (rr or {}).get('path')
    chk('8 出报告成功', code == 200 and path, (rr or {}).get('detail') if code != 200 else path)
    if code == 200 and path:
        import zipfile
        docx = path if os.path.isabs(path) else os.path.join(DBHOME, path)
        with zipfile.ZipFile(docx) as z:
            xml = z.read('word/document.xml').decode('utf8')
        m = re.search(r'w:pgSz w:w="(\d+)" w:h="(\d+)"', xml)
        chk('9 docx 纸型 = A4（11909x16834）',
            m is not None and m.group(1) == '11909' and m.group(2) == '16834',
            (m.group(0) if m else 'no pgSz'))
finally:
    srv.terminate()

print()
print('PASS' if not fails else 'FAIL %d 项' % len(fails))
sys.exit(0 if not fails else 1)
