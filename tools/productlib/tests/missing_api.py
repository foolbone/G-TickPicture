# -*- coding: utf-8 -*-
"""缺失照片 API 回归（2026-10-22）

覆盖 routes/photos.py 新加的两个端点：
    GET  /api/photos/missing
    POST /api/photos/repair-missing   (scan / fix / copy / mark_skip / retry)

跑法：
    python tools/productlib/tests/missing_api.py

⚠️ 不碰真实库：全程在临时目录里造库 + 造真 jpg。
⚠️ 断言一律用「前后对比」，不写死绝对条数（后面加行就假红）。
"""
import os
import sys
import json
import shutil
import sqlite3
import tempfile
import traceback

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(os.path.dirname(HERE)))
if REPO not in sys.path:
    sys.path.insert(0, REPO)

PASS = 0
FAIL = 0


def ok(name, cond, extra=''):
    global PASS, FAIL
    if cond:
        PASS += 1
        print('  PASS  %s' % name)
    else:
        FAIL += 1
        print('  FAIL  %s %s' % (name, extra))


def jpg(path, seed):
    """造一张「内容不同」的真 jpg（md5 必须互不相同，别用纯色 PIL 图）。"""
    os.makedirs(os.path.dirname(path), exist_ok=True)
    # 最小合法 JPEG：SOI + APP0 + EOI，尾巴上再挂 seed 字节 —— 只要有坏解码器
    # 就报错，所以用 PIL 生成更稳。但 PIL 纯色图内容会被 hash 去重，故写入随机像素。
    from PIL import Image
    import random
    rnd = random.Random(seed)
    im = Image.new('RGB', (24, 24))
    im.putdata([(rnd.randrange(256), rnd.randrange(256), rnd.randrange(256))
                for _ in range(24 * 24)])
    im.save(path, 'JPEG', quality=88)
    return path


def main():
    tmp = tempfile.mkdtemp(prefix='pl_missing_api_')
    home = os.path.join(tmp, 'home')
    origin = os.path.join(home, 'origin')
    src = os.path.join(tmp, 'old_photos')          # 「照片现在在哪」
    os.makedirs(home, exist_ok=True)
    os.environ['PL_HOME'] = home

    # ── 造库 ────────────────────────────────────────────────────
    from tools.productlib import store
    db = os.path.join(home, 'productlib.db')
    # store.connect 自己会 executescript(schema.SCHEMA) + 迁移，别手写建表
    c = store.connect(db)
    # 三张：A 在库里（相对路径，健康）；B 缺失（相对路径、文件不在）；
    #       C 外部绝对路径（旧机器形态，文件不在）
    jpg(os.path.join(origin, 'BOX1', 'A.jpg'), 1)
    os.makedirs(origin, exist_ok=True)
    ids = []
    rows = [
        ('p1', 'origin/BOX1/A.jpg', 'A.jpg'),
        ('p2', 'origin/BOX1/B.jpg', 'B.jpg'),
        # 旧机器形态：绝对路径、不含 data 段、文件已不存在 → external
        ('p3', 'D:\\other_machine\\WXGROUP01\\C.jpg', 'C.jpg'),
    ]
    for pid, p, f in rows:
        # 🔴 photos.id 是 TEXT PRIMARY KEY，必须自己给（不给就是 NULL，
        #    后面的 UPDATE ... WHERE id=? 全部静默匹配 0 行 —— 踩过一次）
        c.execute(
            'INSERT INTO photos(id,path,file,taken_at,govern_state,created_at) '
            'VALUES(?,?,?,?,?,?)',
            (pid, p, f, '2026-10-01 10:00:00', 'failed', '2026-10-01 10:00:00'))
        ids.append(pid)
    c.commit()

    # 源目录里放 B 和 C（同名，内容与库记录一致才该被 copy）
    jpg(os.path.join(src, 'any', 'B.jpg'), 2)
    jpg(os.path.join(src, 'other', 'C.jpg'), 3)
    # 造一个「同名但内容不同」的诱饵，确认不会被误当成原图
    jpg(os.path.join(src, 'decoy', 'B.jpg'), 99)

    # 库里给 B 记 md5（这样 decoy 会被 md5 挡掉；index 会有两份 B）
    import hashlib
    with open(os.path.join(src, 'any', 'B.jpg'), 'rb') as fh:
        bmd5 = hashlib.md5(fh.read()).hexdigest()
    c.execute('UPDATE photos SET md5=? WHERE id=?', (bmd5, ids[1]))
    c.commit()
    c.close()

    # ── 起 TestClient ───────────────────────────────────────────
    from fastapi.testclient import TestClient
    from tools.productlib.server import app
    cli = TestClient(app)

    print('── /api/photos/missing（只读快照）')
    r = cli.get('/api/photos/missing?refresh=1')
    ok('200', r.status_code == 200, r.text[:200])
    d = r.json()
    ok('total=3', d.get('total') == 3, d.get('total'))
    ok('missing=2', d.get('missing') == 2, d.get('missing'))
    ok('needs_copy=2', d.get('needs_copy') == 2, d.get('needs_copy'))
    ok('repairable=0', d.get('repairable') == 0, d.get('repairable'))
    ok('by_dir 非空', len(d.get('by_dir') or []) > 0, d.get('by_dir'))
    ok('by_verdict 有 ok_rel', (d.get('by_verdict') or {}).get('ok_rel') == 1, d.get('by_verdict'))

    print('── POST repair-missing / scan（只读统计）')
    r = cli.post('/api/photos/repair-missing', json={'action': 'scan', 'search': [src]})
    ok('200', r.status_code == 200, r.text[:200])
    d = r.json()
    ok('name_hit=2', d.get('name_hit') == 2, d.get('name_hit'))
    ok('missing=2', d.get('missing') == 2, d.get('missing'))

    print('── 参数校验')
    r = cli.post('/api/photos/repair-missing', json={'action': 'copy', 'search': []})
    ok('空 search 400', r.status_code == 400, r.status_code)
    r = cli.post('/api/photos/repair-missing', json={'action': 'scan', 'search': ['Z:/nope']})
    ok('目录不存在 400', r.status_code == 400, r.status_code)
    r = cli.post('/api/photos/repair-missing', json={'action': 'bogus'})
    ok('非法 action 400', r.status_code == 400, r.status_code)

    print('── POST repair-missing / copy（唯一写盘动作）')
    r = cli.post('/api/photos/repair-missing', json={'action': 'copy', 'search': [src]})
    ok('200', r.status_code == 200, r.text[:300])
    d = r.json()
    ok('copied=2', d.get('copied') == 2, d)
    ok('failed=0', d.get('failed') == 0, d)
    # B 落回原目录结构；C 是外部散路径，按父目录名落 origin/<父目录>/
    # ⚠️ 父目录名不能用 'photos'/'图片' 这种泛称（_GENERIC_DIRS 会判无意义，
    #    落到 origin/_recovered/）—— 这里刻意用像柜号/批次的真实目录名。
    ok('B 落回 origin/BOX1', os.path.isfile(os.path.join(origin, 'BOX1', 'B.jpg')))
    ok('C 按父目录名落 origin/WXGROUP01',
       os.path.isfile(os.path.join(origin, 'WXGROUP01', 'C.jpg')), os.listdir(origin))
    # md5 挡诱饵：落盘内容必须等于 any 那份，不是 decoy 那份
    with open(os.path.join(origin, 'BOX1', 'B.jpg'), 'rb') as fh:
        ok('B 补的是 md5 一致那份', hashlib.md5(fh.read()).hexdigest() == bmd5)

    print('── 复制后快照应清零')
    d = cli.get('/api/photos/missing?refresh=1').json()
    ok('missing=0', d.get('missing') == 0, d.get('missing'))
    ok('total 不变', d.get('total') == 3, d.get('total'))

    print('── 幂等：再跑一次 copy 不该重复复制')
    d = cli.post('/api/photos/repair-missing', json={'action': 'copy', 'search': [src]}).json()
    ok('copied=0', d.get('copied') == 0, d)
    ok('not_found=0（已无缺失）', d.get('not_found') == 0, d)

    print('── fix / retry / mark_skip')
    # 再造一张「绝对路径含 data 段、能拼到当前根」的行 → resolvable → fix 能修
    c = store.connect(db)
    c.execute('INSERT INTO photos(id,path,file,taken_at,govern_state,created_at) '
              'VALUES(?,?,?,?,?,?)',
              ('p4', 'D:\\old\\data\\origin\\BOX1\\A.jpg', 'A2.jpg',
               '2026-10-01 10:00:00', 'failed', '2026-10-01 10:00:00'))
    nid = 'p4'
    c.commit()
    c.close()

    d = cli.get('/api/photos/missing?refresh=1').json()
    ok('resolvable 计入 repairable', d.get('repairable') == 1, d.get('repairable'))

    d = cli.post('/api/photos/repair-missing', json={'action': 'fix'}).json()
    ok('fix repaired=1', d.get('repaired') == 1, d)
    c = store.connect(db)
    p = c.execute('SELECT path FROM photos WHERE id=?', (nid,)).fetchone()[0]
    c.close()
    ok('fix 后 path 变相对', p == 'origin/BOX1/A.jpg', p)

    # retry：已能解析的 failed → pending（A 那张 ok_rel 的就是 failed 状态）
    d = cli.post('/api/photos/repair-missing', json={'action': 'retry'}).json()
    ok('retry updated>0', d.get('updated') > 0, d)

    # mark_skip：文件确实不存在的 failed → skipped
    c = store.connect(db)
    c.execute('INSERT INTO photos(id,path,file,taken_at,govern_state,created_at) '
              'VALUES(?,?,?,?,?,?)',
              ('p5', 'origin/BOX1/GONE.jpg', 'GONE.jpg',
               '2026-10-01 10:00:00', 'failed', '2026-10-01 10:00:00'))
    c.commit()
    c.close()
    d = cli.post('/api/photos/repair-missing', json={'action': 'mark_skip'}).json()
    ok('mark_skip updated>=1', d.get('updated') >= 1, d)
    c = store.connect(db)
    st = c.execute("SELECT govern_state FROM photos WHERE file='GONE.jpg'").fetchone()[0]
    c.close()
    ok('GONE 变 skipped', st == 'skipped', st)

    print()
    print('=' * 50)
    print('PASS %d / FAIL %d' % (PASS, FAIL))
    if FAIL:
        print('目录保留以便排查：%s' % tmp)
        return 1
    shutil.rmtree(tmp, ignore_errors=True)
    return 0


if __name__ == '__main__':
    try:
        sys.exit(main())
    except Exception:
        traceback.print_exc()
        sys.exit(2)
