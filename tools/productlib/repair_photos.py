# -*- coding: utf-8 -*-
"""repair_photos.py —— 照片源文件缺失：诊断 + 修复（现场便携包用）。

背景
────
便携化改造后，库里 `photos.path` 可能是老机器的绝对路径；换电脑 / 换盘符 /
只拷了部分目录时，前端缩略图全变成灰色的「源文件缺失」占位图，那批照片的
`govern_state` 也停留在 `failed`（治理时读不到文件抛异常）。

本工具只做两件事，边界很硬：
  1. **诊断**（默认，只读）：把「路径形态」和「文件是否真在」分清楚，
     告诉你缺的是「能修的位置问题」还是「文件根本没拷过来」。
  2. **修复**（显式 --fix）：把能定位到的路径回写成相对形态（便携），
     可选把确定没文件的失败照片降级为 skipped、把修好的失败照片重置为 pending。

⚠️ 本工具**不会**凭空造出照片。文件不在就是不在，只能从原盘补拷 —— 诊断
报告会把「缺哪个目录、缺多少张」列清楚，方便一次拷全。

用法（在装有 Python 的机器上）
─────────────────────────────
    # 1. 先诊断（只读，随便跑，不改库）
    python repair_photos.py
    python repair_photos.py --home "D:/集刻产品库/data"

    # 2. 老前缀重定位：老机器路径前缀 -> 本机新位置
    python repair_photos.py --map "Z:/旧电脑/照片=" --fix ...

    # 3. 文件在本机别的目录（如原始抓拍盘），先看能找回多少
    python repair_photos.py --search "E:/预检图片"

    # 4. 确认后修复
    python repair_photos.py --fix --yes
    python repair_photos.py --fix --mark-skip --yes        # 顺带降级确缺的
    python repair_photos.py --retry-failed --yes           # 文件修好后重治理

自动探测数据库：--db / --home / 脚本同级 data/productlib.db / 当前目录往下找。
写操作前自动备份库为 `productlib.db.bak-repair-<时间戳>`。
"""
from __future__ import print_function

import argparse
import collections
import datetime
import hashlib
import os
import re
import shutil
import sqlite3
import sys

# 与 store.py 保持同一口径（唯一真源是 store.photo_rel_path，这里不能 import，
# 因为工具要能脱离源码树、独立拷到现场机器上跑）
_DATA_SEG_RE = re.compile(r'^.*?[\\/]+data[\\/]+(.+)$', re.IGNORECASE)
_ABS_RE = re.compile(r'^[A-Za-z]:')
IMG_EXT = ('.jpg', '.jpeg', '.png', '.webp', '.bmp', '.heic', '.JPG', '.JPEG')


# ── 路径口径（与 store.py 逐字一致）────────────────────────────────
def norm(p):
    return str(p or '').replace('\\', '/')


def is_abs(p):
    q = norm(p)
    return bool(_ABS_RE.match(q)) or q.startswith('/')


def rel_of(p):
    """归一为相对 data 根的路径；真正的外部绝对路径返回 None。"""
    q = norm(p)
    if is_abs(q):
        m = _DATA_SEG_RE.match(q)
        return m.group(1) if m else None
    return q.lstrip('/') or None


def join_root(root, rel):
    return os.path.join(root, *rel.split('/'))


def human(n):
    return '{:,}'.format(n)


# ── 定位数据库 ────────────────────────────────────────────────────
def find_db(explicit=None, home=None):
    if explicit:
        return os.path.abspath(explicit)
    if home:
        return os.path.abspath(os.path.join(home, 'productlib.db'))
    here = os.path.dirname(os.path.abspath(sys.argv[0] if getattr(sys, 'frozen', False)
                                           else __file__))
    cands = [
        os.path.join(here, 'data', 'productlib.db'),
        os.path.join(here, 'productlib.db'),
        os.path.join(here, '..', 'data', 'productlib.db'),
        os.path.join(os.getcwd(), 'data', 'productlib.db'),
        os.path.join(os.getcwd(), 'productlib', 'data', 'productlib.db'),
    ]
    # 打包版：exe 同级 data/；源码版：仓库根/productlib/data/
    for c in cands:
        if os.path.isfile(c):
            return os.path.abspath(c)
    # 最后：从当前目录向上找 data/productlib.db（最多 6 层）
    d = os.getcwd()
    for _ in range(6):
        c = os.path.join(d, 'data', 'productlib.db')
        if os.path.isfile(c):
            return os.path.abspath(c)
        nd = os.path.dirname(d)
        if nd == d:
            break
        d = nd
    return None


# ── 诊断 ──────────────────────────────────────────────────────────
class Row(object):
    __slots__ = ('id', 'path', 'state', 'file', 'taken', 'batch', 'md5', 'nbytes')

    def __init__(self, r):
        self.id = r['id']
        self.path = r['path'] or ''
        self.state = r['govern_state'] or ''
        self.file = r['file'] or ''
        self.taken = r['taken_at']
        self.batch = r['batch_id']
        keys = r.keys()
        self.md5 = (r['md5'] or '').lower() if 'md5' in keys else ''
        self.nbytes = r['bytes'] if 'bytes' in keys and r['bytes'] else 0


def load_rows(con):
    """读照片行。md5 / bytes 列在极老的库里可能不存在 —— 降级查询，不影响诊断。

    🔴 2026-10-24 老板需求 14「缺失统计与列表页对不上」：这里原来**全库**
       都算，而列表页默认隐藏「无效照片」和「已忽略」—— 体检说缺 12 张，
       列表里只有 8 张，差的正是这两类。口径统一成与列表默认视图一致：
       **排除 is_invalid=1 与 photo_ignored=1 的行**（都已退出日常视图，
       也不该再被补拷/回写）。
    """
    # 🔴 2026-10-25 回归修复（repair_photos_paths 抓到）：is_invalid /
    #     photo_ignored 是后来才加的列，无条件写进 where 会让**老库**
    #     （表里就没这些列）一跑体检就 OperationalError，且三层降级
    #     全挂在同一处（降级只减 SELECT 列、从不动 where）。先探测列，
    #     缺哪列就不带哪个条件 —— 老库里这些行本来也没有「无效/忽略」
    #     状态可言，不过滤即全量，语义正确。
    cols = {r[1] for r in con.execute('PRAGMA table_info(photos)')}
    conds = []
    if 'is_invalid' in cols:
        conds.append('IFNULL(is_invalid,0)=0')
    if 'photo_ignored' in cols:
        conds.append('IFNULL(photo_ignored,0)=0')
    where = (' WHERE ' + ' AND '.join(conds)) if conds else ''
    base = 'SELECT id,path,govern_state,file,taken_at,batch_id'
    extra = [c for c in ('md5', 'bytes') if c in cols]
    sql = (base + (',' + ','.join(extra) if extra else '')
           + ' FROM photos' + where)
    return [Row(r) for r in con.execute(sql)]


def classify(rows, root, maps):
    """返回 [(row, verdict, resolved_abs, note)]。

    verdict:
      ok_abs        原绝对路径有效（未迁移的老机器本机）
      ok_rel        已经是相对路径且文件在
      resolvable    绝对路径失效但能截 data 段拼到本机 data 根（可回写）
      mappable      --map 前缀替换后能找到（可回写）
      missing       rel 拼出来不存在 —— **文件真的不在 data 下**
      external      绝对路径不含 data 段且不存在 —— 位置不明，需要 --map/--search
      empty         path 为空
    """
    out = []
    for r in rows:
        p = r.path
        if not p:
            out.append((r, 'empty', None, ''))
            continue
        if os.path.exists(p):
            out.append((r, 'ok_abs' if is_abs(p) else 'ok_rel', p, ''))
            continue
        rl = rel_of(p)
        if rl and not is_abs(p):
            full = join_root(root, rl)
            # note 一定要带 rel：相对路径形态的缺失照片，--copy 要落回**原目录**，
            # 不能因为「本来就是相对」就退化成 origin/_recovered（2026-10-22 修）
            out.append((r, 'ok_rel' if os.path.exists(full) else 'missing',
                        full, 'rel=' + rl))
            continue
        if rl:  # 绝对路径，含 data 段 -> 拼当前 data 根
            full = join_root(root, rl)
            if os.path.exists(full):
                out.append((r, 'resolvable', full, 'rel=' + rl))
                continue
        # 前缀重映射
        hit = None
        for old, new in maps:
            q = norm(p)
            o = norm(old)
            if o and q.lower().startswith(o.lower()):
                cand = (new or '') + q[len(o):]
                cand = cand.replace('//', '/')
                if os.path.exists(cand):
                    hit = cand
                    break
        if hit:
            rl2 = rel_of(hit)
            out.append((r, 'mappable', hit, 'rel=%s' % (rl2 or hit)))
            continue
        if rl:
            out.append((r, 'missing', join_root(root, rl), 'rel=' + rl))
        else:
            out.append((r, 'external', None, ''))
    return out


def build_search_index(dirs):
    """按文件名建索引：basename(lower) -> [绝对路径, ...]。"""
    idx = collections.defaultdict(list)
    for d in dirs:
        if not os.path.isdir(d):
            continue
        for base, _dirs, files in os.walk(d):
            for f in files:
                if f.lower().endswith(IMG_EXT):
                    idx[f.lower()].append(os.path.join(base, f))
    return idx


def dir_key(rel):
    """缺失聚合键：origin/<柜号目录>；没有 origin 就用前两级目录。"""
    parts = rel.split('/')
    if parts and parts[0] == 'origin' and len(parts) > 1:
        return 'origin/' + parts[1]
    return '/'.join(parts[:2]) if len(parts) > 2 else '/'.join(parts[:-1]) or rel


def diagnose(db, root, rows, cls, search_dirs):
    cnt = collections.Counter(v for _r, v, _a, _n in cls)
    states = collections.Counter(r.state or '(空)' for r in rows)

    lines = []
    add = lines.append
    add('=' * 66)
    add('照片源文件诊断')
    add('=' * 66)
    add('数据库  : %s' % db)
    add('data 根 : %s' % root)
    add('照片总数: %s' % human(len(rows)))
    add('')
    add('治理状态分布')
    for k, v in states.most_common():
        add('  %-10s %s' % (k, human(v)))
    add('')
    add('路径形态 / 解析结果')
    label = [
        ('ok_abs', '绝对路径·文件在原处（可回写相对）'),
        ('ok_rel', '相对路径·文件在（健康）'),
        ('resolvable', '绝对路径失效·能在 data 根拼到（可修）'),
        ('mappable', '--map 重映射后能找到（可修）'),
        ('missing', '截 data 段后仍找不到 → 文件不在 data 下'),
        ('external', '外部绝对路径且不存在 → 位置不明'),
        ('empty', 'path 为空'),
    ]
    for key, desc in label:
        if cnt.get(key):
            add('  %-10s %s  %s' % (key, human(cnt[key]), desc))
    add('')

    bad = [x for x in cls if x[1] in ('missing', 'external', 'empty')]
    if bad:
        groups = collections.Counter()
        samples = collections.defaultdict(list)
        for r, v, _a, note in bad:
            if v == 'empty':
                groups['(path 为空)'] += 1
                continue
            rl = note[4:] if note.startswith('rel=') else norm(r.path)
            k = dir_key(rl)
            groups[k] += 1
            if len(samples[k]) < 2:
                samples[k].append(os.path.basename(rl) or rl)
        add('缺失聚合（按目录，Top 20）')
        for k, v in groups.most_common(20):
            add('  %6s 张  %s' % (human(v), k))
            for s in samples.get(k, [])[:1]:
                add('            例：%s' % s)
        add('')

    # 缩略图缓存：有缓存说明这张照片**曾经**在本机被读过
    tdir = os.path.join(root, 'thumbs')
    thumb_hit = 0
    if bad and os.path.isdir(tdir):
        for r, v, _a, _n in bad:
            if os.path.exists(os.path.join(tdir, '%s.jpg' % r.id)):
                thumb_hit += 1
    if bad:
        add('旁证：缺失照片里 %s / %s 张有缩略图缓存（曾在本机成功读过）'
            % (human(thumb_hit), human(len(bad))))
        add('')

    # 按文件名找回
    if search_dirs:
        idx = build_search_index(search_dirs)
        found = [r for r, v, _a, _n in bad if r.file and r.file.lower() in idx]
        add('按文件名找回（搜索目录：%s）' % '、'.join(search_dirs))
        add('  索引 %s 个不同文件名；缺失照片中**同名**命中 %s 张'
            % (human(len(idx)), human(len(found))))
        add('  ⚠️ 这里只按文件名数，不做校验、不动文件；真要补回用 '
            '--search <目录> --copy（补之前会按 md5 逐一核对，对不上的一律不拷）')
        by_dir = collections.Counter()
        for r, _v, _a, note in bad:
            if not (r.file and r.file.lower() in idx):
                continue
            rl = note[4:] if note.startswith('rel=') else (norm(r.path) or r.file)
            by_dir[dir_key(rl)] += 1
        for k, v in by_dir.most_common(10):
            add('  %6s 张  %s' % (human(v), k))
        add('')

    # 大小不符：路径能定位但文件不是库里记的那一张（迁移时目标目录已有同名文件）
    mism = find_mismatch(cls)
    if mism:
        add('大小不符（路径能定位，但文件大小与库里记录不一致）%s 张'
            % human(len(mism)))
        add('  ⚠️ 这些**不会被自动回写** —— 先把原图找回来核对，别让错图顶替。')
        for r, p, sz in mism[:10]:
            add('    %s  期望 %s 字节 / 实际 %s 字节' % (r.file, human(r.nbytes),
                                                       human(sz)))
        if len(mism) > 10:
            add('    ……其余 %s 张见下方明细文件' % human(len(mism) - 10))
        add('')

    # 结论
    fixable = cnt.get('resolvable', 0) + cnt.get('mappable', 0) + cnt.get('ok_abs', 0)
    add('=' * 66)
    add('结论')
    add('=' * 66)
    if fixable:
        add('  可修 %s 张：路径能定位，跑 --fix 回写相对路径即可（不需要照片）。'
            % human(fixable))
    if bad:
        add('  待补 %s 张：文件不在当前 data 根下，必须从原盘/原目录补拷。'
            % human(len(bad)))
        add('        补拷目标 = <data 根>/<上面每个目录>，保持目录结构即可，'
            '不要改名。')
    if not fixable and not bad:
        add('  全部健康，没有缺失。')
    add('')
    return '\n'.join(lines)


# ── 修复 ──────────────────────────────────────────────────────────
def backup_db(db):
    ts = datetime.datetime.now().strftime('%Y%m%d_%H%M%S')
    dst = '%s.bak-repair-%s' % (db, ts)
    shutil.copy2(db, dst)
    return dst


def find_mismatch(cls):
    """路径能定位、但文件大小与库里记录对不上的行。

    「位置对 + 名字对」不代表就是同一张图 —— 迁移时目标目录里已经有同名文件
    （或有人手工换过图）就会出现这种。这类**不许自动回写**，单独列出来让人确认，
    否则会把一张错图悄悄认成原图。
    """
    out = []
    for r, v, resolved, _n in cls:
        if v not in ('ok_abs', 'ok_rel', 'resolvable', 'mappable'):
            continue
        if not r.nbytes or not resolved:
            continue
        try:
            if os.path.getsize(resolved) != r.nbytes:
                out.append((r, resolved, os.path.getsize(resolved)))
        except OSError:
            continue
    return out


def do_fix(con, rows, cls, root, args):
    """回写路径。只改能证明新位置存在的行。

    优先级：能落成相对 data 根的 → 相对（便携，首选）；
    只在 data 根之外找到（--map 映射到本机别的目录）→ 写本机绝对路径
    （便携性差但至少这张能用；文件本身没搬过，改成相对反而更糟）。
    大小与库记录不符的一律跳过（见 find_mismatch）。
    """
    bad_ids = {r.id for r, _p, _s in find_mismatch(cls)}
    repaired = 0
    for (r, verdict, resolved, _note) in cls:
        if verdict not in ('resolvable', 'ok_abs', 'mappable'):
            continue
        if r.id in bad_ids:
            continue
        src = resolved or r.path
        newpath = None
        rl = rel_of(src)
        if not rl and src:
            # root 目录名不叫 data 时 rel_of() 算不出相对段（PL_HOME 指到任意
            # 目录、现场改过 data 目录名都会这样）—— 退一步按真实相对位置算，
            # 否则「文件明明在 data 根下却不修」，看着像功能失灵。
            try:
                _r = os.path.relpath(src, root).replace('\\', '/')
                rl = None if _r.startswith('..') else _r
            except ValueError:
                rl = None
        if rl and os.path.exists(join_root(root, rl)):
            newpath = rl
        elif verdict == 'mappable' and src and os.path.exists(src):
            newpath = norm(src)
        if newpath and norm(r.path) != newpath:
            con.execute('UPDATE photos SET path=? WHERE id=?', (newpath, r.id))
            repaired += 1
    con.commit()
    return repaired


def do_mark_skip(con, rows, cls, args):
    """把「确定找不到文件」的 failed 照片降级为 skipped。

    只碰 failed，不碰 pending/done；govern_error 保留原文并附注来源，便于回溯。
    这样「失败 N 张」不再虚高，也不会被「重试失败」反复捞起来重跑。
    """
    n = 0
    for (r, verdict, _resolved, _note) in cls:
        if verdict != 'missing':
            continue
        if r.state != 'failed':
            continue
        if args.batch and r.batch != args.batch:
            continue
        con.execute(
            "UPDATE photos SET govern_state='skipped', govern_error="
            "CASE WHEN IFNULL(govern_error,'')='' "
            "THEN '[repair] 源文件缺失，已置 skipped' "
            "ELSE govern_error || ' | [repair] 源文件缺失，已置 skipped' END "
            "WHERE id=? AND govern_state='failed'", (r.id,))
        n += 1
    con.commit()
    return n


def do_retry(con, cls, args):
    """路径已能解析的 failed 照片 -> pending（之后在界面上点治理即可）。"""
    ok_ids = [r.id for (r, v, _a, _n) in cls
              if v in ('ok_abs', 'ok_rel', 'resolvable', 'mappable')
              and r.state == 'failed'
              and (not args.batch or r.batch == args.batch)]
    n = 0
    for i in range(0, len(ok_ids), 400):     # 大批量 IN 分批，避免参数上限
        chunk = ok_ids[i:i + 400]
        q = ('UPDATE photos SET govern_state=\'pending\', govern_error=NULL '
             'WHERE govern_state=\'failed\' AND id IN (%s)'
             % ','.join('?' * len(chunk)))
        cur = con.execute(q, chunk)
        n += cur.rowcount if cur.rowcount and cur.rowcount > 0 else 0
    con.commit()
    return n


def file_md5(path):
    h = hashlib.md5()
    with open(path, 'rb') as f:
        for chunk in iter(lambda: f.read(1 << 20), b''):
            h.update(chunk)
    return h.hexdigest()


_GENERIC_DIRS = ('', '.', 'data', 'origin', 'uploads', 'thumbs', 'view',
                 'desktop', 'downloads', 'documents', 'pictures', 'photos',
                 'temp', 'tmp', '照片', '图片', '新建文件夹')


def pick_dest_rel(r, pick, note=''):
    """决定补回来的文件落在 data 根下的哪个相对位置。

    1. 库里本来就有相对段（path 含 /data/ 或本来就是相对的）→ 原样落回；
    2. 外部路径（老机器上散目录导入的）→ 用**父目录名**当一层，
       保住「按柜号/箱号分目录」的结构（report/分组不依赖它，但人看得懂、
       以后重导入也好对）；父目录名没意义时才落 origin/_recovered/。
    """
    if note.startswith('rel='):
        return note[4:]
    q = norm(r.path)
    parent = os.path.basename(os.path.dirname(q)) if q else ''
    parent = re.sub(r'[<>:"|?*]', '_', parent).strip(' .')
    if parent and parent.lower() not in _GENERIC_DIRS and \
            parent not in _GENERIC_DIRS:
        return 'origin/%s/%s' % (parent, r.file or os.path.basename(pick))
    return 'origin/_recovered/%s' % (r.file or os.path.basename(pick))


def do_copy(con, rows, cls, root, args):
    """把 --search 目录里找回来（同名 + md5 对得上）的文件补进 data 根。

    ⚠️ 这是**唯一会往磁盘写照片**的动作，规则很硬：
      · 只认「文件名相同**且** md5 与库里记录一致」的候选；
        库里没 md5 且候选不止一个 → 一律不动（同名不同图的事故成本太高）；
      · 目标位置沿用库里本来的相对路径（origin/<柜号>/xxx.jpg 原样落回）；
        外部散路径（老机器上直接指某个目录）按**父目录名**落一层；
        父目录名没意义才落到 origin/_recovered/；
      · 目标已存在且大小不同 → 判冲突，**跳过不覆盖**（现场可能是有人改过）；
      · 复制完顺手把 path 改成相对形态（复制即生效，不用再跑 --fix）。
    """
    idx = build_search_index(args.search)
    st = collections.Counter()
    detail = []
    if not idx:
        return st, ['搜索目录没有可索引的图片（--search 路径对吗？）']

    # 建 name -> [候选] 之后，逐张处理缺失的
    todo = [(r, verdict, note) for (r, verdict, _a, note) in cls
            if verdict in ('missing', 'external')
            and (not args.batch or r.batch == args.batch)]
    for r, _verdict, note in todo:
        fname = (r.file or '').lower()
        if not fname:
            st['no_name'] += 1
            continue
        cands = idx.get(fname) or []
        if not cands:
            st['not_found'] += 1
            continue
        pick = None
        if len(cands) == 1:
            pick = cands[0]
        elif r.md5:
            for c in cands:
                try:
                    if file_md5(c) == r.md5:
                        pick = c
                        break
                except Exception:  # noqa: BLE001
                    continue
            if not pick:
                st['ambiguous'] += 1
                detail.append('同名多份且 md5 都不符，跳过：%s' % r.file)
                continue
        else:
            st['ambiguous'] += 1
            detail.append('同名多份且库里无 md5，跳过：%s' % r.file)
            continue

        rel = pick_dest_rel(r, pick, note)
        dst = join_root(root, rel)
        if os.path.exists(dst):
            if os.path.getsize(dst) == os.path.getsize(pick):
                con.execute('UPDATE photos SET path=? WHERE id=?', (rel, r.id))
                st['already'] += 1
                continue
            st['conflict'] += 1
            detail.append('目标已存在且大小不同，跳过：%s' % rel)
            continue
        try:
            d = os.path.dirname(dst)
            if d and not os.path.isdir(d):
                os.makedirs(d)
            shutil.copy2(pick, dst)
        except Exception as e:  # noqa: BLE001
            st['failed'] += 1
            detail.append('复制失败 %s -> %s (%s)' % (pick, rel, e))
            continue
        con.execute('UPDATE photos SET path=? WHERE id=?', (rel, r.id))
        st['copied'] += 1
    con.commit()
    return st, detail


# ── main ──────────────────────────────────────────────────────────
def main(argv=None):
    ap = argparse.ArgumentParser(
        description='照片源文件缺失：诊断与修复（默认只读）')
    ap.add_argument('--db', help='productlib.db 路径')
    ap.add_argument('--home', help='data 目录（含 productlib.db）')
    ap.add_argument('--map', action='append', default=[],
                    help='前缀重映射 老前缀=新前缀，可多次。新前缀留空表示去掉老前缀')
    ap.add_argument('--search', action='append', default=[],
                    help='按文件名找回的搜索目录，可多次（只统计，不改库）')
    ap.add_argument('--copy', action='store_true',
                    help='配合 --search：把 md5 对得上的文件真正补进 data 根（会写盘）')
    ap.add_argument('--fix', action='store_true', help='回写相对路径（会备份库）')
    ap.add_argument('--mark-skip', action='store_true',
                    help='把确认缺文件的 failed 照片置为 skipped')
    ap.add_argument('--retry-failed', action='store_true',
                    help='把路径已可解析的 failed 照片置回 pending')
    ap.add_argument('--batch', help='只处理指定批次 id')
    ap.add_argument('--yes', action='store_true', help='跳过写操作确认')
    ap.add_argument('--report', help='报告输出路径（默认库同级 修复报告_时间.txt）')
    args = ap.parse_args(argv)

    db = find_db(args.db, args.home)
    if not db or not os.path.isfile(db):
        print('[FAIL] 找不到 productlib.db —— 用 --db 或 --home 指定')
        return 2
    root = os.path.dirname(os.path.abspath(db))

    maps = []
    for m in args.map:
        if '=' not in m:
            print('[FAIL] --map 格式应为 老前缀=新前缀：%s' % m)
            return 2
        old, new = m.split('=', 1)
        maps.append((old, new))

    writable = args.copy or args.fix or args.mark_skip or args.retry_failed
    if args.copy and not args.search:
        print('[FAIL] --copy 需要同时给 --search <来源目录>')
        return 2
    if writable:
        # 先确认能拿到写锁，别在只读/被占用时白干
        try:
            con = sqlite3.connect(db, timeout=5)
            con.execute('BEGIN IMMEDIATE')
            con.rollback()
        except Exception as e:  # noqa: BLE001
            print('[FAIL] 数据库当前不可写（%s）—— 先关掉产品库再跑' % e)
            return 2
        if not args.yes:
            ans = input('即将修改 %s\n已自动备份。继续？[y/N] ' % db).strip().lower()
            if ans not in ('y', 'yes'):
                print('[SKIP] 已取消')
                return 1
        bak = backup_db(db)
        print('[ OK ] 已备份 -> %s' % bak)
    else:
        con = sqlite3.connect('file:%s?mode=ro' % norm(db), uri=True, timeout=5)

    con.row_factory = sqlite3.Row
    try:
        rows = load_rows(con)
        cls = classify(rows, root, maps)
        text = diagnose(db, root, rows, cls, args.search)
        print(text)

        if writable:
            print('=' * 66)
            print('修复执行')
            print('=' * 66)
            text += '\n' + '=' * 66 + '\n修复执行\n' + '=' * 66 + '\n'
            if args.copy:
                st, detail = do_copy(con, rows, cls, root, args)
                msg = ('  按文件名补回：复制 %d 张 · 已就位 %d · 未找到 %d · '
                       '同名多份 %d · 冲突 %d · 失败 %d'
                       % (st.get('copied', 0), st.get('already', 0),
                          st.get('not_found', 0), st.get('ambiguous', 0),
                          st.get('conflict', 0), st.get('failed', 0)))
                print('  [ OK ]' + msg)
                text += msg + '\n'
                if st.get('no_name'):
                    m = '  无文件名跳过的：%d 张' % st['no_name']
                    print(m)
                    text += m + '\n'
                for line in detail[:20]:
                    print('    - ' + line)
                    text += '    - ' + line + '\n'
                if len(detail) > 20:
                    m = '    （另有 %d 条明细省略）' % (len(detail) - 20)
                    print(m)
                    text += m + '\n'
            if args.fix:
                n = do_fix(con, rows, cls, root, args)
                msg = '  路径回写：%d 张' % n
                print('  [ OK ]' + msg)
                text += msg + '\n'
            if args.mark_skip:
                n = do_mark_skip(con, rows, cls, args)
                msg = '  缺文件的失败照片置 skipped：%d 张' % n
                print('  [ OK ]' + msg)
                text += msg + '\n'
            if args.retry_failed:
                n = do_retry(con, cls, args)
                msg = '  重置为待治理：%d 张（在界面点「治理」即重跑）' % n
                print('  [ OK ]' + msg)
                text += msg + '\n'
            # 修完再算一遍，给个前后对照
            rows2 = load_rows(con)
            cls2 = classify(rows2, root, maps)
            c2 = collections.Counter(v for _r, v, _a, _n in cls2)
            healthy = (c2.get('ok_abs', 0) + c2.get('ok_rel', 0)
                       + c2.get('resolvable', 0) + c2.get('mappable', 0))
            still = (c2.get('missing', 0) + c2.get('external', 0)
                     + c2.get('empty', 0))
            msg = '  复检：健康 %s 张 · 仍缺 %s 张' % (human(healthy), human(still))
            print(msg)
            text += msg + '\n'
    finally:
        con.close()

    out = args.report
    if not out:
        ts = datetime.datetime.now().strftime('%Y%m%d_%H%M%S')
        out = os.path.join(root, '修复报告_%s.txt' % ts)
    try:
        with open(out, 'w', encoding='utf-8-sig') as f:
            f.write(text)
        print('[ OK ] 报告 -> %s' % out)
    except Exception as e:  # noqa: BLE001
        print('[WARN] 报告写不进去（%s），以上面屏幕输出为准' % e)
    return 0


if __name__ == '__main__':
    sys.exit(main())
