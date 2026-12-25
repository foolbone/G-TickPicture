"""隔离验证升级回滚、停止治理、同名照片、分卷及历史报告。"""
import json
import os
from pathlib import Path
import sqlite3
import sys
import tempfile
import threading
from unittest.mock import patch

from PIL import Image

sys.path.insert(0, str(Path(__file__).resolve().parents[3]))
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    data = root / 'data'
    os.environ['PL_HOME'] = str(data)
    os.environ.pop('PL_DB', None)
    from tools.productlib import store, pipeline, upgrade, health
    from tools.productlib.routes.photos import _delivery_meta
    from fastapi import HTTPException

    db = data / 'productlib.db'
    c = store.connect()
    cid = store.create_container(c, 'CTN1')['id']
    code = '203160000002'
    store.upsert_products(c, [dict(code=code, name='A')])
    src = root / 'delivery'
    for i in ('101', '102'):
        file = src / '预检' / i / 'same.jpg'
        file.parent.mkdir(parents=True)
        Image.new('RGB', (320, 320), (int(i) * 2, 50, 100)).save(file)
    manifest = {'unmatched': [{'fileName': '预检/'+i+'/same.jpg','carton':i}
                              for i in ('101', '102')],
                'volume': {'index': 1, 'total': 2, 'photoCount': 2},
                'collaboration': {'packageId': 'test<test>'}}
    (src / 'manifest.json').write_text(json.dumps(manifest))
    meta, _ = _delivery_meta(src, 2)
    try:
        _delivery_meta(src, 1)
    except HTTPException as e:
        assert e.status_code == 400
    else:
        raise AssertionError('卷内数量错误')
    assert {r[1] for r in store.scan_standard_folder(str(src))} == {'101','102'}
    result = store.import_standard_folder(c, str(src), container_id=cid, force_copy=True)
    assert result['added'] == 2
    bid = result['containers'][0]['batch_id']
    c.execute('INSERT INTO delivery_volumes VALUES (?,?,?,?,?)', (bid, *meta))
    for pid, in c.execute('select id from photos').fetchall():
        store.link(c, code, pid, 'auto_vision')
    stop = threading.Event()
    stop.set()
    pipeline.govern_all(c, reset=True, stop_event=stop, use_ocr=False, use_vision=False)
    assert c.execute('SELECT count(*) FROM links').fetchone()[0] == 2
    doc = health.page(db)
    assert '历史模型自动关联' in doc and 'test&lt;test&gt;' in doc
    assert store.report_owner('LOADING REPORT-CNTR#CTN1-B-20261006-1020.docx',
                              {cid:'CTN1','other':'CTN1-B'}) == 'CTN1-B'
    c.execute('DROP TABLE auto_link_blocks')
    c.commit()
    def fail(con, before):
        con.execute('DELETE FROM links')
        raise ValueError('injected')
    with patch.object(upgrade, '_check_upgrade', side_effect=fail):
        failed = upgrade.auto_upgrade(str(data))
        assert failed['failed'] and 'injected' in failed['error']
    assert store.needs_migration(str(db))
    assert c.execute('SELECT count(*) FROM links').fetchone()[0] == 2
    ok = upgrade.auto_upgrade(str(data))
    assert ok['needed'] and not ok['failed']
    with sqlite3.connect(Path(ok['backup'])/'productlib.db') as old:
        assert old.execute('SELECT count(*) FROM links').fetchone()[0] == 2
    assert not upgrade.auto_upgrade(str(data))['needed']
    c.close()
    from tools.productlib.server import app
    from fastapi.testclient import TestClient
    from io import BytesIO
    from zipfile import ZipFile
    with TestClient(app) as client:
        assert '交付卷登记不全' in client.get('/data-health').text
        manifest['volume'].update(index=2, photoCount=1)
        buf = BytesIO()
        with ZipFile(buf, 'w') as z:
            z.writestr('manifest.json', json.dumps(manifest))
            z.write(file, '预检/103/different.jpg')
        res = client.post('/api/photos/import-zip', data={'container_id':cid},
                          files={'file': ('sample.zip', buf.getvalue(), 'application/zip')})
        assert res.status_code == 200 and res.json()['added'] == 1, res.text
        assert '交付卷登记不全' not in client.get('/data-health').text
    print('PASS')
