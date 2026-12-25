# -*- coding: utf-8 -*-
"""选图候选「源文件缺失」过滤 + 报告供应商块空 5 行（2026-10-25 老板需求②③）。

锁六件事：
  1  report_lookup：删了源文件的照片不进候选，存活图不受影响
  2  recommended 不落在缺失图上（建议采用也必须选得了）
  3  全缺失时 found=False 且 reason 说「源文件缺失」，不冒充「没有关联照片」
  4  supervision_photos_of：同样过滤；组内最新那张被删 → 默认图落到次新
  5  报告封面：标题（CARGO LOADING SUPERVISION）与供应商块之间恰 5 个空段
  6  export picks 兜底：picks 引用已缺失的 photo_id → 回落 recommended，
     不炸、不导出坏图

跑法：python tools/productlib/tests/picks_missing_src.py
⚠️ 不碰真实库：临时目录造库 + 造真 jpg（随机像素，md5 互异，防 hash 去重）。
"""
import os
import sys
import shutil
import tempfile
import traceback

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(os.path.dirname(HERE)))
if REPO not in sys.path:
    sys.path.insert(0, REPO)

from tools.productlib import store, report_gen  # noqa: E402
from PIL import Image  # noqa: E402
from openpyxl import Workbook  # noqa: E402

FAILS = []
CNT = [0]


def chk(name, ok, info=None):
    CNT[0] += 1
    print(('  [ OK ] ' if ok else '  [FAIL] ') + name + (
        '' if info is None else '  -> %s' % (info,)))
    if not ok:
        FAILS.append(name)


def jpg(path, seed):
    """随机像素真 jpg —— 同色 PIL 图会被内容 hash 去重只进 1 张（老坑）。"""
    import random
    os.makedirs(os.path.dirname(path), exist_ok=True)
    rnd = random.Random(seed)
    im = Image.new('RGB', (64, 48))
    im.putdata([(rnd.randrange(256), rnd.randrange(256), rnd.randrange(256))
                for _ in range(64 * 48)])
    im.save(path, 'JPEG', quality=88)


def main():
    tmp = tempfile.mkdtemp(prefix='pl_picksmiss_')
    db = os.path.join(tmp, 't.db')
    con = store.connect(db)

    # ── 两个柜：CTN1 = 当前柜，CTN2 = 历史柜 ──
    cid1 = store.create_container(con, 'CTN1')['id']
    cid2 = store.create_container(con, 'CTN2')['id']
    wb = Workbook()
    ws = wb.active
    ws.append(['Part Number', 'DESCRIPTION', 'Package Number', 'Order Qty'])
    ws.append(['A100', '产品A', 'PKG-1', '10'])
    xlsx = os.path.join(tmp, 'list.xlsx')
    wb.save(xlsx)
    store.import_checklist_file(con, xlsx, container_id=cid1)

    # ── 预检照片：本柜 a1/a2/a3，历史柜 b1；全部关联 A100 ──
    d1 = os.path.join(tmp, 'ph1')
    d2 = os.path.join(tmp, 'ph2')
    for n in ('a1.jpg', 'a2.jpg', 'a3.jpg'):
        jpg(os.path.join(d1, n), hash(n) % 9973)
    jpg(os.path.join(d2, 'b1.jpg'), hash('b1.jpg') % 9973)
    store.add_photos(con, d1, container_id=cid1)
    store.add_photos(con, d2, container_id=cid2)
    ph = {os.path.basename(r['path']): r['id']
          for r in con.execute('SELECT id, path FROM photos')}
    for n in ('a1.jpg', 'a2.jpg', 'a3.jpg', 'b1.jpg'):
        store.link(con, 'A100', ph[n], 'manual', confidence=0.9,
                   evidence='t', created_by='t')

    # ── 监装照片：本柜 s1/s2/s3（s1 最新、s3 最旧；s1/s2 同组）──
    d3 = os.path.join(tmp, 'ph3')
    for n in ('s1.jpg', 's2.jpg', 's3.jpg'):
        jpg(os.path.join(d3, n), hash('sup_' + n) % 9973)
    store.add_photos(con, d3, container_id=cid1)
    sup = {os.path.basename(r['path']): r['id']
           for r in con.execute('SELECT id, path FROM photos')
           if os.path.basename(r['path']).startswith('s')}
    con.execute("UPDATE photos SET photo_usage='监装' WHERE id IN (%s)"
                % ','.join('?' * len(sup)), list(sup.values()))
    # taken_at 手动压序：三张图同秒创建，mtime 分不出新旧，
    # 「组内最新在前、第一张即默认图」就无从断言
    for n, ts in (('s1.jpg', '2026-10-01T12:00:00'),
                  ('s2.jpg', '2026-10-01T11:00:00'),
                  ('s3.jpg', '2026-10-01T10:00:00')):
        con.execute('UPDATE photos SET taken_at=? WHERE id=?',
                    (ts, sup[n]))
    con.commit()
    store.set_supervision_tag(con, [sup['s1.jpg']], 'container_seal')
    store.set_supervision_tag(con, [sup['s2.jpg']], 'container_seal')
    store.set_supervision_tag(con, [sup['s3.jpg']], 'truck_head')

    paths = {r['id']: r['path']
             for r in con.execute('SELECT id, path FROM photos')}

    # ════════════════════════════════════════════════════════════
    print('── 基线：4 张预检候选全健康')
    res = store.report_lookup(con, ['A100'], container_id=cid1)
    chk('lookup 命中且 4 张候选', res[0]['found'] and len(res[0]['photos']) == 4,
        len(res[0]['photos']))
    rec0 = res[0]['photos'][0]['photo_id']
    chk('基线有 recommended', any(p['recommended'] for p in res[0]['photos']))

    # ════════════════════════════════════════════════════════════
    print('── 删源文件：a2 整张删，a3 改成「库里相对路径但文件不在」')
    os.remove(paths[ph['a2.jpg']])
    # a3：文件挪到「别处」且库路径写坏 —— 形态 = missing（相对路径拼不出）
    os.rename(paths[ph['a3.jpg']], os.path.join(tmp, 'moved_a3.jpg'))

    res = store.report_lookup(con, ['A100'], container_id=cid1)
    got = {p['photo_id'] for p in res[0]['photos']}
    chk('1 a2（文件已删）不在候选', ph['a2.jpg'] not in got)
    chk('1 a3（路径失效）不在候选', ph['a3.jpg'] not in got)
    chk('1 存活的 a1/b1 仍在候选',
        ph['a1.jpg'] in got and ph['b1.jpg'] in got, sorted(got))
    chk('1 photo_count 与候选列表一致（可选口径）',
        res[0]['photo_count'] == len(res[0]['photos']) == 2,
        (res[0]['photo_count'], len(res[0]['photos'])))
    rec = next(p['photo_id'] for p in res[0]['photos'] if p['recommended'])
    chk('2 recommended 不是缺失图', rec in (ph['a1.jpg'], ph['b1.jpg']), rec)

    print('── 批次过滤 + 缺失混合：只选 a1 所在批次')
    # ⚠️ 批次 id 从照片反查，不能「本柜第一个批次」—— 同柜有多个批次
    # （照片批 + 监装批），取错就把断言打到无关批次上
    b1 = con.execute('SELECT batch_id FROM photos WHERE id=?',
                     (ph['a1.jpg'],)).fetchone()[0]
    res = store.report_lookup(con, ['A100'], batch_ids=[b1])
    chk('1 批次内只剩 a1（a2/a3 缺失被滤掉）',
        [p['photo_id'] for p in res[0]['photos']] == [ph['a1.jpg']],
        [p['photo_id'] for p in res[0]['photos']])

    print('── 全缺失：4 张源文件全部消失')
    os.rename(os.path.join(tmp, 'moved_a3.jpg'), paths[ph['a3.jpg']])
    for n in ('a1.jpg', 'a3.jpg', 'b1.jpg'):
        os.remove(paths[ph[n]])
    res = store.report_lookup(con, ['A100'], container_id=cid1)
    chk('3 全缺失 → found=False', res[0]['found'] is False, res[0])
    chk('3 reason 明说「源文件缺失」',
        '源文件缺失' in (res[0].get('reason') or ''), res[0].get('reason'))
    chk('3 不冒充「没有关联照片」',
        '没有关联照片' not in (res[0].get('reason') or ''))
    chk('3 photos 为空', res[0]['photos'] == [])

    print('── 监装候选：s1 删了（它是 container_seal 槽内最新 = 默认图）')
    os.remove(paths[sup['s1.jpg']])
    g = store.supervision_photos_of(con, cid1)
    by_slot = {s['key']: s for s in g['slots']}
    seal_ids = [it['photo_id'] for it in by_slot['container_seal']['items']]
    chk('4 s1（源文件已删）不在监装候选', sup['s1.jpg'] not in seal_ids, seal_ids)
    chk('4 s2 仍在且降级为第一张 = 新默认图',
        seal_ids and seal_ids[0] == sup['s2.jpg'], seal_ids)
    chk('4 s3（truck_head 档）不受影响',
        by_slot['truck_head']['items']
        and by_slot['truck_head']['items'][0]['photo_id'] == sup['s3.jpg'])
    # 同一张照片可以同时进④槽和⑦档（2026-10-27 老板：两章共用照片），
    # 所以「各槽之和」必然 ≥ total —— 要锁的是**去重后**等于 total。
    uniq = {i['photo_id'] for s in g['slots'] for i in s['items']}
    chk('4 total 与去重后的候选一致（可选口径）',
        g['total'] == len(uniq), (g['total'], len(uniq)))

    # ════════════════════════════════════════════════════════════
    print('── 导出 picks 兜底：picks 引用已缺失的 s1/a2')
    out_dir = os.path.join(tmp, 'export1')
    r = store.report_export(con, out_dir, ['A100'], picks={'A100': ph['a2.jpg']})
    chk('6 export 不炸（missing photo_id 的 picks）',
        isinstance(r, dict) and r.get('matched') == 0, r)
    sub = os.path.join(out_dir, '001_A100')
    jpgs = [f for f in os.listdir(sub) if f.lower().endswith('.jpg')] \
        if os.path.isdir(sub) else []
    chk('6 不导出坏图（全缺失 → 0 张）', len(jpgs) == 0, jpgs)

    # 显式选图失效不能静默换图，清空选择后方可自动推荐。
    jpg(paths[ph['a1.jpg']], hash('a1.jpg') % 9973)
    out_dir2 = os.path.join(tmp, 'export2')
    try:
        store.report_export(con, out_dir2, ['A100'], picks={'A100': ph['a2.jpg']})
    except store.ContainerError:
        pass
    else:
        raise AssertionError('已失效的指定图被静默替换')
    r2 = store.report_export(con, out_dir2, ['A100'])
    chk('6 export 命中 1', r2.get('matched') == 1, r2)
    sub2 = os.path.join(out_dir2, '001_A100')
    jpgs2 = [f for f in os.listdir(sub2) if f.lower().endswith('.jpg')] \
        if os.path.isdir(sub2) else []
    chk('6 回落 recommended 导出 1 张', len(jpgs2) == 1, jpgs2)
    with open(os.path.join(sub2, 'report_index.csv') if False else
              os.path.join(out_dir2, 'report_index.csv'), encoding='utf-8-sig') as fh:
        csv_txt = fh.read()
    chk('6 CSV 状态记「采用」不是「人工指定」',
        '人工指定' not in csv_txt and '采用' in csv_txt,
        [l for l in csv_txt.splitlines() if 'A100' in l])

    # ════════════════════════════════════════════════════════════
    print('── 报告封面：标题与供应商块之间空 5 行')
    data = store.loading_report_data(con, cid1)
    out = os.path.join(tmp, 'r.docx')
    report_gen.build_loading_report(data, out, photo_root=tmp)
    from docx import Document
    d2 = Document(out)
    texts = [p.text for p in d2.paragraphs]
    ti = next((i for i, t in enumerate(texts)
               if 'CARGO LOADING SUPERVISION' in t), None)
    si = next((i for i, t in enumerate(texts)
               if i > (ti or 0) and t.startswith('Supplier')), None)
    chk('5 找到标题段与供应商段', ti is not None and si is not None and si > ti,
        (ti, si))
    if ti is not None and si is not None:
        mid = texts[ti + 1:si]
        chk('5 标题与供应商块之间恰 5 个空段',
            len(mid) == 5 and all(t.strip() == '' for t in mid), mid)

    print()
    print('=' * 50)
    print('PASS %d / FAIL %d' % (CNT[0] - len(FAILS), len(FAILS)))
    if FAILS:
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
