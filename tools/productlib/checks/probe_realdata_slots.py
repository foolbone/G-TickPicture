# -*- coding: utf-8 -*-
"""真实数据只读取证：拿打包版 exe 指向**现场那份 data**，看槽位怎么分。

与 pkg_verify_slots.py 的分工：那支造隔离库验「逻辑对不对」，这支不开新库、
不写任何东西，只回答老板最关心的问题 ——「我库里这些老照片，新口径下到底
能不能用、都在哪些格子里」。

用法：
  python checks/probe_realdata_01820.py [exe] [data目录]
默认指向验证测试版（0.18.20 已装在那儿）。只调 GET 接口。

⚠️ 沙箱留不住常驻进程：拉活 + 查询必须写在同一个进程里跑完，命令一结束
   子进程就被回收，第二条命令再去 curl 一定是 10061 连接被拒。
⚠️ 中文目录下直接跑 exe 会让 PyInstaller 引导器报「Could not load PKG
   archive」，所以这里允许传一个 ASCII 路径下的同一份 exe。
"""
import json
import os
import subprocess
import sys
import time
import urllib.request

EXE = (sys.argv[1] if len(sys.argv) > 1 else
       os.environ.get('PL_PROBE_EXE') or
       r'C:\Users\Bone\AppData\Local\Temp\pl_pkg_slots_app\集刻产品库.exe')
PL_HOME = (sys.argv[2] if len(sys.argv) > 2 else
           os.environ.get('PL_PROBE_HOME') or
           r'D:\集刻产品库_验证测试版\集刻产品库\data')
PORT = int(os.environ.get('PL_PROBE_PORT') or 8791)
BASE = 'http://127.0.0.1:%d' % PORT

for _k in ('http_proxy', 'https_proxy', 'HTTP_PROXY', 'HTTPS_PROXY'):
    os.environ.pop(_k, None)
os.environ['no_proxy'] = '127.0.0.1,localhost'
OP = urllib.request.build_opener(urllib.request.ProxyHandler({}))

errlog = open(os.path.join(os.environ.get('TEMP', '.'), 'pl_realdat.log'),
              'wb')
srv = subprocess.Popen([EXE, '--port', str(PORT)],
                       env={**os.environ, 'PL_HOME': PL_HOME},
                       cwd=os.path.dirname(EXE),
                       stdout=errlog, stderr=subprocess.STDOUT)
try:
    ping = None
    for _ in range(60):
        try:
            ping = json.load(OP.open(BASE + '/api/ping', timeout=3))
            break
        except Exception:
            time.sleep(0.5)
    print('PING', ping)
    if not ping:
        sys.exit(1)
    d = json.load(OP.open(BASE + '/api/containers', timeout=20))
    items = d.get('items') or []
    sups = [(x['container_no'], x['id'], x.get('supervision'))
            for x in items if (x.get('supervision') or 0) > 0]
    print('柜总数 %d，其中有监装照的 %d 个' % (len(items), len(sups)))
    print('前几个：', sups[:4])
    for cno, cid, n in sups[:3]:
        r = json.load(OP.open(BASE + '/api/containers/%s/supervision-photos'
                              % cid, timeout=60))
        print('\n柜 %s（库侧监装 %s 张，可选 %s 张）' % (cno, n, r.get('total')))
        for s in r.get('slots', []):
            print('   %-5s %-16s cap=%-4s 候选=%d'
                  % (s['section'], s['key'], s['cap'], len(s['items'])))
finally:
    srv.terminate()
    time.sleep(0.5)
