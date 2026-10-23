# -*- coding: utf-8 -*-
"""概览统计

由 server.py 按业务域切出，逻辑未改。
"""
import json
import os
import shutil
import time
import uuid
from datetime import datetime

from fastapi import APIRouter, File, Form, HTTPException, Response, UploadFile
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse

# deps 放最前：它负责 sys.path 引导
from tools.productlib.deps import (  # noqa: F401
    DATA_DIR, ROOT, THUMB_DIR, UPLOAD_DIR, WEB_DIR,
    _GOVERN, _LOCK, _photo_out, _run_govern, con,
)
from tools.productlib import pipeline, schema, store, vision

router = APIRouter()

# ═══════════════════════════════════════════════════════════════════
# 概览
# ═══════════════════════════════════════════════════════════════════

@router.get('/api/stats')
def api_stats(response: Response):
    """概览统计。**禁缓存**：这是实时计数，界面靠它显示待治理/失败/待关联。

    🔴 2026-10-23 踩到的坑：Edge 对没有 Cache-Control 的 GET JSON 走了启发式
    缓存 —— 治理面板改库后重开抽屉，拿到的还是上一次的 stats（failed 一直 0，
    「重跑失败的」永远置灰、数字不显示），而后端接口单测却是对的。
    现场表现就是「功能做了但看不见」，与 v-if 用数据状态当条件那类坑同源。
    """
    response.headers['Cache-Control'] = 'no-store, max-age=0'
    c = con()
    try:
        d = store.stats(c)
        d['vision_enabled'] = vision.enabled()
        d['vision_model'] = (vision.load_config().get('model') or '') if vision.enabled() else ''
        d['threshold'] = schema.AUTO_LINK_THRESHOLD
        return d
    finally:
        c.close()
