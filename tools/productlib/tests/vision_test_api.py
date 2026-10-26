# -*- coding: utf-8 -*-
"""多模态「拿一张照片试调」回归（2026-10-26）

现场（老板截图「换了 key 之后，就这样了」）：配好 key 点「试调」必报
`调用失败：No item with that key`。根因不在网关、不在 key，而是
routes/settings.py 这个端点自己的两个坑：

  ① `SELECT path ...` 只取了 path，下面却取 `r['id']` —— sqlite3.Row
     取不存在的列名抛的就是 `IndexError: No item with that key`
     （这句既不是网关文案也不是我们的文案，极易误判成「key 无效」）；
  ② 连接在 finally 里 close 了，`store.resolve_photo_path` 还要用它
     PRAGMA / 惰性回写 —— 只修 ① 会接着报 closed database。

没配 key 时端点 400 提前返回，所以这个 bug 从上线起一直是
「配好 key 第一次试调」才现形 —— 本用例必须**先配 key 再试调**才复现。

跑法：
    python tools/productlib/tests/vision_test_api.py

⚠️ 不碰真实库、不连真 API：临时目录造库 + 造真 jpg，
   vision.classify/describe 在本进程内替换成假实现。
"""
import json
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(os.path.dirname(HERE)))
if REPO not in sys.path:
    sys.path.insert(0, REPO)

PASS = 0
FAIL = 0


def ok(name, cond, extra=''):
    global PASS, FAIL
    if cond:
        PASS += 1
        print('  PASS  %s' % name)
    else:
        FAIL += 1
        print('  FAIL  %s %s' % (name, extra))


def jpg(path, seed):
    """造一张内容不同的真 jpg（随机像素，别用纯色——hash 去重会只留一张）。"""
    import random
    from PIL import Image
    os.makedirs(os.path.dirname(path), exist_ok=True)
    rnd = random.Random(seed)
    im = Image.new('RGB', (40, 30))
    im.putdata([(rnd.randrange(256), rnd.randrange(256), rnd.randrange(256))
                for _ in range(40 * 30)])
    im.save(path, 'JPEG', quality=88)
    return path


def start_fake_api():
    """起一个假的 OpenAI 兼容网关（本地回环、固定文案）。

    🔴 为什么单元测试也要真起一个网关：2026-10-26 第一版修复里
    `vision.probe` 用了 time.time() 但忘了 `import time`，单测因为把
    probe 整个替换成假实现而全绿，直到**打包实测**才炸出
    `name 'time' is not defined`。真实链路（probe → _call → httpx →
    解析）必须至少跑通一次，否则「假实现全绿」= 假绿。
    """
    import threading
    from http.server import BaseHTTPRequestHandler, HTTPServer

    class H(BaseHTTPRequestHandler):
        def do_POST(self):
            try:
                n = int(self.headers.get('Content-Length') or 0)
                self.rfile.read(n)
                body = json.dumps({'choices': [{'index': 0,
                                                'message': {'role': 'assistant',
                                                            'content': '一只缠着膜的纸箱'}}]}
                                  , ensure_ascii=False).encode('utf-8')
                self.send_response(200)
                self.send_header('Content-Type', 'application/json')
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            except Exception:  # noqa: BLE001 —— 假网关自己炸了要看得见
                import traceback
                traceback.print_exc()

        def log_message(self, *a):
            pass

    try:
        srv = HTTPServer(('127.0.0.1', 0), H)
    except Exception:
        return None
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv.server_address[1]


def main():
    # 环境变量优先级最高会盖掉临时库配置，先清掉，保证用例自洽
    for k in ('VISION_API_BASE', 'VISION_API_KEY', 'VISION_MODEL'):
        os.environ.pop(k, None)

    tmp = tempfile.mkdtemp(prefix='pl_vision_test_')
    home = os.path.join(tmp, 'home')
    os.makedirs(home, exist_ok=True)
    os.environ['PL_HOME'] = home

    from tools.productlib import store
    from tools.productlib import vision

    db = os.path.join(home, 'productlib.db')
    c = store.connect(db)
    c.close()

    from fastapi.testclient import TestClient
    from tools.productlib.server import app
    cli = TestClient(app)

    print('── A 未配置：明确的 400，不是 500')
    r = cli.post('/api/vision/test', json={})
    ok('A 未配置 API key -> 400', r.status_code == 400, r.text[:200])
    ok('A 文案是「未配置 API key」',
       (r.json().get('detail') or '') == '未配置 API key', r.text[:200])

    print('── B 配好 key（现场就是这一步之后开始报错）')
    r = cli.post('/api/vision/config', json={
        'api_base': 'https://example.invalid/compatible-mode/v1',
        'api_key': 'sk-test-123', 'model': 'qwen-test'})
    ok('B 保存配置 200', r.status_code == 200, r.text[:200])
    d = r.json()
    ok('B enabled=True', d.get('enabled') is True, d)
    ok('B has_key=True', d.get('has_key') is True, d)

    print('── C 库里有照片但一张都没治理过')
    r = cli.post('/api/vision/test', json={})
    ok('C 无可测照片 -> 400「库里没有可测试的照片」',
       r.status_code == 400
       and '没有可测试的照片' in (r.json().get('detail') or ''), r.text[:200])

    print('── D 健康照片 + 假模型：必须 200（曾经的 No item with that key）')
    origin = os.path.join(home, 'origin')
    jpg(os.path.join(origin, 'BOX1', 'A.jpg'), 1)
    from tools.productlib import schema  # noqa: F401  (建表已由 connect 完成)
    c = store.connect(db)
    c.execute(
        'INSERT INTO photos(id,path,file,taken_at,govern_state,created_at) '
        'VALUES(?,?,?,?,?,?)',
        ('pv1', 'origin/BOX1/A.jpg', 'A.jpg',
         '2026-10-01 10:00:00', 'pending', '2026-10-01 10:00:00'))
    c.commit()
    c.close()

    calls = []

    def fake_probe(path, max_tokens=60, timeout=60):
        calls.append(path)
        return '一只缠着膜的纸箱', 1.3

    real_probe = vision.probe
    vision.probe = fake_probe
    try:
        r = cli.post('/api/vision/test', json={})
        ok('D 试调 200（不再有 No item with that key）',
           r.status_code == 200, r.text[:300])
        ok('D 响应里没有那句误导文案',
           'No item with that key' not in r.text, r.text[:200])
        if r.status_code == 200:
            d = r.json()
            ok('D ok=True', d.get('ok') is True, d)
            ok('D file=A.jpg', d.get('file') == 'A.jpg', d.get('file'))
            ok('D 回的是模型原话（能证明它真答了话）',
               d.get('reply') == '一只缠着膜的纸箱', d.get('reply'))
            ok('D 传进去的是**绝对路径**（连接没提前关）',
               len(calls) == 1 and os.path.isabs(calls[0]), calls)

        print('── E 第一张照片源文件缺失：自动挑下一张能用的（现场 0.jpg 场景）')
        # 插一张更新的、源文件不存在的照片 —— 只取第一行的老实现会挑到它，
        # 于是「库里 300 张好照片，试调永远报错」。
        c2 = store.connect(db)
        c2.execute(
            'INSERT INTO photos(id,path,file,taken_at,govern_state,created_at) '
            'VALUES(?,?,?,?,?,?)',
            ('pv2', 'origin/BOX1/MISSING.jpg', 'MISSING.jpg',
             '2026-10-02 10:00:00', 'pending', '2026-10-02 10:00:00'))
        c2.commit()
        c2.close()
        r = cli.post('/api/vision/test', json={})
        ok('E 跳过缺源文件那张 -> 200', r.status_code == 200, r.text[:200])
        ok('E 实际用的是有源文件的 A.jpg',
           (r.json() or {}).get('file') == 'A.jpg', (r.json() or {}).get('file'))

        print('── F 全都没源文件：如实说「都不在」并指向补拷')
        os.remove(os.path.join(origin, 'BOX1', 'A.jpg'))
        n_calls = len(calls)
        r = cli.post('/api/vision/test', json={})
        detail = (r.json() or {}).get('detail') or ''
        ok('F 全缺源文件 -> 400', r.status_code == 400, r.text[:200])
        ok('F 文案说清「都不在」并指向补拷',
           '源文件' in detail and '都不在' in detail and '补拷' in detail, detail[:200])
        ok('F 一张都没调模型（不白花钱）', len(calls) == n_calls, calls)

        print('── F2 还没治理过的照片也能试调（刚导入就该测得了 key）')
        jpg(os.path.join(origin, 'BOX1', 'A.jpg'), 1)
        c3 = store.connect(db)
        c3.execute("UPDATE photos SET govern_state='raw' WHERE id='pv1'")
        c3.execute("DELETE FROM photos WHERE id='pv2'")
        c3.commit()
        c3.close()
        r = cli.post('/api/vision/test', json={})
        ok('F2 非 done/pending 的照片也能试调 -> 200',
           r.status_code == 200, r.text[:200])

        print('── G 调不通必须报失败（关键语义：不能「key 填错也报调用成功」）')

        def boom(path, max_tokens=60, timeout=60):
            raise vision.VisionUnavailable('HTTP 401: {"error":"invalid api key"}')

        vision.probe = boom
        r = cli.post('/api/vision/test', json={})
        detail = (r.json() or {}).get('detail') or ''
        ok('G 上游 401 -> 500（绝不是 200）', r.status_code == 500,
           '%s %s' % (r.status_code, detail[:120]))
        ok('G 文案带上游原因', 'HTTP 401' in detail, detail)
        ok('G 只有一层「调用失败：」前缀',
           detail.startswith('调用失败：HTTP 401')
           and '调用失败：调用失败：' not in detail, detail)
    finally:
        vision.probe = real_probe

    print('── H 真链路：不换假实现，本地假网关必须真答话（防「假实现全绿」）')
    fport = start_fake_api()
    ok('H0 假网关起来了', fport is not None, fport)
    if fport:
        r = cli.post('/api/vision/config', json={
            'api_base': 'http://127.0.0.1:%d/v1' % fport,
            'api_key': 'sk-test-123', 'model': 'fake-model'})
        ok('H 配到假网关', r.status_code == 200, r.text[:120])
        r = cli.post('/api/vision/test', json={})
        ok('H 真 probe 跑通 -> 200', r.status_code == 200, r.text[:300])
        if r.status_code == 200:
            ok('H 回的是网关给的原文', (r.json() or {}).get('reply') == '一只缠着膜的纸箱',
               (r.json() or {}).get('reply'))

        print('── I 真 probe 连不上 -> 500 真实网络错误')
        cli.post('/api/vision/config', json={
            'api_base': 'http://127.0.0.1:9/v1', 'api_key': 'sk-test-123',
            'model': 'fake-model'})
        r = cli.post('/api/vision/test', json={})
        detail = (r.json() or {}).get('detail') or ''
        ok('I 连不上 -> 500', r.status_code == 500, '%s %s' % (r.status_code, detail[:120]))
        ok('I 是真实网络错误（不是脚本/依赖错）',
           any(k in detail.lower() for k in (
               'connect', 'refused', 'errno', 'timeout', 'timed out',
               'winerror', '10054', '远程主机', 'aborted', 'reset'))
           and 'is not defined' not in detail,
           detail[:160])

    print('\nPASS %d / FAIL %d' % (PASS, FAIL))
    return 1 if FAIL else 0


if __name__ == '__main__':
    raise SystemExit(main())
