"""Release gate: exercise the actual launcher in an isolated, disposable data directory."""
import argparse
import io
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from zipfile import ZipFile

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT))
CODE = "203160000004"


def run(exe):
    import httpx
    with tempfile.TemporaryDirectory(prefix="gtick-release-smoke-") as tmp:
        data = Path(tmp) / "data"
        os.environ["PL_HOME"] = str(data)
        os.environ.pop("PL_DB", None)
        from tools.productlib import store
        c = store.connect()
        cid = store.create_container(c, "GTICK-SMOKE")["id"]
        store.upsert_products(c, [{"code": CODE, "name": "Synthetic label"}])
        for kind in ("photos", "checklist"):
            c.execute("INSERT INTO batches(id,kind,created_at,container_id) VALUES (?,?,?,?)",
                      (kind, kind, store.now_iso(), cid))
        c.execute("INSERT INTO checklist_rows(batch_id,seq,code,code_norm,name,created_at) "
                  "VALUES ('checklist',1,?,?,?,?)", (CODE, CODE, "Synthetic label", store.now_iso()))
        fixture_dir = Path(__file__).parent / "fixtures"
        files = sorted(fixture_dir.glob("*.jpg"))
        assert len(files) == 4, "four synthetic OCR fixtures required"
        origin = data / "origin"
        origin.mkdir(exist_ok=True)
        for p in files:
            shutil.copyfile(p, origin / p.name)
            c.execute("INSERT INTO photos(id,file,path,batch_id,created_at,photo_kind,govern_state) "
                      "VALUES (?,?,?,'photos',?,'label','pending')",
                      (p.stem, p.name, "origin/" + p.name, store.now_iso()))
        c.commit()
        c.close()

        cmd = [str(exe)] if exe else [sys.executable, str(ROOT / "tools/productlib/run_server.py")]
        cwd = exe.parent if exe else ROOT
        env = dict(os.environ, PYTHONUTF8="1")
        # A successful and failing upgrade path must have the correct process exit status.
        good = subprocess.run(cmd + ["--upgrade", "--dry-run"], cwd=cwd, env=env,
                              capture_output=True, timeout=60)
        assert good.returncode == 0, good.stderr.decode("utf-8", "replace")
        missing = subprocess.run(cmd + ["--upgrade", "--data", str(Path(tmp) / "missing")],
                                 cwd=cwd, env=env, capture_output=True, timeout=60)
        assert missing.returncode != 0, "invalid upgrade reported success"

        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            port = s.getsockname()[1]
        log_file = Path(tmp) / "service.log"
        with log_file.open("wb") as log:
            proc = subprocess.Popen(cmd + ["--port", str(port), "--no-browser"],
                                    cwd=cwd, env=env, stdout=log, stderr=subprocess.STDOUT)
            try:
                with httpx.Client(base_url=f"http://127.0.0.1:{port}", timeout=90, trust_env=False) as h:
                    deadline = time.monotonic() + 60
                    while True:
                        if proc.poll() is not None:
                            raise RuntimeError("service exited before ready")
                        try:
                            info = h.get("/api/ping", timeout=2).raise_for_status().json()
                            break
                        except (httpx.HTTPError, ValueError):
                            if time.monotonic() >= deadline:
                                raise RuntimeError("service startup timed out")
                            time.sleep(.4)
                    assert info["version"] == "0.18.29", info
                    assert info["mode"] == ("frozen" if exe else "dev"), info
                    assert Path(info["data_dir"]).resolve() == data.resolve(), info
                    h.get("/data-health").raise_for_status()
                    html = h.get("/app/").raise_for_status().text
                    assets = re.findall(r'(?:src|href)="(/app/assets/[^"]+)"', html)
                    assert assets, "Vue build assets missing"
                    for asset in assets:
                        h.get(asset).raise_for_status()
                    h.get("/").raise_for_status()
                    for p in files:
                        result = h.post("/api/photos/" + p.stem + "/regovern", json={"mode":"ocr"})
                        assert result.status_code == 200, result.text
                        assert result.json()["ocr_ok"] and result.json()["tokens_n"], result.text
                        print("OCR", p.name, result.json()["tokens_n"], flush=True)
                    con = store.connect()
                    try:
                        for p in files:
                            assert con.execute("SELECT 1 FROM ocr_tokens WHERE photo_id=? AND raw_text=?",
                                               (p.stem, CODE)).fetchone(), p.name
                            assert con.execute("SELECT 1 FROM links WHERE photo_id=? AND code_norm=?",
                                               (p.stem, CODE)).fetchone(), p.name
                    finally:
                        con.close()
                    report = h.post("/api/report/loading-docx", json={
                        "container_id":cid,"picks":{"codes":{CODE:["upright"]}}
                    }).raise_for_status().json()
                    doc = h.get(report["download"]).raise_for_status().content
                    with ZipFile(io.BytesIO(doc)) as z:
                        assert z.read("word/document.xml").count(b"<w:drawing>") == 1
                    print("PASS launcher, isolated DB, health, Vue assets, 4-direction real OCR, single-image DOCX", flush=True)
            except Exception:
                log.flush()
                print(log_file.read_text(encoding="utf-8", errors="replace")[-8000:])
                raise
            finally:
                proc.terminate()
                try:
                    proc.wait(timeout=15)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--exe", type=Path)
    a = ap.parse_args()
    run(a.exe.resolve() if a.exe else None)
