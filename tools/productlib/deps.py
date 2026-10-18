# -*- coding: utf-8 -*-
"""Web 层的共享依赖（路径常量、DB 连接、治理后台任务、照片输出结构）。

抽出来的原因：这些是 routes/ 下多个模块共用的东西，留在 server.py 里
会让路由包反向依赖入口文件，形成环。

⚠️ 本模块必须能在没有 FastAPI 路由的情况下单独 import（cli / selftest 也用）。
"""
import os
import sys
import threading

# ⚠️ 导入顺序有讲究：paths 是包内模块，导入它需要包能被找到，而包能不能找到
# 又取决于 ROOT 是否已在 sys.path。所以先用 os 原地算一次 ROOT（bootstrap），
# 再导入 paths 用它的正式结果覆盖。顺序反了会 ImportError。
_BOOTSTRAP_ROOT = getattr(sys, 'frozen', False) and None or \
    os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
if _BOOTSTRAP_ROOT and _BOOTSTRAP_ROOT not in sys.path:
    sys.path.insert(0, _BOOTSTRAP_ROOT)

# 路径一律走 paths.py（唯一真源）。此前 ROOT 在这里/server.py/cli.py 各算一遍，
# 打包成 exe 后三处全失效 —— 2026-10-06 抽出 paths 统一。
from tools.productlib import paths  # noqa: E402

ROOT = paths.app_root()
if ROOT not in sys.path:
    sys.path.insert(0, ROOT)

from tools.productlib import pipeline, schema, store  # noqa: E402

DATA_DIR = paths.data_dir()
UPLOAD_DIR = paths.upload_dir()
THUMB_DIR = paths.thumb_dir()
VIEW_DIR = paths.view_dir()
STANDARD_DIR = paths.standard_dir()
REPORT_DIR = paths.reports_dir()
WEB_DIR = paths.web_dir()
STATIC_DIR = paths.static_dir()

paths.ensure_dirs()


def con():
    """每个请求开一条自己的 sqlite 连接（sqlite 连接不能跨线程复用）。"""
    return store.connect()


# ═══════════════════════════════════════════════════════════════════
# 治理任务（后台线程）—— 进程内单例，routes/govern.py 读写它
# ═══════════════════════════════════════════════════════════════════

_GOVERN = {'running': False, 'done': 0, 'total': 0, 'linked': 0,
           'file': '', 'result': None, 'started': None, 'error': None}
_LOCK = threading.Lock()
# 治理停止信号（2026-10-17）：进程内单例。start 时 clear，stop 端点 set，
# govern_all 每张照片前检查 —— 协作式停止，当前这张跑完就收。
_GOVERN_STOP = threading.Event()


def _run_govern(limit, use_vision, use_ocr, reset=False, batch_id=None,
                retry_failed=False, skip_linked=False):
    c = None
    try:
        _GOVERN_STOP.clear()
        c = store.connect()

        def prog(done, total, fname, linked):
            with _LOCK:
                _GOVERN.update(done=done, total=total, file=fname, linked=linked)

        res = pipeline.govern_all(c, limit=limit, use_vision=use_vision,
                                  use_ocr=use_ocr, progress=prog, reset=reset,
                                  batch_id=batch_id, retry_failed=retry_failed,
                                  stop_event=_GOVERN_STOP,
                                  skip_linked=skip_linked)
        with _LOCK:
            _GOVERN.update(running=False, result=res)
    except Exception as e:  # noqa: BLE001
        with _LOCK:
            _GOVERN.update(running=False, error=str(e)[:500])
    finally:
        _GOVERN_STOP.set()          # 兜底：线程退出后残留信号不留给下一轮
        if c:
            try:
                c.close()
            except Exception:
                pass


# ═══════════════════════════════════════════════════════════════════
# 照片输出结构（products / photos / review 三处共用）
# ═══════════════════════════════════════════════════════════════════

def _photo_out(c, r):
    """统一照片输出结构。加 thumb/view/full 的 URL，前端不必自己拼。

    [view] 长边受限的预览图 —— 抽屉/详情**显示**用这个，不要直接上原图：
    真实库单张 3.8~21MB，原图冷加载实测 4.47s，左右切换会一张卡一次。
    [full] 原图 —— 只在「点击看细节」时用。
    """
    d = dict(r)
    d['thumb'] = '/thumb/%s' % r['id']
    d['view'] = '/img/%s?w=%d' % (r['id'], schema.VIEW_LONG_EDGE)
    d['full'] = '/img/%s' % r['id']
    d['size_mb'] = round((r['bytes'] or 0) / 1048576, 2)
    return d
