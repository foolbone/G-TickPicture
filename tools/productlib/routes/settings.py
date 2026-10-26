# -*- coding: utf-8 -*-
"""多模态（vision）配置与连通性测试

由 server.py 按业务域切出，逻辑未改。
"""
import json
import os
import shutil
import time
import uuid
from datetime import datetime

from fastapi import APIRouter, File, Form, HTTPException, UploadFile
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse

# deps 放最前：它负责 sys.path 引导
from tools.productlib.deps import (  # noqa: F401
    DATA_DIR, ROOT, THUMB_DIR, UPLOAD_DIR, WEB_DIR,
    _GOVERN, _LOCK, _photo_out, _run_govern, con,
)
from tools.productlib import pipeline, schema, store, vision

router = APIRouter()

# ═══════════════════════════════════════════════════════════════════
# 多模态配置
# ═══════════════════════════════════════════════════════════════════

@router.get('/api/vision/config')
def api_vision_get():
    cfg = vision.load_config()
    return {
        'enabled': vision.enabled(),
        'api_base': cfg.get('api_base') or '',
        'model': cfg.get('model') or '',
        'has_key': bool(cfg.get('api_key')),
    }


@router.post('/api/vision/config')
def api_vision_set(payload: dict):
    vision.save_config(payload.get('api_base', ''), payload.get('api_key', ''),
                       payload.get('model', ''))
    return api_vision_get()


@router.post('/api/vision/test')
def api_vision_test():
    """拿一张照片试调一次 —— 配了 key 之后先跑这个，别直接全量治理。"""
    if not vision.enabled():
        raise HTTPException(400, '未配置 API key')
    # 🔴 2026-10-26 现场（老板截图「换了 key 之后就这样了」）：配好 key 一点
    #    「拿一张照片试调」必炸 `调用失败：No item with that key`。两个叠加的
    #    坑，都只在「有 key」时才走得到（没 key 上面 400 提前返回，所以从
    #    上线起一直没现形）：
    #    ① SELECT 只取了 path，下面却取 `r['id']` —— sqlite3.Row 取不存在的
    #       列名抛的就是 `IndexError: No item with that key`（这句不是网关
    #       报的，也不是我们的文案，容易误判成「key 无效」去反复换 key）；
    #    ② 连接在 finally 里已经 close 了，`resolve_photo_path` 还要拿它
    #       PRAGMA database_list / 惰性回写 —— 只修 ① 会接着报
    #       「Cannot operate on a closed database」。
    #    连接的生命周期改成覆盖「取照片 + 解析路径」，网络调用放在关掉之后。
    c = con()
    try:
        # 挑一张**源文件真的在**的照片来试。原来只取第一行：
        #   · 源文件不在（换机/U盘拔掉后很常见）→ 明明库里有几百张能用的，
        #     却拿一张坏的一直报错（2026-10-26 现场：第一张 0.jpg 就缺失，
        #     老板点试调看到的仍是报错，还是测不了 key）；
        #   · 只认已治理/待治理 → 刚导入还没跑治理时没有可试的照片。
        # 现在：优先已治理/待治理，其次任意一张；都在库里按时间倒序扫，
        # 命中第一张有源文件的。库里照片多也只是一次 exists，很便宜。
        rows = c.execute(
            'SELECT id, path FROM photos'
            ' WHERE is_dup=0 AND path IS NOT NULL'
            " ORDER BY CASE WHEN IFNULL(govern_state,'') IN ('done','pending')"
            '               THEN 0 ELSE 1 END,'
            '          IFNULL(taken_at, created_at) DESC LIMIT 300').fetchall()
        picked = None
        for r in rows:
            full = store.resolve_photo_path(c, r['id'], r['path'])
            if full and os.path.isfile(full):
                picked = (r, full)
                break
        if not picked:
            if not rows:
                raise HTTPException(400, '库里没有可测试的照片')
            raise HTTPException(
                400, '库里 %d 张照片的源文件都不在 —— 先去「照片库」跑一次'
                     '体检/补拷，再回来试调' % len(rows))
        r, _full = picked
        _name = os.path.basename(r['path'])
    finally:
        c.close()
    try:
        # 🔴 必须用 vision.probe，不能用 classify/describe：那两个为保治理
        #    管道不中断会把异常吞成 None，试调就会「key 填错也报调用成功」
        #    （2026-10-26 打包实测复现）；
        #    probe 直接走底层 _call，失败把真实原因抛出来。
        #    只调一次（不走分类/描述）—— 试调要的是「通不通 + 它答没答话」，
        #    多打一次接口只是多花钱多等一轮。
        raw, secs = vision.probe(_full)
        return {'ok': True, 'seconds': secs, 'reply': (raw or '')[:200],
                'file': _name}
    except Exception as e:  # noqa: BLE001
        raise HTTPException(500, '调用失败：%s' % e)


# ═══════════════════════════════════════════════════════════════════
# 供应商（2026-10-24 老板需求 1）
# 建柜时选一个，报告封面那块信息用它印。刻意做成最简 CRUD：
# 只有报告里会印的字段，不做联系人/报价/账期这些 CRM 概念。
# ═══════════════════════════════════════════════════════════════════

@router.get('/api/suppliers')
def api_suppliers(q: str = ''):
    c = con()
    try:
        items = store.list_suppliers(c, q)
        return {'items': items, 'total': len(items)}
    finally:
        c.close()


@router.post('/api/suppliers')
def api_supplier_create(payload: dict):
    c = con()
    try:
        try:
            pl = dict(payload or {})
            name = (pl.pop('name', '') or '')
            return store.create_supplier(c, name, **pl)
        except store.ContainerError as e:
            raise HTTPException(400, str(e))
    finally:
        c.close()


@router.put('/api/suppliers/{sid}')
def api_supplier_update(sid: str, payload: dict):
    c = con()
    try:
        try:
            return store.update_supplier(c, sid, **payload)
        except store.ContainerError as e:
            raise HTTPException(400, str(e))
    finally:
        c.close()


@router.delete('/api/suppliers/{sid}')
def api_supplier_delete(sid: str):
    c = con()
    try:
        try:
            store.delete_supplier(c, sid)
            return {'deleted': 1}
        except store.ContainerError as e:
            raise HTTPException(400, str(e))
    finally:
        c.close()
