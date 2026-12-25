"""Same filenames are not evidence; only same-batch identical content may inherit."""
import sys
import tempfile
from pathlib import Path
from PIL import Image

sys.path.insert(0, str(Path(__file__).resolve().parents[3]))
from tools.productlib import store, pipeline

with tempfile.TemporaryDirectory() as td:
    root=Path(td)
    con=store.connect(str(root/'data'/'productlib.db'))
    cid=store.create_container(con,'DUP-CAB')['id']
    for folder,col in [('first','red'),('second','blue')]:
        src=root/folder
        src.mkdir()
        Image.new('RGB',(80,80),col).save(src/'original.jpg')
        (src/'duplicate.jpg').write_bytes((src/'original.jpg').read_bytes())
        store.add_photos(con,str(src),container_id=cid,force_copy=True)
    store.upsert_products(con,[{'code':'203160000002','name':'Red'},{'code':'203160000004','name':'Blue'}])
    rows=con.execute("SELECT * FROM photos ORDER BY batch_id,is_dup").fetchall()
    assert len(rows)==4
    for i in (0,2):
        original, dup=rows[i:i+2]
        assert not original['is_dup'] and dup['is_dup'] and dup['dup_of']==original['file']
        assert original['md5']==dup['md5']
    orig, dup, wrong, wrongdup=rows
    con.execute("UPDATE photos SET govern_state='done',photo_kind='label' WHERE id=?",(orig['id'],))
    store.link(con,'203160000002',orig['id'],'manual',created_by='user')
    # Simulate legacy corrupt filename pointer to another batch.
    con.execute("UPDATE photos SET dup_of=? WHERE id=?",(orig['file'],wrongdup['id']))
    con.commit()
    pipeline.inherit_duplicates(con)
    assert con.execute("SELECT code_norm,source FROM links WHERE photo_id=?",(dup['id'],)).fetchone()[:]==('203160000002','auto_duplicate')
    assert not con.execute("SELECT 1 FROM links WHERE photo_id=?",(wrongdup['id'],)).fetchone()
    assert con.execute("SELECT govern_state FROM photos WHERE id=?",(wrongdup['id'],)).fetchone()[0]=='pending'
    con.close()
print('Duplicate provenance PASS')
