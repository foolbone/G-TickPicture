# -*- coding: utf-8 -*-
"""删柜回归（2026-12-16 老板：柜子被重复创建 / 创建错了之后，没法删除）。

柜号建柜后改不了（update_container 不收 container_no），建错 / 重复建只能删了
重建 —— 之前根本没有删柜接口。本脚本真起一个隔离实例（PL_HOME 临时目录），
把「删柜」的每条闸门与副作用都盯死：

  A 空柜：不带 cascade 直接删（同步），柜从列表消失
  B 有内容的柜：不带 cascade → 400，**什么都不删**（柜/批次/照片还在）
  C cascade=1 + 有照片 → 后台任务（{started:true}），轮询 purge-status 到结束：
      · 照片记录 / 原图 / 缩略图 / 预览 全删，批次行删
      · 清单行删，**产品库产品记录不动**（与删清单批次同口径）
      · 只删本柜的报告（CNTR#<柜号>- 精确匹配，柜号是别人前缀时不误伤）
      · 最后柜本身删掉
  D cascade=1 + 只有清单/报告、没照片 → 同步返回，不用排队
  E 报错面：柜不存在 400；「（未分柜）」汇总桶不许删 400

跑法：python tools/productlib/tests/container_delete.py
⚠️ 不碰真实库：PL_HOME 指向临时目录 + 独立端口（PL_PORT 可改，默认 8819）。
"""
import io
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

PY = os.environ.get('PL_PY') or sys.executable
REPO = os.path.dirname(os.path.dirname(os.path.dirname(
    os.path.dirname(os.path.abspath(__file__)))))
PORT = int(os.environ.get('PL_PORT', '8819'))
DBHOME = os.path.join(tempfile.gettempdir(), 'pl_ctdel_home')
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


def http(method, path, body=None, timeout=120):
    data = None
    headers = {}
    if body is not None:
        data = json.dumps(body).encode('utf8')
        headers['Content-Type'] = 'application/json'
    req = urllib.request.Request(BASE + path, data=data, headers=headers,
                                 method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read().decode('utf8') or '{}')
    except urllib.error.HTTPError as e:
        raw = e.read().decode('utf8', 'replace')
        try:
            return e.code, json.loads(raw)
        except Exception:  # noqa: BLE001
            return e.code, {'raw': raw[:300]}


def post_file(path, fields, files, timeout=600):
    b = '----plctdel' + str(int(time.time()))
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
        return e.code, {'raw': e.read().decode('utf8', 'replace')[:300]}


def wait_task(timeout=60):
    """轮询 /api/photos/purge-status 直到后台删除任务结束。"""
    t0 = time.time()
    while time.time() - t0 < timeout:
        code, s = http('GET', '/api/photos/purge-status')
        if code == 200 and not s.get('running'):
            return s
        time.sleep(0.4)
    return {'error': 'timeout'}


def main():
    shutil.rmtree(DBHOME, ignore_errors=True)
    os.makedirs(DBHOME, exist_ok=True)
    srv = subprocess.Popen([PY, '-m', 'tools.productlib.server', '--port', str(PORT)],
                           env={**os.environ, 'PL_HOME': DBHOME}, cwd=REPO,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    tmp = os.path.join(tempfile.gettempdir(), 'pl_ctdel_files')
    try:
        for _ in range(60):
            try:
                with urllib.request.urlopen(BASE + '/api/ping', timeout=2) as r:
                    json.loads(r.read())
                break
            except Exception:  # noqa: BLE001
                time.sleep(0.5)
        else:
            print('[FAIL] 隔离实例没起来')
            return 1

        def container_nos():
            code, d = http('GET', '/api/containers')
            return [x['container_no'] for x in (d.get('items') or [])]

        # ── 造柜 ────────────────────────────────────────────────
        _, e = http('POST', '/api/containers', {'container_no': 'JUNK_EMPTY'})
        _, f = http('POST', '/api/containers', {'container_no': 'JUNK_FULL'})
        _, f2 = http('POST', '/api/containers', {'container_no': 'JUNK_FULL2'})
        cid_empty, cid_full, cid_f2 = e['id'], f['id'], f2['id']
        chk('0 建了三个测试柜', all([cid_empty, cid_full, cid_f2]))

        # ── 给 FULL 造内容：2 张真照片（上传）+ 1 个清单批次 2 行 + 报告 ──
        shutil.rmtree(tmp, ignore_errors=True)
        os.makedirs(tmp, exist_ok=True)
        files = []
        for i in range(2):
            fp = os.path.join(tmp, 'p%d.jpg' % i)
            with open(fp, 'wb') as fh:
                fh.write(jpg_bytes(30 + i))
            files.append(('files', fp, 'p%d.jpg' % i))
        code, r = post_file('/api/photos/upload', {'container_id': cid_full}, files)
        chk('0b 上传 2 张照片', code == 200 and r.get('added') == 2,
            '%s %s' % (code, r))

        db = os.path.join(DBHOME, 'productlib.db')
        con = sqlite3.connect(db)
        con.row_factory = sqlite3.Row
        pids = [x['id'] for x in con.execute(
            'SELECT p.id FROM photos p JOIN batches b ON b.id=p.batch_id'
            ' WHERE b.container_id=?', (cid_full,))]
        paths = [x['path'] for x in con.execute(
            'SELECT path FROM photos WHERE id IN (%s)'
            % ','.join('?' * len(pids)), pids)]
        chk('0c 库里 2 张照片', len(pids) == 2 and len(paths) == 2,
            '%s %s' % (pids, paths))
        # 假缩略图 / 假预览（验证 _purge_rows 的缓存图清理路径）
        os.makedirs(os.path.join(DBHOME, 'thumbs'), exist_ok=True)
        os.makedirs(os.path.join(DBHOME, 'view'), exist_ok=True)
        thumb = os.path.join(DBHOME, 'thumbs', pids[0] + '.jpg')
        viewf = os.path.join(DBHOME, 'view', pids[0] + '_a.jpg')
        for p in (thumb, viewf):
            with open(p, 'wb') as fh:
                fh.write(b'x')
        # 清单批次 + 2 行 + 1 个产品（产品不该被删柜带走）
        con.execute("INSERT INTO batches(id,kind,name,container_no,item_count,"
                    "created_at,container_id) VALUES(?,?,?,?,?,?,?)",
                    ('ck_junk', 'checklist', 'junk.xlsx', 'JUNK_FULL', 1,
                     '2026-12-16T10:00:00', cid_full))
        for seq in (1, 2):
            con.execute('INSERT INTO checklist_rows(batch_id,seq,code,code_norm,'
                        'created_at) VALUES(?,?,?,?,?)',
                        ('ck_junk', seq, 'KEEPCODE%d' % seq, 'KEEPCODE%d' % seq,
                         '2026-12-16T10:00:00'))
        con.execute("INSERT INTO products(code,code_norm,name,created_at,updated_at)"
                    " VALUES('KEEPCODE1','KEEPCODE1','保留产品','2026-12-16','2026-12-16')")
        con.commit()
        con.close()

        # 报告文件：FULL 一份、FULL2 一份（JUNK_FULL 是 JUNK_FULL2 的前缀 → 测误伤）
        rdir = os.path.join(DBHOME, 'reports')
        os.makedirs(rdir, exist_ok=True)
        rep_full = 'LOADING REPORT-CNTR#JUNK_FULL-16th_Dec_2026.docx'
        rep_f2 = 'LOADING REPORT-CNTR#JUNK_FULL2-16th_Dec_2026.docx'
        rep_other = 'LOADING REPORT-CNTR#OTHER-16th_Dec_2026.docx'
        for nm in (rep_full, rep_f2, rep_other):
            with open(os.path.join(rdir, nm), 'wb') as fh:
                fh.write(b'PK-fake-docx')

        origin_abs = [os.path.join(DBHOME, p.replace('/', os.sep)) for p in paths]
        chk('0d 原图真实存在', all(os.path.isfile(p) for p in origin_abs),
            origin_abs)

        # ── B 有内容不带 cascade → 400 且什么都没删 ─────────────
        code, r = http('DELETE', '/api/containers/%s' % cid_full)
        chk('B1 有内容的柜不带 cascade → 400', code == 400, (code, r))
        chk('B2 提示里说清里面有什么', '批次' in json.dumps(r, ensure_ascii=False)
            and 'cascade=1' in json.dumps(r, ensure_ascii=False), r)
        chk('B3 拒绝后柜还在', 'JUNK_FULL' in container_nos())
        con = sqlite3.connect(db)
        n_ph = con.execute('SELECT COUNT(*) FROM photos WHERE id IN (%s)'
                           % ','.join('?' * len(pids)), pids).fetchone()[0]
        con.close()
        chk('B4 拒绝后照片没动', n_ph == 2, n_ph)
        chk('B5 拒绝后原图没动', all(os.path.isfile(p) for p in origin_abs))

        # ── A 空柜直接删 ────────────────────────────────────────
        code, r = http('DELETE', '/api/containers/%s' % cid_empty)
        chk('A1 空柜删除成功', code == 200 and r.get('deleted') is True, (code, r))
        chk('A2 空柜从列表消失', 'JUNK_EMPTY' not in container_nos())

        # ── C 连数据删（有照片 → 后台任务）──────────────────────
        code, r = http('DELETE', '/api/containers/%s?cascade=1' % cid_full)
        chk('C1 有照片时返回 started（后台删）',
            code == 200 and r.get('started') is True, (code, r))
        s = wait_task()
        chk('C2 后台任务成功结束', not s.get('error') and s.get('result') is not None,
            s.get('error') or s.get('result'))
        res = s.get('result') or {}
        chk('C3 删了 2 张照片', res.get('deleted_photos') == 2, res)
        chk('C4 删了 2 个批次（照片+清单）', res.get('deleted_batches') == 2, res)
        chk('C5 删了 2 行清单', res.get('deleted_rows') == 2, res)
        chk('C6 删了 1 份本柜报告', res.get('deleted_reports') == 1, res)
        chk('C7 柜从列表消失', 'JUNK_FULL' not in container_nos())
        chk('C8 原图文件已删', not any(os.path.exists(p) for p in origin_abs))
        chk('C9 缩略图/预览已删',
            not os.path.exists(thumb) and not os.path.exists(viewf))
        chk('C10 报告：自己的删了、别人的还在（前缀不误伤）',
            not os.path.exists(os.path.join(rdir, rep_full))
            and os.path.exists(os.path.join(rdir, rep_f2))
            and os.path.exists(os.path.join(rdir, rep_other)))
        con = sqlite3.connect(db)
        chk('C11 库里照片/批次/清单行/柜 全清',
            con.execute('SELECT COUNT(*) FROM photos WHERE id IN (%s)'
                        % ','.join('?' * len(pids)), pids).fetchone()[0] == 0
            and con.execute('SELECT COUNT(*) FROM batches WHERE container_id=?',
                            (cid_full,)).fetchone()[0] == 0
            and con.execute('SELECT COUNT(*) FROM checklist_rows WHERE batch_id=?',
                            ('ck_junk',)).fetchone()[0] == 0
            and con.execute('SELECT COUNT(*) FROM containers WHERE id=?',
                            (cid_full,)).fetchone()[0] == 0)
        chk('C12 产品库产品记录保留（与删清单批次同口径）',
            con.execute("SELECT COUNT(*) FROM products WHERE code_norm='KEEPCODE1'"
                        ).fetchone()[0] == 1)
        con.close()

        # ── D 只有报告没有照片 → 同步删 ─────────────────────────
        code, r = http('DELETE', '/api/containers/%s?cascade=1' % cid_f2)
        chk('D1 无照片的柜同步删（不排队）',
            code == 200 and r.get('deleted') is True, (code, r))
        chk('D2 删了它的报告', r.get('deleted_reports') == 1, r)
        chk('D3 它的报告文件已删', not os.path.exists(os.path.join(rdir, rep_f2)))
        chk('D4 别的报告还在', os.path.exists(os.path.join(rdir, rep_other)))

        # ── E 报错面 ────────────────────────────────────────────
        code, r = http('DELETE', '/api/containers/nope12345')
        chk('E1 柜不存在 → 400', code == 400 and '不存在' in json.dumps(
            r, ensure_ascii=False), (code, r))
        con = sqlite3.connect(db)
        row = con.execute("SELECT id FROM containers WHERE container_no=?",
                          ('_UNCATEGORIZED',)).fetchone()
        unc_id = row[0] if row else 'unc1'
        if not row:
            con.execute("INSERT INTO containers(id,container_no,created_at,updated_at)"
                        " VALUES('unc1',?, '2026-12-16','2026-12-16')",
                        ('_UNCATEGORIZED',))
            con.commit()
        con.close()
        code, r = http('DELETE', '/api/containers/%s?cascade=1' % unc_id)
        chk('E2 （未分柜）汇总桶拒删', code == 400 and '未分柜' in json.dumps(
            r, ensure_ascii=False), (code, r))
    finally:
        srv.terminate()
        try:
            srv.wait(timeout=10)
        except Exception:  # noqa: BLE001
            srv.kill()
        shutil.rmtree(tmp, ignore_errors=True)

    print()
    if fails:
        print('[FAIL] %d 项未过：%s' % (len(fails), fails))
        return 1
    print('[ ALL OK ]')
    return 0


if __name__ == '__main__':
    sys.exit(main())
