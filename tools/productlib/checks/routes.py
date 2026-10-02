# -*- coding: utf-8 -*-
"""校验 server.py 拆包后：路由集合与拆分前完全一致，且全部 import 正常。"""
import os
import sys

HERE = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

# 拆分前 server.py 里登记的全部路由（从原文件逐行抄下来的 (方法, 路径)）
BEFORE = [
    ('GET', '/'),
    ('GET', '/api/stats'),
    ('GET', '/api/products'),
    ('GET', '/api/products/{code}'),
    ('GET', '/api/products/{code}/photos'),
    ('POST', '/api/products/import'),
    ('POST', '/api/products'),
    ('PATCH', '/api/products/{code}'),
    ('POST', '/api/photos/skip'),
    ('GET', '/api/photos/skipped'),
    ('GET', '/api/fields'),
    ('POST', '/api/photos/import-folder'),
    ('POST', '/api/photos/upload'),
    ('GET', '/api/photos'),
    ('GET', '/api/batches'),
    ('GET', '/api/photos/{pid}'),
    ('GET', '/thumb/{pid}'),
    ('GET', '/img/{pid}'),
    ('POST', '/api/govern'),
    ('GET', '/api/govern/status'),
    ('GET', '/api/workbench'),
    ('GET', '/api/photos/{pid}/candidates'),
    ('GET', '/api/search-products'),
    ('POST', '/api/links'),
    ('DELETE', '/api/links'),
    ('GET', '/api/discover'),
    ('POST', '/api/products/from-photo'),
    ('POST', '/api/discover/ignore'),
    ('GET', '/api/merge-suggestions'),
    ('POST', '/api/merge/confirm'),
    ('POST', '/api/export/standard'),
    ('POST', '/api/report/lookup'),
    ('POST', '/api/report/export'),
    ('POST', '/api/report/codes-from-file'),
    ('POST', '/api/standard-images'),
    ('GET', '/api/standard-images'),
    ('GET', '/std-img/{sid}'),
    ('DELETE', '/api/standard-images/{sid}'),
    ('GET', '/api/vision/config'),
    ('POST', '/api/vision/config'),
    ('POST', '/api/vision/test'),
]

fails = []


def chk(name, cond, info=''):
    print(('[ OK ] ' if cond else '[FAIL] ') + name + ((' | ' + str(info)) if info else ''))
    if not cond:
        fails.append(name)


def main():
    from tools.productlib.server import app
    builtin = ('/openapi.json', '/docs', '/docs/oauth2-redirect', '/redoc')
    after = []
    for r in app.routes:
        methods = getattr(r, 'methods', None)
        if not methods or r.path in builtin:
            continue  # 静态挂载 / FastAPI 自带文档
        for m in sorted(methods):
            if m in ('HEAD', 'OPTIONS'):
                continue
            after.append((m, r.path))

    a, b = set(after), set(BEFORE)
    chk('路由总数一致', len(after) == len(BEFORE), '%d vs %d' % (len(after), len(BEFORE)))
    miss = sorted(b - a)
    extra = sorted(a - b)
    chk('无丢失的路由', not miss, miss)
    chk('无多出的路由', not extra, extra)

    # 关键顺序：字面量路径必须早于路径参数
    order = [r.path for r in app.routes if getattr(r, 'methods', None)]
    chk('/api/photos/skipped 早于 /api/photos/{pid}',
        order.index('/api/photos/skipped') < order.index('/api/photos/{pid}'),
        '%d < %d' % (order.index('/api/photos/skipped'), order.index('/api/photos/{pid}')))

    # deps 能被独立 import（cli / selftest 也要用）
    import importlib
    for m in ('deps', 'routes.pages', 'routes.stats', 'routes.products', 'routes.photos',
              'routes.govern', 'routes.review', 'routes.discover', 'routes.merge',
              'routes.report', 'routes.standard', 'routes.settings'):
        try:
            importlib.import_module('tools.productlib.' + m)
            chk('import tools.productlib.%s' % m, True)
        except Exception as e:
            chk('import tools.productlib.%s' % m, False, '%s: %s' % (type(e).__name__, e))

    print('----')
    print('FAIL %d' % len(fails))
    for f in fails:
        print('  - ' + f)
    return len(fails) == 0


if __name__ == '__main__':
    sys.exit(0 if main() else 1)

