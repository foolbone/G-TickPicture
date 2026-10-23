# -*- coding: utf-8 -*-
"""「产品·有编码 / 产品·无编码 展示分开」的验收探针（对**正在运行的实例**）。

    python tools/productlib/checks/probe_kind_split_20261024.py http://127.0.0.1:8766

背景（2026-10-24 老板两次拍板）：
  先要求「产品·有编码」与「产品·无编码」在展示层统一为「产品」；
  **当天改口「产品有编码和产品无编码还是分开吧」** —— 两键展示也分开：
  各自徽标文案、各自配色（k-label 松石青 / k-product 深靛蓝）、树上各自
  一项、改判下拉各自一个选项、字典表各自一行。
  唯一保留的是「单一出口」：所有显示分类徽标的地方仍统一走 core.js 的
  kindName / kindShort / kindCls（指令里「统一展现」的那部分仍然有效）。

存储键 label/product 从头到尾**一个都没删** —— 它们在 4 处有实质分流：
  · schema.OCR_WORTHY_KINDS —— 只有 label 值得跑 OCR
  · pipeline expect_codes —— 只对 label/unknown 请求大模型读码
  · store 缺全景判定 —— 只认 product/packaging
  · store 候选池白名单 —— label/product/packaging/unknown 进候选

⚠️ 必须打在**跑了新构建**的实例上：旧构建是「合并」口径，本探针会全红。
⑩ 有一条写库用例（改判往返，跑完即还原）—— 别打在只读实例上。

验的落点：
  1  照片库卡片徽标：label 显示「产品·有编码」、product 显示「产品·无编码」
  2  两个产品徽标**不同色**（松石青 #0d9488 vs 深靛蓝 #3730a3）
  3  分类树：label / product 是**两项**，各自计数与 facet 对得上
  4  点树上「产品·有编码」→ 选中值 label，列表条数 = label 计数
  5  人工改判下拉：**6 项**，两个产品选项各自独立
  6  后端只认 6 个存储键：'__product__' 聚合口径已撤（应报 400）
  7  柜作业③ 与照片库同口径（同一套 core.js 出口）
  8  字典表逐键列：6 行，「产品·有编码」「产品·无编码」各一行
  9  存储层计数前后一致（写用例已还原）
 10  全程无 JS 运行时异常
"""
import asyncio
import json
import os
import subprocess
import sys
import tempfile
import urllib.request

import websockets

URL = (sys.argv[1] if len(sys.argv) > 1 else 'http://127.0.0.1:8765').rstrip('/')
CDP_PORT = 9336

EDGE = next((p for p in [
    r'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe',
    r'C:\Program Files\Microsoft\Edge\Application\msedge.exe',
    r'C:\Program Files\Google\Chrome\Application\chrome.exe',
] if os.path.isfile(p)), None)

OP = urllib.request.build_opener(urllib.request.ProxyHandler({}))
OK = [0, 0]

# 期望的两个产品配色（styles.css 第二轨）：松石青 / 深靛蓝
C_LABEL = 'rgb(13, 148, 136)'
C_PRODUCT = 'rgb(55, 48, 163)'


def chk(name, cond, info=''):
    if cond:
        OK[0] += 1
        print('[ OK ] %s' % name)
    else:
        OK[1] += 1
        print('[FAIL] %s   %s' % (name, str(info)[:400]))


def http_json(path, port=None, timeout=8):
    host = 'http://127.0.0.1:%d' % port if port else URL
    try:
        with OP.open(host + path, timeout=timeout) as r:
            return json.loads(r.read().decode('utf-8'))
    except Exception as e:
        return {'__err__': str(e)}


async def main():
    if not EDGE:
        print('[FAIL] 找不到 Edge/Chrome')
        return 1
    home = tempfile.mkdtemp(prefix='probe_kind_')
    proc = subprocess.Popen(
        [EDGE, '--headless=new', '--disable-gpu', '--no-sandbox', '--no-proxy-server',
         '--remote-debugging-port=%d' % CDP_PORT, '--user-data-dir=' + home,
         '--window-size=1500,940', URL],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        for _ in range(60):
            if http_json('/json/version', port=CDP_PORT, timeout=3):
                break
            await asyncio.sleep(0.5)
        else:
            print('[FAIL] 调试端口未就绪')
            return 1
        page = next((t for t in (http_json('/json/list', port=CDP_PORT) or [])
                     if t.get('type') == 'page'), None)
        if not page:
            print('[FAIL] 找不到 page')
            return 1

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
                        m = json.loads(await asyncio.wait_for(ws.recv(), 0.25))
                        if m.get('method') == 'Runtime.exceptionThrown':
                            excs.append(m['params'])
                except asyncio.TimeoutError:
                    pass

            async def js(expr):
                r = await cmd('Runtime.evaluate', {'expression': expr,
                                                   'returnByValue': True,
                                                   'awaitPromise': True})
                ex = r.get('exceptionDetails')
                if ex:
                    return 'EXC: ' + str((ex.get('exception') or {}).get('description')
                                         or ex.get('text'))[:300]
                return (r.get('result') or {}).get('value')

            async def sleep(s):
                await asyncio.sleep(s)
                await drain()

            async def wait(expr, t=15.0):
                v = None
                for _ in range(int(t / 0.4)):
                    v = await js(expr)
                    if v:
                        return v
                    await asyncio.sleep(0.4)
                    await drain()
                return v

            async def go(url, s=5.0):
                await cmd('Page.navigate', {'url': url})
                await sleep(s)

            await cmd('Runtime.enable')
            await cmd('Page.enable')
            await cmd('Emulation.setDeviceMetricsOverride',
                      {'width': 1500, 'height': 940, 'deviceScaleFactor': 1, 'mobile': False})

            # ── 先拿存储层真值（⑩ 会写库，所以先记下原始计数，最后核对还原）──
            kinds_all = (http_json('/api/photos/facets') or {}).get('kind') or {}
            raw_label = kinds_all.get('label', 0)
            raw_product = kinds_all.get('product', 0)
            print('  存储层原始分布：label=%s product=%s' % (raw_label, raw_product))
            chk('0 存储层确有 label/product 两个键（分开的是展示，不是删键）',
                raw_label > 0 or raw_product > 0, kinds_all)

            # ══ ①② 照片库卡片徽标：两键分开显示、分开配色 ══
            await go(URL + '/app/photos', 6.5)
            await wait("document.querySelectorAll('.shot').length > 0")
            badges = await js("""(()=>{const out=[];
                document.querySelectorAll('.shot').forEach(e=>{
                  const b=e.querySelector('.badge'); if(!b) return;
                  const s=getComputedStyle(b);
                  out.push({t:(b.innerText||'').trim(), bg:s.backgroundColor,
                            title:b.getAttribute('title')||''});});
                return JSON.stringify(out.slice(0,60));})()""")
            bl = json.loads(badges or '[]')
            texts = sorted(set(b['t'] for b in bl))
            lab_b = [b for b in bl if b['t'] == '产品·有编码']
            prod_b = [b for b in bl if b['t'] == '产品·无编码']
            chk('1a 徽标没有合并口径的「产品」单串，按存储键显示全称',
                '产品' not in texts and ('产品·有编码' in texts or '产品·无编码' in texts),
                'texts=%s label_badges=%d product_badges=%d'
                % (texts, len(lab_b), len(prod_b)))
            chk('1b 徽标 title 是「分类：全称」（信息没丢）',
                all(b['title'] == '分类：' + b['t'] for b in (lab_b + prod_b)),
                [b['title'] for b in (lab_b + prod_b)][:4])
            chk('1c 「产品·有编码」徽标实底是松石青',
                bool(lab_b) and all(b['bg'] == C_LABEL for b in lab_b),
                [b['bg'] for b in lab_b][:4])
            chk('1d 「产品·无编码」徽标实底是深靛蓝',
                bool(prod_b) and all(b['bg'] == C_PRODUCT for b in prod_b),
                [b['bg'] for b in prod_b][:4])
            if lab_b and prod_b:
                chk('1e 两个产品徽标**不同色**（合并期是同色，已撤）',
                    lab_b[0]['bg'] != prod_b[0]['bg'],
                    '%s vs %s' % (lab_b[0]['bg'], prod_b[0]['bg']))
            else:
                print('  [skip] 首页两种产品徽标没同时出现，跳过 1e')

            # ══ ③ 分类树：label / product 是两项，各自计数 ══
            tree = await js("""(()=>{const out=[];
                document.querySelectorAll('.ptree-sec').forEach(sec=>{
                  const t=sec.querySelector('.ptree-t');
                  const title=(t?t.innerText:'').trim();
                  if(!title.includes('分类')) return;
                  sec.querySelectorAll('.ptree-i').forEach(b=>{
                    out.push({v:b.getAttribute('data-v'),
                              label:(b.querySelector('.ptree-l')||{}).innerText||'',
                              n:parseInt((b.querySelector('.ptree-n')||{}).innerText||'0',10)});});
                });
                return JSON.stringify(out);})()""")
            ti = json.loads(tree or '[]')
            labels = [x['label'] for x in ti]
            chk('3a 树上「产品·有编码」「产品·无编码」各是一项（不再合并）',
                labels.count('产品·有编码') <= 1 and labels.count('产品·无编码') <= 1
                and ('产品·有编码' in labels or '产品·无编码' in labels),
                labels)
            n_label = next((x['n'] for x in ti if x['label'] == '产品·有编码'), None)
            n_prod = next((x['n'] for x in ti if x['label'] == '产品·无编码'), None)
            chk('3b 树上 label 计数 = facet label（数字同源）',
                n_label is None or n_label == raw_label,
                'tree=%s api=%s' % (n_label, raw_label))
            chk('3c 树上 product 计数 = facet product（数字同源）',
                n_prod is None or n_prod == raw_product,
                'tree=%s api=%s' % (n_prod, raw_product))

            # ══ ④ 点树上「产品·有编码」→ 选中值 label，列表条数对得上 ══
            if '产品·有编码' in labels:
                await js("""(()=>{const b=[...document.querySelectorAll('.ptree-i')]
                    .find(x=>{const l=x.querySelector('.ptree-l');
                      return l && (l.innerText||'').trim()==='产品·有编码';});
                    if(b) b.click(); return !!b;})()""")
                await sleep(2.5)
                filt = await js("""(()=>{
                  const el=document.querySelector('.ptree-i.on');
                  return el?el.getAttribute('data-v'):''})()""")
                chk('4a 点「产品·有编码」后选中值就是存储键 label',
                    filt == 'label', filt)
                lst = http_json('/api/photos?kind=label&limit=1') or {}
                chk('4b 后端 kind=label 条数 = facet label',
                    lst.get('total') is not None and int(lst['total']) == raw_label,
                    'total=%s expect=%s' % (lst.get('total'), raw_label))
                await js("""(()=>{const b=[...document.querySelectorAll('.ptree-i')]
                    .find(x=>{const l=x.querySelector('.ptree-l');
                      return l && (l.innerText||'').trim()==='产品·有编码';});
                    if(b) b.click(); return !!b;})()""")
                await sleep(1.5)

            # ══ ⑤ 人工改判下拉：6 项，两个产品选项各自独立 ══
            await js("""(()=>{const s=document.querySelector('.shot');
                if(s) s.click(); return !!s;})()""")
            await sleep(2.5)
            menu = await js("""(async()=>{
              const sels=[...document.querySelectorAll('.el-select')];
              let target=null;
              for(const se of sels){
                const lab=(se.closest('.kv')||{}).innerText||'';
                if(lab.includes('分类')) { target=se; break; }
              }
              if(!target) return 'NONE';
              const inp=target.querySelector('input');
              if(!inp) return 'NOINPUT';
              inp.click();
              await new Promise(r=>setTimeout(r,700));
              const pops=[...document.querySelectorAll('.el-select-dropdown__item')];
              const vis=pops.filter(e=>e.offsetParent!==null);
              return JSON.stringify(vis.map(e=>(e.innerText||'').trim()));})()""")
            ml = json.loads(menu) if str(menu).startswith('[') else []
            chk('5a 改判下拉是 6 项（逐键，不再聚合）', len(ml) == 6, ml)
            chk('5b 下拉里「产品·有编码」「产品·无编码」各出现一次',
                ml.count('产品·有编码') == 1 and ml.count('产品·无编码') == 1, ml)
            chk('5c 下拉里没有聚合口径的「产品」单选项',
                '产品' not in ml, ml)
            await js("document.body.click()")
            await sleep(0.8)

            # ══ ⑥ 后端只认 6 个存储键：聚合口径 __product__ 已撤 ══
            req = urllib.request.Request(
                URL + '/api/photos/kind',
                data=json.dumps({'photo_ids': ['0'], 'kind': '__product__'}).encode('utf-8'),
                headers={'Content-Type': 'application/json'}, method='POST')
            code = 0
            body = ''
            try:
                with OP.open(req, timeout=15) as r:
                    code = r.getcode()
                    body = r.read().decode('utf-8')[:200]
            except urllib.error.HTTPError as e:
                code = e.code
                body = e.read().decode('utf-8')[:200]
            except Exception as e:
                body = str(e)
            chk('6 聚合写入口径 __product__ 已被后端拒绝（400）',
                code == 400, 'code=%s body=%s' % (code, body))

            # ══ ⑥b 两个产品键都能独立改判（写往返，跑完还原）══
            before = http_json('/api/photos?kind=label&limit=1') or {}
            it = (before.get('items') or [])
            if it:
                pid = it[0]['id']
                out = {}
                try:
                    rq = urllib.request.Request(
                        URL + '/api/photos/kind',
                        data=json.dumps({'photo_ids': [pid], 'kind': 'product'}).encode('utf-8'),
                        headers={'Content-Type': 'application/json'}, method='POST')
                    with OP.open(rq, timeout=15) as r:
                        out = json.loads(r.read().decode('utf-8'))
                except Exception as e:
                    out = {'__err__': str(e)}
                chk('6b label 照片可独立改判为 product（200）',
                    '__err__' not in out and out.get('ok'), out)
                # 还原
                try:
                    rq2 = urllib.request.Request(
                        URL + '/api/photos/kind',
                        data=json.dumps({'photo_ids': [pid], 'kind': 'label'}).encode('utf-8'),
                        headers={'Content-Type': 'application/json'}, method='POST')
                    OP.open(rq2, timeout=15).read()
                except Exception:
                    pass
            else:
                print('  [skip] 库里没有 kind=label 的照片，跳过 6b')

            # ══ ⑦ 柜作业③ 同口径（同一套 core.js 出口；新 IA 地址）══
            conts = http_json('/api/containers?limit=1') or {}
            cid = ((conts.get('items') or [{}])[0] or {}).get('id')
            if cid:
                await go(URL + '/app/containers/%s/photos' % cid, 6.0)
                await sleep(2.5)
                wiz = await js("""(()=>{const t=document.body.innerText||'';
                    return JSON.stringify({hasLab:t.includes('产品·有编码'),
                      hasProd:t.includes('产品·无编码')});})()""")
                wj = json.loads(wiz or '{}')
                chk('7 柜作业③ 显示分开的产品分类文案',
                    wj.get('hasLab') or wj.get('hasProd'), wj)
            else:
                print('  [skip] 没有柜，跳过 7')

            # ══ ⑧ 字典表逐键列：6 行，两个产品键各一行 ══
            # ⚠️ 字典抽屉挂在**产品库页**（Products.vue 的「? 规范」），不在照片库。
            #    逐键列的第一列是**存储键**（label/product），第二列才是含义。
            await go(URL + '/app/products', 5.0)
            await sleep(2.0)
            dict_ok = await js("""(async()=>{
              const btns=[...document.querySelectorAll('button')];
              const b=btns.find(x=>(x.innerText||'').replace(/\\s+/g,'').includes('规范'));
              if(!b) return 'NOBTN';
              b.click();
              await new Promise(r=>setTimeout(r,2800));
              const dr=document.querySelector('.el-drawer');
              if(!dr) return 'NODRAWER';
              const tb=[...dr.querySelectorAll('.el-table')];
              if(tb.length<2) return 'NOTB';
              const rows=[...tb[1].querySelectorAll('.el-table__row')].map(r=>
                (r.innerText||'').replace(/\\s+/g,' ').trim());
              return JSON.stringify({txt:dr.innerText||'', rows:rows});})()""")
            dj = json.loads(dict_ok) if str(dict_ok).startswith('{') else {'raw': dict_ok}
            chk('8a 字典抽屉能打开（第二张表=分类字典）', 'rows' in dj, dj)
            if 'rows' in dj:
                rows = dj['rows']
                chk('8b 字典逐键列：label 行带「产品·有编码」、product 行带「产品·无编码」',
                    any(r.startswith('label') and '产品·有编码' in r for r in rows)
                    and any(r.startswith('product') and '产品·无编码' in r for r in rows),
                    [r for r in rows if '产品' in r])
                chk('8c 字典是 6 行（逐键：label/product/packaging/packing_list/unknown/scene）',
                    len(rows) == 6, rows)
                chk('8d 字典没有聚合口径的「存储键」列表头',
                    '存储键' not in (dj.get('txt') or ''), (dj.get('txt') or '')[:200])
            await js("document.body.click()")
            await sleep(0.5)

            # ══ ⑨ 存储层没被动过（⑥b 已还原）══
            kinds_after = (http_json('/api/photos/facets') or {}).get('kind') or {}
            chk('9 存储层 label/product 计数与开头一致（写用例已还原）',
                kinds_after.get('label', 0) == raw_label
                and kinds_after.get('product', 0) == raw_product,
                'before=%s/%s after=%s/%s' % (raw_label, raw_product,
                                              kinds_after.get('label'),
                                              kinds_after.get('product')))

            chk('10 全程无 JS 运行时异常', not excs, excs[:3])
    finally:
        try:
            proc.terminate()
        except Exception:
            pass

    print('\n通过 %d 项，失败 %d 项' % (OK[0], OK[1]))
    return 1 if OK[1] else 0


if __name__ == '__main__':
    sys.exit(asyncio.get_event_loop().run_until_complete(main()))
