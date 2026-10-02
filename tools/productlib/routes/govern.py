# -*- coding: utf-8 -*-
"""治理：启动与进度

由 server.py 按业务域切出，逻辑未改。
"""
import json
import os
import shutil
import threading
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
# 治理
# ═══════════════════════════════════════════════════════════════════

@router.post('/api/govern')
def api_govern(payload: dict):
    """启动后台治理。轮询 /api/govern/status 看进度。

    body: {limit, use_vision, use_ocr, reset, batch_id, retry_failed}
    [batch_id]：只治理该批次（新批次导入后的常规用法）。
    [reset]=True：把范围内照片重置为待治理再跑（配好多模态后想重新分类时用）。
    [retry_failed]=True：只把范围内失败的照片重置为待治理再跑，不清关联。
    """
    with _LOCK:
        if _GOVERN['running']:
            return {'started': False, 'reason': '已有治理任务在跑'}
        _GOVERN.update(running=True, done=0, total=0, linked=0, file='',
                       result=None, error=None,
                       started=datetime.now().isoformat(timespec='seconds'))
    limit = payload.get('limit') or None
    use_vision = bool(payload.get('use_vision', True))
    use_ocr = bool(payload.get('use_ocr', True))
    reset = bool(payload.get('reset', False))
    retry_failed = bool(payload.get('retry_failed', False))
    batch_id = (payload.get('batch_id') or '').strip() or None
    t = threading.Thread(target=_run_govern,
                         args=(limit, use_vision, use_ocr, reset, batch_id,
                               retry_failed),
                         daemon=True)
    try:
        t.start()
    except Exception as e:
        with _LOCK:
            _GOVERN.update(running=False, error='启动失败：%s' % str(e)[:200])
        raise HTTPException(status_code=500, detail='治理线程启动失败')
    return {'started': True, 'limit': limit, 'use_vision': use_vision,
            'use_ocr': use_ocr, 'reset': reset, 'retry_failed': retry_failed,
            'batch_id': batch_id, 'vision_enabled': vision.enabled()}


@router.get('/api/govern/status')
def api_govern_status():
    with _LOCK:
        return dict(_GOVERN)
