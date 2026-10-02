# -*- coding: utf-8 -*-
"""
server.py -- 产品库 Web 界面（应用装配 + 入口）

启动：
    python -m tools.productlib.server
    python -m tools.productlib.server --port 8765
浏览器打开 http://127.0.0.1:8765

═══════════════════════════════════════════════════════════════════════
结构
═══════════════════════════════════════════════════════════════════════
本文件只做「装配」：建 app、挂静态目录、include 路由包、提供 CLI 入口。
具体接口按业务域放在 routes/ 下：

    routes/pages.py      页面外壳
    routes/stats.py      概览
    routes/products.py   产品清单
    routes/photos.py     照片导入/浏览
    routes/govern.py     治理启停与进度
    routes/review.py     人工关联
    routes/discover.py   发现新产品
    routes/merge.py      合并建议 + 标准库落盘
    routes/report.py     报告素材
    routes/standard.py   标准图
    routes/settings.py   多模态配置

共享的（路径常量 / DB 连接 / 治理后台任务 / 照片输出结构）在 deps.py。

═══════════════════════════════════════════════════════════════════════
设计上的三条硬约束
═══════════════════════════════════════════════════════════════════════
1. 关联只能经 store.link() 写入。Web 层不直接 INSERT links ——
   与 APP 侧「归属只能由 AssignService 写」是同一条原则。
2. 治理跑在后台线程，线程内自建 sqlite 连接（sqlite 连接默认不能跨线程）。
3. 缩略图必缓存。原图 3072x4096，每次现开会把页面拖垮。
"""
import argparse
import os
import sys
import threading
import webbrowser

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
if ROOT not in sys.path:
    sys.path.insert(0, ROOT)

from fastapi import FastAPI  # noqa: E402
from fastapi.staticfiles import StaticFiles  # noqa: E402

from tools.productlib import store, vision  # noqa: E402
from tools.productlib.deps import STATIC_DIR  # noqa: E402
from tools.productlib.routes import api_router  # noqa: E402

app = FastAPI(title='集刻 产品库', version='0.1.0')


# 静态文件禁用强缓存 —— 前端 JS/CSS 频繁迭代，浏览器缓存旧文件会导致
# "新功能不起作用"的假象。no-store 表示每次都重新下载。
@app.middleware('http')
async def no_cache_static(request, call_next):
    response = await call_next(request)
    if request.url.path.startswith('/static/'):
        response.headers['Cache-Control'] = 'no-cache, no-store, must-revalidate'
        response.headers['Pragma'] = 'no-cache'
        response.headers['Expires'] = '0'
    return response


# 前端已拆成外置资源（app.css + js 模块），静态目录必须挂上
app.mount('/static', StaticFiles(directory=STATIC_DIR), name='static')
app.include_router(api_router)


def main():
    ap = argparse.ArgumentParser(description='集刻 产品库 Web 界面')
    ap.add_argument('--port', type=int, default=8765)
    ap.add_argument('--host', default='127.0.0.1')
    ap.add_argument('--no-browser', action='store_true')
    a = ap.parse_args()

    url = 'http://%s:%d/' % (a.host, a.port)
    print('[ OK ] productlib server: %s' % url)
    print('[ OK ] db: %s' % store.DEFAULT_DB)
    print('[ .. ] vision: %s' % ('enabled' if vision.enabled() else 'NOT configured (degraded)'))
    if not a.no_browser:
        threading.Timer(1.0, lambda: webbrowser.open(url)).start()

    import uvicorn
    uvicorn.run(app, host=a.host, port=a.port, log_level='warning')


if __name__ == '__main__':
    main()
