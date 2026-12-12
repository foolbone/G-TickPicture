# 项目：G-TickPicture（集刻-采集）

## 环境与跑法
- Flutter App（3.29+Riverpod+drift，minSdk26）+ Web 端 productlib（FastAPI+SQLite+PyInstaller 绿色包，`tools/productlib/`）。细节看当日 daily log。
- Flutter `D:\dev\flutter`；SDK `D:\dev\Android\SDK`；JDK21；flutter 一律经 `tools/run_unsandboxed.ps1`（只认 `EXIT=` 行）。Python `C:/Users/Bone/.workbuddy/binaries/python/versions/3.13.12/python.exe`。
- productlib 三实例：主装 `D:\集刻产品库`、验证测试版 `D:\集刻产品库_验证测试版`、dev 源码本仓库（`productlib/data`）。**绿色包默认端口 8765**（`server.py --port default=8765`），被占才依次往后挪 → 主装平时就在 8765，8766/8767 是「8765 被验证测试版占着」时才出现；端口避让在 exe 内，脚本不再重复探测。
- **沙箱留不住常驻服务**：拉活+校验写同一条命令，常驻只能用户双击（`启动产品库_dev.cmd` / `升级助手.cmd`）。**长任务一律后台**（前台会被 600s 回收）。
- 多会话同工作树：别人的分支切换会把未提交改动卷进 checkpoint 提交 → **小步快提交**，动手前先 `git log`/`git status`。

## 最贵教训：改对了，但用户跑的不是新代码
- **「还是不行」第一件事：查他跑的进程/版本/启动时间**（`/api/ping` 看 version+data_dir；`Get-NetTCPConnection -LocalPort N` → 进程 StartTime）。2026-10-28 实证：8766 是 10/24 的 0.18.15 旧进程，改好的 0.18.22 一行没进去。
- 打包、装验证测试版 ≠ 他在用的实例升级了。改完重启那个实例，再用 `checks/probe_*.py` 只读探针对**正在跑的实例**取一次证：单测/e2e 都跑在隔离库，全绿不代表他那台看得见。

## 核心原则
- 三段式物理隔离（采集→对应→交付）；采集期零智能；归属 itemId 只 AssignService 写。
- 分组：**普通拍摄默认「未分组」**，只有相册导入「一次一组」；`regroupPending` 默认 true 保留旧行为、App 自动入口传 false；补组信号用 `watchPendingAlbumPhotoCount`。
- 照片名 `yyyyMMdd_HHmmss_000NN.jpg`（时间戳=快门、末段=会话序号）是连拍第一手判据：同件货 = 同箱号目录 + 秒~分钟窗 + 序号相邻。`import_seq` 是扫描序**禁取邻居**；窗宽按**文件名形态**分档（App 300s / 微信·mtime 1800s，`time_trustworthy()`）不看 `time_src`；k 上限在过滤之后；候选带 `anchor`；改 group_idx 后清 `_cand_cache.json`。

## App 端铁律
- 进下一层 `context.push` 不能 `go`；返回 `canPop ? pop : go`。「按下瞬间干事」用 `Listener.onPointerDown`。
- 交付记录在 `deliveries`，历史包读 `DeliveryRepository.recentByProject`，多卷从 `_第NN卷-共MM卷.zip` 还原，drift 行不外泄 UI。**交付默认不压缩**（`compressPhotos=false`），改默认值要扫测试（靠默认值走路径的用例会假绿）。
- UI 禁 import data/；NewPhoto 无归属；服务不持 BuildContext。
- drift：时间 int 毫秒；改表先 build_runner；迁移幂等（PRAGMA 探测）；`Value.absent()`=跳列、`Value(null)`=清空；confirmGroup 先写 assignments 再改 itemId。
- 拍照：`_capturing` 只锁取帧，落盘入库走 `core/serial_queue.dart`；dispose 前 `await _sink.drain()`；失败走 errorStream 禁静默。性能：IN(...) 分批 400；缩略图原生 PerfBridge；写原图走 isolate；`build()` 禁同步 IO。
- 改 Kotlin 先 `gradlew :app:compileReleaseKotlin`；发版中断续跑 `-Bump none`。
- MediaStore：列名带下划线前缀；分桶禁 GROUP BY；**selection 禁 SQL 表达式/函数**（真机成功却 0 行）——过滤走 cursor 遍历内存。
- `testWidgets` 三坑：FakeAsync 不 flush 真实事件循环（IO/drift await 包 `tester.runAsync`）；`overrideWithValue` 在 pumpWidget 时封对象；mock makeThumbs 必须真写非空文件。

## Web 端（productlib）铁律
- `store.py` 唯一写入口；路径真源 `paths.py`；打包 `build_portable.py --clean`；字面量路由排在 `{pid}` 前，新端点登记 `checks/routes.py`。
- **数字同源**：统计/徽章与列表同一 SQL，慢聚合不挂列表主查询。**facet 计数必须排除自身维度**（数用途只带 kind、数分类只带 usage）。
- **④ 自动值同源**：④ 呈现值必须等于 `loading_report_data(picks=None)`，与候选同池（usage=监装 + `_src_ok` + 排无效 + 同排序）；⑦ 自动组合同补 src 过滤。回归 `sup_auto_base.py` G 组 + 打包实测。
- **async 里 TypeError 是静默的**（rejected promise 不触发 CDP exceptionThrown → 列表空、无报错）：改结构全局搜引用点，取值防御式 `(x || []).length`。
- 报错 `No item with that key` = `sqlite3.Row` 取错列名；顺带查连接是否在 finally 提前 close。
- 试调/健康检查不能复用「会降级」的业务函数（`vision.classify` 吞异常成 None → key 错也报成功），要单写 `vision.probe`，试调选图挑源文件真在的。
- 柜号：`container_id→containers.container_no` 权威 + `batches.container_no` 老库兜底，两路取 max 不相加。
- 部类双口径：预检墙查「组」、监装墙查「照片行」，改部类要组+行事务两写；改回预检要摘组。
- 测试：不写真实库；UI 数据必须真生成 jpg；**入库按内容 hash 去重（同色 PIL 图只进 1 张）**，张数断言会假绿；别断言「各柜之和==总数」。**exit 2 = SKIP**（缺 `9.13 5x40HQ\MIEU2012616.xlsx` 的用例），非零一律当红会连报假失败。
- 报告：每页 6 张（2×3）；**纸型显式设 A4**。④/⑦ 槽位唯一真源 `schema.CONDITION_SLOTS`/`TRUCK_SLOTS`：④ 四槽各 cap1、柜侧槽=带柜号/其他/未分侧并集；⑦ 车头1→带柜号1→**其他侧面2**→空柜3→装柜过程(不限,时间升序)→其他(不限)→**锁门3**（2026-12-12 老板），缺档不留位；老照片只标「柜侧」不用重标。回归 `checks/pkg_verify_slots.py`、`probe_realdata_slots.py`；docx 验图靠解压 `word/media/*` 算平均色。
- **侧面照兜底是双向的**（`schema.TRUCK_MANUAL_EXTRA` + `truck_slot_tags(key, ui)`）：界面可挑池子比报告自动池宽 → 「带柜号」档列未分侧老照片、「其他侧面」档列**标成带柜号的**照片（实测 MRSU2065286 四张全标 no，该档 0 候选、整档不出现）。`items[].auto=false` = 兜底；点它 = 人工确认，写**后端下发的 `confirm_tag`**（本档原生第一个细分，别前端硬编码）。`initSupAuto` 跳过 auto=false；`buildSupSel` 按**原生档优先**归属，否则同张在两档候选里勾会串档（实测「已选 3/1」）。
- **新增细分键必须三处同步**：`schema.SUPERVISION_TAGS`（枚举/报告）→ `frontend/src/lib/core.js` `SUPTAGS`（详情页下拉，漏了只显示原文键名、下拉选不到）→ `web/static/js/drawer.js`（旧页）。前端下拉项 = `SUPTAG_KEYS`，不看后端。
- **监装候选排序 = 报告⑦同尺子：`taken_at ASC`**（2026-10-28 老板「每类按时间顺序，报告也一样」）。但 ④ 代表图仍取**最新**，所以不能再取 `items[0]`（升序后最新在末尾）：后端下发 `auto_pick`，前端 `initSupAuto` 用它；`_items` 的 rows 是同一把尺子的升序，`items[-1]` 才等于旧 DESC 的 `items[0]`。
- 选图 picks `{codes, trucks, conds}`：trucks 缺键=自动、`[]`=明确留空。**柜作业时长**按 `(batch_id, group_idx)` 段算，绝不取全柜 MIN/MAX；净时长=区间并集；零散只看宽段（>12h），文案口径 `core.js`。
- 编码检索：现场记后几位/中间几位 → 精确>后缀>前缀>包含，匹配在 Dart 侧（`domain/search/code_norm.dart`）；`_LOOKS_CODE_RE=^[1-9][0-9A-Z]{7,17}$`，OCR 前缀走 `store.strip_code_prefix`。
- 待关联：只有产品图（0201/0202）进队列，真源 `schema.LINKABLE_KINDS` + usage<>'监装'；UI 写「待关联」。`photo_ignored` ≠ `is_invalid`（忽略只退本次队列，relink 仍捞回），四处 SQL 带 `IFNULL(photo_ignored,0)=0`，缓存戳含忽略维度。
- 分类：`photo_usage` 01 监装/02 预检/03 其他 → `photo_kind` 0201–0205 / `supervision_tag` 0101–0107；键永不变只改文案，编号不上 UI。缓存 `cand_code_map` 内存 TTL + 落盘，戳带逻辑版本号+usage 维度+锁。
- CSS：flex 容器包 img 会裂 → `display:block;line-height:0` + `img{margin:0 auto}`，改前 CDP 量盒模型。
- **功能入口禁止拿数据状态当 v-if/disabled**：入口常驻（无问题退成中性文案），禁用只看「有前置输入 + 是否在忙」；统计失败必须显示原因，不能 catch 静默置 null。
- `readonly database`：强杀后立刻重启，WAL 恢复窗口首条写报一次 readonly，几秒即恢复；持续 500 才是真只读。ESM/CDP：静态检查抓不到运行期环 import，必跑 `cdp_regress`；CDP 打生产端口=旧进程假绿，用 `PL_PORT` 隔离。

## 照片导入落地（2026-10-27/28 两连事故）
- **照片唯一去处 `data/origin/`**；`uploads/zips`、`uploads/<id>` 都是临时目录、导完即删。
- **绝不用「源在不在 data 内」判生命周期**（临时目录也在库里 → 不复制 → path 指向马上被删的目录 → 整批打不开）：必须显式 `force_copy=True`；`copy_failed` 时**禁止删**临时目录。解压目录名=压缩包名（不带 uuid，同名才加 `_2`）；网页上传同款，origin 下 `网页上传_日期/`。
- **收尾删除绝不能弄崩服务**：`shutil.rmtree(ignore_errors=True)` 只压 OSError，压不住 `SystemExit`（运行环境安全垫会抛）→ 2026-10-28 导 218 张后进程被杀、请求失联（导入其实成功了）。一律走 `_rmtree_quiet()`（接 BaseException）。回归 `tests/cleanup_guard.py`。
- 原生 `<input type="file">` 必须自己造「清除」（清变量不影响 DOM 值、同文件重选不触发 change → 「选过就锁死、重开还挂着」），清时 `input.value=''`。包里没图片要 400 明说「没找到图片」，不能因 `all_duplicate` 谎报「均已存在」。
- 回归：`tests/zip_import.py`、`checks/cdp_vue_import_zip.py`（真浏览器）、`checks/pkg_verify_zip.py`（打包版）。

## App 系统相机收图（v2 = 同步契约 + 拉模式）
- launchSession 相机返回后同步收首批（≤2s）随结果返回；晚到的 Dart 每 700ms `collectLate` 拉差集（changed=true 修复重拷）；连续 3 空轮且 ≥5s 或 30s 收口；`endCollect` 释放（120s 自清）。**无推送、无会话状态机**；结局 missed 必须明说。
- **媒体库来源免 EOI**（`IS_PENDING=0` 即写完；EOI 末 16 字节窗会把带私有数据段的三星 SEF JPEG 永久否决；fs 来源保留 EOI、尾窗 512 字节）——宽容比误杀安全。`collectLate` 差集必须含媒体库增量。
- `onActivityResult` 对称分支清理必须成对审查（漏清 pendingResult → 之后永远 ALREADY_RUNNING）。ingest：`move:false`、`galleryMirror:false`；一次性服务 `dispose(awaitDerived:false)`；并发 3 且前置 startSession；进程被杀靠 SP(`syscam_pending`) + `recoverSession` 全量重收、按 source_path 去重。
- diag 三数（媒体库 可用/快照/fs）+ EOI 豁免张数落「关于」。native→Dart 反向 invoke 必须主线程。**卓易通（鸿蒙 NEXT 兼容层）不支持**。
- Kotlin：跨线程上下文先捕获局部变量；`map[k]?["x"]` 非法（用 `.get()`）；`val x = try { if (c) continue } catch` 报「if 缺 else」。

## 版本管理与打包
- `tools/release.ps1 -Bump`（内部已调 run_unsandboxed）；六道门禁；密钥不入库；App tag `v0.x`、productlib 用 `pl-v`。
- **接打包先核对基线**：`git tag --sort=-creatordate | head` 与 `app/pubspec.yaml` 同代（曾在 v0.24.19 快照上构建，覆盖 v0.25~0.27 共 30 文件/1400 行）→ **不一致先问以哪个为准**。中止后先回滚 pubspec 再重发；构建在版本号写入之后；`-CommitPaths` 别用宽目录。
- **打包版验证铁律**：源码全绿 ≠ 打包版能跑。三坑：① 程序**目录**含中文 → PyInstaller `Could not load embedded PKG archive`（复制到纯 ASCII 目录）；② `http_proxy=127.0.0.1:9752` 代理 localhost → 502（脚本 pop proxy + `ProxyHandler({})`，curl `--noproxy '*'`）；③ 沙箱留不住常驻进程。
- 升级验证测试版：data 在程序目录内（exe 同级 `data/`），整目录改名前先把 data 挪回新目录，否则新程序起来是空库。
- 命名：产品库/照片库/柜作业；`标准产品库` 是真实目录名永别改。
