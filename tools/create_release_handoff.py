"""Create data-free, checksummed build handoffs. No cross-platform EXE/APK claims."""
from datetime import datetime
import hashlib
from pathlib import Path
import shutil
import tempfile
from zipfile import ZipFile, ZIP_DEFLATED

ROOT = Path(__file__).resolve().parents[1]
STAMP = datetime.now().strftime("%Y%m%d_%H%M%S")
OUTPUT = ROOT / "dist" / ("交付_" + STAMP)
EXCLUDE_DIRS = {".git", ".dart_tool", ".gradle", ".idea", ".vscode", "build", "dist",
                "node_modules", "__pycache__", ".venv", ".venv-win"}
EXCLUDE_NAMES = {".DS_Store", "key.properties", "local.properties", "vision.json"}
EXCLUDE_EXT = {".db", ".sqlite", ".sqlite3", ".db-wal", ".db-shm", ".jks", ".keystore",
               ".apk", ".aab", ".pyc", ".log", ".pfx", ".p12", ".pem", ".key"}


def allowed(rel):
    return (not any(p in EXCLUDE_DIRS for p in rel.parts[:-1])
            and rel.name not in EXCLUDE_NAMES and rel.suffix.lower() not in EXCLUDE_EXT
            and not rel.name.startswith(".env"))


def copy(src, stage, rel=None):
    dest = stage / (rel or src.relative_to(ROOT))
    if src.is_dir():
        for f in sorted(src.rglob("*")):
            if f.is_file() and not f.is_symlink() and allowed(f.relative_to(src)):
                target = dest / f.relative_to(src)
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(f, target)
    elif src.is_file():
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src, dest)
    else:
        raise FileNotFoundError(src)


def sha(p):
    with p.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def write(stage, rel, text, crlf=False):
    p = stage / rel
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_bytes(text.replace("\n", "\r\n").encode("ascii") if crlf else text.encode("utf-8"))


def zip_stage(stage, filename):
    files = [p for p in stage.rglob("*") if p.is_file()]
    for p in files:
        assert allowed(p.relative_to(stage)), p
    write(stage, "SHA256SUMS.txt", "".join(
        f"{sha(p)}  {p.relative_to(stage).as_posix()}\n" for p in sorted(files)))
    path = OUTPUT / filename
    with ZipFile(path, "x", ZIP_DEFLATED, compresslevel=6) as z:
        for p in sorted(stage.rglob("*")):
            if p.is_file():
                z.write(p, (Path(stage.name) / p.relative_to(stage)).as_posix())
    with ZipFile(path) as z:
        assert z.testzip() is None
        prefix = stage.name + "/"
        manifest = z.read(prefix + "SHA256SUMS.txt").decode("utf-8")
        for line in manifest.splitlines():
            h, name = line.split("  ", 1)
            assert hashlib.sha256(z.read(prefix + name)).hexdigest() == h, name
        assert len(z.namelist()) == len(manifest.splitlines()) + 1
    digest = sha(path)
    path.with_suffix(".zip.sha256").write_text(f"{digest}  {filename}\n", encoding="utf-8")
    print(f"{path.name}: {path.stat().st_size:,} bytes; {len(files)} files; CRC & SHA256 OK", flush=True)


def windows(stage):
    base = ROOT / "tools/productlib"
    for f in base.glob("*"):
        if f.is_file() and f.suffix in {".py", ".spec", ".cmd", ".ps1", ".txt"}:
            copy(f, stage)
    for d in ("routes", "web", "web-app-dist", "models", "frontend"):
        copy(base / d, stage)
    # Only synthetic, standalone build gates; no migrated customer/sample assets.
    for f in ("association_report.py", "stability_upgrade.py", "ocr_rotation.py",
              "ocr_stability.py", "duplicate_inherit.py"):
        copy(base / "tests" / f, stage)
    copy(base / "checks/package_smoke.py", stage)
    copy(base / "checks/fixtures", stage)
    for f in ("build_library.py", "pc_ocr_probe.py"):
        copy(ROOT / "tools" / f, stage)
    copy(ROOT / "app/android/app/src/main/assets/ppocr", stage)
    copy(ROOT / "doc/升级说明.md", stage)
    write(stage, "构建Windows绿色包.cmd", r"""@echo off
setlocal
cd /d "%~dp0"
call tools\productlib\build_windows.cmd --prebuilt
set "RC=%ERRORLEVEL%"
if not "%RC%"=="0" echo Build failed. No verified green ZIP was released.
pause
exit /b %RC%
""", crlf=True)
    write(stage, "构建说明.txt", """集刻产品库 0.18.29 — Windows x64 构建交付包
本 ZIP 是源码构建交付包，不是已经生成的 EXE 绿色包。当前 Mac 无法原生生成 Windows EXE。

1. 将 ZIP 解压到一台联网的 Windows 10/11 x64 电脑的独立目录。
2. 安装 64 位 CPython 3.11（推荐），勾选 Python Launcher。3.12/3.13 也可尝试，实际依赖安装和测试必须通过。
3. 双击“构建Windows绿色包.cmd”。使用本包已编译的 Vue 前端，通常无需安装 Node.js。
   如需重新编译前端，在有 Node.js/npm 的机器上直接运行 tools\\productlib\\build_windows.cmd（不带 --prebuilt）。
4. 脚本会创建独立环境并下载依赖，运行回归测试、真实 OCR 与报告测试，再冻结成 EXE。
   冻结版实际启动并通过 OCR、页面和报告测试后，才会生成 dist\\日期时间\\集刻产品库_绿色包_0.18.29_日期时间.zip。
   若失败，保留日志/目录，不要手工绕开测试或把构建目录当成发布包。
5. 在另一独立目录解压真正的绿色包，先验证空库，然后停旧程序，把完整旧 data 副本移到新版目录进行升级。
   保留旧程序、旧 data 和库外原图。详细见 doc\\升级说明.md。

本包包含编译好的前端、本地 OCR、分类模型及独立合成测试图。
不包含现场数据库、开发数据库、照片库、历史报告、账号密钥、Android 签名密钥或已生成的 EXE。
Windows 依赖版本由构建机解析；冻结版测试通过后会写 BUILD_INFO.txt 记录版本。
""")


def android(stage):
    copy(ROOT / "app", stage)
    copy(ROOT / "doc/升级说明.md", stage)
    write(stage, "构建Android正式APK.cmd", r"""@echo off
setlocal
cd /d "%~dp0app" || exit /b 1
if not exist android\key.properties (
  echo Missing original release signing configuration. See build instructions.
  pause
  exit /b 1
)
call flutter pub get --enforce-lockfile || goto fail
call flutter test || goto fail
call flutter build apk --release --no-pub || goto fail
echo APK: app\build\app\outputs\flutter-apk\app-release.apk
echo Compare signing certificate and versionCode with installed app before upgrade.
pause
exit /b 0
:fail
echo Release build or tests failed. Do not distribute.
pause
exit /b 1
""", crlf=True)
    write(stage, "build_android_release.sh", """#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/app"
if [[ ! -f android/key.properties ]]; then
  echo "Missing original release signing configuration. See build instructions." >&2
  exit 1
fi
flutter pub get --enforce-lockfile
flutter test
flutter build apk --release --no-pub
echo "APK: app/build/app/outputs/flutter-apk/app-release.apk"
echo "Compare signing certificate and versionCode with installed app before upgrade."
""")
    write(stage, "构建说明.txt", """集刻 Android 采集端 1.6.1+75 — 正式 APK 源码构建交付包
本 ZIP 不是 APK。当前 Mac 离线缓存缺少 flutter_launcher_icons 0.14.3 对应依赖和 Gradle 8.10.2，原依赖解析未通过。未降级依赖、未改签名，也没有生成可安装 APK。

使用原项目兼容的 Flutter、Android SDK、JDK 17 与网络环境。
在受信任的构建机配置原正式签名（app/android/key.properties 及原 keystore），不要新建 debug 或其他签名代替。
本交付包没有签名私钥、密码和本机 local.properties。原项目本地已有签名材料，须由维护人员按旧正式版本配置使用。
Windows 双击“构建Android正式APK.cmd”；Mac/Linux 在终端运行 bash build_android_release.sh。
脚本执行锁文件依赖解析、Flutter 测试及正式签名 release 构建。产物 app/build/app/outputs/flutter-apk/app-release.apk。
现有包名 com.gtick.g_tick_picture，版本 1.6.1+75。发布前使用 apksigner verify --print-certs 对比旧正式 APK 的签名证书，并确认版本码严格高于客户现场版本。
若签名、包名或版本码不匹配，停止升级，禁止卸载客户旧应用来规避。
升级前独立备份手机数据库、相册原图并验证备份可恢复。详见 doc/升级说明.md。
""")


if __name__ == "__main__":
    OUTPUT.mkdir(parents=True, exist_ok=False)
    with tempfile.TemporaryDirectory(prefix="handoff-", dir=OUTPUT) as tmp:
        for name, fn, filename in (
            ("G-Tick-Windows-0.18.29", windows, "集刻产品库_Windows构建交付包_0.18.29.zip"),
            ("G-Tick-Android-1.6.1-75", android, "集刻采集端_Android构建交付包_1.6.1_75.zip"),
        ):
            stage = Path(tmp) / name
            stage.mkdir()
            fn(stage)
            zip_stage(stage, filename)
    print("OUTPUT:", OUTPUT, flush=True)
