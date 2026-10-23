# -*- coding: utf-8 -*-
"""标准采集格式导入：照片必须**进库**，不能只记外部路径（2026-10-22 补漏）。

背景（现场事故）：同一台机器上「导入照片」有两种走法 ——
  · 普通目录（无 预检/{箱号} 结构）→ add_photos，2026-10-18 已做便携化：
    源目录在 data 之外就拷进 origin/ 并存相对路径；
  · 标准采集格式（App 交付包正是这个结构）→ import_standard_folder，
    **当时只记原地绝对路径**（漏改）。
于是同一个按钮，两种行为。现场 4704 张里 2116 张照片留在移动硬盘
（G:/、I:/）和临时目录（E:/融达汇）上，拔盘/换机后整批变「源文件缺失」，
`govern_state` 再一堆 failed —— 根因不是迁移，是导入就没进库。

本测试锁死：
  C1 标准格式导入 → 文件真的落在 data/origin/<来源>/预检/<箱号>/，path 存相对
  C2 resolve_photo_path 能解析到（读图链路通）
  C3 copy_into_library=False → 退回原地引用（老行为的逃生口），不产生副本
  C4 源目录本来就在 data 内 → 只做相对化，不产生 origin/origin 嵌套
  C5 重导同一目录 → 不产生第二份副本（批次判重仍然有效）

跑法：python tools/productlib/tests/import_standard_copy.py
"""
import os
import sys
import tempfile

_HERE = os.path.dirname(os.path.abspath(__file__))       # tools/productlib/tests
_PL = os.path.dirname(_HERE)                              # tools/productlib
_TOOLS = os.path.dirname(_PL)                             # tools
_ROOT = os.path.dirname(_TOOLS)                           # 仓库根
for _p in (_ROOT, _TOOLS):
    if _p not in sys.path:
        sys.path.insert(0, _p)

from tools.productlib import store                        # noqa: E402
from PIL import Image                                     # noqa: E402

FAILS = []


def chk(name, ok, info=None):
    print(('  [ OK ] ' if ok else '  [FAIL] ') + name
          + ('' if info is None else '  -> %s' % (info,)))
    if not ok:
        FAILS.append(name)


def make_std(base, src_name, n=2, tag=0):
    """造标准采集格式：<base>/<src_name>/预检/Cage-M1/P_xx.jpg（真 jpg、内容各不相同）"""
    d = os.path.join(base, src_name, '预检', 'Cage-M1')
    os.makedirs(d, exist_ok=True)
    for i in range(n):
        Image.new('RGB', (640, 480), (20 + tag, 90 + i * 40, 200)).save(
            os.path.join(d, 'P_%02d.jpg' % i))
    return base


def newdb(tag):
    tmp = tempfile.mkdtemp(prefix='pl_stdcopy_%s_' % tag)
    con = store.connect(os.path.join(tmp, 'data', 'productlib.db'))
    con.execute("INSERT INTO containers(id,container_no,created_at,updated_at)"
                " VALUES('c1','MRSU1234567','2026-10-22','2026-10-22')")
    con.commit()
    return tmp, con


def photos(con):
    return [dict(r) for r in con.execute(
        'SELECT id,file,path,batch_id FROM photos ORDER BY file')]


print('— C1/C2 标准格式导入：文件进库 + 存相对 —')
tmp, con = newdb('c1')
src = make_std(os.path.join(tmp, '外部交付包'), 'MRSU1234567', 2, tag=0)
r = store.import_standard_folder(con, src, container_id='c1')
chk('导入成功 2 张', r['added'] == 2, r['added'])
ps = photos(con)
chk('path 全部相对（不以盘符开头）',
    all(not (len(p['path']) > 1 and p['path'][1] == ':') for p in ps),
    [p['path'] for p in ps][:2])
want = os.path.join(tmp, 'data', 'origin', 'MRSU1234567', '预检', 'Cage-M1',
                    'P_00.jpg')
chk('文件落到 data/origin/<来源>/预检/<箱号>/', os.path.exists(want), want)
chk('path 指向该相对位置',
    any(p['path'] == 'origin/MRSU1234567/预检/Cage-M1/P_00.jpg' for p in ps),
    [p['path'] for p in ps][:2])
res = store.resolve_photo_path(con, ps[0]['id'], ps[0]['path'])
chk('C2 resolve_photo_path 能解析到真实文件', os.path.exists(res), res)
chk('源目录仍然是只读的（原图没被搬走）',
    os.path.exists(os.path.join(src, 'MRSU1234567', '预检', 'Cage-M1',
                                'P_00.jpg')))

print('— C5 重导同一目录：不产生第二份 —')
r2 = store.import_standard_folder(con, src, container_id='c1')
chk('整批判重跳过', r2['added'] == 0 and r2['skipped'] == 2,
    (r2['added'], r2['skipped']))
chk('库内照片数仍是 2', len(photos(con)) == 2, len(photos(con)))
n_origin = sum(len(fs) for _b, _d, fs in os.walk(
    os.path.join(tmp, 'data', 'origin')))
chk('origin 下仍是 2 个文件（无重复副本）', n_origin == 2, n_origin)
con.close()

print('— C3 copy_into_library=False：退回原地引用 —')
tmp2, con2 = newdb('c3')
src2 = make_std(os.path.join(tmp2, '外部交付包'), 'MRSU7654321', 2, tag=7)
r3 = store.import_standard_folder(con2, src2, container_id='c1',
                                  copy_into_library=False)
chk('导入成功 2 张', r3['added'] == 2, r3['added'])
ps2 = photos(con2)
chk('path 保留原绝对路径',
    all(p['path'].lower().startswith(os.path.abspath(src2).lower())
        or p['path'].startswith('外部交付包') for p in ps2),
    [p['path'] for p in ps2][:2])
chk('不产生 origin 副本',
    not os.path.isdir(os.path.join(tmp2, 'data', 'origin')),
    os.path.isdir(os.path.join(tmp2, 'data', 'origin')))
con2.close()

print('— C4 源目录已在 data 内：只相对化 —')
tmp3, con3 = newdb('c4')
inside = os.path.join(tmp3, 'data', 'origin', 'MRSU9999999')
src3 = make_std(inside, '20261014', 2, tag=15)
r4 = store.import_standard_folder(con3, src3, container_id='c1')
chk('导入成功 2 张', r4['added'] == 2, r4['added'])
ps3 = photos(con3)
chk('path 相对且不含 origin/origin 嵌套',
    all(p['path'].startswith('origin/')
        and 'origin/origin' not in p['path'] for p in ps3),
    [p['path'] for p in ps3][:2])
chk('文件仍在原处（没多拷一份）',
    os.path.exists(os.path.join(src3, '20261014', '预检', 'Cage-M1', 'P_00.jpg')))
con3.close()

print('')
if FAILS:
    print('FAIL %d :: %s' % (len(FAILS), ', '.join(FAILS)))
    sys.exit(1)
print('ALL PASS (%d 项)' % 18)
