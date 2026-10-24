# -*- coding: utf-8 -*-
"""CDP 实跑：Vue 3 版设置 /app/settings（2026-10-23 设计审查 4.4 新 IA）。

上一轮 IA 改造把设置页从 5 张卡削到 2 张 —— 只留**改这里会改变系统行为**的东西：
  · 多模态大模型：读取回填 / 保存（key 不留在明文框里）/ 未配置时的降级文案
  · 数据位置：只读（数据目录 + 程序模式）
迁走的四张卡在本脚本里以「不在了 + 新家有」双向断言钉死：
  ② 标准库自动落盘 → 「产品库」顶栏「导出标准库」按钮
  ③④ 产品数据规范 + 照片分类字典 → 顶栏「? 规范」抽屉（HelpDrawer）
  ⑤ 已跳过的照片 → 「照片库」全部待办下拉「已跳过（可恢复）」档

⚠️ 隔离实例 8810 / CDP 9370，不碰 8765。
跑法：python tools/productlib/checks/cdp_vue_settings.py
"""
import asyncio
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

import websockets

EDGE = r'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'
PORT = int(os.environ.get('PL_PORT', '8810'))
CDP_PORT = int(os.environ.get('PL_CDP', '9370'))
HOME = os.path.join(tempfile.gettempdir(), 'pl_cdp_vueset_edge')
DBHOME = os.path.join(tempfile.gettempdir(), 'pl_cdp_vueset_db')
BASE = 'http://127.0.0.1:%d' % PORT
URL = BASE + '/app/settings'
PY = os.environ.get('PL_PY') or sys.executable
REPO = os.path.dirname(os.path.dirname(os.path.dirname(
    os.path.dirname(os.path.abspath(__file__)))))

fails = []


def chk(name, cond, info=''):
    print(('[ OK ] ' if cond else '[FAIL] ') + name
          + ((' | ' + str(info)) if info else ''), flush=True)
    if not cond:
        fails.append(name)


def http_json(path, port=PORT, retries=40, timeout=8):
    for _ in range(retries):
        try:
            with urllib.request.urlopen('http://127.0.0.1:%d%s' % (port, path),
                                        timeout=timeout) as r:
                return json.loads(r.read().decode('utf-8'))
        except Exception:  # noqa: BLE001
            time.sleep(0.5)
    return None


def _req(method, path, obj=None, timeout=120):
    data = json.dumps(obj).encode('utf8') if obj is not None else None
    req = urllib.request.Request(BASE + path, data=data, method=method,
                                 headers={'Content-Type': 'application/json'})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read().decode('utf-8'))
    except urllib.error.HTTPError as e:
        return e.code, {'raw': e.read().decode('utf8', 'replace')[:200]}


shutil.rmtree(HOME, ignore_errors=True)
shutil.rmtree(DBHOME, ignore_errors=True)
os.makedirs(HOME, exist_ok=True)
os.makedirs(DBHOME, exist_ok=True)

srv = subprocess.Popen(
    [PY, '-m', 'tools.productlib.server', '--port', str(PORT)],
    env={**os.environ, 'PL_HOME': DBHOME}, cwd=REPO,
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
for _ in range(60):
    try:
        with urllib.request.urlopen(BASE + '/api/ping', timeout=2) as r:
            json.loads(r.read()); break
    except Exception:  # noqa: BLE001
        time.sleep(0.5)
else:
    print('[FAIL] 隔离实例没起来')
    sys.exit(1)

# ── 造数据：1 柜 + 1 张照片（页面有真实上下文即可） ──
code, c = _req('POST', '/api/containers', {'container_no': 'VST1', 'inspector': 'cdp'})
cid = (c or {}).get('id')
chk('0 建柜', bool(cid), cid)

from PIL import Image  # noqa: E402

tmpd = os.path.join(tempfile.gettempdir(), 'pl_vue_set')
shutil.rmtree(tmpd, ignore_errors=True)
os.makedirs(tmpd)
p = os.path.join(tmpd, 'ST_00.jpg')
Image.new('RGB', (900, 700), (70, 150, 170)).save(p)
b = '----plset' + str(int(time.time()))
buf = b''
buf += ('--%s\r\nContent-Disposition: form-data; name="files"; filename="ST_00.jpg"\r\n'
        'Content-Type: application/octet-stream\r\n\r\n' % b).encode('utf8')
with open(p, 'rb') as f:
    buf += f.read() + b'\r\n'
buf += ('--%s\r\nContent-Disposition: form-data; name="container_id"\r\n\r\n%s\r\n'
        % (b, cid)).encode('utf8')
buf += ('--%s--\r\n' % b).encode('utf8')
req = urllib.request.Request(BASE + '/api/photos/upload', data=buf,
                             headers={'Content-Type':
                                      'multipart/form-data; boundary=%s' % b})
try:
    with urllib.request.urlopen(req, timeout=600) as r:
        up = json.loads(r.read().decode('utf-8'))
except urllib.error.HTTPError as e:
    up = {'raw': e.read().decode('utf8', 'replace')[:200]}
chk('0b 上传 1 张', (up or {}).get('added') == 1,
    json.dumps(up, ensure_ascii=False)[:120])

# API 层钉死基线
fd = http_json('/api/fields') or {}
chk('1 /api/fields 有字段与分类字典',
    len(fd.get('fields') or []) >= 3 and len(fd.get('kinds') or {}) >= 5,
    '%s / %s' % (len(fd.get('fields') or []), len(fd.get('kinds') or {})))
vc = http_json('/api/vision/config') or {}
chk('2 多模态未配置（降级文案可测）', not vc.get('enabled'),
    json.dumps(vc, ensure_ascii=False)[:120])
pg = http_json('/api/ping') or {}
chk('2b /api/ping mode=dev（隔离实例是源码运行）', pg.get('mode') == 'dev', pg.get('mode'))

edge = subprocess.Popen(
    [EDGE, '--headless=new', '--disable-gpu', '--no-sandbox',
     '--no-proxy-server',
     '--remote-debugging-port=%d' % CDP_PORT, '--user-data-dir=' + HOME,
     '--window-size=1400,1200', URL],
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


async def main():
    if not http_json('/json/version', port=CDP_PORT, retries=40, timeout=3):
        print('[FAIL] 调试端口未就绪'); return False
    page = next((t for t in (http_json('/json/list', port=CDP_PORT) or [])
                 if t.get('type') == 'page'
                 and '/app/' in (t.get('url') or '')), None)
    if not page:
        print('[FAIL] 找不到 /app/ 的 page'); return False

    async with websockets.connect(page['webSocketDebuggerUrl'], max_size=None) as ws:
        _id = [0]

        async def cmd(method, params=None):
            _id[0] += 1
            await ws.send(json.dumps({'id': _id[0], 'method': method,
                                      'params': params or {}}))
            while True:
                m = json.loads(await ws.recv())
                if m.get('id') == _id[0]:
                    return m.get('result', {})

        excs = []

        async def drain():
            try:
                while True:
                    m = json.loads(await asyncio.wait_for(ws.recv(), 0.3))
                    if m.get('method') == 'Runtime.exceptionThrown':
                        excs.append(m['params'])
            except asyncio.TimeoutError:
                pass

        await cmd('Runtime.enable')
        await cmd('Page.enable')
        await cmd('Page.navigate', {'url': URL})
        await asyncio.sleep(7.5)
        await drain()

        async def js(expr):
            r = await cmd('Runtime.evaluate', {'expression': expr,
                                               'returnByValue': True,
                                               'awaitPromise': True})
            ex = r.get('exceptionDetails')
            if ex:
                return 'EXC: ' + str((ex.get('exception') or {}).get('description')
                                     or ex.get('text'))[:200]
            return (r.get('result') or {}).get('value')

        async def wait(fn, val, tries=40):
            for _ in range(tries):
                await asyncio.sleep(0.4)
                v = await js(fn)
                if v == val:
                    return v
            return await js(fn)

        async def click_text(label):
            return await js("""(()=>{const b=[...document.querySelectorAll('button')]
                .find(x=>(x.innerText||'').trim()===%s);
                if(b){b.click();return true;} return false;})()"""
                            % json.dumps(label))

        async def set_input(card_idx, inp_idx, val):
            """第 card_idx 张卡里的第 inp_idx 个 input（el-input 的真实输入框）。"""
            return await js("""(()=>{const cs=document.querySelectorAll('.set-page .el-card');
                const c=cs[%d]; if(!c) return false;
                const i=c.querySelectorAll('input')[%d]; if(!i) return false;
                const s=Object.getOwnPropertyDescriptor(
                    window.HTMLInputElement.prototype,'value').set;
                s.call(i,%s); i.dispatchEvent(new Event('input',{bubbles:true}));
                i.dispatchEvent(new Event('change',{bubbles:true})); return true;})()"""
                            % (card_idx, inp_idx, json.dumps(val)))

        async def card_input(card_idx, inp_idx):
            return await js("""(()=>{const cs=document.querySelectorAll('.set-page .el-card');
                const c=cs[%d]; if(!c) return '';
                const i=c.querySelectorAll('input')[%d]; return i?i.value:'';})()"""
                            % (card_idx, inp_idx))

        # ════ ① 首屏：只剩两块 ════
        chk('3 标题带「设置」', '设置' in str(await js('document.title')),
            await js('document.title'))
        # ⚠️ h3 里还挂着一行行内副标题（<span class="sub">），innerText 会直接
        #    拼成「多模态大模型选配 —— 没配也能用…」（行内元素不产生换行，
        #    split('\n') 无效）—— 取 h3 的**首个文本节点**才是标题本身。
        heads = await js("""(()=>{const t=(h)=>{for(const n of h.childNodes){
                if(n.nodeType===3&&n.textContent.trim())return n.textContent.trim();}
                return h.innerText.trim();};
            const hs=[...document.querySelectorAll('.set-page h3')].map(t);
            return JSON.stringify(hs);})()""")
        # 2026-10-24 晚：供应商升为一级功能（侧栏独立菜单），设置页回到两块
        chk('4 设置页只有两块：多模态大模型 + 数据位置',
            json.loads(heads or '[]') == ['多模态大模型', '数据位置'], heads)
        body = await js('document.body.innerText')
        # 🔴 迁走的四张卡：设置页里不该再出现（各自的新家在下面跨页断言）
        chk('4b 迁走的四块不在设置页',
            not any(k in str(body) for k in
                    ('标准库自动落盘', '产品数据规范', '照片分类字典', '已跳过的照片')),
            [k for k in ('标准库自动落盘', '产品数据规范', '照片分类字典', '已跳过的照片')
             if k in str(body)])

        vmsg = await js("""(()=>{const t=document.querySelector('.set-page .el-card .faint');
            return t?t.innerText:'';})()""")
        chk('5 多模态未配置 → 说清「降级运行」', '降级运行' in str(vmsg), vmsg)
        chk('5b 保留「未经真实 API 验证」的警示',
            '未经真实 API 验证' in str(body))

        # ════ ② 数据位置（只读） ════
        ddir = await js("""(()=>{const cs=[...document.querySelectorAll('.set-page .el-card')];
            for(const c of cs){ if((c.innerText||'').includes('数据位置')){
                const m=[...c.querySelectorAll('.mono')]; return m.length?m[0].innerText:'';}}
            return '';})()""")
        chk('6 数据位置显示数据目录（非空）', bool(ddir), ddir)
        chk('6b 程序模式显示「源码运行」', '源码运行' in str(body))

        # ════ ③ 多模态保存 ════
        # 卡内 input 顺序：[0]=API Base [1]=模型名 [2]=API Key（密码）
        ok1 = await set_input(0, 0, 'https://api.example.com/v1')
        ok2 = await set_input(0, 1, 'gpt-4o-mini')
        # ⚠️ vision.enabled() = api_key 且 model 都非空 → 只填 base/model 后端仍报
        #    未配置，测「已启用」文案必须把 key 也填上
        ok3 = await set_input(0, 2, 'sk-test-dummy')
        chk('7 API Base / 模型名 / Key 可填', ok1 and ok2 and ok3,
            '%s %s %s' % (ok1, ok2, ok3))
        await click_text('保存')
        await asyncio.sleep(2.0)
        await drain()
        vc2 = http_json('/api/vision/config') or {}
        chk('7b 保存落库（api_base / model / has_key）',
            vc2.get('api_base') == 'https://api.example.com/v1'
            and vc2.get('model') == 'gpt-4o-mini'
            and vc2.get('has_key') is True,
            json.dumps(vc2, ensure_ascii=False)[:140])
        chk('7c API Key 输入框保存后清空（不留明文在框里）',
            await card_input(0, 2) == '', repr(await card_input(0, 2)))
        chk('7d 状态文案变「已配置，多模态已启用」',
            '已配置，多模态已启用' in str(await js(
                "(document.querySelector('.set-page .el-card .faint')||{}).innerText||''")),
            await js("(document.querySelector('.set-page .el-card .faint')||{}).innerText||''"))

        # ════ ④ 刷新保持 ════
        await cmd('Page.navigate', {'url': URL})
        await asyncio.sleep(6.5)
        await drain()
        chk('8 刷新仍落在 /app/settings', '/app/settings' in str(await js('location.pathname')),
            await js('location.pathname'))
        chk('8b 刷新后 API Base / 模型名从后端回填',
            await card_input(0, 0) == 'https://api.example.com/v1'
            and await card_input(0, 1) == 'gpt-4o-mini',
            '%s / %s' % (await card_input(0, 0), await card_input(0, 1)))
        chk('8c 刷新后 Key 框仍是空的（只回填非密文）',
            await card_input(0, 2) == '', repr(await card_input(0, 2)))
        chk('8d 刷新后状态文案仍是「已配置」',
            '已配置' in str(await js(
                "(document.querySelector('.set-page .el-card .faint')||{}).innerText||''")))

        # ════ ⑤ 跨页：迁走的功能在新家（双向钉死） ════
        # ⑤-1 产品库顶栏：导出标准库 + ? 规范
        await cmd('Page.navigate', {'url': BASE + '/app/products'})
        await asyncio.sleep(6.0)
        await drain()
        chk('9 「导出标准库」在产品库顶栏',
            await click_text('导出标准库') is True)
        chk('9b 「? 规范」按钮在产品库顶栏',
            await js("""(()=>{const b=[...document.querySelectorAll('button')]
                .find(x=>(x.innerText||'').trim().includes('规范')); return !!b;})()""") is True)
        await js("""(()=>{const b=[...document.querySelectorAll('button')]
            .find(x=>(x.innerText||'').trim().includes('规范')); if(b) b.click();})()""")
        await asyncio.sleep(2.0)
        await drain()
        dw = await js("""(()=>{const d=[...document.querySelectorAll('.el-drawer')]
            .find(x=>(x.innerText||'').includes('规范与字典')); return d?d.innerText:'';})()""")
        chk('9c 规范抽屉能打开', bool(dw), str(dw)[:80])
        # 2026-10-24：老板先要求字典按展示组聚合（「产品」一行带两个存储键），
        # 当天改口「还是分开吧」—— 字典恢复**逐键列**：6 行，「产品·有编码」
        # 「产品·无编码」各一行，与树上、徽标上的口径一致。
        chk('9d 字典逐键列（有「产品·有编码」「产品·无编码」，无聚合「存储键」列）',
            '产品·有编码' in str(dw) and '产品·无编码' in str(dw)
            and 'label' in str(dw) and 'product' in str(dw)
            and '存储键' not in str(dw),
            [x for x in ('产品·有编码', '产品·无编码', 'label', 'product', '存储键')
             if x in str(dw)])
        chk('9e 字典表是 6 行（逐键：label/product/packaging/packing_list/unknown/scene）',
            await js("""(()=>{const d=[...document.querySelectorAll('.el-drawer')]
                .find(x=>(x.innerText||'').includes('照片分类字典'));
                if(!d) return -1;
                const tb=[...d.querySelectorAll('.el-table')]; if(tb.length<2) return -1;
                return tb[1].querySelectorAll('.el-table__body-wrapper tr').length;})()""") == 6)
        # 关抽屉，别挡住后面的导航
        await js("""(()=>{const b=[...document.querySelectorAll('.el-drawer button')]
            .find(x=>(x.innerText||'').trim()==='关闭'||x.getAttribute('aria-label')==='close');
            if(b) b.click();})()""")
        await asyncio.sleep(1.0)

        # ⑤-2 照片库：「已忽略（可恢复）」档还在。
        # 🔴 2026-10-24 老板要求删掉「全部待办」查询条件 —— 这个入口没消失，
        #    它搬到了「关联」视图的五档选项卡里（本来就更该在那儿：常驻 + 带计数）。
        await cmd('Page.navigate', {'url': BASE + '/app/photos'})
        await asyncio.sleep(6.0)
        await drain()
        await js("""(()=>{const r=[...document.querySelectorAll('.el-radio-button')]
            .find(x=>(x.innerText||'').trim()==='关联'); if(r) r.click();})()""")
        got_tabs = await wait("document.querySelectorAll('.el-tabs__item').length === 5", True, 12)
        chk('10 照片库「已忽略（可恢复）」档在关联视图的五档里',
            got_tabs is True and await js("""[...document.querySelectorAll('.el-tabs__item')]
                .some(x=>(x.innerText||'').includes('已忽略'))""") is True,
            await js("""JSON.stringify([...document.querySelectorAll('.el-tabs__item')]
                .map(x=>(x.innerText||'').trim()))"""))

        # 供应商独立页：侧栏菜单直达（建柜选 + 报告封面用）
        await cmd('Page.navigate', {'url': BASE + '/app/suppliers'})
        await asyncio.sleep(4.0)
        await drain()
        sup_heads = await js("""(()=>{const hs=[...document.querySelectorAll('.sup-page h3')].map(x=>x.innerText.trim());
            return JSON.stringify(hs);})()""")
        # h3 含副标题（「供应商建柜时选一个 —— …」），断前缀
        chk('4c 供应商独立页（侧栏菜单 → /app/suppliers）',
            (json.loads(sup_heads or '[]') or [''])[0].startswith('供应商'), sup_heads)
        chk('4d 供应商页有列表与新增按钮',
            await js("""(()=>{const pg=document.querySelector('.sup-page'); if(!pg) return false;
              return !!pg.querySelector('.el-table') &&
                [...pg.querySelectorAll('button')].some(b=>b.innerText.trim()==='新增供应商');})()""")
            is True)
        # 回到设置页收尾（本块放在最后，避免中途换页让后续断言读到未挂载完的页面）
        await cmd('Page.navigate', {'url': BASE + '/app/settings'})
        await asyncio.sleep(4.0)
        await drain()
        chk('11 全程无 JS 异常', not excs, json.dumps(excs, ensure_ascii=False)[:300])
        return not fails


ok = asyncio.run(main())
edge.terminate()
srv.terminate()
print(('FAIL %d 项' % len(fails)) if fails else 'PASS')
sys.exit(0 if ok and not fails else 1)
