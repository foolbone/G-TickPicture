# -*- coding: utf-8 -*-
"""④选图「当前柜 / 标准图 / 历史柜」分档的口径回归（2026-10-24）。

老板原话：「④选图时，将每个码命中的照片，按当前柜，标准图，历史柜区分开」。
分档键 `grp` 由 report_lookup 随每张照片下发，前端只按它分组渲染，
**不本地重算**「哪个批次属于本柜」—— 算两套必然与后端 stats 漂移。

锁四件事：
  1  本柜批次的照片            → 'cur'（当前柜）
  2  非本柜 + 做过标准图的      → 'std'（标准图）
  3  非本柜 + 没做过标准图的    → 'his'（历史柜）
  4  优先级：本柜拍的图哪怕同时是标准图源，也归 'cur'
     （标准图只是它身上的一个 tag，不把它从本柜里抽走）
  5  不传 container_id 时不炸（没有 cur 档，退化成 std/his）

跑法：python tools/productlib/tests/picks_groups.py
"""
import os, sys, tempfile, shutil

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))))
from tools.productlib import store                 # noqa: E402
from PIL import Image                              # noqa: E402
from openpyxl import Workbook                      # noqa: E402

tmp = tempfile.mkdtemp(prefix='pl_picksgrp_')
db = os.path.join(tmp, 't.db')
store.STANDARD_DIR = os.path.join(tmp, 'standard')
con = store.connect(db)

_FAILED = False


def chk(name, ok, extra=''):
    global _FAILED
    print(('[ OK ] ' if ok else '[FAIL] ') + name + (('  ' + str(extra)) if extra else ''))
    if not ok:
        _FAILED = True


def jpg(path, seed):
    Image.new('RGB', (800, 600), (seed, 120, 160)).save(path, 'JPEG', quality=88)


# ── 两个柜：CTN1 = 当前柜，CTN2 = 历史柜 ──
cid1 = store.create_container(con, 'CTN1')['id']
cid2 = store.create_container(con, 'CTN2')['id']
wb = Workbook(); ws = wb.active
ws.append(['Part Number', 'DESCRIPTION', 'Package Number', 'Order Qty'])
ws.append(['A100', '产品A', 'PKG-1', '10'])
xlsx = os.path.join(tmp, 'list.xlsx'); wb.save(xlsx)
store.import_checklist_file(con, xlsx, container_id=cid1)

# ── 本柜照片：cur1 / cur2（普通）+ cur_std（本柜拍的、还做了标准图）──
d1 = os.path.join(tmp, 'ph1'); os.makedirs(d1, exist_ok=True)
for n in ('cur1.jpg', 'cur2.jpg', 'cur_std.jpg'):
    jpg(os.path.join(d1, n), hash(n) % 200)
store.add_photos(con, d1, container_id=cid1)
# ── 历史柜照片：his1（普通）+ std1（做过标准图）──
d2 = os.path.join(tmp, 'ph2'); os.makedirs(d2, exist_ok=True)
for n in ('his1.jpg', 'std1.jpg'):
    jpg(os.path.join(d2, n), hash(n) % 200)
store.add_photos(con, d2, container_id=cid2)

ph = {os.path.basename(r['file']): r['id']
      for r in con.execute('SELECT id, file FROM photos')}
assert len(ph) == 5, ph
store.link(con, 'A100', ph['cur1.jpg'], 'manual', confidence=0.9, evidence='t', created_by='t')
store.link(con, 'A100', ph['cur2.jpg'], 'manual', confidence=0.9, evidence='t', created_by='t')
store.link(con, 'A100', ph['cur_std.jpg'], 'manual', confidence=0.9, evidence='t', created_by='t')
store.link(con, 'A100', ph['his1.jpg'], 'manual', confidence=0.9, evidence='t', created_by='t')
store.link(con, 'A100', ph['std1.jpg'], 'manual', confidence=0.9, evidence='t', created_by='t')
# 标准图：cur_std（本柜）与 std1（历史柜）各做一张
with open(os.path.join(d1, 'cur_std.jpg'), 'rb') as f:
    store.add_standard_image(con, 'A100', ph['cur_std.jpg'], 'product', f.read(), by='t')
with open(os.path.join(d2, 'std1.jpg'), 'rb') as f:
    store.add_standard_image(con, 'A100', ph['std1.jpg'], 'product', f.read(), by='t')

# ═══════════════════════════════════════════════════════════════════
res = store.report_lookup(con, ['A100'], container_id=cid1)
chk('lookup 命中 1 个编码', len(res) == 1 and res[0]['found'], res)
grp_of = {p['photo_id']: p['grp'] for p in res[0]['photos']}
chk('照片数 = 5（两柜合计）', len(grp_of) == 5, list(grp_of))

chk('1 本柜普通照片 → cur', grp_of.get(ph['cur1.jpg']) == 'cur'
    and grp_of.get(ph['cur2.jpg']) == 'cur', grp_of)
chk('2 历史柜做过标准图 → std', grp_of.get(ph['std1.jpg']) == 'std', grp_of)
chk('3 历史柜普通照片 → his', grp_of.get(ph['his1.jpg']) == 'his', grp_of)
chk('4 本柜拍的、同时是标准图源 → 仍归 cur（当前柜优先）',
    grp_of.get(ph['cur_std.jpg']) == 'cur', grp_of)

# 分档键必须落在合法枚举里（前端只认这三个）
chk('5 grp 只取 cur/std/his 三值',
    set(grp_of.values()) <= {'cur', 'std', 'his'}, set(grp_of.values()))

# ── 不传 container_id：没有 cur 档，但不炸 ──
res2 = store.report_lookup(con, ['A100'])
g2 = {p['photo_id']: p['grp'] for p in res2[0]['photos']}
chk('6 无 container_id 时无 cur 档、std/his 仍对',
    'cur' not in g2.values() and g2.get(ph['std1.jpg']) == 'std'
    and g2.get(ph['cur1.jpg']) == 'his', g2)

# ── 换当前柜（CTN2）：原来的「历史柜」翻成「当前柜」──
res3 = store.report_lookup(con, ['A100'], container_id=cid2)
g3 = {p['photo_id']: p['grp'] for p in res3[0]['photos']}
chk('7 以 CTN2 为当前柜时 his1/std1 → cur，cur1 → his',
    g3.get(ph['his1.jpg']) == 'cur' and g3.get(ph['std1.jpg']) == 'cur'
    and g3.get(ph['cur1.jpg']) == 'his', g3)

print()
print('FAIL' if _FAILED else 'ALL PASS')
con.close()
shutil.rmtree(tmp, ignore_errors=True)
sys.exit(1 if _FAILED else 0)
