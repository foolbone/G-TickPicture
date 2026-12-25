"""隔离库复现：模型误读、人工纠正、重跑、同码多照片选图与 DOCX。"""
import json
import sys
import tempfile
from pathlib import Path
from zipfile import ZipFile

from PIL import Image

sys.path.insert(0, str(Path(__file__).resolve().parents[3]))
from tools.productlib import store, pipeline, vision, report_gen

A, B = '203160000002', '203160000004'
with tempfile.TemporaryDirectory() as tmp:
    con = store.connect(str(Path(tmp) / 'test.db'))
    cid = store.create_container(con, 'WHSU7414056')['id']
    for kind in ('photos', 'checklist'):
        con.execute("INSERT INTO batches(id,kind,created_at,container_id) VALUES (?,?,?,?)",
                    (kind, kind, store.now_iso(), cid))
    store.upsert_products(con, [{'code': x, 'name': x} for x in (A, B)])
    con.execute("INSERT INTO checklist_rows(batch_id,seq,code,code_norm,name,created_at) "
                "VALUES ('checklist',1,?,?,?,?)", (A, A, 'Test', store.now_iso()))
    for i in range(47):
        pid = 'p%d' % i
        path = Path(tmp) / (pid + '.jpg')
        Image.new('RGB', (64, 64), (i * 5, 20, 20)).save(path)
        con.execute("INSERT INTO photos(id,file,path,batch_id,created_at,photo_kind,vision_codes,govern_state) "
                    "VALUES (?,?,?,'photos',?,'label',?,'done')",
                    (pid, path.name, str(path), store.now_iso(), json.dumps([A])))
        store.link(con, A, pid, 'manual', created_by='user')
    def report(ids):
        return store.loading_report_data(con, cid, picks={'codes': {A: ids}})
    con.execute("UPDATE checklist_rows SET package_no='Cage-M501'")
    con.execute("UPDATE photos SET carton_no=CASE WHEN id='p9' THEN '501' ELSE '501-2' END")
    assert report([])['checks'][0]['photo_id'] == 'p9'
    assert store.report_lookup(con, [A], container_id=cid)[0]['photos'][0]['photo_id'] == 'p9'
    data = report(['p8'])
    assert [r['photo_id'] for r in data['checks']] == ['p8']
    out = str(Path(tmp) / 'sample.docx')
    report_gen.build_loading_report(data, out)
    with ZipFile(out) as z:
        assert z.read('word/document.xml').count(b'<w:drawing>') == 1
    print('47 linked, 1 selected, 1 DOCX drawing')
    assert len(report(['p8','p9'])['checks']) == 2
    def auto(pid, code):
        return pipeline.apply_auto_links(con, pid, [(code, .95, 'exact', 'OCR:exact')])
    def links(pid):
        return [tuple(r) for r in con.execute('SELECT code_norm,source FROM links WHERE photo_id=?',(pid,))]
    store.unlink(con, A, 'p8')
    assert auto('p8', A) == 0 and not links('p8'), 'removed code automatically restored'
    store.link(con, B, 'p8', 'manual', created_by='user')
    assert not auto('p8', B) and not auto('p8', A)
    assert not auto('p9', B) and links('p9') == [(A,'manual')]
    sql, args = store._q_filter(A)
    assert not con.execute("SELECT 1 FROM photos p WHERE p.id='p8'" + sql, args).fetchone()
    store.link(con, A, 'p8', 'manual', created_by='user')
    assert len(links('p8')) == 2 and (A,'p8') not in store.rejected_pairs(con)
    assert A not in vision.DESCRIBE_PROMPT_CODES
    assert len(report(['p8','p8'])['checks']) == 1
    con.close()
    print('PASS')
