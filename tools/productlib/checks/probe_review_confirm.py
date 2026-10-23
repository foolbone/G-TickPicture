# -*- coding: utf-8 -*-
"""只读探针：复现 cdp_vue_review 14/15/15b 失败，定位确认入库到底卡在哪。

不起 Edge、不点 UI —— 直接打后端 API，把「候选 → 确认 → 候选消失」走一遍，
看是哪一步返回错。隔离实例 8825，不碰 8765/8766。
"""
import json
import os
import shutil
import subprocess
import sqlite3
import sys
import tempfile
import time
import urllib.error
import urllib.request

PORT = int(os.environ.get('PL_PORT', '8825'))
BASE = 'http://127.0.0.1:%d' % PORT
DBHOME = os.path.join(tempfile.gettempdir(), 'pl_probe_rv_db')
PY = os.environ.get('PL_PY') or sys.executable
REPO = os.path.dirname(os.path.dirname(os.path.dirname(
    os.path.dirname(os.path.abspath(__file__)))))


def _req(method, path, obj=None, timeout=60):
    data = json.dumps(obj).encode('utf8') if obj is not None else None
    req = urllib.request.Request(BASE + path, data=data, method=method,
                                 headers={'Content-Type': 'application/json'})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read().decode('utf-8'))
    except urllib.error.HTTPError as e:
        return e.code, {'raw': e.read().decode('utf8', 'replace')[:400]}
    except Exception as e:  # noqa: BLE001
        return -1, {'exc': str(e)}


def hj(path, timeout=10):
    try:
        with urllib.request.urlopen(BASE + path, timeout=timeout) as r:
            return json.loads(r.read().decode('utf-8'))
    except Exception as e:  # noqa: BLE001
        return {'exc': str(e)}


shutil.rmtree(DBHOME, ignore_errors=True)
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
    print('隔离实例没起来'); sys.exit(1)

try:
    from PIL import Image
    tmpd = os.path.join(tempfile.gettempdir(), 'pl_probe_rv')
    shutil.rmtree(tmpd, ignore_errors=True)
    os.makedirs(tmpd)
    files = []
    for i in range(6):
        p = os.path.join(tmpd, 'RV_%02d.jpg' % i)
        Image.new('RGB', (1200, 900), (60 + i * 30, 120, 190)).save(p)
        files.append(p)

    def upload(paths, fields):
        b = '----plrv' + str(int(time.time()))
        buf = b''
        for k, v in fields.items():
            buf += ('--%s\r\nContent-Disposition: form-data; name="%s"\r\n\r\n%s\r\n'
                    % (b, k, v)).encode('utf8')
        for fp in paths:
            with open(fp, 'rb') as f:
                d = f.read()
            buf += ('--%s\r\nContent-Disposition: form-data; name="files";'
                    ' filename="%s"\r\nContent-Type: application/octet-stream\r\n\r\n'
                    % (b, os.path.basename(fp))).encode('utf8')
            buf += d + b'\r\n'
        buf += ('--%s--\r\n' % b).encode('utf8')
        req = urllib.request.Request(
            BASE + '/api/photos/upload', data=buf,
            headers={'Content-Type': 'multipart/form-data; boundary=%s' % b})
        try:
            with urllib.request.urlopen(req, timeout=600) as r:
                return json.loads(r.read().decode('utf-8'))
        except urllib.error.HTTPError as e:
            return {'code': e.code, 'raw': e.read().decode('utf8', 'replace')[:300]}

    code, c = _req('POST', '/api/containers',
                   {'container_no': 'VRV1', 'inspector': 'cdp'})
    cid = (c or {}).get('id')
    print('建柜', code, cid)

    up = upload(files, {'container_id': cid})
    print('上传', json.dumps(up, ensure_ascii=False)[:160])

    d = hj('/api/photos?container_id=%s&limit=50' % cid)
    pids = [x['id'] for x in (d.get('items') or [])]
    print('照片 id 数', len(pids))

    NEW_V = '2030BG0000011'
    NEW_V2 = '2030BG0000022'
    NEW_OCR = '2030BG0000033'
    con = sqlite3.connect(os.path.join(DBHOME, 'productlib.db'), timeout=30)
    con.execute("UPDATE photos SET govern_state='done'")
    con.execute("UPDATE photos SET photo_usage='预检', photo_kind='label', kind_conf=0.95")
    con.execute("UPDATE photos SET vision_codes=? WHERE id=?",
                (json.dumps([NEW_V]), pids[0]))
    con.execute("UPDATE photos SET vision_codes=? WHERE id=?",
                (json.dumps([NEW_V2]), pids[1]))
    con.execute("UPDATE photos SET vision_codes=? WHERE id=?",
                (json.dumps([NEW_V]), pids[2]))
    con.execute("INSERT INTO ocr_tokens (photo_id, raw_text, confidence, created_at)"
                " VALUES (?,?,?,datetime('now'))", (pids[0], 'PN:' + NEW_V, 0.93))
    con.execute("INSERT INTO ocr_tokens (photo_id, raw_text, confidence, created_at)"
                " VALUES (?,?,?,datetime('now'))", (pids[3], NEW_OCR, 0.91))
    con.commit()
    con.close()

    dsc = hj('/api/discover')
    items = dsc.get('items') or []
    print('候选数', len(items), '编码', [x.get('code') for x in items])
    for x in items:
        print('   候选 %s photo_ids=%s conf=%s' % (
            x.get('code'), x.get('photo_ids'), x.get('confidence')))

    print('--- 逐个打 /api/products/from-photo ---')
    for x in items:
        st, r = _req('POST', '/api/products/from-photo',
                     {'code': x['code'], 'name': '', 'spec': '',
                      'photo_ids': x.get('photo_ids') or [], 'by': 'probe'})
        print('   %s -> %s %s' % (x['code'], st,
                                  json.dumps(r, ensure_ascii=False)[:300]))

    dsc2 = hj('/api/discover')
    print('确认后候选数', len(dsc2.get('items') or []),
          [x.get('code') for x in (dsc2.get('items') or [])])
    tot = hj('/api/products?limit=100')
    print('产品库 total', tot.get('total'))
    for p in (tot.get('items') or []):
        print('   ', p.get('code'), p.get('name'), p.get('review_state'))

    print('--- /api/discover/count ---')
    print(json.dumps(hj('/api/discover/count'), ensure_ascii=False))
finally:
    srv.terminate()
