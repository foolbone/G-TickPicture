# -*- coding: utf-8 -*-
"""监装选图「自动选的基础上手动改」的同源铁律（2026-10-25 老板新需求）。

前端（wizardStore.initSupAuto / StepPicks）现在把**后端自动值**呈现成
「已选」，用户在其上增删。这份测试锁死「前端呈现的自动值」与「后端
不表态时报告实际出的」是同一组：

  A container_detail.condition_photos[tag] == supervision_photos_of
    cond 组 items[0]（④ 自动代表图同排序同口径，含同秒 tie-break）
  B initSupAuto 的 Python 镜像（前端逻辑在这里有个逐句对应的描述）
    conds == condition_photos 的 id
  C loading_report_data(picks=init) 的 ⑦ trucks == 不表态时的 trucks
    （**逐项含顺序**：taken_at 升序，同秒不掺和 fixture 不造同秒）
  D 同上，④ conditions 每 tag 的 path 列表相等
  E is_invalid=1 的监装照：不进候选、不进自动 ⑦（不表态 ≠ 带病出图）
  F 老语义不回归：trucks=[] = ⑦ 明确留空；conds[tag]=[] = 该类明确不要
  G 同源铁律的两种脏数据形态（2026-10-25 打包实测真实库实证）：
    G1 细分标了 cond 但 usage=预检 且更新 → 不当④自动代表图、不进候选
    G2 truck 照源文件缺失 → 不进候选也不进自动⑦

跑法：python tools/productlib/tests/sup_auto_base.py
⚠️ 不碰真实库：临时目录造库 + 造真 jpg（随机像素，md5 互异，防 hash 去重）。
"""
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(os.path.dirname(HERE)))
if REPO not in sys.path:
    sys.path.insert(0, REPO)

from tools.productlib import store, schema  # noqa: E402
from PIL import Image  # noqa: E402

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


def front_init(groups):
    """initSupAuto 的 Python 镜像 —— 前端 JS 逻辑在这里有一份逐句对应的
    描述，两边漂了这套测试就红。④每类最新一张（items[0]）；⑦全部候选按
    taken_at 升序（后端自动 ⑦ 的 ORDER BY taken_at；groups 给的是降序）。"""
    trucks, conds = [], {}
    for g in groups['groups']:
        if not g['items']:
            continue
        if g['kind'] == 'cond':
            conds[g['tag']] = [g['items'][0]['photo_id']]
        else:
            trucks.extend((p['photo_id'], p['taken_at']) for p in g['items'])
    trucks.sort(key=lambda t: t[1])
    return {'trucks': [t[0] for t in trucks], 'conds': conds}


def main():
    tmp = tempfile.mkdtemp(prefix='pl_supauto_')
    db = os.path.join(tmp, 't.db')
    con = store.connect(db)
    cid = store.create_container(con, 'CTN1')['id']

    # ── 监装照片 fixture ──
    # ④ cond（柜况）：container_seal 三张（seal1 最新；seal1/seal1b **同秒**，
    #   专测 tie-break：先插入的 id 小，应排前）；empty_container 一张。
    # ⑦ truck：truck_head 三张，taken_at 各异（不造同秒——后端自动 ⑦ 同秒
    #   未定序， fixture 不掺和）；另造一张 is_invalid=1 的夹在中间。
    # 合法 tag 值从 schema 取，不硬编码（sup_tag 枚举报错的教训）。
    # 脏数据两种（G 组用）：seal_p 标了 seal 但 usage=预检 且比监装照更新；
    #   t4 是 truck 照但源文件稍后删掉（候选与自动⑦都该排掉它）。
    seal_tag = [t for t in schema.CONTAINER_CONDITION_TAGS
                if t == 'container_seal'][0]
    empty_tag = [t for t in schema.CONTAINER_CONDITION_TAGS
                 if t == 'empty_container'][0]
    truck_tag = [t for t in schema.TRUCK_PICTURE_TAGS
                 if t == 'truck_head'][0]

    d = os.path.join(tmp, 'ph')
    plan = [
        ('seal1.jpg', '2026-10-01T12:00:00'),
        ('seal1b.jpg', '2026-10-01T12:00:00'),   # 与 seal1 同秒
        ('seal2.jpg', '2026-10-01T11:00:00'),
        ('empty1.jpg', '2026-10-01T13:00:00'),
        ('t1.jpg', '2026-10-01T12:00:00'),
        ('t2.jpg', '2026-10-01T11:00:00'),
        ('t3.jpg', '2026-10-01T10:00:00'),
        ('tinv.jpg', '2026-10-01T11:30:00'),     # 无效照，夹在 t1/t2 之间
        ('seal_p.jpg', '2026-10-01T12:30:00'),   # 脏数据：usage=预检（G1）
        ('t4.jpg', '2026-10-01T11:15:00'),       # 脏数据：源文件将缺失（G2）
    ]
    for n, _ts in plan:
        jpg(os.path.join(d, n), hash('supauto_' + n) % 9973)
    store.add_photos(con, d, container_id=cid)
    ids = {os.path.basename(r['path']): r['id']
           for r in con.execute('SELECT id, path FROM photos')}
    for n, ts in plan:
        con.execute('UPDATE photos SET photo_usage=?, taken_at=? WHERE id=?',
                    ('监装', ts, ids[n]))
    con.execute('UPDATE photos SET is_invalid=1 WHERE id=?', (ids['tinv.jpg'],))
    con.commit()
    store.set_supervision_tag(con, [ids['seal1.jpg']], seal_tag)
    store.set_supervision_tag(con, [ids['seal1b.jpg']], seal_tag)
    store.set_supervision_tag(con, [ids['seal2.jpg']], seal_tag)
    store.set_supervision_tag(con, [ids['empty1.jpg']], empty_tag)
    for n in ('t1.jpg', 't2.jpg', 't3.jpg', 'tinv.jpg', 't4.jpg'):
        store.set_supervision_tag(con, [ids[n]], truck_tag)
    # G1 脏数据：细分标了 seal 但用途是预检、还比监装照更新。set_supervision_tag
    #    会拒绝非监装照打细分 —— 用直改 SQL 模拟历史脏数据（真实库
    #    MIEU2012616 的 empty_container 就是这个形态，2026-10-25 实测抓出）。
    con.execute('UPDATE photos SET photo_usage=?, supervision_tag=?,'
                ' sup_tag_confirmed=1 WHERE id=?',
                ('预检', seal_tag, ids['seal_p.jpg']))
    # G2 脏数据：源文件删掉（库里的行还在，path 指向不存在的文件）。
    os.remove(os.path.join(d, 't4.jpg'))
    con.commit()

    # ═══ A：condition_photos 与 cond 候选 items[0] 同一张 ═══
    # ⚠️ 同秒（seal1/seal1b）不指定赢家：tie-break 落到 id DESC，而 photo id
    #    每次运行都不同（内容/随机 hash）——赌谁赢 = flaky 测试。要锁的是
    #    「两处同一把尺子、赢家相同」，赢家是谁无所谓（同秒连拍取哪张都对）。
    det = store.container_detail(con, cid)
    cond_auto = {tag: (row['id'] if row else None)
                 for tag, row in (det.get('condition_photos') or {}).items()}
    sup = store.supervision_photos_of(con, cid)
    cond_items0 = {g['tag']: (g['items'][0]['photo_id'] if g['items'] else None)
                   for g in sup['groups'] if g['kind'] == 'cond'}
    chk('A ④自动代表图 == 候选组第一张（seal，同秒两处同赢家）',
        cond_auto.get(seal_tag) == cond_items0.get(seal_tag)
        and cond_auto.get(seal_tag) in (ids['seal1.jpg'], ids['seal1b.jpg']),
        (cond_auto.get(seal_tag), cond_items0.get(seal_tag)))
    chk('A ④自动代表图 == 候选组第一张（empty）',
        cond_auto.get(empty_tag) == cond_items0.get(empty_tag) == ids['empty1.jpg'])
    seal_items = next(g for g in sup['groups'] if g['tag'] == seal_tag)['items']
    chk('A 同秒 tie-break：候选前两张就是 seal1/seal1b 这一对',
        {p['photo_id'] for p in seal_items[:2]}
        == {ids['seal1.jpg'], ids['seal1b.jpg']},
        [p['photo_id'] for p in seal_items[:2]])

    # ═══ B：initSupAuto 镜像的 conds == condition_photos ═══
    init = front_init(sup)
    chk('B init 的 conds 与④自动一致',
        init['conds'] == {seal_tag: [cond_auto[seal_tag]],
                          empty_tag: [cond_auto[empty_tag]]}, init['conds'])
    chk('B init 的⑦候选不含无效照',
        ids['tinv.jpg'] not in init['trucks'], init['trucks'])
    chk('B init 的⑦ = 三张健康 truck 照', len(init['trucks']) == 3)

    # ═══ C：显式传 init == 不表态（⑦ 逐项含顺序）═══
    base = store.loading_report_data(con, cid)
    explicit = store.loading_report_data(
        con, cid, picks={'trucks': init['trucks'], 'conds': init['conds']})
    chk('C ⑦ 显式 init == 不表态自动（逐项含顺序）',
        [t['photo_id'] for t in explicit['trucks']]
        == [t['photo_id'] for t in base['trucks']],
        ([t['photo_id'] for t in explicit['trucks']],
         [t['photo_id'] for t in base['trucks']]))
    chk('C ⑦ 顺序 = taken_at 升序',
        [t['photo_id'] for t in base['trucks']]
        == [ids['t3.jpg'], ids['t2.jpg'], ids['t1.jpg']])
    chk('C ⑦ 无效照不在自动结果里',
        all(t['photo_id'] != ids['tinv.jpg'] for t in base['trucks']))

    # ═══ D：④ conditions 每 tag 相等 ═══
    for tag in (seal_tag, empty_tag):
        chk('D ④[%s] 显式 init == 不表态' % tag,
            explicit['conditions'].get(tag) == base['conditions'].get(tag),
            (explicit['conditions'].get(tag), base['conditions'].get(tag)))

    # ═══ E：老语义不回归（三态：缺键=自动 / []=明确不要）═══
    chk('E trucks=[] → ⑦ 明确一张不要',
        store.loading_report_data(con, cid, picks={'trucks': []})['trucks'] == [])
    chk('E conds[tag]=[] → 该类明确不要（回落空，不悄悄用自动值）',
        store.loading_report_data(
            con, cid, picks={'conds': {seal_tag: []}})['conditions'].get(seal_tag)
        == [])
    chk('E 不传 picks → 自动 ⑦ 三张',
        len(store.loading_report_data(con, cid, picks=None)['trucks']) == 3)

    # ═══ F：在 init 基础上「手动改」的两种典型动作 ═══
    # F1 ⑦ 取消一张（前端 toggleSup 把 t2 移出 trucks）
    mod = store.loading_report_data(con, cid, picks={
        'trucks': [t for t in init['trucks'] if t != ids['t2.jpg']],
        'conds': init['conds']})
    chk('F1 ⑦ 取消 t2 → 报告少一张、其余不动',
        [t['photo_id'] for t in mod['trucks']] == [ids['t3.jpg'], ids['t1.jpg']])
    # F2 ④ 加一张（conds[seal] = [seal1, seal2]）
    mod2 = store.loading_report_data(con, cid, picks={
        'trucks': init['trucks'],
        'conds': dict(init['conds'], **{seal_tag: [ids['seal1.jpg'],
                                                   ids['seal2.jpg']]})})
    chk('F2 ④ seal 类加一张 → 报告出两张',
        len(mod2['conditions'].get(seal_tag) or []) == 2)
    chk('F2 ④ empty 类不受影响',
        mod2['conditions'].get(empty_tag) == base['conditions'].get(empty_tag))

    # ═══ G：同源铁律的两种脏数据形态 ═══
    # （2026-10-25 打包实测在真实库实证：MIEU2012616 的 empty_container
    #  最新一张 tagged 照 usage=预检，报告选它、④候选里却没有它 ——
    #  UI 标「自动」的与报告出的不是同一张。condition_photos 改用与候选
    #  同一个池子后修复；⑦ 自动同样补 src 存在性过滤。）
    truck_items = next(g for g in sup['groups'] if g['tag'] == truck_tag)['items']
    chk('G1 预检用途的 tagged 照不当④自动代表图（seal1/seal1b 仍是）',
        cond_auto.get(seal_tag) in (ids['seal1.jpg'], ids['seal1b.jpg'])
        and cond_auto.get(seal_tag) != ids['seal_p.jpg'],
        cond_auto.get(seal_tag))
    chk('G1b 它也不在④候选里（候选本来就过滤 usage）',
        all(p['photo_id'] != ids['seal_p.jpg'] for p in seal_items))
    chk('G1c 报告自动④出的就是候选那张（同源）',
        base['conditions'].get(seal_tag)
        == explicit['conditions'].get(seal_tag)
        and len(base['conditions'].get(seal_tag) or []) == 1)
    chk('G2 源文件缺失的 truck 照不进候选',
        all(p['photo_id'] != ids['t4.jpg'] for p in truck_items))
    chk('G2b 源文件缺失的 truck 照不进自动⑦',
        all(t['photo_id'] != ids['t4.jpg'] for t in base['trucks']))
    chk('G2c 自动⑦仍是健康三张（缺文件的不掺和）',
        [t['photo_id'] for t in base['trucks']]
        == [ids['t3.jpg'], ids['t2.jpg'], ids['t1.jpg']])

    con.close()
    print()
    print('PASS %d / FAIL %d' % (CNT[0] - len(FAILS), len(FAILS)))
    if FAILS:
        print('失败项：%s' % '；'.join(FAILS))
    return 1 if FAILS else 0


if __name__ == '__main__':
    sys.exit(main())
