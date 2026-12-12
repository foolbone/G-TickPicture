# -*- coding: utf-8 -*-
"""监装选图：④ 每槽一张 + ⑦ 固定叙事顺序（2026-10-27 老板口径）。

老板把报告这两章定死了：
  ④ 四槽（空柜 / 柜侧 / 封条 / 锁门），**每槽只出一张**；
  ⑦ 固定顺序：车头1 → 带柜号侧面1 → 另一侧侧面2 → 空柜≤3 →
     装柜过程(不限，按拍摄时间升序) → 其他(不限) → 锁门≤3
     （2026-12-12 老板：最后锁门照片要 3 张进报告）；
     缺档直接不出现，锁门永远是最后一档。

这份测试锁三件事：
  A 前端呈现的自动值 == 后端不表态时报告实际出的（2026-10-25 同源铁律）
  B ④ 每槽**只有一张**（哪怕人工传多张、哪怕候选有 4 张）
  C ⑦ 的**顺序与张数**严格按 schema.TRUCK_SLOTS（顺序错=报告叙事乱）

分组：
  A condition_photos[槽] == supervision_photos_of 的 cond 槽 items[0]
  B initSupAuto 的 Python 镜像（前端逻辑在这里有逐句对应描述）
  C 显式传 init == 不表态（⑦ 逐项含顺序）
  D ④ conditions 每槽相等
  E 三态不回归：trucks=[] 明确留空；conds[槽]=[] 该类明确不要
  F 手动改的三类动作：⑦ 取消一张 / ④ 换一张 / ④ 传多张只认第一张
  G 脏数据：细分标了 cond 但 usage=预检（不进④自动）；源文件缺失（不进候选/⑦）
  H ⑦ 各档张数上限：车头 3 张只出 1、空柜 4 张只出 3、装柜过程 3 张全出
  I ⑦ 装柜过程按拍摄时间升序（不是点击顺序）
  J ④ 每槽输出恒 ≤ 1 张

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


def front_init(sup):
    """initSupAuto 的 Python 镜像 —— 前端 JS 逐句对应的描述，两边漂了就红。

    ④：每槽取后端下发的 auto_pick（= 池内最新一张；候选自 2026-10-28 起
        按拍摄时间升序，所以它在列表**最后**，不再是 items[0]）。
    ⑦：每槽内按 taken_at **升序**（叙事），取前 cap 张（cap=None 不限）；
        跳过 items[].auto === False 的兜底候选（老照片没细分哪一侧，
        系统不猜它是不是拍到柜号那一面）。
    """
    trucks, conds = [], {}
    for s in sup['slots']:
        if not s['items']:
            continue
        if s['section'] == 'cond':
            conds[s['key']] = [s.get('auto_pick') or s['items'][-1]['photo_id']]
        else:
            picked = sorted([p for p in s['items'] if p.get('auto') is not False],
                            key=lambda p: (p['taken_at'] or '', str(p['photo_id'])))
            if s['cap'] is not None:
                picked = picked[:s['cap']]
            trucks.extend(p['photo_id'] for p in picked)
    return {'trucks': trucks, 'conds': conds}


def main():
    tmp = tempfile.mkdtemp(prefix='pl_supauto_')
    db = os.path.join(tmp, 't.db')
    con = store.connect(db)
    cid = store.create_container(con, 'CTN1')['id']

    # ── fixture ──
    # 时间刻意错开：⑦ 每档按时间升序取前 N 张，顺序错了断言会红。
    # 脏数据两种：seal_p 标了 seal 但 usage=预检且最新；t4 是 truck 照但
    #   源文件稍后删掉（候选与自动⑦都该排掉它）；tinv 是无效照。
    tag = {
        'seal': 'container_seal', 'empty': 'empty_container',
        'lock': 'container_lock', 'side_no': 'container_side_no',
        'side_ot': 'container_side_other', 'side': 'container_side',
        'head': 'truck_head', 'load': 'loading_process', 'other': 'other',
    }
    for k, v in tag.items():
        assert v in schema.SUPERVISION_TAGS, (k, v)   # 枚举漂了立刻红

    d = os.path.join(tmp, 'ph')
    # (文件, 拍摄时间, 细分标签)
    plan = [
        ('seal1.jpg', '2026-10-01T12:00:00', 'seal'),
        ('seal1b.jpg', '2026-10-01T12:00:00', 'seal'),    # 与 seal1 同秒
        ('seal2.jpg', '2026-10-01T11:00:00', 'seal'),
        ('seal_p.jpg', '2026-10-01T12:30:00', 'seal'),    # 脏：usage=预检
        ('empty1.jpg', '2026-10-01T13:00:00', 'empty'),   # ④ 空柜取它（最新）
        ('empty2.jpg', '2026-10-01T08:50:00', 'empty'),
        ('empty3.jpg', '2026-10-01T08:40:00', 'empty'),
        ('empty4.jpg', '2026-10-01T08:30:00', 'empty'),   # ⑦ 空柜 3 张从它起
        ('sno1.jpg', '2026-10-01T09:10:00', 'side_no'),   # ⑦ 带柜号取它（最早）
        ('sno2.jpg', '2026-10-01T09:20:00', 'side_no'),
        # 其他侧面 3 张候选、cap 2（老板 2026-10-27：带柜号 1 张 + 其他侧面 2 张）
        ('sot0.jpg', '2026-10-01T09:00:00', 'side_ot'),   # ⑦ 其他侧面取它（最早）
        ('sot1.jpg', '2026-10-01T09:30:00', 'side_ot'),   # ⑦ 其他侧面第 2 张
        ('sot2.jpg', '2026-10-01T09:40:00', 'side_ot'),   # ④ 柜侧取它（最新）；⑦ 被 cap 截掉
        # 未分侧的老照片（只标了 container_side）：⑦「带柜号」档的**人工兜底**
        # 候选 —— 自动不认它（系统不猜哪张拍到了柜号），老板点了才写细分。
        # 时间放在 sot1(09:30) 之后、sot2(09:40) 之前：④ 柜侧仍取 sot2，
        # ⑦ 其他侧面自动值仍是 sot0/sot1（升序前 2 张），不牵动既有断言。
        ('side1.jpg', '2026-10-01T09:35:00', 'side'),
        ('side2.jpg', '2026-10-01T09:37:00', 'side'),
        ('t1.jpg', '2026-10-01T12:00:00', 'head'),
        ('t2.jpg', '2026-10-01T11:00:00', 'head'),
        ('t3.jpg', '2026-10-01T10:00:00', 'head'),        # ⑦ 车头取它（最早）
        ('tinv.jpg', '2026-10-01T11:30:00', 'head'),      # 无效照
        ('t4.jpg', '2026-10-01T11:15:00', 'head'),        # 缺源文件
        ('load1.jpg', '2026-10-01T14:00:00', 'load'),
        ('load3.jpg', '2026-10-01T14:15:00', 'load'),     # 名的顺序≠时间顺序
        ('load2.jpg', '2026-10-01T14:30:00', 'load'),
        ('oth1.jpg', '2026-10-01T16:00:00', 'other'),
        # 锁门 4 张候选、cap 3（2026-12-12 老板：锁门要 3 张）——
        # 升序取最早 3 张，最晚那张（lock1 18:00）被 cap 截掉。
        ('lock0.jpg', '2026-10-01T17:35:00', 'lock'),
        ('lock2.jpg', '2026-10-01T17:45:00', 'lock'),
        ('lock3.jpg', '2026-10-01T17:50:00', 'lock'),
        ('lock1.jpg', '2026-10-01T18:00:00', 'lock'),     # ⑦ 永远最后一档
    ]
    for n, _ts, _k in plan:
        jpg(os.path.join(d, n), hash('supauto_' + n) % 9973)
    store.add_photos(con, d, container_id=cid)
    ids = {os.path.basename(r['path']): r['id']
           for r in con.execute('SELECT id, path FROM photos')}
    for n, ts, _k in plan:
        con.execute('UPDATE photos SET photo_usage=?, taken_at=? WHERE id=?',
                    ('监装', ts, ids[n]))
    con.execute('UPDATE photos SET is_invalid=1 WHERE id=?', (ids['tinv.jpg'],))
    con.commit()
    for n, _ts, k in plan:
        store.set_supervision_tag(con, [ids[n]], tag[k])
    # G1 脏数据：细分标了 seal 但用途是预检、还比监装照更新。
    # set_supervision_tag 会拒绝非监装照打细分 —— 直改 SQL 模拟历史脏数据
    # （真实库 MIEU2012616 的 empty_container 就是这个形态，2026-10-25 抓出）。
    con.execute('UPDATE photos SET photo_usage=?, supervision_tag=?,'
                ' sup_tag_confirmed=1 WHERE id=?',
                ('预检', tag['seal'], ids['seal_p.jpg']))
    # G2 脏数据：源文件删掉（行还在，path 指向不存在的文件）。
    os.remove(os.path.join(d, 't4.jpg'))
    con.commit()

    det = store.container_detail(con, cid)
    cond_auto = {k: (row['id'] if row else None)
                 for k, row in (det.get('condition_photos') or {}).items()}
    sup = store.supervision_photos_of(con, cid)
    slots = {s['key']: s for s in sup['slots']}

    # ═══ A ④自动 == 候选槽第一张（同秒 tie-break 同一赢家）═══
    chk('A ④槽位齐全（4 个 cond）',
        [s['key'] for s in sup['slots'] if s['section'] == 'cond']
        == list(schema.CONTAINER_CONDITION_TAGS), [s['key'] for s in sup['slots']])
    for k in ('empty_container', 'container_side', 'container_seal',
              'container_lock'):
        chk('A ④[%s] 自动代表图 == 候选槽最后一张（列表升序，最新在末尾）' % k,
            cond_auto.get(k) == (slots[k]['items'][-1]['photo_id']
                                 if slots[k]['items'] else None),
            (cond_auto.get(k), [p['photo_id'] for p in slots[k]['items'][-2:]]))
    chk('A 全部槽位候选都按拍摄时间升序（2026-10-28 老板：每类按时间排列）',
        all([str(p['taken_at'] or '') for p in s['items']]
            == sorted(str(p['taken_at'] or '') for p in s['items'])
            for s in sup['slots']),
        {s['key']: [p['taken_at'] for p in s['items']] for s in sup['slots']
         if [str(p['taken_at'] or '') for p in s['items']]
         != sorted(str(p['taken_at'] or '') for p in s['items'])})
    chk('A ④空柜取的是最新那张（empty1 13:00）',
        cond_auto.get('empty_container') == ids['empty1.jpg'],
        cond_auto.get('empty_container'))
    chk('A ④柜侧池子含三档，取最新那张（sot2 09:40）',
        cond_auto.get('container_side') == ids['sot2.jpg']
        and {p['tag'] for p in slots['container_side']['items']}
        == {'container_side_no', 'container_side_other', 'container_side'},
        cond_auto.get('container_side'))
    chk('A ④封条同秒两处同赢家（seal1/seal1b 之一）',
        cond_auto.get('container_seal') in (ids['seal1.jpg'], ids['seal1b.jpg']),
        cond_auto.get('container_seal'))

    # ═══ B 前端镜像的 conds == 后端自动 ═══
    init = front_init(sup)
    expect_conds = {k: [cond_auto[k]] for k in schema.CONTAINER_CONDITION_TAGS
                    if cond_auto.get(k)}
    chk('B init 的 conds == ④自动（逐槽）', init['conds'] == expect_conds,
        (init['conds'], expect_conds))

    # ═══ C 显式传 init == 不表态（⑦ 逐项含顺序）═══
    base = store.loading_report_data(con, cid)
    explicit = store.loading_report_data(
        con, cid, picks={'trucks': init['trucks'], 'conds': init['conds']})
    c_trucks = [t['photo_id'] for t in base['trucks']]
    chk('C 显式 init == 不表态（⑦ 逐项含顺序）',
        [t['photo_id'] for t in explicit['trucks']] == c_trucks,
        ([t['photo_id'] for t in explicit['trucks']], c_trucks))

    # ═══ H/I ⑦ 的顺序与张数 ═══
    want = [
        ids['t3.jpg'],                                  # 车头 1（最早那张）
        ids['sno1.jpg'],                                # 带柜号 1（最早）
        ids['sot0.jpg'], ids['sot1.jpg'],               # 其他侧面 2（升序）
        ids['empty4.jpg'], ids['empty3.jpg'], ids['empty2.jpg'],  # 空柜 3（升序）
        ids['load1.jpg'], ids['load3.jpg'], ids['load2.jpg'],     # 装柜过程（升序）
        ids['oth1.jpg'],                                # 其他
        ids['lock0.jpg'], ids['lock2.jpg'], ids['lock3.jpg'],  # 锁门 3（升序）
    ]
    chk('H ⑦ 顺序与张数严格按槽位定义', c_trucks == want, c_trucks)
    chk('H ⑦ 锁门 4 张候选只出 3 张（升序取最早，最晚那张 18:00 被截）',
        sum(1 for t in c_trucks if t in (ids['lock0.jpg'], ids['lock1.jpg'],
                                         ids['lock2.jpg'], ids['lock3.jpg']))
        == 3
        and ids['lock1.jpg'] not in c_trucks,
        [t for t in c_trucks if t in (ids['lock0.jpg'], ids['lock1.jpg'],
                                      ids['lock2.jpg'], ids['lock3.jpg'])])
    chk('H ⑦ 车头 3 张候选只出 1 张',
        sum(1 for t in c_trucks if t in (ids['t1.jpg'], ids['t2.jpg'],
                                         ids['t3.jpg'])) == 1)
    chk('H ⑦ 其他侧面候选只出 2 张（带柜号 1 + 其他侧面 2）',
        sum(1 for t in c_trucks if t in (ids['sot0.jpg'], ids['sot1.jpg'],
                                         ids['sot2.jpg'])) == 2
        and ids['sot2.jpg'] not in c_trucks)
    chk('H ⑦ 空柜 4 张候选只出 3 张',
        sum(1 for t in c_trucks if t in (ids['empty1.jpg'], ids['empty2.jpg'],
                                         ids['empty3.jpg'], ids['empty4.jpg']))
        == 3)
    chk('I ⑦ 装柜过程按时间升序（load1→load3→load2，不是文件名序）',
        [t for t in c_trucks if t in (ids['load1.jpg'], ids['load2.jpg'],
                                      ids['load3.jpg'])]
        == [ids['load1.jpg'], ids['load3.jpg'], ids['load2.jpg']])
    chk('I ⑦ 锁门是最后一档', c_trucks[-1] == ids['lock3.jpg'], c_trucks[-1:])
    chk('C ⑦ 无效照不在结果里',
        all(t['photo_id'] != ids['tinv.jpg'] for t in base['trucks']))
    chk('C ⑦ 槽位字段齐全（报告图注按槽位给）',
        all(t.get('slot') for t in base['trucks']),
        [t.get('slot') for t in base['trucks']])

    # ═══ J ⑦「带柜号」档的人工兜底（2026-10-28 老板现场：M 柜 3 张侧面照
    #     全是老标签「柜侧（未分侧）」，要 1 张带柜号 + 2 张其他侧面）═══
    sn = slots['side_no']
    so = slots['side_other']
    sn_auto = {p['photo_id'] for p in sn['items'] if p.get('auto') is not False}
    sn_back = {p['photo_id'] for p in sn['items'] if p.get('auto') is False}
    chk('J1 ⑦带柜号档：自动池只认原生 container_side_no',
        sn_auto == {ids['sno1.jpg'], ids['sno2.jpg']}, sn_auto)
    chk('J2 ⑦带柜号档：未分侧老照片是兜底候选（auto=False）',
        sn_back == {ids['side1.jpg'], ids['side2.jpg']}, sn_back)
    chk('J3 ⑦自动值不认兜底候选（系统不猜哪张拍到柜号）',
        not (sn_back & set(c_trucks)), [t for t in c_trucks if t in sn_back])
    chk('J4 同一张未分侧照片在「其他侧面」档是原生候选（auto=True）',
        all(p.get('auto') is not False for p in so['items']
            if p['photo_id'] in sn_back),
        [(p['photo_id'], p.get('auto')) for p in so['items']])
    # 老板点了那张 → 细分改成 container_side_no → 它就进了「带柜号」档的自动池
    # （不再是兜底），「其他侧面」档也不再把它算一份。
    store.set_supervision_tag(con, [ids['side1.jpg']], 'container_side_no')
    sup2 = store.supervision_photos_of(con, cid)
    base2 = store.loading_report_data(con, cid)
    c2 = [t['photo_id'] for t in base2['trucks']]
    sn2 = next(s for s in sup2['slots'] if s['key'] == 'side_no')
    so2 = next(s for s in sup2['slots'] if s['key'] == 'side_other')
    chk('J5 人工确认后：它进「带柜号」档自动池（auto=True，不再是兜底）',
        any(p['photo_id'] == ids['side1.jpg'] and p.get('auto') is not False
            for p in sn2['items'])
        # 「其他侧面」档里它只剩兜底身份（2026-10-28 起 side_other 允许
        # 把标成 container_side_no 的照片指认成另一面），不再是原生候选
        and not any(p['photo_id'] == ids['side1.jpg']
                    and p.get('auto') is not False for p in so2['items']),
        [(p['photo_id'], p.get('auto')) for p in so2['items']])
    chk('J6 人工确认后：其他侧面自动仍是 2 张且不含它',
        sum(1 for t in c2 if t in (ids['sot0.jpg'], ids['sot1.jpg'],
                                   ids['side2.jpg'])) == 2
        and ids['side1.jpg'] not in [t for t in c2
                                     if t != ids['sno1.jpg']], c2)
    # 显式指定（= 老板在选图里点过）时，报告按它的**新细分**给档位 →
    # 图注写 "Container side picture (container no.)"，不会写错成「另一侧」
    _p = store.loading_report_data(con, cid, picks={'trucks': [ids['side1.jpg']]})
    chk('J7 人工确认后：报告里这张的槽位是 side_no（图注不会写错）',
        [t['slot'] for t in _p['trucks']] == ['side_no'],
        [t['slot'] for t in _p['trucks']])
    store.set_supervision_tag(con, [ids['side1.jpg']], 'container_side')   # 还原
    chk('J8 兜底池由 schema 唯一定义（改口径只改一处）',
        set(schema.truck_slot_tags('side_no', ui=True))
        - set(schema.truck_slot_tags('side_no'))
        == set(schema.TRUCK_MANUAL_EXTRA['side_no']))

    # ═══ K 反方向兜底（2026-10-28 老板第二次现场：MRSU2065286 4 张侧面照
    #     全标成「带柜号」，「其他侧面」档没候选 → 选不了）═══
    so_auto2 = {p['photo_id'] for p in so['items'] if p.get('auto') is not False}
    so_back2 = {p['photo_id'] for p in so['items'] if p.get('auto') is False}
    chk('K1 其他侧面档：自动池仍只认原生（other + 未分侧）',
        so_auto2 == {ids['sot0.jpg'], ids['sot1.jpg'], ids['sot2.jpg'],
                     ids['side1.jpg'], ids['side2.jpg']}, so_auto2)
    chk('K2 其他侧面档：标成「带柜号」的照片是可指认的兜底候选',
        so_back2 == {ids['sno1.jpg'], ids['sno2.jpg']}, so_back2)
    chk('K3 其他侧面档的确认标签是 container_side_other（点了才不会写错档）',
        so['confirm_tag'] == 'container_side_other'
        and sn['confirm_tag'] == 'container_side_no',
        (sn['confirm_tag'], so['confirm_tag']))
    chk('K4 自动值不认兜底（sno2 不在 ⑦ 自动值里）',
        ids['sno2.jpg'] not in c_trucks)
    # 老板把「多标了带柜号」的那张指认成另一面 → 写 other → 它挪到其他侧面档
    store.set_supervision_tag(con, [ids['sno2.jpg']], 'container_side_other')
    sup3 = store.supervision_photos_of(con, cid)
    base3 = store.loading_report_data(con, cid)
    sn3 = next(s for s in sup3['slots'] if s['key'] == 'side_no')
    so3 = next(s for s in sup3['slots'] if s['key'] == 'side_other')
    chk('K5 指认后：它进其他侧面档的自动池（不再是兜底）',
        any(p['photo_id'] == ids['sno2.jpg'] and p.get('auto') is not False
            for p in so3['items']))
    chk('K6 指认后：带柜号档自动池少一张（不会一张图占两档）',
        {p['photo_id'] for p in sn3['items'] if p.get('auto') is not False}
        == {ids['sno1.jpg']},
        [p['photo_id'] for p in sn3['items']])
    chk('K7 指认后：报告里这张的槽位是 side_other（图注写「另一侧」）',
        [t['slot'] for t in base3['trucks']
         if t['photo_id'] == ids['sno2.jpg']] == ['side_other'],
        [t['slot'] for t in base3['trucks']
         if t['photo_id'] == ids['sno2.jpg']])
    store.set_supervision_tag(con, [ids['sno2.jpg']], 'container_side_no')  # 还原

    # ═══ D ④ conditions 每槽相等 ═══
    for k in schema.CONTAINER_CONDITION_TAGS:
        chk('D ④[%s] 显式 init == 不表态' % k,
            explicit['conditions'].get(k) == base['conditions'].get(k),
            (explicit['conditions'].get(k), base['conditions'].get(k)))

    # ═══ J ④ 每槽恒 ≤ 1 张 ═══
    chk('J ④ 四槽每槽输出的 path 数 ≤ 1',
        all(len(base['conditions'].get(k) or []) <= 1
            for k in schema.CONTAINER_CONDITION_TAGS),
        {k: len(base['conditions'].get(k) or [])
         for k in schema.CONTAINER_CONDITION_TAGS})

    # ═══ E 三态不回归 ═══
    chk('E trucks=[] → ⑦ 明确一张不要',
        store.loading_report_data(con, cid, picks={'trucks': []})['trucks'] == [])
    chk('E conds[槽]=[] → 该槽明确不要（不回头用自动值）',
        store.loading_report_data(
            con, cid,
            picks={'conds': {'container_seal': []}})['conditions'].get(
                'container_seal') == [])
    chk('E 不传 picks → 自动 ⑦ 与 init 一致',
        [t['photo_id'] for t in store.loading_report_data(
            con, cid, picks=None)['trucks']] == init['trucks'])

    # ═══ F 手动改 ═══
    # F1 ⑦ 取消一张（前端 toggleSup 把它移出 trucks）
    mod = store.loading_report_data(con, cid, picks={
        'trucks': [t for t in init['trucks'] if t != ids['load1.jpg']],
        'conds': init['conds']})
    chk('F1 ⑦ 取消 load1 → 只少这一张、顺序不变',
        [t['photo_id'] for t in mod['trucks']]
        == [t for t in init['trucks'] if t != ids['load1.jpg']],
        [t['photo_id'] for t in mod['trucks']])
    # F2 ④ 换一张（柜侧槽改成 sno2）
    mod2 = store.loading_report_data(con, cid, picks={
        'trucks': init['trucks'],
        'conds': dict(init['conds'], container_side=[ids['sno2.jpg']])})
    f2 = mod2['conditions'].get('container_side') or []
    b2 = base['conditions'].get('container_side') or []
    chk('F2 ④ 柜侧换成人选的 sno2（覆盖自动的 sot1）',
        len(f2) == 1 and len(b2) == 1 and f2[0] != b2[0], (f2, b2))
    # F3 ④ 传多张（旧客户端/旧 localStorage）→ 只认**第一张**
    m_a = store.loading_report_data(con, cid, picks={
        'trucks': init['trucks'],
        'conds': {'container_seal': [ids['seal1.jpg'], ids['seal2.jpg']]}})
    m_b = store.loading_report_data(con, cid, picks={
        'trucks': init['trucks'],
        'conds': {'container_seal': [ids['seal2.jpg'], ids['seal1.jpg']]}})
    p_a = m_a['conditions'].get('container_seal') or []
    p_b = m_b['conditions'].get('container_seal') or []
    chk('F3 ④ 传两张只认第一张（每槽只出一张，且顺序敏感）',
        len(p_a) == 1 and len(p_b) == 1 and p_a[0] != p_b[0],
        (p_a, p_b, ids['seal1.jpg'], ids['seal2.jpg']))

    # ═══ G 脏数据 ═══
    chk('G1 预检用途的 tagged 照不当④封条代表图',
        cond_auto.get('container_seal') in (ids['seal1.jpg'], ids['seal1b.jpg'])
        and cond_auto.get('container_seal') != ids['seal_p.jpg'],
        cond_auto.get('container_seal'))
    chk('G1b 它也不在④候选里（候选过滤 usage）',
        all(p['photo_id'] != ids['seal_p.jpg']
            for p in slots['container_seal']['items']))
    chk('G2 源文件缺失的 truck 照不进候选',
        all(p['photo_id'] != ids['t4.jpg'] for p in slots['truck_head']['items']))
    chk('G2b 源文件缺失的 truck 照不进自动⑦',
        all(t['photo_id'] != ids['t4.jpg'] for t in base['trucks']))
    chk('G2c 车头档跳过缺文件的、取最早的健康那张（t3）',
        [t['photo_id'] for t in base['trucks']][0] == ids['t3.jpg'])

    con.close()
    print()
    if FAILS:
        print('[FAIL] %d 项未过：%s' % (len(FAILS), FAILS))
        return 1
    print('[ ALL OK ] %d 项' % CNT[0])
    return 0


if __name__ == '__main__':
    sys.exit(main())
