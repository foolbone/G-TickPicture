# -*- coding: utf-8 -*-
"""repair_photos.py（照片缺失诊断/修复工具）的回归。

造一个「换机器 + 只拷了一部分目录」的典型库，锁住七种路径形态的判定，
以及三种写操作（--fix / --mark-skip / --retry-failed）各自只碰该碰的行。

关键约束（写死在这里，改工具时别破坏）：
  · 只改「能证明新位置存在」的行 —— 绝不把 path 改成同样指不到的地方；
  · --mark-skip 只吃 failed 且文件确实找不到的；done/pending 一张都不许动；
  · --retry-failed 只重置「路径已能解析」的 failed（否则重启治理还是失败）；
  · 重复跑必须幂等（第二次 --fix 回写 0 张）。
"""
import io
import os
import sys
import tempfile
from contextlib import redirect_stdout

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.dirname(
    os.path.dirname(os.path.abspath(__file__))))))
from tools.productlib import repair_photos as RP  # noqa: E402

FAILS = []
TOTAL = []


def chk(name, ok, info=None):
    TOTAL.append(1)
    print(('  [ OK ] ' if ok else '  [FAIL] ') + name + (
        '' if info is None else '  -> %s' % (info,)))
    if not ok:
        FAILS.append(name)


TMP = tempfile.mkdtemp(prefix='pl_repair_')
DATA = os.path.join(TMP, 'data')
ORIGIN = os.path.join(DATA, 'origin')
os.makedirs(os.path.join(ORIGIN, 'AAA111'), exist_ok=True)
os.makedirs(os.path.join(ORIGIN, 'BBB222'), exist_ok=True)
DB = os.path.join(DATA, 'productlib.db')


def touch(p, body=b'jpg'):
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, 'wb') as f:
        f.write(body)


# 真实存在的文件
touch(os.path.join(ORIGIN, 'AAA111', 'a1.jpg'))
touch(os.path.join(DATA, 'origin', 'BBB222', 'b1.jpg'))
# 外部目录（模拟老机器的照片目录，本机还在）
EXT = os.path.join(TMP, 'oldphotos')
touch(os.path.join(EXT, 'c1.jpg'))
touch(os.path.join(EXT, 'd1.jpg'))

import sqlite3  # noqa: E402
import hashlib  # noqa: E402

# --map 用到的两处旁证：一个在 data 根之外（旧抓拍盘），一个在 data 根之内
EXT2 = os.path.join(TMP, 'ext2')
touch(os.path.join(EXT2, 'x9.jpg'))
touch(os.path.join(DATA, 'pics', 'z1.jpg'))

# --copy 用到的找回源目录
SRC = os.path.join(TMP, 'src')
touch(os.path.join(SRC, 'rec.jpg'), b'AAA')
touch(os.path.join(SRC, 'a', 'dup.jpg'), b'BBB')     # md5 对得上的那份
touch(os.path.join(SRC, 'b', 'dup.jpg'), b'CCC')     # 同名但内容不同
touch(os.path.join(SRC, 'keep.jpg'), b'DDDDDD')
touch(os.path.join(SRC, 'keep2.jpg'), b'EE')
touch(os.path.join(SRC, 'rel.jpg'), b'F')
touch(os.path.join(SRC, 'xyz.jpg'), b'GG')
# 目标位置已有一份内容不同的 keep.jpg（库记录说应该是 6 字节，实际 1 字节）
touch(os.path.join(ORIGIN, 'BBB222', 'keep.jpg'), b'X')


def md5b(b):
    return hashlib.md5(b).hexdigest()


con = sqlite3.connect(DB)
con.execute('''CREATE TABLE photos(
    id TEXT PRIMARY KEY, file TEXT, path TEXT, batch_id TEXT,
    taken_at INTEGER, govern_state TEXT, govern_error TEXT, md5 TEXT,
    bytes INTEGER, is_dup INTEGER DEFAULT 0)''')
rows = [
    # id, file, path, state            -> 期望 verdict
    ('p1', 'a1.jpg', os.path.join(ORIGIN, 'AAA111', 'a1.jpg'), 'done'),
    # 老机器绝对路径，文件已随 data 拷到本机 -> resolvable
    ('p2', 'b1.jpg', 'Z:/old/data/origin/BBB222/b1.jpg', 'failed'),
    # 相对路径，文件在                      -> ok_rel
    ('p3', 'a1.jpg', 'origin/AAA111/a1.jpg', 'failed'),
    # 截 data 段后仍找不到                  -> missing
    ('p4', 'gone.jpg', 'Z:/old/data/origin/AAA111/gone.jpg', 'failed'),
    # 外部绝对路径，不存在，但本机 oldphotos 里有 -> 需 --map 才 mappable
    ('p5', 'c1.jpg', os.path.join(EXT, 'c1.jpg').replace('/', '\\'), 'failed'),
    # 外部绝对路径，彻底找不到               -> external
    ('p6', 'nope.jpg', 'Q:/nowhere/nope.jpg', 'failed'),
    # path 空                               -> empty
    ('p7', 'zero.jpg', '', 'failed'),
    # 正常的 done 行，任何操作都不该被动
    ('p8', 'b1.jpg', 'origin/BBB222/b1.jpg', 'done'),
    # 老前缀可映射到本机 data 根之外 -> mappable（回写本机绝对路径）
    ('p9', 'x9.jpg', 'Q:/gone/x9.jpg', 'failed'),
    # 老前缀可映射到本机 data 根之内 -> mappable（回写相对）
    ('p10', 'z1.jpg', 'K:/oldroot/z1.jpg', 'failed'),
    # --copy：文件在搜索目录里，md5 对得上 -> 复制到 origin/AAA111/rec.jpg
    ('p11', 'rec.jpg', 'Z:/old/data/origin/AAA111/rec.jpg', 'failed'),
    # --copy：同名多份，只有 md5 一致的那份该被选
    ('p12', 'dup.jpg', 'Z:/old/data/origin/BBB222/dup.jpg', 'failed'),
    # 路径能定位但目标文件大小与库记录不符 -> 不许自动回写
    ('p13', 'keep.jpg', 'Z:/old/data/origin/BBB222/keep.jpg', 'failed'),
    # 外部绝对路径 + 父目录名无意义（新建文件夹）→ 落 origin/_recovered/
    ('p14', 'keep2.jpg', 'Q:/新建文件夹/keep2.jpg', 'failed'),
    # 本来就是相对路径但文件缺了 -> copy 必须落回原目录，不能进 _recovered
    ('p15', 'rel.jpg', 'origin/CCC333/rel.jpg', 'failed'),
    # 外部路径但父目录有意义（老机器上按柜名分目录导入）→ 保结构落 origin/<柜名>/
    ('p16', 'xyz.jpg', 'I:/曼萨尼约10.12 4x40HQ/xyz.jpg', 'failed'),
]
MD5 = {'p11': md5b(b'AAA'), 'p12': md5b(b'BBB'), 'p13': md5b(b'DDDDDD'),
       'p14': md5b(b'EE'), 'p15': md5b(b'F'), 'p16': md5b(b'GG')}
BYTES = {'p11': 3, 'p12': 3, 'p13': 6, 'p14': 2, 'p15': 1, 'p16': 2}
for rid, f, p, st in rows:
    con.execute('INSERT INTO photos(id,file,path,batch_id,taken_at,govern_state,'
                'md5,bytes) VALUES(?,?,?,?,?,?,?,?)',
                (rid, f, p, 'bt1', 0, st, MD5.get(rid), BYTES.get(rid)))
con.commit()
con.close()


def run(argv):
    buf = io.StringIO()
    with redirect_stdout(buf):
        old_stdin = sys.stdin
        sys.stdin = io.StringIO('y\n')
        try:
            rc = RP.main(argv)
        finally:
            sys.stdin = old_stdin
    return rc, buf.getvalue()


def q(sql, args=()):
    c = sqlite3.connect(DB)
    try:
        return c.execute(sql, args).fetchall()
    finally:
        c.close()


print('— 诊断（只读）—')
before = q("SELECT COUNT(*) FROM photos WHERE path LIKE 'Z:/%'")[0][0]
rc, out = run(['--db', DB])
chk('返回码 0', rc == 0, rc)
chk('识别 resolvable', 'resolvable' in out)
after = q("SELECT COUNT(*) FROM photos WHERE path LIKE 'Z:/%'")[0][0]
chk('只读模式不改库', before == after, '%s -> %s' % (before, after))
chk('生成报告文件', '修复报告' in out, out.strip().splitlines()[-1][:60])

print('— --map 前缀重映射 —')
MAPS = ['Q:/gone/=' + RP.norm(EXT2) + '/',
        'K:/oldroot/=' + RP.norm(os.path.join(DATA, 'pics')) + '/']
rc, out = run(['--db', DB] + sum([['--map', m] for m in MAPS], []))
chk('识别 mappable 2 张', 'mappable' in out and '2 ' in out.split('mappable')[1][:8],
    out.split('mappable')[1][:12].strip())
rc, out = run(['--db', DB, '--map', EXT + '=' + os.path.join(DATA, 'x')])
chk('错误映射不产生命中', 'mappable' not in out)

print('— --search 只读统计 —')
rc, out = run(['--db', DB, '--search', SRC])
chk('返回码 0', rc == 0, rc)
chk('报告统计了同名命中', '同名' in out and '命中' in out)
chk('--search 不写盘', not os.path.exists(os.path.join(ORIGIN, 'AAA111', 'rec.jpg')))
chk('--search 不改库', q("SELECT path FROM photos WHERE id='p11'")[0][0].startswith('Z:/'))

print('— --copy（按 md5 校验后补回 data 根）—')
rc, out = run(['--db', DB, '--search', SRC, '--copy', '--yes'])
chk('返回码 0', rc == 0, rc)
rec = os.path.join(ORIGIN, 'AAA111', 'rec.jpg')
dup = os.path.join(ORIGIN, 'BBB222', 'dup.jpg')
keep = os.path.join(ORIGIN, 'BBB222', 'keep.jpg')
chk('文件落到原相对位置', os.path.exists(rec))
chk('复制的是同名那份内容', open(rec, 'rb').read() == b'AAA')
chk('path 改成相对', q("SELECT path FROM photos WHERE id='p11'")[0][0]
    == 'origin/AAA111/rec.jpg', q("SELECT path FROM photos WHERE id='p11'")[0][0])
chk('同名多份时按 md5 选对', os.path.exists(dup) and open(dup, 'rb').read() == b'BBB')
rec2 = os.path.join(ORIGIN, '_recovered', 'keep2.jpg')
chk('外部路径落到 origin/_recovered/',
    os.path.exists(rec2) and open(rec2, 'rb').read() == b'EE')
chk('_recovered 的 path 也写相对',
    q("SELECT path FROM photos WHERE id='p14'")[0][0]
    == 'origin/_recovered/keep2.jpg',
    q("SELECT path FROM photos WHERE id='p14'")[0][0])
chk('copy 不覆盖目标已存在的内容', open(os.path.join(ORIGIN, 'BBB222',
                                                   'keep.jpg'), 'rb').read() == b'X')
relp = os.path.join(ORIGIN, 'CCC333', 'rel.jpg')
chk('相对路径缺失 -> 落回原目录',
    os.path.exists(relp) and open(relp, 'rb').read() == b'F',
    os.path.exists(os.path.join(ORIGIN, '_recovered', 'rel.jpg')) and
    '误落 _recovered' or 'ok')
gan = os.path.join(ORIGIN, '曼萨尼约10.12 4x40HQ', 'xyz.jpg')
chk('外部路径按父目录名保结构',
    os.path.exists(gan) and open(gan, 'rb').read() == b'GG',
    'origin/曼萨尼约10.12 4x40HQ/xyz.jpg')
chk('保结构的 path 也是相对',
    q("SELECT path FROM photos WHERE id='p16'")[0][0]
    == 'origin/曼萨尼约10.12 4x40HQ/xyz.jpg',
    q("SELECT path FROM photos WHERE id='p16'")[0][0])
chk('大小不符的照片 copy 也不碰',
    q("SELECT path FROM photos WHERE id='p13'")[0][0].startswith('Z:/'))
chk('报告里有大小不符段', '大小不符' in out, [l for l in out.splitlines()
                                          if '大小不符' in l][:1])

print('— --fix（回写相对路径）—')
rc, out = run(['--db', DB, '--fix', '--yes'] + sum([['--map', m] for m in MAPS], []))
chk('返回码 0', rc == 0, rc)
p1 = q("SELECT path FROM photos WHERE id='p1'")[0][0]
p2 = q("SELECT path FROM photos WHERE id='p2'")[0][0]
p3 = q("SELECT path FROM photos WHERE id='p3'")[0][0]
p4 = q("SELECT path FROM photos WHERE id='p4'")[0][0]
p6 = q("SELECT path FROM photos WHERE id='p6'")[0][0]
p7 = q("SELECT path FROM photos WHERE id='p7'")[0][0]
p9 = q("SELECT path FROM photos WHERE id='p9'")[0][0]
p10 = q("SELECT path FROM photos WHERE id='p10'")[0][0]
chk('绝对·文件在 -> 相对', p1 == 'origin/AAA111/a1.jpg', p1)
chk('老路径能拼到 -> 相对', p2 == 'origin/BBB222/b1.jpg', p2)
chk('本来就健康的不动', p3 == 'origin/AAA111/a1.jpg', p3)
chk('文件真缺的不动', p4 == 'Z:/old/data/origin/AAA111/gone.jpg', p4)
chk('位置不明的不动', p6 == 'Q:/nowhere/nope.jpg', p6)
chk('空 path 不动', p7 == '', repr(p7))
chk('映射到 data 外 -> 本机绝对', p9 == RP.norm(os.path.join(EXT2, 'x9.jpg')), p9)
chk('映射到 data 内 -> 相对', p10 == 'pics/z1.jpg', p10)
chk('大小不符的不回写',
    q("SELECT path FROM photos WHERE id='p13'")[0][0]
    == 'Z:/old/data/origin/BBB222/keep.jpg',
    q("SELECT path FROM photos WHERE id='p13'")[0][0])
chk('自动备份存在', any(n.startswith('productlib.db.bak-repair-')
                        for n in os.listdir(DATA)),
    [n for n in os.listdir(DATA) if 'bak-repair' in n][:1])

print('— 幂等：再跑一次 --fix 应回写 0 张 —')
rc, out = run(['--db', DB, '--fix', '--yes'] + sum([['--map', m] for m in MAPS], []))
chk('幂等（回写 0）', '路径回写：0 张' in out, [l for l in out.splitlines()
                                         if '路径回写' in l])

print('— --mark-skip（只吃缺文件的 failed）—')
rc, out = run(['--db', DB, '--mark-skip', '--yes'])
chk('返回码 0', rc == 0, rc)
states = dict(q('SELECT id, govern_state FROM photos'))
chk('p4（missing+failed）-> skipped', states['p4'] == 'skipped', states['p4'])
chk('p6（external+failed）留在 failed', states['p6'] == 'failed', states['p6'])
chk('p9（mappable）不被 skip', states['p9'] == 'failed', states['p9'])
chk('p1（done）没被动', states['p1'] == 'done', states['p1'])
chk('p8（done）没被动', states['p8'] == 'done', states['p8'])
err = q("SELECT govern_error FROM photos WHERE id='p4'")[0][0]
chk('govern_error 留痕', err and '[repair]' in err, err)

print('— --retry-failed（只重置能解析的）—')
rc, out = run(['--db', DB, '--retry-failed', '--yes'])
chk('返回码 0', rc == 0, rc)
states = dict(q('SELECT id, govern_state FROM photos'))
chk('p2 -> pending', states['p2'] == 'pending', states['p2'])
chk('p3 -> pending', states['p3'] == 'pending', states['p3'])
chk('p9（已映射到本机）-> pending', states['p9'] == 'pending', states['p9'])
chk('p6（位置不明）仍 failed', states['p6'] == 'failed', states['p6'])
chk('p4（已 skip）不被捞回', states['p4'] == 'skipped', states['p4'])

print('')
if FAILS:
    print('FAIL %d :: %s' % (len(FAILS), ', '.join(FAILS)))
    sys.exit(1)
print('ALL PASS (%d 项)' % len(TOTAL))
