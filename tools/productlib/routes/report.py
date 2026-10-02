# -*- coding: utf-8 -*-
"""报告素材：编码检索/素材包导出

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
# 第 9 条：报告素材（清单编码 → 批次/标准库快速检索 → 素材包落盘）
# ═══════════════════════════════════════════════════════════════════

def _codes_from_payload(payload):
    """body 里的编码列表：codes 直接给，或 text 粘贴文本按分隔符切。"""
    codes = payload.get('codes') or []
    if isinstance(codes, str):
        codes = [codes]
    text = payload.get('text') or ''
    if text:
        import re as _re
        codes += [s for s in _re.split(r'[\s,，、;；\t]+', text) if s]
    # 保序去重
    seen, out = set(), []
    for c in codes:
        c = str(c or '').strip()
        if c and c not in seen:
            seen.add(c)
            out.append(c)
    return out


@router.post('/api/report/lookup')
def api_report_lookup(payload: dict):
    """报告素材检索。body: {codes:[...] | text:'粘贴文本', batch_ids:[...],
    std_only:bool, std_prefer:bool}"""
    codes = _codes_from_payload(payload)
    if not codes:
        raise HTTPException(400, '没有可检索的编码')
    c = con()
    try:
        items = store.report_lookup(c, codes,
                                    batch_ids=payload.get('batch_ids') or [],
                                    std_only=bool(payload.get('std_only', False)),
                                    std_prefer=bool(payload.get('std_prefer', True)))
        return {'items': items,
                'matched': sum(1 for r in items if r['found']),
                'missing': sum(1 for r in items if not r['found'])}
    finally:
        c.close()


@router.post('/api/report/export')
def api_report_export(payload: dict):
    """素材包落盘。body: {dir, codes|text, batch_ids, all_photos}"""
    out_dir = (payload.get('dir') or '').strip()
    if not out_dir:
        raise HTTPException(400, '请填写导出目录')
    if os.path.exists(out_dir) and not os.path.isdir(out_dir):
        raise HTTPException(400, '该路径不是目录：%s' % out_dir)
    codes = _codes_from_payload(payload)
    if not codes:
        raise HTTPException(400, '没有可导出的编码')
    c = con()
    try:
        # G2 长边压缩（默认 1600，0=原图）；G4 人工指定采用照 {编码: photo_id}
        try:
            long_edge = int(payload.get('long_edge') or 1600)
        except (TypeError, ValueError):
            long_edge = 1600
        picks = payload.get('picks') or {}
        if not isinstance(picks, dict):
            picks = {}
        return store.report_export(c, out_dir, codes,
                                   batch_ids=payload.get('batch_ids') or [],
                                   all_photos=bool(payload.get('all_photos', False)),
                                   long_edge=long_edge, picks=picks)
    except Exception as e:  # noqa: BLE001
        raise HTTPException(500, '导出失败：%s' % e)
    finally:
        c.close()


@router.post('/api/report/codes-from-file')
async def api_report_codes_from_file(file: UploadFile = File(...)):
    """从清单文件提取编码列表（复用 parse_checklist：表头定位/箱号填充/数字去尾零）。"""
    ext = os.path.splitext(file.filename or '')[1].lower()
    if ext not in ('.xls', '.xlsx'):
        raise HTTPException(400, '只支持 .xls / .xlsx（当前：%s）' % (ext or '无扩展名'))
    dst_dir = os.path.join(UPLOAD_DIR, 'report')
    os.makedirs(dst_dir, exist_ok=True)
    dst = os.path.join(dst_dir, '%s_%s' % (uuid.uuid4().hex[:8], file.filename))
    with open(dst, 'wb') as f:
        shutil.copyfileobj(file.file, f)
    try:
        import build_library as BL
        items, _meta = BL.parse_checklist(dst)
        merged = BL.merge_items(items)
        codes, seen = [], set()
        for m in merged:
            code = str(m.get('code') or '').strip()
            if code and code not in seen:
                seen.add(code)
                codes.append(code)
        return {'codes': codes, 'count': len(codes), 'file': file.filename}
    except Exception as e:  # noqa: BLE001
        raise HTTPException(500, '清单解析失败：%s' % e)
    finally:
        try:
            os.remove(dst)
        except OSError:
            pass
