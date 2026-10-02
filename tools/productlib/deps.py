# -*- coding: utf-8 -*-
"""Web 层的共享依赖（路径常量、DB 连接、治理后台任务、照片输出结构）。

抽出来的原因：这些是 routes/ 下多个模块共用的东西，留在 server.py 里
会让路由包反向依赖入口文件，形成环。

⚠️ 本模块必须能在没有 FastAPI 路由的情况下单独 import（cli / selftest 也用）。
"""
import os
import sys
import threading

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
if ROOT not in sys.path:
    sys.path.insert(0, ROOT)

from tools.productlib import pipeline, store  # noqa: E402

DATA_DIR = os.path.join(ROOT, 'productlib', 'data')
UPLOAD_DIR = os.path.join(DATA_DIR, 'uploads')
THUMB_DIR = os.path.join(DATA_DIR, 'thumbs')
WEB_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'web')
STATIC_DIR = os.path.join(WEB_DIR, 'static')

for _d in (DATA_DIR, UPLOAD_DIR, THUMB_DIR, STATIC_DIR):
    os.makedirs(_d, exist_ok=True)


def con():
    """每个请求开一条自己的 sqlite 连接（sqlite 连接不能跨线程复用）。"""
    return store.connect()


# ═══════════════════════════════════════════════════════════════════
# 治理任务（后台线程）—— 进程内单例，routes/govern.py 读写它
# ═══════════════════════════════════════════════════════════════════

_GOVERN = {'running': False, 'done': 0, 'total': 0, 'linked': 0,
           'file': '', 'result': None, 'started': None, 'error': None}
_LOCK = threading.Lock()


def _run_govern(limit, use_vision, use_ocr, reset=False, batch_id=None,
                retry_failed=False):
    c = None
    try:
        c = store.connect()

        def prog(done, total, fname, linked):
            with _LOCK:
                _GOVERN.update(done=done, total=total, file=fname, linked=linked)

        res = pipeline.govern_all(c, limit=limit, use_vision=use_vision,
                                  use_ocr=use_ocr, progress=prog, reset=reset,
                                  batch_id=batch_id, retry_failed=retry_failed)
        with _LOCK:
            _GOVERN.update(running=False, result=res)
    except Exception as e:  # noqa: BLE001
        with _LOCK:
            _GOVERN.update(running=False, error=str(e)[:500])
    finally:
        if c:
            try:
                c.close()
            except Exception:
                pass


# ═══════════════════════════════════════════════════════════════════
# 照片输出结构（products / photos / review 三处共用）
# ═══════════════════════════════════════════════════════════════════

def _photo_out(c, r):
    """统一照片输出结构。加 thumb/full 的 URL，前端不必自己拼。"""
    d = dict(r)
    d['thumb'] = '/thumb/%s' % r['id']
    d['full'] = '/img/%s' % r['id']
    d['size_mb'] = round((r['bytes'] or 0) / 1048576, 2)
    return d
