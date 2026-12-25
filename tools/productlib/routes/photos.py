# -*- coding: utf-8 -*-
"""照片：导入文件夹/上传/列表/批次/原图与缩略图

由 server.py 按业务域切出，逻辑未改。
"""
import json
import os
import re
import shutil
import threading
import zipfile
import sqlite3
import time
import uuid
import functools
from datetime import datetime

from fastapi import APIRouter, File, Form, HTTPException, UploadFile
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse, Response

# deps 放最前：它负责 sys.path 引导
from tools.productlib.deps import (  # noqa: F401
    DATA_DIR, ROOT, THUMB_DIR, UPLOAD_DIR, VIEW_DIR, WEB_DIR,
    _GOVERN, _LOCK, _photo_out, _run_govern, con,
)
from tools.productlib import pipeline, schema, store, vision

router = APIRouter()


def _parse_dt(s):
    """taken_at 字符串 → datetime；解析不了返回 None（调用方不过滤）。
    容忍 'YYYY-MM-DD HH:MM:SS' / 'YYYY-MM-DDTHH:MM:SS' / 带小数秒。"""
    if not s:
        return None
    t = str(s).strip().replace('T', ' ')
    for fmt in ('%Y-%m-%d %H:%M:%S.%f', '%Y-%m-%d %H:%M:%S', '%Y-%m-%d %H:%M'):
        try:
            return datetime.strptime(t[:26], fmt)
        except ValueError:
            continue
    return None

# ═══════════════════════════════════════════════════════════════════
# 第 2 条：照片批量上传
# ═══════════════════════════════════════════════════════════════════

@router.post('/api/photos/import-folder')
def api_import_folder(payload: dict):
    """从本机目录导入（900MB 的照片走这条路，不要走网页上传）。

    body: {folder: 'D:/...', name: '批次名', container_id: '柜 id（必填）'}

    ⚠️ 2026-10-05 v3：container_id 必填（无柜不导）。闸门在后端 ——
    前端拦得住误操作，拦不住脚本。
    """
    # 先柜后目录：柜是流程第一步，别让用户去折腾路径（与 import-auto 同口径）
    cid = (payload.get('container_id') or '').strip()
    if not cid:
        raise HTTPException(400, '请先选择柜（先到「柜」页新建或选一个柜）')
    folder = (payload.get('folder') or '').strip()
    if not folder or not os.path.isdir(folder):
        raise HTTPException(400, '目录不存在：%s' % folder)
    c = con()
    try:
        return store.add_photos(c, folder, batch_name=payload.get('name'),
                                container_id=cid)
    except store.ContainerError as e:
        raise HTTPException(400, str(e))
    finally:
        c.close()


@router.post('/api/photos/import-standard')
def api_import_standard(payload: dict):
    """按标准采集格式导入：.../预检/{箱号}/照片.jpg + .../监装/

    🔴 **柜号一律取 body 里的 container_id（界面上选的柜）**；目录名只当
    "来源目录"用于批次命名与追溯，**绝不用于建柜或挂批次**（2026-10-06
    老板定口径）。原来这个端点按目录名自动建柜，网页入口已改走
    /import-auto，这里同步口径，避免脚本调用时又造出残缺柜。

    body: {folder: 'D:/预检图片', container_id: '柜 id（必填）'}
    """
    cid = (payload.get('container_id') or '').strip()
    if not cid:
        raise HTTPException(400, '请先选择柜 —— 照片要挂在柜下面'
                                '（先到「柜」页新建或选一个柜）')
    folder = (payload.get('folder') or '').strip()
    if not folder or not os.path.isdir(folder):
        raise HTTPException(400, '目录不存在：%s' % folder)
    c = con()
    try:
        return store.import_standard_folder(
            c, folder, container_id=cid,
            copy_into_library=payload.get('copy', True) is not False)
    except store.ContainerError as e:
        raise HTTPException(400, str(e))
    finally:
        c.close()


@router.post('/api/photos/import-auto')
def api_import_auto(payload: dict):
    """自动识别格式导入 —— 老板只要选一个目录，不用判断该点哪个按钮。

    先按标准采集格式 `.../预检/{箱号}/照片.jpg` 探测：
      命中 → 走标准导入
      未命中 → 走普通目录导入（整目录一个批次）

    ⚠️ 探测用 scan_standard_folder 而不是自己再写一份目录判断 ——
       格式规则只能有一个真源，写两份必然漂移。

    🔴 **柜号一律取 container_id（界面上选的柜）**；目录名只当"来源目录"，
    绝不用于建柜或挂批次（2026-10-06 老板定口径）。两种格式都必须先选柜。

    body: {folder: 'D:/...', container_id: '柜 id（必填）'}
    返回统一结构：{mode: 'standard'|'plain', ...各模式自己的字段}
    """
    # ⚠️ 顺序：**先查柜、再查目录**。柜是流程第一步（闸门），
    #    目录不存在是次要问题。反过来的话用户看到"目录不存在"，
    #    会去折腾路径，而真正该做的是先建柜。
    cid = (payload.get('container_id') or '').strip()
    if not cid:
        raise HTTPException(400, '请先选择柜 —— 照片要挂在柜下面'
                                '（先到「柜」页新建或选一个柜）')
    folder = (payload.get('folder') or '').strip()
    if not folder or not os.path.isdir(folder):
        raise HTTPException(400, '目录不存在：%s' % folder)
    c = con()
    try:
        # 探测：能扫到标准格式照片就走标准路径
        try:
            probe = store.scan_standard_folder(folder)
        except Exception:  # noqa: BLE001
            probe = []
        if probe:
            r = store.import_standard_folder(
                c, folder, container_id=cid,
                copy_into_library=payload.get('copy', True) is not False)
            r['mode'] = 'standard'
            return r
        r = store.add_photos(c, folder, container_id=cid)
        r['mode'] = 'plain'
        return r
    except store.ContainerError as e:
        raise HTTPException(400, str(e))
    finally:
        c.close()


def retry_write(fn):
    """SQLite 瞬时写错误自动重试（2026-10-14 打包版实测踩坑）。

    现象：v0.10.0 打包验收时，新库高频写入偶发 500 —— add_photos /
    set_photo_usage 等写路径随机撞
    `sqlite3.OperationalError: attempt to write a readonly database`
    （~30% 概率；换目录、单进程、WAL+30s busy_timeout 都排除过，
    高度疑似杀软对**新建 DB 文件**的瞬时拦截，等一下就好）。

    🔴 重试必须**整个函数重跑**而不是重放 SQL：readonly 一旦出现，坏掉
    的是那个连接，路由函数里 `c = con()` 会拿到新连接。只兜瞬时类错误，
    真问题照抛。
    """
    @functools.wraps(fn)
    def wrapper(*a, **k):
        for attempt in range(3):
            try:
                return fn(*a, **k)
            except sqlite3.OperationalError as e:
                s = str(e)
                transient = ('readonly' in s or 'locked' in s
                             or 'I/O error' in s)
                if not transient or attempt == 2:
                    raise
                time.sleep(0.4 * (attempt + 1))
    return wrapper


@router.post('/api/photos/upload')
@retry_write
def api_upload(files: list[UploadFile] = File(...), name: str = Form(''),
               container_id: str = Form('')):
    """网页批量上传。文件先落盘到 uploads/<id>/（**临时目录**），再走与目录
    导入同一条扫描逻辑 —— MD5 去重、EXIF 时间、分组全部复用，不存在两套口径。

    🔴 2026-10-27：上传目录导完即删，照片必须先复制进 origin/。原来是把
    path 直接指向上传目录（导完还留着），于是「uploads 可以删」这句说明
    （使用说明.txt 里就写着）一旦照做，网页上传的照片全变打不开。
    """
    if not (container_id or '').strip():
        raise HTTPException(400, '请先选择柜（先到「柜」页新建或选一个柜）')
    bid = uuid.uuid4().hex[:8]
    dst_dir = os.path.join(UPLOAD_DIR, bid)
    os.makedirs(dst_dir, exist_ok=True)
    saved = 0
    for f in files:
        fn = os.path.basename(f.filename or '')
        if not fn:
            continue
        dst = os.path.join(dst_dir, fn)
        i = 1
        while os.path.exists(dst):
            stem, ext = os.path.splitext(fn)
            dst = os.path.join(dst_dir, '%s_%d%s' % (stem, i, ext))
            i += 1
        with open(dst, 'wb') as o:
            shutil.copyfileobj(f.file, o)
        saved += 1
    if saved == 0:
        raise HTTPException(400, '没有收到任何文件')
    c = con()
    try:
        # origin/ 下那层目录用「网页上传_时间」，别用 uuid（老板要看得懂）
        label = '网页上传_' + datetime.now().strftime('%Y%m%d_%H%M')
        r = store.add_photos(c, dst_dir, batch_name=name or '网页上传 %s' % bid,
                             container_id=container_id.strip(),
                             force_copy=True, src_label=label)
        r['saved'] = saved
        if r.get('added'):
            _rmtree_quiet(dst_dir)   # 已复制进库，临时目录不留
        return r
    except store.ContainerError as e:
        raise HTTPException(400, str(e))
    finally:
        c.close()


@router.get('/api/photos')
def api_photos(state: str = '', kind: str = '', unlinked: int = 0,
               linked: int = 0,
               batch: str = '', q: str = '', usage: str = '',
               container_id: str = '', limit: int = 60, offset: int = 0,
               flag: str = '', mark: int = 0, invalid: str = 'hide',
               ignored: str = 'hide',
               pending: int = 0, todo: str = '', sort: str = 'time'):
    """[linked] 1 = 只要已关联的（10-07 老板：照片要能按「已关联/未关联」分组看）。

    ⚠️ 与 `unlinked` 是**两把独立的筛子**，不是同一个开关的两态 —— 前端分组视图
    要各发一次请求拿各自的总数，一把开关给不出「两组各多少张」。
    同时传两个（linked=1&unlinked=1）逻辑上为空集，不做特殊处理。

    ⚠️ 口径**故意不对称**：`unlinked` 沿用既有写法（未关联 **且** 非重复照片），
    `linked` 只看「在 links 表里」，不排重复 —— 一张重复照片若被关联过，
    它就是一条有效关联，藏起来反而不该。副作用：两组之和 ≤ 该范围总数
    （差值就是被 unlinked 排除掉的重复照片），前端文案因此写
    「共 a+b 张（已关联 a · 未关联 b）」，不声称等于全部。

    [flag]  分组档位（10-07 第二轮）：'' 全部 / linked / unlinked /
            cand（待确认关联） / newprod（新产品确认）。前两档等价于
            linked/unlinked 参数（保留参数是为了不破坏老调用方）。
    [mark]  1 = 每张带上 in_cand / in_newprod 角标（列表页要画「待确认」
            「新产品」小标签时用；默认关，因为要多算一次映射）。
    [pending] 1 = 只要「监装细分待确认」集合（2026-10-14：③的待办从独立
            列表合并进左侧树形筛选，走的就是这个参数）。与③的待办清单
            **同一个函数**（supervision_pending_of），按 container_id
            收窄；没给柜号就没有范围，返回空（不撒谎成全库的数）。
    """
    c = con()
    try:
        extra_ids = []
        # 🔴 flag 的前两档必须翻译成 linked/unlinked 筛子（docstring 声称
        #    「等价于 linked/unlinked 参数」，但此前代码只处理 cand/newprod，
        #    前端选项卡只传 flag、不传 linked/unlinked → 两档都返回全部照片，
        #    「已关联/未关联」选项卡看到的是同一批 = 筛选失效）。
        if flag == 'linked':
            linked = 1
        elif flag == 'unlinked':
            unlinked = 1
        elif flag == 'invalid':
            # 无效图片档（2026-10-15 需求5）：翻成「只看无效」。
            # 与徽章 photo_flag_counts 的 invalid 档同一口径（photo_where_sql）。
            invalid = 'only'
        elif flag == 'ignored':
            # 已忽略档（2026-10-18 老板需求）：本次忽略的照片（新产品确认时
            # 标记的），退出一切关联队列后的查看/恢复入口。
            ignored = 'only'
        if pending:
            if not container_id:
                return {'total': 0, 'items': [], 'pending': 1}
            # 🔴 supervision_pending_of 返回 {items, total, labels}，取 .items
            extra_ids = [r['photo_id'] for r in
                         store.supervision_pending_of(c, container_id)['items']]
            if not extra_ids:
                return {'total': 0, 'items': [], 'pending': 1}
        elif flag == 'cand':
            extra_ids = sorted(store.cand_photo_ids(c))
            if not extra_ids:
                return {'total': 0, 'items': [], 'flag': flag}
        elif flag == 'newprod':
            extra_ids = sorted(store.newprod_photo_map(c))
            if not extra_ids:
                return {'total': 0, 'items': [], 'flag': flag}
        # 关联待办进查询条件（2026-10-15 需求3）：与树/状态/分类自由组合。
        # 与 flag 的 extra_ids 取交集 —— 两个筛子同时给时不许互相覆盖。
        if todo in ('cand', 'newprod'):
            ids = set(store.cand_photo_ids(c)) if todo == 'cand' \
                else set(store.newprod_photo_map(c))
            if container_id:
                scope = {r[0] for r in c.execute(
                    'SELECT p.id FROM photos p JOIN batches b ON b.id=p.batch_id'
                    ' WHERE b.container_id=?', [container_id])}
                ids &= scope
            extra = sorted(ids)
            if not extra:
                return {'total': 0, 'items': [], 'todo': todo}
            extra_ids = sorted(set(extra_ids) & set(extra)) if extra_ids else extra
            if not extra_ids:
                return {'total': 0, 'items': [], 'todo': todo}
        join, frag, args = store.photo_where_sql(
            state=state, kind=kind, batch=batch, usage=usage,
            unlinked=unlinked, linked=linked, q=q, container_id=container_id,
            invalid=invalid, ignored=ignored)
        if extra_ids:
            # id 集合可能上千，IN 参数分批（SQLite 变量上限 999）——
            # 用 OR 串起来而不是分批查询，避免「总数与列表条数不一致」。
            parts = []
            for i in range(0, len(extra_ids), 400):
                chunk = extra_ids[i:i + 400]
                parts.append('p.id IN (%s)' % ','.join('?' * len(chunk)))
                args.extend(chunk)
            # ⚠️ frag 为空时要补 WHERE —— 直接接 ' AND (...)' 会语法错。
            frag += (' WHERE ' if not frag.strip() else ' AND ') + '(%s)' % ' OR '.join(parts)
        sql = ('SELECT p.*, (SELECT COUNT(*) FROM links l WHERE l.photo_id=p.id) AS nlink'
               ' FROM photos p' + join + frag)
        total = c.execute(
            'SELECT COUNT(*) FROM (%s)' % sql.replace('SELECT p.*,', 'SELECT p.id,', 1),
            list(args)).fetchone()[0]
        # 排序（2026-10-19 老板需求「显示当前排序规则，增加更多排序方式」）：
        #   time（默认，拍摄时间升序 —— 连拍判断的基线）/ code（按读出的编码，
        #   同编码聚在一起方便核对）/ state（按治理状态：待治理→已治理，
        #   干活时先看到没处理的）。全部带 id 兜底保证稳定分页。
        _SORTS = {
            'time': 'p.taken_at, p.id',
            'code': 'p.vision_codes, p.taken_at, p.id',
            'state': "CASE p.govern_state WHEN 'pending' THEN 0 WHEN 'failed' THEN 1"
                     " WHEN 'done' THEN 2 ELSE 3 END, p.taken_at, p.id",
        }
        sql += ' ORDER BY %s LIMIT ? OFFSET ?' % _SORTS.get(sort or 'time',
                                                            _SORTS['time'])
        args2 = list(args) + [limit, offset]
        rows = c.execute(sql, args2).fetchall()
        items = [_photo_out(c, r) for r in rows]
        # 按页批取实际关联。保留原始 vision_codes 供抽屉核查。
        by_id = {it['id']: it for it in items}
        for it in items:
            it['linked_codes'] = []
        for i in range(0, len(items), 400):
            ids = [it['id'] for it in items[i:i + 400]]
            for pid, code in c.execute(
                    'SELECT photo_id,code_norm FROM links WHERE photo_id IN (%s) '
                    'ORDER BY code_norm' % ','.join('?' * len(ids)), ids):
                by_id[pid]['linked_codes'].append(code)
        if mark:
            fm = store.photo_flag_map(c, [r['id'] for r in rows])
            for it in items:
                t = fm.get(it['id']) or []
                it['in_cand'] = 'cand' in t
                it['in_newprod'] = 'newprod' in t
        return {'total': total, 'items': items, 'flag': flag}
    finally:
        c.close()


@router.get('/api/photo-flags')
def api_photo_flags(ids: str = ''):
    """给一批照片打「待确认关联 / 新产品确认」角标（ids 逗号分隔）。

    🔴 **独立端点，不做成 /api/photos 的 mark 参数** —— 这两个集合要全库
    模糊匹配 + OCR 聚合，冷缓存实测 6.6 秒（2738 张照片），缓存命中 0.3 秒。
    挂在列表主查询上会把照片页首屏从 0.3s 拖成 6.6s，而且用户是「先看到照片
    再看到角标」更自然。所以：列表照常返回，前端渲染完再异步来补角标。
    （角标没到之前就是不显示 —— 不显示 ≠ 「没有」，别画成 0。）

    返回 {photo_id: ['cand'|'newprod', ...]}。
    """
    ids = [i for i in (ids or '').split(',') if i]
    if not ids or len(ids) > 500:
        return {}
    c = con()
    try:
        return store.photo_flag_map(c, ids)
    finally:
        c.close()


@router.get('/api/photos/linkstate')
def api_photo_linkstate(container_id: str = '', batch: str = '',
                        state: str = '', kind: str = '', usage: str = '',
                        q: str = '', unlinked: int = 0, invalid: str = 'hide',
                        pending: int = 0, todo: str = ''):
    """五档分组计数（全部 / 已关联 / 未关联 / 待确认关联 / 新产品确认）。

    选项卡徽章的数据源 —— 与 /api/photos 列表**共用 `_photo_where_sql`**，
    徽章数字与列表条数不会漂（各写一份 WHERE 必然漂一位）。
    ⚠️ 2026-10-14 起接收**完整筛选上下文**（state/kind/usage/q/unlinked/
    invalid/pending）：左侧树选了用途/分类后，徽章与「共 N 张」必须跟着
    收窄 —— 否则「树选了监装 3 张、统计还写全柜 1072」= 数字撒谎
    （老板实测反馈）。
    """
    c = con()
    try:
        return store.photo_flag_counts(c, container_id=container_id,
                                       batch_id=batch, state=state, kind=kind,
                                       usage=usage, q=q, unlinked=unlinked,
                                       invalid=invalid, pending=pending,
                                       todo=todo)
    finally:
        c.close()


@router.get('/api/photos/facets')
def api_photo_facets(state: str = '', kind: str = '', batch: str = '',
                     q: str = '', usage: str = '', container_id: str = '',
                     unlinked: int = 0, invalid: str = 'hide', todo: str = ''):
    """用途 / 分类分布计数（左侧树形筛选，2026-10-14 老板需求）。

    与 /api/photos 列表共用 photo_where_sql —— 树上的数字和点进去的条数
    同源，不会漂。交叉筛选：传 kind 时用途计数反映该分类，反之亦然。
    """
    c = con()
    try:
        return store.photo_facet_counts(c, state=state, kind=kind, batch=batch,
                                        q=q, usage=usage,
                                        container_id=container_id,
                                        unlinked=unlinked, invalid=invalid,
                                        todo=todo)
    finally:
        c.close()


@router.get('/api/photos/carton-groups')
def api_photos_carton_groups(container_id: str = '', state: str = '',
                             kind: str = '', usage: str = '', q: str = '',
                             unlinked: int = 0, invalid: str = 'hide',
                             pending: int = 0, limit: int = 30, offset: int = 0):
    """按箱号（carton_no）聚合的照片组（2026-10-14 老板需求：③按箱号分组看）。

    筛选口径与 /api/photos 完全一致（photo_where_sql 同源）；pending=1 时
    只聚合「监装细分待确认」集合 —— 树上选了待确认，箱号分组也只出待办。
    🔴 字面量端点，必须排在 /api/photos/{pid} 之前（路由顺序陷阱）。
    """
    c = con()
    try:
        extra = None
        if pending:
            if not container_id:
                return {'total': 0, 'items': []}
            extra = [r['photo_id'] for r in
                     store.supervision_pending_of(c, container_id)['items']]
        return store.photos_by_carton(
            c, container_id=container_id, state=state, kind=kind, usage=usage,
            q=q, unlinked=unlinked, invalid=invalid, extra_ids=extra,
            limit=limit, offset=offset)
    finally:
        c.close()


@router.get('/api/batches')
def api_batches(kind: str = 'photos', container_id: str = ''):
    """批次列表 + 每批次的照片/治理/关联进度。预检批次页的数据源。"""
    c = con()
    try:
        items = store.batches_stats(c, kind=kind or None)
        cid = (container_id or '').strip()
        if cid:
            items = [b for b in items if (b.get('container_id') or '') == cid]
        return {'items': items}
    finally:
        c.close()


@router.get('/api/photos/groups')
def api_photo_groups(state: str = '', kind: str = '', unlinked: int = 0,
                     batch: str = '', q: str = '', usage: str = '',
                     limit: int = 30, offset: int = 0, invalid: str = 'hide',
                     todo: str = ''):
    """按 (batch_id, group_idx) 聚合的照片组视图。

    筛选条件匹配到的照片 → 返回其所属组的全部照片。
    每组带分类分布、读到的编码、已关联产品等语义摘要。
    用于"分组聚类"视图：同货品连拍聚成一组，点开看整组。
    """
    c = con()
    try:
        return store.photo_groups(c, state=state, kind=kind, batch=batch,
                                  unlinked=unlinked, q=q, usage=usage,
                                  limit=limit, offset=offset, invalid=invalid,
                                  todo=todo)
    finally:
        c.close()


@router.post('/api/photos/regroup')
def api_regroup(batch_id: str = '', dry_run: bool = False, gap_sec: int = 0,
                max_per_group: int = 0):
    """按拍照时间重算照片分组（去掉旧口径的「满 12 张就切一组」）。

    一次连拍十几张是常态，旧口径（满 12 张就切）把一段连拍切得太碎。
    新口径：间隔 > gap_sec（默认 45 秒）才切；张数上限 30 只作安全阀
    （这批照片常是 0~2 秒一张的连续流，没上限会切出 400+ 张的巨型组）。

    只改 photos.group_idx：不动关联、不动文件、不重跑识别。
    dry_run=1 只统计不写库 —— 前端/CLI 都应该先试算再真跑。
    """
    c = con()
    try:
        return store.regroup_photos_by_time(
            c, batch_id=(batch_id or '').strip() or None,
            dry_run=dry_run, gap_sec=gap_sec or None,
            max_per_group=max_per_group or None)
    except Exception as e:  # noqa: BLE001
        raise HTTPException(500, '重算分组失败：%s' % e)
    finally:
        c.close()


@router.post('/api/photos/kind')
@retry_write
def api_set_photo_kind(payload: dict):
    """人工改照片分类（2026-10-15 老板需求：模型识别不一定准，要能手改）。

    body: {photo_ids: [...], kind: 'label'|'packing_list'|'product'|
           'packaging'|'scene'|'unknown'}

    单张也走这里（photo_ids=[id]）—— 抽屉里的分类下拉与照片库的批量
    下拉共用同一个入口，改一处生效。
    人工选完之后 kind_conf 清空（那是模型的置信度，人拍的板不挂模型分数）。

    ⚠️ 2026-10-24：老板先要求展示层合并「产品·有编码/产品·无编码」并配套
    了聚合写入标记 '__product__'，当天改口「还是分开吧」—— 该口径已撤，
    这里恢复「只认 6 个存储键」的原样（store.set_photo_kinds 同步）。
    """
    ids = payload.get('photo_ids') or []
    if not ids:
        raise HTTPException(400, 'photo_ids 不能为空')
    kind = (payload.get('kind') or '').strip()
    try:
        n = store.set_photo_kinds(con(), ids, kind,
                                  by=payload.get('by') or 'web')
    except ValueError as e:
        raise HTTPException(400, str(e))
    return {'ok': True, 'updated': n, 'kind': kind or 'unknown'}


@router.post('/api/photos/{pid}/regovern')
def api_photo_regovern(pid: str, payload: dict = None):
    """改判即重治（2026-10-15 需求1：分类准确性保障）。

    人工在抽屉里改了分类 → 前端紧接着调这里：按**人工的 kind** 重跑
    读码链路（OCR token 匹配 + 视觉读码 + 精确命中自动关联），把「分类
    判错导致编码没识别」的图救回来。不重新分类 —— 人拍板的值是权威。
    同步执行（单张本地 OCR 1~3s / 视觉 API 2~5s），前端 toast 等结果。

    body: {mode: 'full'|'ocr'}（2026-10-19 老板要求：抽屉里拆成两个按钮）
      · full（缺省，兼容老调用）—— 完整链路，含视觉读码，花多模态额度
      · ocr  —— 只跑本地 OCR（**强制重跑**，成功后替换旧 token），不花一分钱；
                视觉字段（codes/desc/model）原值保留
    """
    c = con()
    try:
        regen = ((payload or {}).get('mode') or 'full').strip().lower()
        if regen not in ('full', 'ocr'):
            raise HTTPException(400, 'mode 只支持 full / ocr')
        row = c.execute('SELECT * FROM photos WHERE id=?', (pid,)).fetchone()
        if not row:
            raise HTTPException(404, '照片不存在')
        index = pipeline._build_index(c)
        out = pipeline.regovern_one(c, row, row['photo_kind'] or 'unknown',
                                    index, regen=regen)
        if not out['ocr_ok'] and not out.get('vision_ok'):
            c.rollback()
            raise HTTPException(503, '本地 OCR 失败：' + out.get('ocr_error', '未知错误'))
        c.commit()
        return {'ok': True, 'kind': out['kind'], 'tokens_n': out['tokens_n'],
                'hits_n': len(out['hits']), 'links_added': out['links_added'],
                'codes': out['vision_codes'], 'ocr_ok': out['ocr_ok'], 'ocr_error': out.get('ocr_error', ''),
                'mode': regen}
    except HTTPException:
        raise
    except Exception as e:  # noqa: BLE001
        raise HTTPException(500, '重新识别失败：%s' % str(e)[:200])
    finally:
        c.close()


@router.post('/api/photos/invalid')
@retry_write
def api_set_photos_invalid(payload: dict):
    """批量标记/撤销「无效照片」（2026-10-12 老板需求）。

    body: {photo_ids: [...], invalid: true|false, by: 'web'}

    无效 = 拍糊/误拍/与作业无关。标记后默认从照片列表、待确认关联、
    监装选图等工作队列排除（「仅看无效」筛选可查看与撤销）。
    只写标记，永不删文件 —— 原始照片是取证证据。
    """
    ids = payload.get('photo_ids') or []
    if not ids:
        raise HTTPException(400, 'photo_ids 不能为空')
    if len(ids) > 500:
        raise HTTPException(400, '一次最多 500 张（先分批）')
    c = con()
    try:
        n = store.set_photos_invalid(c, ids, bool(payload.get('invalid')),
                                     by=payload.get('by', 'web'))
        return {'ok': True, 'updated': n,
                'invalid': bool(payload.get('invalid'))}
    finally:
        c.close()


@router.post('/api/photos/ignore')
@retry_write
def api_set_photos_ignored(payload: dict):
    """批量标记/恢复「本次忽略」（2026-10-18 老板需求）。

    body: {photo_ids: [...], ignored: true|false, by: 'web'}

    忽略 = 这张照片本次不关联（新产品先不入库）—— 退出待关联/候选/
    新产品确认等一切关联队列；「已忽略」选项卡可查看与恢复。
    与无效的区别：照片本身没问题，只是本次不处理；数据保留，
    后续柜清单导入同一编码时 relink 仍可能自动关联上。
    """
    ids = payload.get('photo_ids') or []
    if not ids:
        raise HTTPException(400, 'photo_ids 不能为空')
    if len(ids) > 500:
        raise HTTPException(400, '一次最多 500 张（先分批）')
    c = con()
    try:
        n = store.set_photo_ignored(c, ids, bool(payload.get('ignored')),
                                    by=payload.get('by', 'web'))
        return {'ok': True, 'updated': n,
                'ignored': bool(payload.get('ignored'))}
    finally:
        c.close()


@router.patch('/api/photos/{pid}/usage')
@retry_write
def api_set_photo_usage(pid: str, payload: dict):
    """设置单张照片的用途分类（监装/预检/空=清除）。"""
    c = con()
    try:
        n = store.set_photo_usage(c, pid, payload.get('usage', ''), by=payload.get('by', 'user'))
        if n == 0:
            raise HTTPException(404, '照片不存在')
        return {'ok': True, 'usage': payload.get('usage', '') or None}
    finally:
        c.close()


@router.post('/api/photos/supervision-tag')
@retry_write
def api_set_supervision_tag(payload: dict):
    """给监装照片打语义标签（空柜/柜侧/封条/锁门/卡车头/装柜过程/其他）。

    body: {photo_ids: [...], tag: 'container_seal'}（空 tag = 清除标注）

    ⚠️ 只写元数据，不碰像素 —— 方向矫正/缩放/裁剪是**报告生成**的事。
    人工真要修图走标准图（standard_images），报告优先用标准图。
    """
    ids = payload.get('photo_ids') or ([payload['photo_id']] if payload.get('photo_id') else [])
    c = con()
    try:
        n = store.set_supervision_tag(c, ids, payload.get('tag', ''),
                                      by=payload.get('by', 'user'))
        return {'ok': True, 'updated': n,
                'tag': (payload.get('tag') or '').strip() or None}
    except ValueError as e:
        raise HTTPException(400, str(e))
    finally:
        c.close()


@router.post('/api/photos/supervision-tag/accept-ai')
def api_accept_sup_tag(payload: dict):
    """采用大模型给的监装细分建议（等价于人工点了那个下拉框）。

    body: {photo_id} 或 {photo_ids:[...]}（批量「全部采用」用同一个端点）

    ⚠️ 建议值在 store 层校验枚举 —— 模型自造的值/历史脏数据会报 400，
    绝不静默写进报告用的 supervision_tag。
    """
    ids = payload.get('photo_ids') or ([payload['photo_id']] if payload.get('photo_id') else [])
    c = con()
    try:
        done, skipped, why = [], [], ''
        for pid in ids:
            try:
                if store.accept_sup_tag_suggestion(c, pid):
                    done.append(pid)
                else:
                    skipped.append(pid)
            except ValueError as e:
                skipped.append(pid)
                why = why or str(e)      # 记第一条原因，别把「为什么不行」吞掉
        if not done and skipped:
            # 全部都没采用成 → 要说清「为什么不行」，不能回 ok=0 了事
            raise HTTPException(400, why or '选中的照片都没有可用的细分建议')
        return {'ok': True, 'accepted': len(done), 'skipped': len(skipped),
                'accepted_ids': done, 'skipped_ids': skipped}
    finally:
        c.close()


@router.get('/api/photos/supervision-tags')
def api_supervision_tags(batch: str = ''):
    """监装标签字典 + 各标签计数 + 待确认建议数（照片页/柜详情页提示）。"""
    c = con()
    try:
        return {'tags': schema.SUPERVISION_TAGS,
                'counts': store.batch_supervision_tags(c, batch_id=batch or ''),
                'pending_ai': store.sup_tag_pending_count(c, batch_id=batch or '')}
    finally:
        c.close()


@router.get('/api/photos/auto-invalid')
def api_auto_invalid(container_id: str = ''):
    """清单/包装照清理名单（2026-10-15 需求2）：系统识别、用户确认。

    未关联的 packing_list / packaging 照片 —— 老板口径「用户都当无效图」。
    只出名单不动数据，确认走既有的 POST /api/photos/invalid。
    🔴 字面量端点，必须排在 /api/photos/{pid} 之前（路由顺序陷阱）。
    """
    if not container_id:
        return {'total': 0, 'linked_n': 0, 'ids': [], 'preview': []}
    c = con()
    try:
        d = store.auto_invalid_candidates(c, container_id)
        rows = []
        if d['ids']:
            qs = ','.join('?' * len(d['ids'][:60]))
            rows = [ _photo_out(c, r) for r in c.execute(
                'SELECT p.* FROM photos p WHERE p.id IN (%s)' % qs,
                d['ids'][:60])]
        d['preview'] = rows
        return d
    finally:
        c.close()


@router.get('/api/photos/dups')
def api_photo_dups(container_id: str = '', backfill: int = 1):
    """相似重复照片分组（2026-10-15 需求3）：dHash 指纹近邻。

    缺指纹的先补算一批（backfill=1 时最多 600 张，防止单请求卡死）；
    remaining>0 表示还没算完，前端提示稍后再开一次。
    🔴 分组行是裸 SQL —— thumb/view 必须在这里补上，否则模态
       src='undefined' 全裂图（2026-10-15 老板实测）。
    🔴 字面量端点，必须排在 /api/photos/{pid} 之前（路由顺序陷阱）。
    """
    if not container_id:
        return {'groups': [], 'total_groups': 0, 'remaining': 0}
    c = con()
    try:
        remaining = 0
        if backfill:
            remaining = store.backfill_phash(c, container_id, limit=600)
        groups = store.dup_groups(c, container_id)
        for g in groups:
            g['keep'] = _photo_out(c, g['keep'])
            g['others'] = [_photo_out(c, o) for o in g['others']]
        return {'groups': groups[:60], 'total_groups': len(groups),
                'remaining': remaining}
    finally:
        c.close()


# ═══════════════════════════════════════════════════════════════════
# 缺失照片：诊断 + 一键补拷（2026-10-22）
# ⚠️ 整段必须排在下面的 '/api/photos/{pid}' **之前**：FastAPI 按注册顺序匹配，
#    否则 GET /api/photos/missing 会被 {pid} 先接住，返回「照片不存在」。
#    checks/routes.py 只查端点存在性，抓不到这种顺序错位，只能靠这里守。
# ═══════════════════════════════════════════════════════════════════
# 现场背景：便携化改造后如果照片没跟着 data 走（导入时原地引用、照片留在
# 移动硬盘/临时目录），界面上就是成片灰色的「源文件缺失」。原来的自救手段
# 是手工比对目录 + 手工拷文件；这里把 repair_photos 的那套判定搬进来，
# 让现场在界面上就能：①看清缺多少、缺在哪个目录 ②指定源目录一键补回。
#
# 判定与落位规则**全部复用 repair_photos.py**（单一真源，别在这儿再写一份）。
_MISS_TTL = 60.0
_miss_cache = {'at': 0.0, 'data': None}


def _missing_snapshot(c, force=False):
    """缺失快照：按路径形态分类 + 按目录聚合。60 秒缓存。

    全库 os.path.exists 在做 5 千张库上约 0.1~0.3s，每次刷新都算会拖慢
    首屏；而缺失状态在「导入/补拷」之外几乎不变，所以缓存足够。
    """
    now = time.time()
    if not force and _miss_cache['data'] and now - _miss_cache['at'] < _MISS_TTL:
        return _miss_cache['data']
    from tools.productlib import repair_photos as rp
    root = store._data_root(c)
    rows = rp.load_rows(c)
    cls = rp.classify(rows, root, [])
    cnt = {}
    for _r, v, _a, _n in cls:
        cnt[v] = cnt.get(v, 0) + 1
    bad = [(r, v, n) for (r, v, _a, n) in cls
           if v in ('missing', 'external', 'empty')]
    groups = {}
    samples = {}
    for r, _v, n in bad:
        rl = n[4:] if n.startswith('rel=') else rp.norm(r.path)
        k = rp.dir_key(rl)
        groups[k] = groups.get(k, 0) + 1
        if len(samples.setdefault(k, [])) < 2:
            samples[k].append(os.path.basename(rl) or rl)
    by_dir = [{'dir': k, 'count': v, 'samples': samples.get(k, [])}
              for k, v in sorted(groups.items(), key=lambda x: -x[1])[:40]]
    data = {
        'total': len(rows),
        'missing': len(bad),
        # 两档要分清，别混成一个「可修复」：
        #   repairable  文件其实在，只是库里写的是旧机器绝对路径 → 改库就好（不动文件）
        #   needs_copy  真要往 data 根里拷文件
        'repairable': cnt.get('resolvable', 0) + cnt.get('mappable', 0),
        'needs_copy': cnt.get('missing', 0) + cnt.get('external', 0) + cnt.get('empty', 0),
        # 文件在原绝对路径（能显示、但换机器就丢）—— 建议顺手转相对
        'abs_outside': cnt.get('ok_abs', 0),
        'by_verdict': cnt,
        'by_dir': by_dir,
    }
    _miss_cache.update(at=now, data=data)
    return data


@router.get('/api/photos/missing')
def api_photos_missing(refresh: int = 0):
    """缺失照片诊断（只读）。refresh=1 强制重算。"""
    c = con()
    try:
        return _missing_snapshot(c, force=bool(refresh))
    finally:
        c.close()


@router.post('/api/photos/repair-missing')
def api_photos_repair(payload: dict):
    """缺失照片自救。body:

      {action: 'scan'|'fix'|'copy'|'mark_skip'|'retry',
       search: ['E:/预检图片', ...],     # scan/copy 用
       batch: '批次 id（可选）'}

    · scan  只统计「源目录里能按文件名找回多少张」，不写盘不改库
    · fix   把能定位的绝对路径回写成相对（不需要照片）
    · copy  按文件名 + md5 校验，把照片补进 data 根（唯一写盘动作）
    · mark_skip  文件确实找不到的 failed → skipped（别一直报失败）
    · retry  已能解析的 failed → pending（等界面重新治理）

    ⚠️ copy 的三条硬规则见 repair_photos.do_copy：同名且 md5 一致才补、
    落回原目录结构、目标已存在且大小不同一律跳过不覆盖。
    """
    from types import SimpleNamespace
    from tools.productlib import repair_photos as rp

    action = (payload.get('action') or '').strip().lower()
    if action not in ('scan', 'fix', 'copy', 'mark_skip', 'retry'):
        raise HTTPException(400, 'action 只能是 scan / fix / copy / mark_skip / retry')
    search = [os.path.abspath(d) for d in (payload.get('search') or []) if d]
    if action in ('scan', 'copy'):
        if not search:
            raise HTTPException(400, '请先选一个源目录（照片现在放在哪）')
        bad = [d for d in search if not os.path.isdir(d)]
        if bad:
            raise HTTPException(400, '目录不存在：%s' % '、'.join(bad))

    args = SimpleNamespace(search=search, batch=(payload.get('batch') or None),
                           fix=True, mark_skip=True, retry_failed=True)

    c = con()
    try:
        root = store._data_root(c)
        rows = rp.load_rows(c)
        cls = rp.classify(rows, root, [])

        if action == 'scan':
            idx = rp.build_search_index(search)
            bad = [(r, v, n) for (r, v, _a, n) in cls
                   if v in ('missing', 'external', 'empty')]
            hit = [r for r, _v, _n in bad if r.file and r.file.lower() in idx]
            return {
                'action': 'scan', 'ok': True,
                'missing': len(bad), 'name_hit': len(hit),
                'indexed_names': len(idx),
                'note': '只按文件名统计，未校验 md5、未动文件；补拷时会逐一核对',
            }

        if action == 'fix':
            n = rp.do_fix(c, rows, cls, root, args)
            _miss_cache['data'] = None
            return {'action': 'fix', 'ok': True, 'repaired': n,
                    'note': '已回写相对路径（不需要照片）；刷新页面即可看到'}

        if action == 'copy':
            st, detail = rp.do_copy(c, rows, cls, root, args)
            _miss_cache['data'] = None
            return {
                'action': 'copy', 'ok': True,
                'copied': st.get('copied', 0), 'already': st.get('already', 0),
                'not_found': st.get('not_found', 0),
                'ambiguous': st.get('ambiguous', 0),
                'conflict': st.get('conflict', 0), 'failed': st.get('failed', 0),
                'detail': detail[:30],
                'note': 'md5 一致的才补；同名但内容不同的一律跳过（detail 里有原因）',
            }

        if action == 'mark_skip':
            n = rp.do_mark_skip(c, rows, cls, args)
            _miss_cache['data'] = None
            return {'action': 'mark_skip', 'ok': True, 'updated': n,
                    'note': '只动「文件确实不存在」的失败照片，已治理好的不动'}

        n = rp.do_retry(c, cls, args)
        _miss_cache['data'] = None
        return {'action': 'retry', 'ok': True, 'updated': n,
                'note': '已放回待治理队列，到批次页点「治理」重跑识别'}
    finally:
        c.close()


# 🔴 这条**必须**排在上面那三个字面量路由之后 —— FastAPI 按注册顺序匹配，
#    '/api/photos/{pid}' 会把 'supervision-tags' 当成 pid 吞掉
#    （表现为：端点写对了、路由检查也绿，但 GET 返回的是照片详情的形状）。
#    checks/routes.py 只校验「有没有这个端点」，抓不到这种顺序错位。
# ═══════════════════════════════════════════════════════════════════
# 永久删除的后台任务版（2026-10-24）。文件删除被杀软实时扫描拖到
# ~0.4s/个（167 张 / 321 文件 = 178s），同步请求会让界面卡到超时 ——
# 与报告生成同一套「启动 + 轮询」模式。同一时刻只允许一个删除任务。
# ═══════════════════════════════════════════════════════════════════
_PURGE_LOCK = threading.Lock()
_PURGE_TASK = {'running': False, 'phase': '', 'done': 0, 'total': 0,
               'result': None, 'error': '', 'started': 0.0}


def start_purge_task(phase, work):
    """在全局删除任务槽里跑 work(con, progress)（与 purge-async 共用一把锁）。

    为什么共用：删除文件被杀软实时扫描拖到 ~0.4s/个，两个删除任务同时跑
    只会互相拖慢，且状态只有一个 /api/photos/purge-status。柜删除（带照片）
    走这里启动后台任务；空柜 / 只有清单的柜走同步分支，不用排队。
    """
    with _PURGE_LOCK:
        if _PURGE_TASK['running']:
            return {'started': False,
                    'reason': '还有一批照片正在删除（%d/%d），等它完成再操作'
                              % (_PURGE_TASK.get('done') or 0,
                                 _PURGE_TASK.get('total') or 0)}
        _PURGE_TASK.update(running=True, phase=phase, done=0, total=0,
                           result=None, error='', started=time.time())

    def work_thread():
        c = con()
        try:
            def prog(done, total):
                _PURGE_TASK['done'] = done
                _PURGE_TASK['total'] = total
            _PURGE_TASK['result'] = work(c, prog)
        except Exception as e:  # noqa: BLE001 —— 校验错误也走 error 字段
            _PURGE_TASK['error'] = str(e)[:300]
        finally:
            _PURGE_TASK['running'] = False
            c.close()

    threading.Thread(target=work_thread, daemon=True).start()
    return {'started': True}


@router.post('/api/photos/purge-async')
def api_purge_async(payload: dict):
    """启动后台永久删除任务。

    body: {photo_ids: [...]} —— 无效照片闸门
       或 {batch_id: '...'}   —— 按照片批次删除（柜详情用）
    返回 {started: true} 后轮询 GET /api/photos/purge-status。
    """
    with _PURGE_LOCK:
        if _PURGE_TASK['running']:
            return {'started': False,
                    'reason': '还有一批照片正在删除（%d/%d），等它完成再操作'
                              % (_PURGE_TASK.get('done') or 0, _PURGE_TASK.get('total') or 0)}
        _PURGE_TASK.update(running=True, phase='准备…', done=0, total=0,
                           result=None, error='', started=time.time())

    def work():
        c = con()
        try:
            batch_id = None
            if payload.get('batch_id'):
                rows, b = store.purge_rows_for_batch(c, payload['batch_id'])
                batch_id = payload['batch_id']
                _PURGE_TASK['phase'] = '删除批次「%s」' % (b.get('name') or '')
            else:
                rows = store.purge_rows_for_invalid(c, payload.get('photo_ids'))
                _PURGE_TASK['phase'] = '删除无效照片'
            _PURGE_TASK['total'] = len(rows)

            def prog(done, total):
                _PURGE_TASK['done'] = done
                _PURGE_TASK['total'] = total

            r = store._purge_rows(c, rows, progress=prog) if rows else \
                {'deleted': 0, 'files_removed': 0, 'freed_mb': 0}
            if batch_id:
                # 🔴 批次行必须在照片删完后一起删，否则抽屉里留一个空批次
                #    （实测踩过：照片删光、批次还在）
                c.execute('DELETE FROM batches WHERE id=?', (batch_id,))
                c.commit()
            _PURGE_TASK['result'] = r
        except Exception as e:  # noqa: BLE001 —— 闸门/校验错误也走 error 字段
            _PURGE_TASK['error'] = str(e)[:300]
        finally:
            _PURGE_TASK['running'] = False
            c.close()

    threading.Thread(target=work, daemon=True).start()
    return {'started': True}


@router.get('/api/photos/purge-status')
def api_purge_status():
    """后台删除任务进度。running=false 且 error 非空 = 失败；result = 汇总。"""
    t = dict(_PURGE_TASK)
    t['elapsed'] = round(time.time() - (t.get('started') or time.time()), 1)
    return t


@router.get('/api/photos/{pid}')
def api_photo(pid: str):
    c = con()
    try:
        r = c.execute('SELECT * FROM photos WHERE id=?', (pid,)).fetchone()
        if not r:
            raise HTTPException(404, '照片不存在')
        out = _photo_out(c, r)
        out['tokens'] = [dict(t) for t in c.execute(
            'SELECT raw_text,confidence FROM ocr_tokens WHERE photo_id=?'
            ' ORDER BY confidence DESC LIMIT 60', (pid,))]
        out['links'] = [dict(l) for l in c.execute(
            'SELECT l.*, p.name FROM links l LEFT JOIN products p ON p.code_norm=l.code_norm'
            ' WHERE l.photo_id=?', (pid,))]
        # 同组其他照片：同一批次(batch_id)内 group_idx 相同 = 同一次连拍
        # ⚠️ 必须同时限定 batch_id：group_idx 是每次导入从 0 开始的局部索引，
        #    不限定批次会导致不同日期/批次的照片被误判为同组。
        gid = r['group_idx']
        bid = r['batch_id']
        if gid is not None and str(gid) != '' and bid:
            gr = c.execute(
                'SELECT * FROM photos WHERE batch_id=? AND group_idx=? AND id!=? AND is_dup=0'
                ' ORDER BY taken_at', (bid, gid, pid)).fetchall()
            out['group_photos'] = [_photo_out(c, x) for x in gr]
        else:
            out['group_photos'] = []
        return out
    finally:
        c.close()


@router.get('/api/photos/{pid}/panoramas')
def api_photo_panoramas(pid: str):
    """「同组连拍 + 可能的全景图」**合并候选**（2026-10-18 老板要求）。

    老板原话：「同组连拍照片可以合并至上方的『可能的全景图』，保留一个就可以，
    规则进行融合。」—— 两块本来回答同一个问题（这几张是不是同一件货），
    分两块等于让老板对同一件事判断两次。

    合并口径（一块列表，按来源打标签，**同组排前**）：
      · group —— 同 batch_id + 同 group_idx 的同一次连拍（强语义，导入时聚类得出）
      · pano  —— product_panorama_candidates：已关联标签近景的**顺序邻居**
                 （微信图无 EXIF，只能靠 import_seq 邻近，故叫「可能」）
    去重按 photo_id；group 来源优先保留（它更确定），pano 补进来的带 gap_txt/used_by。
    **绝不自动关联**，一律人工确认。

    另附 `siblings`：**同产品编码的其他照片**，作为辅助判断参考 —— 老板看到
    同编码的其它图，才能判断"这件货长什么样"。
    """
    c = con()
    try:
        row = c.execute(
            'SELECT id, batch_id, group_idx FROM photos WHERE id=?', (pid,)).fetchone()
        if not row:
            return {'items': [], 'siblings': []}
        codes = [r['code_norm'] for r in c.execute(
            'SELECT code_norm FROM links WHERE photo_id=?', (pid,))]
        rej = store.rejected_pairs(c)
        items, seen = [], set()

        def _add(it, source):
            p = it.get('photo_id')
            if not p or p == pid or p in seen:
                return
            it = dict(it)
            it['source'] = source
            seen.add(p)
            items.append(it)

        # ① 同组连拍：同批次同 group_idx = 同一次连拍（强语义，先入池）
        gid, bid = row['group_idx'], row['batch_id']
        if gid is not None and str(gid) != '' and bid:
            gr = c.execute(
                'SELECT p.* FROM photos p WHERE p.batch_id=? AND p.group_idx=? '
                'AND p.id!=? AND IFNULL(p.is_dup,0)=0 AND IFNULL(p.is_invalid,0)=0 '
                'ORDER BY p.taken_at, p.import_seq', (bid, gid, pid)).fetchall()
            for i, x in enumerate(gr):
                _why = store.burst_reason(row, x, store.burst_gap_sec(row, x))
                _add({'photo_id': x['id'], 'file': x['file'],
                      'path': x['path'],
                      'taken_at': x['taken_at'], 'photo_kind': x['photo_kind'],
                      # carton_no 必须带上：前端/测试要靠它确认「推荐的还是这个箱」
                      # —— 同组条目原先没有这个字段，一校验就被当成跨箱。
                      'carton_no': x['carton_no'],
                      'reason': _why or '同一次连拍',
                      'thumb': '/thumb/%s' % x['id'], 'full': '/img/%s' % x['id'],
                      'same_group': True, 'group_idx': gid,
                      'used_by': c.execute(
                          'SELECT COUNT(DISTINCT code_norm) FROM links '
                          'WHERE photo_id=?', (x['id'],)).fetchone()[0],
                      'seq': i}, 'group')

        # ② 可能的全景图：同文件夹 + 同一时间段内的邻居（多个编码合并去重）
        #
        # ⏱ 口径全部委托给 store.within_burst（**唯一真源**），这里不再自己
        #    算时间窗 —— 2026-10-19 事故：这里原来写
        #    `win = 300 if time_src=='exif' else 1800`，把 App 采集命名
        #    （`20260927_151257_00896.jpg`，时间戳就是快门时刻）当成"微信那种
        #    不可信时间"放宽到 30 分钟。实测候选里 61% 相隔 5 分钟以上、
        #    36% 推荐到了别的箱号 —— 老板反馈「推荐不是很准」就是这么来的。
        #
        #    现在两道闸：① 同一个文件夹（箱号目录）② 时间窗按文件名形态分档。
        #    store 侧已按「已关联的那张照」筛过一次，这里再按**当前这张**筛一次
        #    （同一编码可能在两个箱里都有，两个方向都要卡）。
        base_row = c.execute('SELECT * FROM photos WHERE id=?', (pid,)).fetchone()
        for cn in codes:
            # anchor=当前这张：store 内部**先按它筛再截断**，否则 k 条名额会被
            # 别的箱号的候选占满（同一编码常常在多个箱里都有已关联照）。
            for s in store.product_panorama_candidates(c, cn, k=4,
                                                       anchor=base_row):
                if (cn, s['photo_id']) in rej:
                    continue
                s = dict(s)
                s['code'] = cn            # 前端「确认为同一产品」直接用
                _add(s, 'pano')

        # 同组在前；组内按拍摄序，邻域按原打分。⚠️ 微信来源一组实测平均 22.9 张
        # —— 整组甩出来不是建议是负担（与 pano 引擎同一条教训），同组最多 8 张。
        GROUP_MAX = 8
        g_n = 0
        items.sort(key=lambda x: (0 if x['source'] == 'group' else 1,
                                  x.get('seq') if x['source'] == 'group' else 0,
                                  -int(x.get('score') or 0), str(x.get('taken_at') or '')))
        kept = []
        for it in items:
            if it['source'] == 'group':
                if g_n >= GROUP_MAX:
                    continue
                g_n += 1
            kept.append(it)
        for it in kept:
            it.pop('seq', None)

        # ③ 同产品编码的其他照片（辅助判断参考）
        siblings = []
        if codes:
            qs = ','.join('?' * len(codes))
            rows = c.execute(
                'SELECT DISTINCT p.id, p.file, p.taken_at, p.photo_kind, p.time_src '
                'FROM links l JOIN photos p ON p.id=l.photo_id '
                'WHERE l.code_norm IN (%s) AND p.id!=? AND IFNULL(p.is_dup,0)=0 '
                'AND IFNULL(p.is_invalid,0)=0 '
                'ORDER BY p.taken_at LIMIT 36' % qs,
                tuple(codes) + (pid,)).fetchall()
            siblings = [{'photo_id': x['id'], 'file': x['file'],
                         'taken_at': x['taken_at'], 'photo_kind': x['photo_kind'],
                         'time_src': x['time_src'],
                         'thumb': '/thumb/%s' % x['id'],
                         'full': '/img/%s' % x['id']} for x in rows]
        return {'items': kept, 'siblings': siblings}
    finally:
        c.close()


@router.post('/api/batches/{bid}/usage')
def api_set_batch_usage(bid: str, payload: dict):
    """批量设置一个照片批次下所有照片的用途分类。"""
    c = con()
    try:
        n = store.set_batch_usage(c, bid, payload.get('usage', ''), by=payload.get('by', 'user'))
        return {'ok': True, 'updated': n, 'usage': payload.get('usage', '') or None}
    finally:
        c.close()

# 缩略图可被浏览器长期缓存：30 天（理由与失效场景见 thumb() 的注释）
_THUMB_HEADERS = {'Cache-Control': 'public, max-age=2592000'}
# 预览图同理：key 是 (photo id, 长边)，内容由原图唯一确定
_VIEW_HEADERS = {'Cache-Control': 'public, max-age=2592000'}


def _placeholder_svg(text='源文件缺失'):
    """源文件不在磁盘时的占位图（移动硬盘没挂载/路径迁移的现场常态）。

    返回 500/404 的话页面上全是裂图图标，用户不知道发生了什么；
    一张写着原因的灰底 SVG 至少把「文件不在了」说出口。
    """
    svg = ('<svg xmlns="http://www.w3.org/2000/svg" width="360" height="270">'
           '<rect width="100%" height="100%" fill="#e8e6e1"/>'
           '<text x="50%" y="46%" text-anchor="middle" font-size="16" '
           'fill="#8a877f" font-family="sans-serif">' + text + '</text>'
           '<text x="50%" y="58%" text-anchor="middle" font-size="11" '
           'fill="#b0ada5" font-family="sans-serif">'
           '请检查照片源盘是否已挂载</text></svg>')
    return Response(content=svg, media_type='image/svg+xml',
                    headers={'Cache-Control': 'no-store'})


@router.get('/thumb/{pid}')
def thumb(pid: str):
    """缩略图 —— 首次生成后落盘缓存。原图 3072x4096，不缓存必卡。

    2026-10-09 性能两处：
      1. `Image.draft()` 让解码器直接按目标尺寸缩放（实测 54~72ms → 39~55ms，
         1.3~1.4x）。注意这不是数量级提升——真正的救星本来就是落盘缓存。
      2. 给响应加 Cache-Control。此前这里什么都不设（`server.py` 的 no-store
         中间件只管 `/static/`），于是**每翻回一页都要重拉 60 张图**。
         key 是 photo id、内容由原图唯一确定，长期可缓存。
         ⚠️ 失效场景：原图被替换成另一张且照片 id 不变（本系统中不会发生，
         照片是取证原件、导入后 id 即固定）。真要强制刷新，删掉 thumbs/ 即可。
    2026-10-15：源文件不在磁盘 → 返回占位 SVG（不再 404/500 裂图满屏）。
    """
    tp = os.path.join(THUMB_DIR, '%s.jpg' % pid)
    if os.path.exists(tp):
        return FileResponse(tp, media_type='image/jpeg', headers=_THUMB_HEADERS)
    c = con()
    try:
        r = c.execute('SELECT path FROM photos WHERE id=?', (pid,)).fetchone()
        full = store.resolve_photo_path(c, pid, r['path']) if r else None
    finally:
        c.close()
    if not r or not full or not os.path.exists(full):
        return _placeholder_svg()
    try:
        from PIL import Image
        im = Image.open(full)
        # draft：让 JPEG 解码器按 1/2^k 直接降采样到够用的量级，再精确缩放到目标。
        # 不加它时，这里会先把 12MP 的原图**完整解码**再缩小 —— 那部分开销全浪费了。
        im.draft('RGB', (360, 360))
        im.thumbnail((360, 360))
        if im.mode != 'RGB':
            im = im.convert('RGB')
        im.save(tp, 'JPEG', quality=72)
    except Exception as e:  # noqa: BLE001
        raise HTTPException(500, '缩略图生成失败：%s' % e)
    return FileResponse(tp, media_type='image/jpeg', headers=_THUMB_HEADERS)


@router.get('/img/{pid}')
def img(pid: str, w: int = 0):
    """原图。带 ?w=<长边> 时返回**预览图**（缩放版，落盘缓存，快一个数量级）。

    🔴 为什么必须有 ?w：抽屉/详情页左右切换时原本直接取原图，真实库单张
    3.8~21MB，冷加载实测 4.47s（同一张的 /thumb 只要 0.02s）——
    「点下一张卡一下」就是这么来的。预览图长边 1600、约 200~400KB。
    看细节（点击放大）仍走不带 w 的原图，两者分工不同，不能合并。
    """
    c = con()
    try:
        r = c.execute('SELECT path FROM photos WHERE id=?', (pid,)).fetchone()
        full = store.resolve_photo_path(c, pid, r['path']) if r else None
    finally:
        c.close()
    if not r or not full or not os.path.exists(full):
        raise HTTPException(404, '文件不在磁盘上')
    if w and w > 0:
        return _scaled(full, pid, min(int(w), 4000))
    # 原图同样可长期缓存：照片是取证原件、导入后 id 即固定、内容不会变
    return FileResponse(full, media_type='image/jpeg',
                        headers={'Cache-Control': 'public, max-age=2592000'})


def _scaled(src_path, pid, long_edge):
    """生成（或复用）一张长边受限的预览图。与 thumb() 同思路：落盘缓存是主力。

    2026-10-17：去掉 optimize=True —— 实测编码 256ms→63ms（省 20%），
    体积只差 1%（442→447KB）。预览图是「快速看」用的，不为 1% 多耗 4 倍编码。
    """
    vdir = VIEW_DIR
    os.makedirs(vdir, exist_ok=True)
    vp = os.path.join(vdir, '%s_%d.jpg' % (pid, long_edge))
    if os.path.exists(vp):
        return FileResponse(vp, media_type='image/jpeg', headers=_VIEW_HEADERS)
    try:
        from PIL import Image
        im = Image.open(src_path)
        im.draft('RGB', (long_edge, long_edge))
        im.thumbnail((long_edge, long_edge))
        if im.mode != 'RGB':
            im = im.convert('RGB')
        im.save(vp, 'JPEG', quality=82)
    except Exception as e:  # noqa: BLE001
        raise HTTPException(500, '预览图生成失败：%s' % e)
    return FileResponse(vp, media_type='image/jpeg', headers=_VIEW_HEADERS)

# ═══════════════════════════════════════════════════════════════════
# 目录浏览（供前端"选择目录"弹窗使用）
# ═══════════════════════════════════════════════════════════════════

@router.get('/api/browse')
def api_browse(path: str = ''):
    """浏览本地目录，返回子目录列表。path 为空时返回盘符列表（Windows）。"""
    if not path or path == '/':
        # Windows：列出可用盘符
        items = []
        for letter in 'ABCDEFGHIJKLMNOPQRSTUVWXYZ':
            d = letter + ':\\'
            try:
                if os.path.isdir(d):
                    items.append({'name': d, 'path': d, 'is_dir': True})
            except Exception:
                pass
        return {'current': '', 'parent': None, 'items': items}
    path = os.path.abspath(path)
    if not os.path.isdir(path):
        raise HTTPException(404, '目录不存在：' + path)
    items = []
    try:
        for name in sorted(os.listdir(path)):
            full = os.path.join(path, name)
            try:
                if os.path.isdir(full) and not name.startswith('.') and not name.startswith('$'):
                    items.append({'name': name, 'path': full, 'is_dir': True})
            except Exception:
                pass
    except PermissionError:
        pass
    parent = os.path.dirname(path)
    if parent == path:
        parent = None  # 已到盘符根目录
    return {'current': path, 'parent': parent, 'items': items}


# ═══════════════════════════════════════════════════════════════════
# 压缩包导入（2026-10-24 老板需求 12）
# 两种包都吃：App 交付的标准包（内部是 预检/{箱号}/ + 监装/ 结构）与
# 普通的图片压缩包（解出来就是一堆图 / 按箱号分的子目录）。
# 判别用 store.scan_standard_folder —— 格式规则只有一个真源，不另写一套。
# ═══════════════════════════════════════════════════════════════════

def _rmtree_quiet(path):
    """删临时目录，**永不抛异常**，返回是否真的删掉了。

    🔴 2026-10-28 事故：老板导一个 218 张的压缩包，导入本身成功了（照片全部
    复制进 origin/、212 条记录都在），收尾这句 `shutil.rmtree(..., ignore_errors=True)`
    却把**整个服务进程**弄崩了 —— 请求没响应、页面失联。
    原因：`ignore_errors=True` 只压 OSError，压不住别的。运行环境给
    shutil.rmtree 套了「一次删太多文件要二次确认」的安全垫，超阈值直接
    `raise SystemExit(1)`；SystemExit 不是 Exception，一路穿到 uvicorn 把
    进程带走。
    结论：清理只是收尾动作，绝不能比正事更致命 —— 这里显式接 BaseException。
    """
    try:
        shutil.rmtree(path, ignore_errors=True)
        return not os.path.exists(path)
    except BaseException:  # noqa: BLE001  （含 SystemExit / KeyboardInterrupt）
        return False


def _zip_name(info):
    """zip 里的文件名统一成中文可读。

    Windows 资源管理器压缩的 zip，中文文件名是 **GBK** 且不打 UTF-8 标志位；
    zipfile 会按 cp437 解出一串乱码 —— 照片记录里的来源文件名就全废了。
    有 UTF-8 标志位（flag 0x800）的按原样，否则按 cp437→GBK 还原。
    """
    if info.flag_bits & 0x800:
        return info.filename
    try:
        return info.filename.encode('cp437').decode('gbk')
    except Exception:  # noqa: BLE001
        return info.filename


def _safe_stem(name):
    """压缩包名 → 可用作目录名的「来源目录」名。

    去掉 Windows 非法字符与控制字符，压掉多余空白，长度收到 40 ——
    这个名字会出现在批次名与 origin/ 目录里，太长或带怪符号都会难看/出事。
    """
    s = re.sub(r'[\\/:*?"<>|\r\n\t]+', '_', str(name or '')).strip(' ._')
    s = re.sub(r'\s+', ' ', s)
    if len(s) <= 40:
        return s
    import hashlib
    return s[:29] + '_' + hashlib.sha256(s.encode()).hexdigest()[:10]


def _delivery_meta(dest, count):
    path = os.path.join(dest, 'manifest.json')
    if not os.path.isfile(path):
        return None, ''
    try:
        with open(path, encoding='utf-8-sig') as data:
            obj = json.load(data)
        missing = int(obj.get('summary', {}).get('missingPhotoCount', 0))
        note = ('采集端有 %d 张源照片未打包。' % missing) if missing else ''
        v = obj.get('volume')
        if not v:
            return None, note
        key = obj['collaboration']['packageId']
        part, total = int(v['index']), int(v['total'])
        if not isinstance(key, str) or not key or len(key) > 256 or not 1 <= part <= total <= 10000:
            raise ValueError()
        if int(v['photoCount']) != count:
            raise HTTPException(400, '本卷照片数与交付清单不符，请重新导出本卷')
        return (key, part, total, missing), note
    except (OSError, AttributeError, KeyError, ValueError, TypeError):
        return None, '交付清单无法校验，请核对原包。'


@router.post('/api/photos/import-zip')
@retry_write
def api_import_zip(file: UploadFile = File(...), container_id: str = Form(''),
                   name: str = Form('')):
    """导入一个 zip 压缩包（App 标准包或普通图片包）。

    解压到 data/uploads/zips/<压缩包名>/ 再走既有导入链路（探测到标准结构走
    import_standard_folder，否则 add_photos）。

    🔴 2026-10-27 老板实测「用压缩包导进来的图片都打不开」——根因是解压目录
    在库内（data/uploads/zips/…），import_standard_folder 的「源在库外才复制」
    判断因此不复制，path 记成了这个**临时目录**；而这里又把它 rmtree 了
    （以为已经复制进库）。现在：标准包一律 force_copy=True，复制失败时
    绝不删解压目录（宁可留一份，也不能留一堆打不开的照片记录）。

    普通包仍然原地引用解压目录（里面就是照片本身，复制一遍纯属浪费空间），
    所以那个目录**要一直留着** —— 删库/删批次时由存储清理统一收拾。
    """
    cid = (container_id or '').strip()
    if not cid:
        raise HTTPException(400, '请先选择柜（先到「柜」页新建或选一个柜）')
    fn = os.path.basename(file.filename or '')
    if not fn.lower().endswith('.zip'):
        raise HTTPException(400, '只支持 .zip 压缩包（其它格式先转成 zip）')
    bid = uuid.uuid4().hex[:8]
    zroot = os.path.join(UPLOAD_DIR, 'zips')
    os.makedirs(zroot, exist_ok=True)
    zip_path = os.path.join(zroot, bid + '.zip')
    with open(zip_path, 'wb') as o:
        shutil.copyfileobj(file.file, o)

    # 解压目录名 = 压缩包名（去扩展名、去非法字符）+ 短 id。
    # 为什么要带原名：解压目录名会变成「来源目录」，进而成为批次名
    # （标准采集-<来源目录>）和 origin/ 下的文件夹名 —— 用 uuid 的话
    # 批次名就是「标准采集-aff5bae3」，老板根本认不出这是什么。
    # 解压目录名 = 压缩包名（**不带 uuid**）。这个目录名会一路变成
    # 来源目录 → 批次名「标准采集-<来源目录>」→ origin/ 下的文件夹名，
    # 带个 uuid 尾巴老板根本认不出这是什么包（实测截图里全是
    # 「标准采集-aff5bae3」）。同名包连导两次才加序号。
    stem = _safe_stem(os.path.splitext(fn)[0]) or 'zip'
    dest = os.path.join(zroot, stem)
    _k = 2
    while os.path.isdir(dest):
        dest = os.path.join(zroot, '%s_%d' % (stem, _k))
        _k += 1
    os.makedirs(dest, exist_ok=True)
    base = os.path.realpath(dest)
    extracted = 0
    try:
        with zipfile.ZipFile(zip_path) as zf:
            for info in zf.infolist():
                nm = _zip_name(info).replace('\\', '/')
                if not nm or nm.endswith('/') or '/__MACOSX' in nm \
                        or os.path.basename(nm).startswith('.'):
                    continue
                target = os.path.realpath(os.path.join(dest, nm))
                if not (target == base or target.startswith(base + os.sep)):
                    raise HTTPException(400, '压缩包里有不安全的路径：%s' % nm)
                os.makedirs(os.path.dirname(target), exist_ok=True)
                if os.path.exists(target):
                    raise HTTPException(400, '压缩包内路径重复，请核对原包')
                with zf.open(info) as f, open(target, 'xb') as o:
                    shutil.copyfileobj(f, o)
                extracted += 1
        if not extracted:
            raise HTTPException(400, '压缩包里没有文件')
        c = con()
        try:
            try:
                probe = store.scan_standard_folder(dest)
            except Exception:  # noqa: BLE001
                probe = []
            meta, note = _delivery_meta(dest, len(probe))
            if probe:
                # ⚠️ import_standard_folder 没有 batch_name 参数（批次名固定
                #    「标准采集-<顶层目录>」），多传会 TypeError → 500（实测踩过）。
                r = store.import_standard_folder(
                    c, dest, container_id=cid, copy_into_library=True,
                    force_copy=True)
                r['mode'] = 'standard'
                if r.get('copy_failed'):
                    # 有照片没复制进 origin/（磁盘满/权限/杀软占用）→ **不能删**
                    # 解压目录：那些记录的 path 还指着它，删了就是打不开的图。
                    r['kept_temp'] = True
                    r['warn'] = ('有 %d 张照片没能复制进库，已保留解压目录以免照片失效；'
                                 '请检查磁盘空间/权限后重新导入'
                                 % r['copy_failed'])
                else:
                    _rmtree_quiet(dest)   # 已复制进库，不留第二份
            else:
                # 普通包：批次名用压缩包文件名，别用解压目录的 uuid。
                # 同样要 force_copy 进 origin/ —— 解压目录导完就删，
                # 不复制的话记录里全是「打过就消失」的路径（2026-10-27 事故）。
                r = store.add_photos(
                    c, dest, batch_name=name or (stem + '（压缩包）'),
                    container_id=cid, force_copy=True, src_label=stem)
                r['mode'] = 'plain'
                if r.get('added'):
                    _rmtree_quiet(dest)
                elif not r.get('skipped'):
                    # 包里一个图片都没有（.txt/.pdf/空目录…）：add_photos 会回
                    # all_duplicate=True，前端就会说「包内 0 张照片均已存在」——
                    # 明明是「没找到照片」，却说得像「都导过了」，必须纠回来。
                    _rmtree_quiet(dest)
                    raise HTTPException(
                        400, '压缩包里没找到图片（支持 jpg/jpeg/png/webp/bmp）；'
                             '如果照片在压缩包里又套了一层 .zip，请先解出来再导')
            if meta:
                key, part, total, missing = meta
                for item in r.get('containers', []):
                    if item.get('batch_id'):
                        c.execute('INSERT INTO delivery_volumes VALUES (?,?,?,?,?)',
                                  (item['batch_id'], *meta))
                c.commit()
                received = {row[0] for row in c.execute(
                    'SELECT part FROM delivery_volumes d JOIN batches b ON b.id=d.batch_id '
                    'WHERE package=? AND total=? AND b.container_id=?', (key, total, cid))}
                if len(received) < total:
                    note += '该柜已登记 %d/%d 卷，请核对其余分卷。' % (len(received), total)
            if note:
                r['warn'] = (r.get('warn') or '') + note
            r['zip_files'] = extracted
            return r
        except store.ContainerError as e:
            raise HTTPException(400, str(e))
        finally:
            c.close()
    finally:
        try:
            os.remove(zip_path)
        except OSError:
            pass


@router.post('/api/photos/purge')
@retry_write
def api_photos_purge(payload: dict):
    """永久删除无效照片：记录 + 原始文件 + 引用，不可恢复（2026-10-24 需求 13）。

    body: {photo_ids: [...]}
    🔴 只接受 is_invalid=1 的照片，闸门在 store.purge_photos 里，前端拦不全。
    """
    ids = payload.get('photo_ids') or []
    if not isinstance(ids, list) or not ids:
        raise HTTPException(400, '没有要删除的照片')
    c = con()
    try:
        try:
            return store.purge_photos(c, ids)
        except store.ContainerError as e:
            raise HTTPException(400, str(e))
    finally:
        c.close()


@router.delete('/api/photos/batches/{bid}')
@retry_write
def api_photo_batch_delete(bid: str):
    """按批次永久删除：批次行 + 批内全部照片（记录+原始文件+引用）。

    2026-10-24 老板需求（柜详情批次列表）。清单批次另有
    DELETE /api/checklists/{bid}（只删清单与核对结论）。
    """
    c = con()
    try:
        try:
            return store.delete_photo_batch(c, bid)
        except store.ContainerError as e:
            raise HTTPException(400, str(e))
    finally:
        c.close()
