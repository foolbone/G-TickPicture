"""OCR migration regressions: no production DB or remote service."""
import os
import sys
import tempfile
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch
from threading import Event
import json

sys.path.insert(0, str(Path(__file__).resolve().parents[3]))
with tempfile.TemporaryDirectory(prefix='ocr-stability-') as tmp:
    os.environ['PL_HOME'] = tmp
    os.environ.pop('PL_DB', None)
    from tools.productlib import pipeline as P, store, vision
    from fastapi.testclient import TestClient
    from tools.productlib.server import app

    c = store.connect()
    A, B = '203160000002', '203160000004'
    cid = store.create_container(c, 'TEST')['id']
    c.execute("INSERT INTO batches(id,kind,created_at,container_id) VALUES ('b','photos',?,?)", (store.now_iso(), cid))
    store.upsert_products(c, [{'code': x, 'name': x} for x in (A, B)])
    def photo(pid, state='done', old=True):
        path = Path(tmp) / 'origin' / (pid + '.jpg')
        path.parent.mkdir(exist_ok=True)
        path.write_bytes(pid.encode())  # mock OCR accepts file; distinct content
        c.execute("INSERT INTO photos(id,file,path,batch_id,created_at,photo_kind,govern_state,md5,vision_codes,vision_desc) VALUES (?,?,?,'b',?,'product',?,'old-db-md5','[]','old metadata')",
                  (pid, path.name, 'origin/' + path.name, store.now_iso(), state))
        c.commit()
        if old:
            store.add_tokens(c, pid, [{'t': A, 'c': .99}])
            store.link(c, A, pid, 'auto_ocr', .99)
    def snapshot(pid):
        return (list(map(tuple,c.execute("SELECT * FROM ocr_tokens WHERE photo_id=?",(pid,)))),
                list(map(tuple,c.execute("SELECT * FROM links WHERE photo_id=?",(pid,)))))
    def codes(pid):
        return list(map(tuple,c.execute("SELECT code_norm,source FROM links WHERE photo_id=?",(pid,))))
    mode = {'result': {'error':'decode failed'}, 'calls': 0}
    def fake(path, **kwargs):
        assert os.path.isabs(path) and os.path.isfile(path)
        mode['calls'] += 1
        return mode['result']
    mock = SimpleNamespace(run_photo=fake, FOUR_DIR_CONF=0)
    def success(code):
        mode['result'] = {'texts': [{'t': code,'c': .99}], 'det_boxes': []}
    legacy = Path(tmp) / '_ocr_cache.json'
    legacy.write_text('[{"file":"old-db-md5","texts":[{"t":"203160000002","c":0.99}]}]')
    with patch.dict(sys.modules, {'pc_ocr_probe': mock}), patch.object(vision,'enabled',return_value=False), patch.object(P,'classify',return_value=('product',.95,'mock','mock',None,None,0,'')):
        photo('single')
        before = snapshot('single')
        client = TestClient(app)
        r = client.post('/api/photos/single/regovern', json={'mode':'ocr'})
        assert r.status_code == 503, r.text
        assert snapshot('single') == before
        assert not P._OCR_CACHE
        success(B)
        r = client.post('/api/photos/single/regovern', json={'mode':'ocr'})
        assert r.status_code == 200, r.text
        assert codes('single') == [(B,'auto_ocr')], codes('single')
        assert c.execute("SELECT vision_desc FROM photos WHERE id='single'").fetchone()[0]=='old metadata'
        assert c.execute("SELECT raw_text FROM ocr_tokens WHERE photo_id='single'").fetchone()[0]==B
        assert legacy.exists()
        # Forced rerun ignores prior cached bytes; failed refresh retains DB.
        before = snapshot('single')
        mode['result'] = {'error':'decode failed'}
        assert client.post('/api/photos/single/regovern',json={'mode':'ocr'}).status_code == 503
        assert snapshot('single') == before
        assert len(P._OCR_CACHE) == 1
        # Manual correction and rejection never overwritten.
        store.unlink(c,B,'single')
        store.link(c,A,'single','manual',created_by='user')
        success(B)
        assert client.post('/api/photos/single/regovern',json={'mode':'ocr'}).status_code == 200
        assert codes('single') == [(A,'manual')]
        photo('bulk','pending')
        before = snapshot('bulk')
        mode['result']={'error':'model unavailable'}
        r = P.govern_all(c,use_vision=False,batch_id='b')
        assert r['failed']==1 and r['ok']==0, r
        assert snapshot('bulk')==before
        assert c.execute("SELECT govern_state FROM photos WHERE id='bulk'").fetchone()[0]=='failed'
        photo('pending','pending')
        success(B)
        r = P.govern_all(c,use_vision=False,batch_id='b',retry_failed=True)
        assert r['total']==1 and r['ok']==1 and codes('bulk')==[(B,'auto_ocr')],r
        assert c.execute("SELECT govern_state FROM photos WHERE id='pending'").fetchone()[0]=='pending'
        # Roll back token/classification/link writes together if association fails.
        before = snapshot('pending')
        with patch.object(P,'_apply_photo_links',side_effect=RuntimeError('injected failure')):
            r=P.govern_all(c,use_vision=False,batch_id='b')
        assert r['failed']==1 and snapshot('pending')==before
        # A stop before committing the current photo also retains previous data.
        event = Event()
        def stopping(path, **kwargs):
            event.set()
            return {'texts':[{'t':B,'c':.99}]}
        mock.run_photo=stopping
        r=P.govern_all(c,use_vision=False,batch_id='b',retry_failed=True,stop_event=event)
        assert r['stopped'] and r['done']==0 and snapshot('pending')==before,r
        mock.run_photo=fake
        photo('backfill',old=False)
        mode['result']={'error':'decode failed'}
        r=P.ocr_backfill(c,batch_id='b')
        assert r['done']==1 and r['failed']==1 and r['ok']==0 and r['error_samples'],r
        mode['result']={'texts':[]}
        r=P.ocr_backfill(c,batch_id='b')
        assert r['ok']==1 and r['empty']==1 and r['failed']==0,r
        cache=json.loads(Path(P.OCR_CACHE_PATH).read_text())
        assert all(not row.get('error') and row['revision']==P.OCR_CACHE_REVISION for row in cache)
        assert '203160000002' in legacy.read_text()
    c.close()
    print('OCR stability PASS')
