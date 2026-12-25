"""只读检查历史数据。候选问题仅供人工复核。"""
import os
import sqlite3
from collections import Counter
from contextlib import closing
from html import escape
from pathlib import Path

from . import store


def findings(db):
    uri = Path(db).resolve().as_uri() + '?mode=ro'
    with closing(sqlite3.connect(uri, uri=True)) as con:
        con.execute('PRAGMA query_only=ON')
        con.execute('BEGIN')
        paths = {}
        for pid, name, path, md5 in con.execute('SELECT id,file,path,md5 FROM photos'):
            if not store._src_ok(con, path):
                yield '源文件未找到', name, pid
            if path:
                key = os.path.normcase(os.path.normpath(store.photo_rel_path(path) or path))
                other = paths.setdefault(key, (pid, md5))
                if md5 and other[1] and other[1] != md5:
                    yield '同一路径对应不同内容', name, other[0] + ' / ' + pid
        for code, name, src, invalid, ignored, skip in con.execute("""
            SELECT l.code_norm,p.file,l.source,p.is_invalid,p.photo_ignored,p.manual_skip
            FROM links l LEFT JOIN photos p ON p.id=l.photo_id ORDER BY l.code_norm"""):
            if not name or invalid or ignored or skip:
                yield '关联照片不可用', code, name or '照片记录不存在'
            elif src == 'auto_vision':
                yield '历史模型自动关联', code, name
        for code, bid in con.execute("""SELECT code_norm,batch_id FROM product_batch
                LEFT JOIN batches ON id=batch_id WHERE id IS NULL"""):
            yield '历史批次不存在', code, bid
        for path, err in con.execute('SELECT path,last_error FROM cleanup_pending'):
            yield '文件清理未完成', os.path.basename(path), err or '待核查'
        for no, package, total, parts, missing in con.execute("""
                SELECT c.container_no,d.package,d.total,group_concat(DISTINCT d.part),max(d.missing)
                FROM delivery_volumes d JOIN batches b ON b.id=d.batch_id
                JOIN containers c ON c.id=b.container_id GROUP BY c.id,d.package,d.total"""):
            if len(parts.split(',')) != total:
                yield '交付卷登记不全', no, '%s · 共 %s 卷，已登记 %s' % (package, total, parts)
            if missing:
                yield '采集端源文件缺失', no, '%s · %s 张未打包' % (package, missing)


def page(db):
    rows = list(findings(db))
    counts = Counter(r[0] for r in rows)
    def fmt(x):
        return escape(str(x))
    options = ''.join('<option value="%s">%s（%d）</option>' % (fmt(k), fmt(k), n)
                      for k, n in counts.items())
    body = ''.join('<tr>' + ''.join('<td>' + fmt(v) + '</td>' for v in row) + '</tr>'
                   for row in rows)
    return """<!doctype html><html lang="zh-CN"><meta charset="utf-8">
<title>集刻 · 数据健康检查</title>
<style>body{font:15px/1.6 system-ui;color:#12344d;max-width:1160px;margin:4vh auto;padding:0 2vw}
table{width:100%%;border-collapse:collapse}th,td{padding:10px;text-align:left;border-bottom:1px solid #dde6ee;overflow-wrap:anywhere}
th{background:#edf6ff;position:sticky;top:0}select,input{font:inherit;padding:6px;margin:10px 10px 20px 0}
td:first-child{white-space:nowrap;color:#96520e}</style>
<h1>数据健康检查</h1><p>共 %d 条提示，可能涉及同一张照片。检查只读，历史模型关联需对照原图确认。
分卷统计只覆盖新版导入时登记的批次。刷新页面重新检查。</p>
<select id="kind" aria-label="问题类别"><option value="">全部类别</option>%s</select>
<input id="query" placeholder="搜索编码、柜号或文件名" type="search"><span id="count"></span>
<table><thead><tr><th>检查项</th><th>编码、柜号或文件</th><th>核对信息</th></tr></thead>
<tbody>%s</tbody></table><script>
const q=document.querySelector('#query'), k=document.querySelector('#kind');
function filterRows(){let n=0;for(const tr of document.querySelectorAll('tbody tr')){
tr.hidden=!!((k.value && tr.cells[0].textContent!==k.value)||!tr.textContent.toLowerCase().includes(q.value.trim().toLowerCase()));
if(!tr.hidden)n++}document.querySelector('#count').textContent=n+' 条'}
q.oninput=k.onchange=filterRows;filterRows()</script></html>""" % (len(rows), options, body)
