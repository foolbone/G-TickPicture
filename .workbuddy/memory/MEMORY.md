# 项目：G-TickPicture（集刻-采集）

## 环境与跑法
- Flutter App（3.29 + Riverpod + drift，minSdk26）+ Web 端 productlib（FastAPI + SQLite + PyInstaller 绿色包，`tools/productlib/`）。细节看当日 daily log。
- Flutter `D:\dev\flutter`；SDK `D:\dev\Android\SDK`；JDK21；flutter 一律经 `tools/run_unsandboxed.ps1`（只认输出里的 `EXIT=` 行）。
- Python `C:/Users/Bone/.workbuddy/binaries/python/versions/3.13.12/python.exe`。
- productlib 三个实例：主装 `D:\集刻产品库`（exe，8766/8767）、验证测试版 `D:\集刻产品库_验证测试版`（8765）、**dev 源码 `D:\G-TickPicture`（8766，老板实际在用，data=`productlib/data`，5697 张）**。端口避让做在 exe 内。
- **沙箱留不住常驻服务**（schtasks 拉黑 / Start-Process 被挡 / nohup 随会话回收）：拉活+校验必须写在同一条命令里；常驻只能用户双击 —— dev 用 `启动产品库_dev.cmd`，现场用 `启动产品库.cmd` / `升级助手.cmd`。
- 多会话同工作树：别人的分支切换会把未提交改动卷进 checkpoint 提交（2026-10-22 实证）→ **小步快提交**，动手前 `git log`/`git status` 确认 HEAD 没被换。

## 最高频翻车：改对了，但用户跑的不是新代码
- **用户说「还是不行」时，第一件事查他跑的是哪个进程、什么版本、几点启动**：`/api/ping` 看 version+data_dir；`Get-NetTCPConnection -LocalPort N` → `Get-Process` 看 StartTime。2026-10-28 实证：8766 挂着 10/24 22:28 起的 0.18.15 旧进程，改好的 0.18.22 一行没进去，老板 06:32/06:34 连导两次、424 张全坏。
- 打包、装验证测试版 **都不等于** 他手上那个实例升级了。改完必须重启他实际在用的那个。

## 核心原则
- 三段式物理隔离（采集→对应→交付）；采集期零智能；归属 itemId 只 AssignService 写。
- 分组：**普通拍摄默认留「未分组」**，只有相册导入「一次一组」；`regroupPending` 默认 true 保留旧行为，App 自动入口一律传 false；自动补组信号用 `watchPendingAlbumPhotoCount`（只算 album）。
- 照片命名 `yyyyMMdd_HHmmss_000NN.jpg` 是连拍第一手判据（时间戳=快门、末段=会话序号），交付结构 `预检/<箱号>/xxx.jpg`：同件货 = 同箱号目录 + 秒~分钟时间窗 + 序号相邻。`import_seq` 是扫描序、跨箱号跳跃，禁取邻居；时间窗按**文件名形态**分档（App 命名 300s、微信/mtime 1800s，看 `time_trustworthy()`），不看 `time_src`；k 条上限必须在过滤之后；候选函数带 `anchor`。
- `group_idx` 改口径后清 `_cand_cache.json`（缓存戳不含该维度）。

## App 端铁律
- **进下一层必须 `context.push` 不能 `go`**（go 替换栈，系统返回直接退 App）；返回按钮 `canPop ? pop : go` 兜底。
- 交付记录在 `deliveries`，历史包读 `DeliveryRepository.recentByProject`，多卷从 `_第NN卷-共MM卷.zip` 还原，drift 行不外泄 UI。
- **交付默认不压缩**（`ExportOptions.compressPhotos=false`）；改默认值要扫所有测试——靠默认值走路径的用例会假绿。
- UI 禁 import data/；NewPhoto 无归属；服务不持 BuildContext。
- drift：时间 int 毫秒；改表先 build_runner；迁移幂等（PRAGMA 探测）；`Value.absent()`=跳列、`Value(null)`=清空；confirmGroup 先写 assignments 再改 itemId。
- 拍照流水线：`_capturing` 只锁取帧，落盘入库走 `core/serial_queue.dart`；dispose 前 `await _sink.drain()`；失败走 errorStream 禁静默。
- 「按下瞬间干事」用 `Listener.onPointerDown`（onTapDown 被手势竞技场吞）。
- 改 Kotlin 先 `gradlew :app:compileReleaseKotlin`；发版中断续跑 `-Bump none`。
- 性能：IN(...) 分批 400；缩略图原生 PerfBridge；写原图走 isolate；`build()` 禁同步 IO。
- MediaStore：列名带下划线前缀（`_display_name`）；分桶禁 GROUP BY；**selection 禁 SQL 表达式/函数**（真机返回成功却 0 行）——过滤一律 cursor 遍历内存。
- `testWidgets` 三坑：FakeAsync 不 flush 真实事件循环（IO/drift await 要包 `tester.runAsync`）；`overrideWithValue` 在 pumpWidget 时封对象；mock makeThumbs 必须真写非空文件。

## Web 端（productlib）铁律
- `store.py` 唯一写入口；路径真源 `paths.py`；打包 `build_portable.py --clean`。
- **数字同源**：统计/徽章与列表共用同一 SQL；慢聚合不挂列表主查询。
- **④ 自动值同源**：④呈现的值必须等于 `loading_report_data(picks=None)`，与候选**同一个池子**（usage=监装 + `_src_ok` + 排无效 + 同排序）；⑦ 自动组合同样补 src 过滤。回归 `sup_auto_base.py` G 组 + 打包实测。
- **facet 计数必须排除自身维度**（数用途只带 kind、数分类只带 usage），否则选了一项其余全消失。
- **async 里 TypeError 是静默的**（rejected promise 不触发 CDP exceptionThrown → 列表空、无报错）：改结构要全局搜引用点，取值防御式 `(x || []).length`。
- 报错 `No item with that key` = `sqlite3.Row` 取错列名（SELECT 里没这列）；顺带查连接是否在 finally 提前 close。
- 试调/健康检查端点不能复用「会降级」的业务函数（`vision.classify` 把异常吞成 None → key 错也报成功），要单写 `vision.probe`；试调选图要挑源文件真在的。
- 柜号：`container_id → containers.container_no` 权威 + `batches.container_no` 老库兜底，两路命中取 max 不相加。
- 路由：字面量端点排在 `{pid}`/`{cid}` 前；新端点登记 `checks/routes.py`。
- 部类双口径：预检墙查「组」、监装墙查「照片行」，改部类必须组+行事务两写；改回预检要摘组。
- 测试：不写真实库；UI 数据必须真生成 jpg；**入库按内容 hash 去重——同色 PIL 图只进 1 张**，张数断言会假绿；别断言「各柜之和==总数」。
- **单测 exit 2 = SKIP 不是失败**：缺真实清单（`9.13 5x40HQ\MIEU2012616.xlsx`）的用例设计为 exit 2；真绿口径 = 40 PASS + 3 SKIP + 0 FAIL。
- docx 验图：解压 `word/media/*` 算 1x1 平均色（纯色 fixture，R 通道 seed 区分，TOL=12）——④/⑦ 出了哪几张的强证据。
- 报告：每页 6 张（2×3）；**纸型必须显式设 A4**（python-docx 默认 Letter）。
- 报告 ④/⑦ 槽位唯一真源 `schema.CONDITION_SLOTS` / `TRUCK_SLOTS`：④ 四槽各 cap1、柜侧槽 = 带柜号/其他侧面/未分侧三档并集；⑦ 固定叙事 车头1 → 带柜号1 → **其他侧面2** → 空柜3 → 装柜过程(不限,时间升序) → 其他(不限) → 锁门1，缺档不留位。**老照片只标「柜侧」不用重标**。cap 只有这一处，两个前端都从接口读。回归 `checks/pkg_verify_slots.py`（22 项）、`checks/probe_realdata_slots.py`。
- 选图 picks：`{codes, trucks, conds}`；trucks 缺键=自动、`[]`=明确留空。
- **柜作业时长**按 `(batch_id, group_idx)` 作业段算，绝不取全柜 MIN/MAX；净时长=段区间并集；零散只看宽段（单段>12h）。文案口径 `core.js`。
- 编码检索：现场记后几位/中间几位 → matchKind 精确>后缀>前缀>包含，匹配在 Dart 侧（`domain/search/code_norm.dart`）。编码形态：`_LOOKS_CODE_RE = ^[1-9][0-9A-Z]{7,17}$`，OCR 前缀走 `store.strip_code_prefix`。
- 待关联口径：只有产品图（0201/0202）进队列，真源 `schema.LINKABLE_KINDS` + usage<>'监装'；UI 写「待关联」。
- `photo_ignored` ≠ `is_invalid`：忽略只退本次队列，relink 仍捞回；改队列口径时四处 SQL 都要带 `IFNULL(photo_ignored,0)=0`，缓存戳含忽略维度。
- 分类体系：`photo_usage` 01 监装/02 预检/03 其他 → `photo_kind` 0201–0205 / `supervision_tag` 0101–0107；键永不变，只改显示文案；编号不上 UI。
- 性能缓存：`cand_code_map` 内存 TTL + 落盘 `_cand_cache.json`，内容戳带逻辑版本号 + usage 维度 + 锁；invalidate 同步清盘。
- CSS：flex 容器包 img 会裂——容器高度跟图走时用 `display:block;line-height:0` + `img{margin:0 auto}`，改前用 CDP 量盒模型。
- **功能入口禁止用数据状态当 v-if/disabled**（2026-10-23 两连翻车）：入口常驻（没问题时退成中性文案），禁用只看「有前置输入 + 是否在忙」；统计失败必须显示原因，不能 catch 静默置 null。
- **界面验完要对「正在跑的实例」再取一次证**：单测/e2e 都跑在隔离库，全绿不代表用户那台看得见 —— 用 `checks/probe_*.py` 只读探针（js 名/接口/DOM/JS 异常/截图）。
- `readonly database`：强杀后立刻重启，WAL 恢复窗口首条写报一次 readonly，等几秒即恢复；持续 500 才是真只读。
- ESM/CDP：静态检查抓不到运行期环 import，必跑 `cdp_regress`；CDP 打 8765 = 旧进程假绿，用 `PL_PORT` 隔离；ES module 函数不挂 window。

## 照片导入落地（2026-10-27/28 事故，最贵的一课）
- **照片唯一去处 = `data/origin/`**。`uploads/zips`、`uploads/<id>` 都是**临时目录，导完即删**。
- **绝不能用「源在不在 data 内」判断生命周期**：临时目录也在库里 → 不复制 → path 指向马上被删的目录 → 整批打不开。必须显式 `force_copy=True`（`import_standard_folder` / `add_photos`），复制失败（`copy_failed`）时**禁止删临时目录**。
- 解压目录名 = 压缩包名（不带 uuid），否则批次名「标准采集-aff5bae3」、origin 目录都认不出；同名包才加 `_2`。
- 网页多文件上传同款：`force_copy` + origin 下 `网页上传_日期/`。
- 原生 `<input type="file">` 必须自己造「清除」：清变量不影响 DOM 显示值，同文件重选不触发 change —— 症状「选过就锁死、关掉重开还挂着」，清时 `input.value=''` 一起清。
- 包里没图片要明确 400「没找到图片」，不能因 `all_duplicate=True` 谎报「均已存在」。
- 回归：`tests/zip_import.py`（14 项）、`checks/pkg_verify_zip.py`（8 项，打包版）、`checks/cdp_vue_import_zip.py`（16 项，真浏览器）。

## App 端系统相机收图（v2 = 同步契约 + 拉模式）
- launchSession 相机返回后同步收首批（≤2s）随结果返回；晚到的 Dart 每 700ms 调 `collectLate` 拉差集（changed=true 走修复重拷）；连续 3 空轮且 ≥5s 或 30s 上限收口；`endCollect` 释放（120s 自清兜底）。**无推送、无会话状态机**；结局 missed 必须明说。
- **媒体库来源免 EOI**：`IS_PENDING=0` 就是写完信号；EOI 末 16 字节窗会把带私有数据段（三星 SEF）的 JPEG 永久否决；fs 来源保留 EOI 但尾窗 512 字节。交早了有 changed 兜底 —— 宽容比误杀安全。
- `collectLate` 差集必须含媒体库增量，不能只看 fs 扫描。
- `onActivityResult` 对称分支的清理必须成对审查：漏清 pendingResult → 之后所有 launch 永远 ALREADY_RUNNING。
- diag 三数口径（媒体库 可用/快照/fs）+ EOI 豁免张数随 launchSession 回传落「关于」，现场截图即可定位。
- ingest：`move:false`、`galleryMirror:false`；一次性服务 `dispose(awaitDerived:false)`；并发上限 3 且前置 startSession。
- 进程被杀恢复：收图三要素写原生 SP(`syscam_pending`)，启动 `recoverSession` 全量重收，DB 账本按 source_path 过滤防重复。
- native→Dart 反向 invoke 必须主线程（`dispatchPlatformMessage` 有硬断言）。
- **卓易通（鸿蒙 NEXT 兼容层）不支持**：相机桥写不进 App 私有目录。
- Kotlin：跨线程上下文先捕获局部变量；`map[k]?["x"]` 非法（用 `.get()`）；`val x = try { if (c) continue } catch` 报「if 缺 else」。

## 版本管理与打包
- `tools/release.ps1 -Bump`（内部已调 run_unsandboxed）；六道门禁；签名密钥不入库；tag App 端 `v0.x`、productlib 用 `pl-v`。
- **接打包先核对基线**：`git tag --sort=-creatordate | head` 与 `app/pubspec.yaml` 同代。曾在 v0.24.19 快照上构建，覆盖掉 v0.25~0.27 共 30 文件 /1400 行。**不一致先问以哪个为准。**
- release 中止后先回滚 pubspec 再重发（否则跳号）；构建必须在版本号写入之后；`-CommitPaths` 别用宽目录，提交前看 `git diff --cached --name-only`。
- run_unsandboxed 等待逻辑 = 轮询 OutFile 里的 `EXIT=` 行；禁用「大小稳定+任务状态」启发式；计划任务名固定，只能串行。
- **长任务一律后台**：前台 flutter test 会被 `^C` 杀、PowerShell 跑 release.ps1 会被 600s 回收。
- **打包版验证铁律**：源码全绿 ≠ 打包版能跑。agent 环境三坑：① 程序**目录**含中文 → PyInstaller 报 `Could not load embedded PKG archive`（复制到纯 ASCII 目录）；② 本机 `http_proxy=127.0.0.1:9752` 会代理掉 localhost → 502，脚本 pop proxy + `ProxyHandler({})`、curl 加 `--noproxy '*'`；③ 沙箱留不住常驻进程。
- 升级验证测试版时 data 在程序目录内（exe 同级 `data/`）：整目录改名前先把 data 挪回新目录，否则新程序起来是空库。
- 命名：产品库/照片库/柜作业；`标准产品库` 是真实目录名永别改。
