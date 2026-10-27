# -*- coding: utf-8 -*-
"""收尾清理不许弄崩服务（2026-10-28 老板现场事故）。

现场：老板导一个 218 张的压缩包，**导入其实成功了**（照片全部复制进
origin/、212 条记录都在），但收尾那句
`shutil.rmtree(dest, ignore_errors=True)` 把整个服务进程干掉了 ——
请求没响应、页面失联、看起来像「导入失败」。

机制：`ignore_errors=True` 只压 OSError。运行环境给 shutil.rmtree 套了
「一次删太多文件要二次确认」的安全垫，超阈值 `raise SystemExit(1)`；
SystemExit 不是 Exception，穿到 uvicorn 直接把进程带走。

本脚本用 sitecustomize 给子进程里的 shutil.rmtree 装上「一删就 raise
SystemExit(1)」的垫子，然后照常导入一个标准包，断言：
  · 导入返回 200（清理失败不影响这次导入的结论）
  · 照片全进库、path 全在 origin/ 下且文件真实存在、/img 能打开
  · **服务还活着**（再 ping 一次、再查一次列表）
跑法：python tools/productlib/tests/cleanup_guard.py
"""
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
import zipfile

PY = os.environ.get('PL_PY') or sys.executable
REPO = os.path.dirname(os.path.dirname(os.path.dirname(
    os.path.dirname(os.path.abspath(__file__)))))
PORT = int(os.environ.get('PL_PORT', '8817'))
DBHOME = os.path.join(tempfile.gettempdir(), 'pl_cleanup_db')
SHIM = os.path.join(tempfile.gettempdir(), 'pl_cleanup_shim')
BASE = 'http://127.0.0.1:%d' % PORT

for _k in ('http_proxy', 'https_proxy', 'HTTP_PROXY', 'HTTPS_PROXY'):
    os.environ.pop(_k, None)
os.environ['no_proxy'] = '127.0.0.1,localhost'
OP = urllib.request.build_opener(urllib.request.ProxyHandler({}))

fails = []


def chk(name, cond, info=''):
    print(('[ OK ] ' if cond else '[FAIL] ') + name
          + ((' | ' + str(info)) if info else ''), flush=True)
    if not cond:
        fails.append(name)


def jpg_bytes(seed):
    from PIL import Image
    im = Image.new('RGB', (320, 240), ((seed * 37) % 255, (seed * 61) % 255,
                                       (seed * 91) % 255))
    buf = io.BytesIO()
    im.save(buf, 'JPEG', quality=90)
    return buf.getvalue()


def post_file(path, fields, files, timeout=600):
    b = '----plcl' + str(int(time.time()))
    buf = b''
    for k, v in fields.items():
        buf += ('--%s\r\nContent-Disposition: form-data; name="%s"\r\n\r\n%s\r\n'
                % (b, k, v)).encode('utf8')
    for k, fp, fn in files:
        with open(fp, 'rb') as f:
            data = f.read()
        buf += ('--%s\r\nContent-Disposition: form-data; name="%s"; filename="%s"\r\n'
                'Content-Type: application/octet-stream\r\n\r\n'
                % (b, k, fn)).encode('utf8') + data + b'\r\n'
    buf += ('--%s--\r\n' % b).encode('utf8')
    req = urllib.request.Request(BASE + path, data=buf,
                                 headers={'Content-Type':
                                          'multipart/form-data; boundary=%s' % b})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read().decode('utf8'))
    except urllib.error.HTTPError as e:
        return e.code, {'raw': e.read().decode('utf8', 'replace')[:300]}
    except Exception as e:                        # noqa: BLE001
        return 0, {'exc': repr(e)[:300]}


def post_json(path, obj, timeout=120):
    req = urllib.request.Request(BASE + path, data=json.dumps(obj).encode('utf8'),
                                 headers={'Content-Type': 'application/json'})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read().decode('utf8'))
    except urllib.error.HTTPError as e:
        return e.code, {'raw': e.read().decode('utf8', 'replace')[:300]}
    except Exception as e:                        # noqa: BLE001
        return 0, {'exc': repr(e)[:300]}


def get_json(path, timeout=60):
    try:
        with urllib.request.urlopen(BASE + path, timeout=timeout) as r:
            return r.status, json.loads(r.read().decode('utf8'))
    except urllib.error.HTTPError as e:
        return e.code, {'raw': e.read().decode('utf8', 'replace')[:300]}
    except Exception as e:                        # noqa: BLE001
        return 0, {'exc': repr(e)[:300]}


def raw(path):
    try:
        with urllib.request.urlopen(BASE + path, timeout=60) as r:
            return r.status, len(r.read())
    except urllib.error.HTTPError as e:
        return e.code, 0
    except Exception:                             # noqa: BLE001
        return 0, 0


# ── 造「删除被拦住」的垫子：任何 shutil.rmtree 都 raise SystemExit(1) ──
shutil.rmtree(SHIM, ignore_errors=True)
os.makedirs(SHIM, exist_ok=True)
with open(os.path.join(SHIM, 'sitecustomize.py'), 'w', encoding='utf-8') as f:
    f.write('''# 模拟运行环境的安全垫：一次删太多文件 → raise SystemExit(1)
import shutil


def _guarded_rmtree(path, ignore_errors=False, onerror=None, **kw):
    raise SystemExit(1)


shutil.rmtree = _guarded_rmtree
''')

shutil.rmtree(DBHOME, ignore_errors=True)
os.makedirs(DBHOME, exist_ok=True)
DATA = DBHOME          # PL_HOME 就是数据根目录本身（origin/ uploads/ …）
N = 12

srv = subprocess.Popen(
    [PY, '-m', 'tools.productlib.server', '--port', str(PORT)],
    env={**os.environ, 'PL_HOME': DBHOME,
         'PYTHONPATH': SHIM + (os.pathsep + os.environ['PYTHONPATH']
                              if os.environ.get('PYTHONPATH') else '')},
    cwd=REPO, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
code = 1
try:
    for _ in range(80):
        try:
            with urllib.request.urlopen(BASE + '/api/ping', timeout=2) as r:
                json.loads(r.read())
            break
        except Exception:                         # noqa: BLE001
            time.sleep(0.5)
    else:
        print('[FAIL] 隔离实例没起来（垫子可能把启动也拦了）')
        sys.exit(1)
    chk('A0 隔离实例起来了（垫子生效但服务正常）', True)

    code, c = post_json('/api/containers', {'container_no': 'CLN001'})
    cid = (c or {}).get('id')
    chk('A1 建柜', bool(cid), cid)

    tmp = os.path.join(tempfile.gettempdir(), 'pl_cleanup_cases')
    shutil.rmtree(tmp, ignore_errors=True)
    os.makedirs(tmp, exist_ok=True)
    zpath = os.path.join(tmp, '标准包_删除被拦.zip')
    with zipfile.ZipFile(zpath, 'w', zipfile.ZIP_DEFLATED) as z:
        for i in range(1, N + 1):
            z.writestr('预检/箱C/20261028_1000%02d_0000%d.jpg' % (i, i),
                       jpg_bytes(i))
    chk('A2 造包（%d 张标准结构）' % N, os.path.getsize(zpath) > 0)

    st, r = post_file('/api/photos/import-zip',
                      {'container_id': cid}, [('file', zpath, '标准包_删除被拦.zip')])
    chk('B1 收尾删除失败 → 导入仍返回 200（不 500、不断连）',
        st == 200, (st, r if st != 200 else ''))
    chk('B2 照片都进库了（%d 张）' % N, (r or {}).get('added') == N,
        (r or {}).get('added'))

    st2, p = get_json('/api/ping')
    chk('C1 服务还活着（清理失败没把进程带走）', st2 == 200, st2)
    st3, lst = get_json('/api/photos?limit=100&container_id=%s' % cid)
    chk('C2 服务还能正常出数据', st3 == 200 and len((lst or {}).get('items') or []) == N,
        st3 if st3 != 200 else len((lst or {}).get('items') or []))

    items = (lst or {}).get('items') or []
    badplace, badfile = [], []
    for it in items:
        pth = it.get('path') or ''
        if not pth.replace('\\', '/').startswith('origin/'):
            badplace.append(pth)
            continue
        if not os.path.exists(os.path.join(DATA, pth.replace('/', os.sep))):
            badfile.append(pth)
    chk('D1 path 全在 origin/ 下（不指向临时解压目录）', not badplace, badplace[:3])
    chk('D2 origin/ 里文件真实存在', not badfile, badfile[:3])

    bad_img = []
    for it in items[:5]:
        s, n = raw('/img/%s' % it.get('id'))
        if s != 200 or n <= 0:
            bad_img.append((it.get('id'), s, n))
    chk('D3 抽 5 张 /img 都能打开', not bad_img, bad_img)

    # 收尾失败的目录应当被「留着」（里面可能还有人在用），但绝不能因此报错
    zp = os.path.join(DATA, 'uploads', 'zips', '标准包_删除被拦')
    chk('E1 删不掉的临时目录留着（不静默丢数据）', os.path.isdir(zp),
        zp if not os.path.isdir(zp) else '')
finally:
    try:
        srv.terminate()
        srv.wait(timeout=20)
    except Exception:                             # noqa: BLE001
        try:
            srv.kill()
        except Exception:                         # noqa: BLE001
            pass

print('')
if fails:
    print('[FAIL] %d 项失败：%s' % (len(fails), '、'.join(fails)))
    sys.exit(1)
print('[PASS] 清理失败也不许弄崩服务（11 项全过）')
