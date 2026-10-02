# -*- coding: utf-8 -*-
"""标准图：上传/列表/读取/删除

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
# 第 8 条：标准图（人工裁剪/编辑后的标准格式资产）
# ═══════════════════════════════════════════════════════════════════

@router.post('/api/standard-images')
def api_add_standard_image(payload: dict):
    """保存标准图。body: {code, photo_id, kind, image(base64 JPEG), width, height}"""
    import base64 as b64mod
    code = (payload.get('code') or '').strip()
    photo_id = (payload.get('photo_id') or '').strip()
    b64 = payload.get('image') or ''
    if not code or not photo_id or not b64:
        raise HTTPException(400, 'code / photo_id / image 都不能为空')
    try:
        data = b64mod.b64decode(b64)
    except Exception:
        raise HTTPException(400, 'image 不是合法 base64')
    if len(data) < 100:
        raise HTTPException(400, '图片数据异常（%d 字节）' % len(data))
    c = con()
    try:
        p = c.execute('SELECT code_norm FROM products WHERE code_norm=? OR code=?',
                      (code, code)).fetchone()
        if not p:
            raise HTTPException(404, '产品不存在：%s（先入库再挂标准图）' % code)
        if not c.execute('SELECT id FROM photos WHERE id=?', (photo_id,)).fetchone():
            raise HTTPException(404, '源照片不存在')
        return store.add_standard_image(
            c, p['code_norm'], photo_id, payload.get('kind') or 'unknown', data,
            payload.get('width'), payload.get('height'), by=payload.get('by') or 'user')
    finally:
        c.close()


@router.get('/api/standard-images')
def api_list_standard_images(code: str = ''):
    if not code:
        raise HTTPException(400, '缺少 code')
    c = con()
    try:
        p = c.execute('SELECT code_norm FROM products WHERE code_norm=? OR code=?',
                      (code, code)).fetchone()
        if not p:
            raise HTTPException(404, '产品不存在')
        items = [dict(r) for r in store.standard_images(c, p['code_norm'])]
        for it in items:
            it['url'] = '/std-img/%s' % it['id']
        return {'items': items}
    finally:
        c.close()


@router.get('/std-img/{sid}')
def api_std_img(sid: str):
    c = con()
    try:
        r = c.execute('SELECT file FROM standard_images WHERE id=?', (sid,)).fetchone()
    finally:
        c.close()
    if not r or not os.path.exists(r['file']):
        raise HTTPException(404, '标准图不存在')
    return FileResponse(r['file'], media_type='image/jpeg')


@router.delete('/api/standard-images/{sid}')
def api_del_standard_image(sid: str):
    c = con()
    try:
        if not store.delete_standard_image(c, sid):
            raise HTTPException(404, '标准图不存在')
        return {'ok': True}
    finally:
        c.close()
