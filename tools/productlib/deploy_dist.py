"""把构建产物铺到某个已安装实例，并**自校验**生效（不再靠肉眼）。

用法：
    python -m tools.productlib.deploy_dist --dest "D:/集刻产品库_验证测试版/集刻产品库/_internal/web-app-dist" \
        --port 8765

为什么要有这个脚本（2026-10-24 事故）：
    手工 `cp -r web-app-dist/. dest/` 时，assets 全都拷过去了，**index.html 却还是旧的**
    （指向上一版 hash）。结果服务端 `/app/` 返回旧 bundle，老板打开治理抽屉只看到
    「开始」，新加的「重跑失败的 / 全部重跑」一个字都看不见 —— 而磁盘上明明躺着新包。
    这类「文件都在、入口没换」的假成功，只有比对 **服务端实际返回的 hash** 才抓得到。

校验三件事（任一不符就非 0 退出）：
  1. dest/index.html 与源 sha256 一致；
  2. dest/index.html 引用的 index-*.js 真的存在于 dest/assets；
  3. 若给了 --port，服务端 /app/ 返回的 bundle hash == 本地构建 hash。
"""

import argparse
import hashlib
import json
import os
import re
import shutil
import sys
import urllib.request

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SRC = os.path.join(REPO, 'tools', 'productlib', 'web-app-dist')
INDEX_RE = re.compile(r'assets/(index-[A-Za-z0-9_-]+\.js)')


def sha256(path):
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for chunk in iter(lambda: f.read(1 << 20), b''):
            h.update(chunk)
    return h.hexdigest()


def bundle_of(text):
    m = INDEX_RE.search(text)
    return m.group(1) if m else ''


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--dest', required=True, help='目标实例的 web-app-dist 目录')
    ap.add_argument('--port', type=int, default=0, help='该实例端口；给了就验服务端实际返回')
    ap.add_argument('--prune', action='store_true', help='删掉没被 index.html 引用的旧 bundle')
    args = ap.parse_args()

    src_index = os.path.join(SRC, 'index.html')
    if not os.path.isfile(src_index):
        print('[FAIL] 源目录没有 index.html：%s（先 npm run build）' % SRC)
        return 1
    dst = args.dest
    if not os.path.isdir(dst):
        print('[FAIL] 目标目录不存在：%s' % dst)
        return 1

    want = sha256(src_index)
    want_bundle = bundle_of(open(src_index, encoding='utf-8').read())
    print('[INFO] 构建版本 %s（index.html sha %s…）' % (want_bundle or '?', want[:12]))

    # 1) 铺文件：入口页必须单独拷（这就是上次漏的那一步）
    shutil.copy2(src_index, os.path.join(dst, 'index.html'))
    src_assets = os.path.join(SRC, 'assets')
    dst_assets = os.path.join(dst, 'assets')
    os.makedirs(dst_assets, exist_ok=True)
    for name in os.listdir(src_assets):
        s = os.path.join(src_assets, name)
        if os.path.isfile(s):
            shutil.copy2(s, os.path.join(dst_assets, name))

    # 2) 校验落盘
    got = sha256(os.path.join(dst, 'index.html'))
    ok = True
    if got != want:
        print('[FAIL] 落盘 index.html 与源不一致（%s… vs %s…）' % (got[:12], want[:12]))
        ok = False
    dst_bundle = bundle_of(open(os.path.join(dst, 'index.html'), encoding='utf-8').read())
    if not os.path.isfile(os.path.join(dst_assets, dst_bundle or 'x')):
        print('[FAIL] index.html 引用的 %s 在 assets 里不存在' % dst_bundle)
        ok = False

    # 3) 校验服务端真的在发这一版（唯一能抓「文件都在但没生效」的一步）
    if args.port:
        url = 'http://127.0.0.1:%d/app/' % args.port
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        try:
            with opener.open(url, timeout=10) as r:
                served = bundle_of(r.read().decode('utf-8', 'replace'))
        except Exception as e:  # noqa: BLE001
            print('[FAIL] 读不到 %s：%s' % (url, e))
            return 1
        if served != want_bundle:
            print('[FAIL] 服务端仍在发旧包：served=%s 期望=%s' % (served, want_bundle))
            ok = False
        else:
            print('[ OK ] 服务端已在发 %s' % served)

    if args.prune and ok:
        keep = {dst_bundle}
        for name in os.listdir(dst_assets):
            if name.startswith('index-') and name.endswith('.js') and name not in keep:
                os.remove(os.path.join(dst_assets, name))
        print('[INFO] 已清理旧 bundle')

    if ok:
        print('[ OK ] 部署完成并已校验：%s' % dst)
        return 0
    return 1


if __name__ == '__main__':
    sys.exit(main())
