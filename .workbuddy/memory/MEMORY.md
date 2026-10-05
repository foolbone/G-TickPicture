# 项目：G-TickPicture（集刻-采集）

## 定位
仓库预检监装 Android 取证工具：按清单拍照 → 对应货品 → 打包交付。仅 Android（minSdk 26）免登录；Flutter 3.29.0/Dart 3.7.0 + Riverpod + go_router + drift；包名 `g_tick_picture`，applicationId `com.gtick.g_tick_picture`。规模：货品几百件×2张、作业1天、覆盖率≥80%。

## 核心原则（v3.1 + M6/M7）
- 三段式（采集→对应→交付）物理隔离；采集期零智能（禁 OCR/联网/弹窗）。
- 归属 `itemId` 只能 AssignService 写；OCR 只落 `suggested_item_id`。部类/箱号与归属正交，OrganizeRepository 直接写。
- **分组 = 按批次一组**（09-29 拍板）：一批 captureSession 整批一组不拆分，时序聚类/间隔/上限/开关全退场（grouping_service 已删）；5min 续接窗口定义「连续拍摄」边界；时间戳只服务排序与交付命名。
- 原始文件永不改名；缺口不阻塞交付；措辞禁「现场未见」。已否决：先选货再拍、拍完即自动归档、按时序分组。
- M6 采集三入口（相机/相册/微信）；预检按用户指定箱号（`carton` 列唯一依据）。M7 删除：项目软删+回收站。
- 相册回存：只有 App 内拍的（source=camera）进 `Pictures/集刻-采集/<项目>`，导入照片再存=重复件。

## 相册选择器（09-29 重写，取代 file_picker）
- 原生 `GalleryBridge.kt`：`queryGalleryImages/queryGalleryBuckets/galleryThumb/readGalleryImages/galleryStatus`，MediaStore 直读。Dart 侧 `native_gallery_photo.dart` + `native_gallery_service.dart`（channel `gtick/gallery`）。
- 导入链路：`runGalleryImport` → 原生 `readGalleryImages` 临时副本 + DATE_TAKEN → `importPaths(takenAts:...)`，结构上不可能把导入照片写回相册。
- **SQL 铁律**：selection/sortOrder 列名一律用 SDK 常量拼（`DATE_TAKEN` 底层是 `datetaken`，裸写报 `Invalid token`）；排序只写「列+方向」——这台 vivo 连 LIMIT/OFFSET 都拒（`Invalid token LIMIT`），分页在 cursor 端做窗口（skip offset、收满 limit 即止），COALESCE→裸列三级降级。
- **版本铁律**：`is_pending`/`BUCKET_DISPLAY_NAME` 是 API 29+ 列，8/9 须版本分支（DATA 路径推桶名）；分桶禁 GROUP BY hack，单列查询+内存计数。
- **权限口径**：原生 `galleryStatus` 为准（Android 14 部分授权查询不报错只减行；partial=granted&&!full），UI 橙色横幅提示。
- **错误可视化**：查询异常原样露出（`_BrokenStateBox`+重试/去设置），禁止把失败渲染成空态——三轮真机问题各一张截图锁死根因。
- **底部贴边 UI 必查 SafeArea**：edgeToEdge 是常态（capture_page 离开时全局设置 + Android 15 强制），底部按钮不消费 bottom inset = 画在导航栏下面（三键导航 48dp 整块盖住）。排查口径：有 SafeArea 或 bottomNavigationBar 的页面安全。
- **记忆/恢复滚动双雷**：①dispose 禁碰 `MediaQuery.of(context)`，行高等派生值在 didChangeDependencies 缓存成字段；②restore 必须 await 帧回调 + hasClients 重试，否则 jumpTo release 静默 no-op；③行高公式须与 GridView 布局严格一致。**位置记忆第二版**：存 MediaStore id（`gallery.last_viewed_id`）为主键+时间兜底；保存 clamp 到末行绝不丢（旧版滚到底直接 return=没存上）；恢复三阶段（已加载列表→翻页上限 30 页找 id→id 失效按时间退化）+ SnackBar 反馈 + restoreArmed 首次 _init 闸门（切相册/重试不恢复）。

## 进度
- M1~M7、P1~P7、M5.1 完成；M5 交付：平铺+CSV、极简 PDF。
- 09-29 三项变更：位置记忆 V2（id 主键）/整理页箱号升第一主按钮（监装收进溢出菜单）/按批次一组，全链验证绿。
- 10-01 v0.14.0：指派 UI 全拆（Service/表保留）；照片页顶部压成 Tab+拍照条+一行状态；项目列表重写（搜索/排序/紧凑行/已交付折叠/滑动删除/多选，setStatus 首次启用）；交付页压缩；分卷与压缩解耦；分享改逐卷（share_plus ≥2 文件走 ACTION_SEND_MULTIPLE，微信不认）。
- **10-04 v0.15.0 照片查重**（老板「同组间和不同组间照片不能重复，显眼位置提示」）：`photos.content_hash`（文件大小+前64KB的SHA-256前8字节，**不全文件读** ——1200张=2.9GB IO）；schema 3→4 **只加列不回填**，进页时 `backfillHashes` 分批 20 张、**有失败就停**；拍照路径 `unawaited` 不拖快门、导入路径 `await` 整批；顶部橙色横幅 + 底部面板（原图并排/跨组标注/保留最早/一键删冗余，**刻意不自动删**）；监装部类下不显示。**NULL = "还没算过"不是"不重复"**，判重 SQL 必须带 `IS NOT NULL`。
- **10-05 v0.15.1 砖化修复**（真机「打开后加载失败」`duplicate column name: content_hash`）：drift `onUpgrade` 无事务 + `user_version` 延后写 → 中断即留「DDL 已落盘/版本号旧」中间态 → 重开重跑 ALTER 永久砖化。5 处 `addColumn` + 1 处 `createIndex` 改幂等（`_hasColumn`/`_hasIndex`）+ 自愈；顺带修 `Index` 第二参语义错误。9 条迁移幂等测试（`migration_idempotency_test.dart`）。**可覆盖安装，无需清数据**。
- **10-05 v0.16.0 查重交互改造**（老板「重复提示要更具体明确的告诉用户，并且当跨组重复时，让用户选择删除哪个组里的哪张」）：三层改法 —— 数据层 `findDuplicates` 改 `LEFT JOIN photo_groups` 取 `gseq`（只查 `group_id` 拿不到次序，UI 只能写「出现在 2 个组」，用户没法判断该动哪张）；模型层新增 `DuplicatePhoto`（`groupLabel`/`isFloating`）+ `groupSummary()`/`soleGroupSeq` + `crossGroupCount`/`withinGroupCount`；UI 层横幅「3 组照片重复 · 要删 9 张 · 2 组跨组」、每张缩略图标「第 N 组/未分组」、卡片「跨组重复 · 第 2 组 ↔ 第 5 组」+「分组可能出错了」。**跨组默认一张都不预勾**（机器按「最早」猜保留会删掉有用的那张），同组内保留一键删冗余。查重测试 29 → 45 条。
- 测试 flaky 两坑：①Windows tearDown 删临时目录偶发 errno 32 → 重试+放弃；②@Timeout 只能标 library/group/test，库级写法 `@Timeout(...) library;`。全量测试时压测会饿穿 30s 默认超时。
- 09-30 v0.11.0：打包卡死真根因（每文件一次 await）修复；交付包去对照表/清单缺口。
- 09-30 v0.12.0：微信 1GB 限制 → 交付压缩（原生 2560/q85，原图直出/失败回退原图，**原图永不改写**）+ 500MB 自动分卷（可选开关，每卷含 manifest 独立可解压）。压缩参数在 PerfBridge.kt。
- 10-01 v0.13.0：**工作台 4 Tab → 2（照片 / 交付）**。采集 Tab 下线（拍照入口
  「拍照入库」+「相册导入」并入整理页顶部，相机仍是独立全屏路由）；整理页改名
  **照片**；概览 Tab 删除 —— 清单缺口搬进照片页（覆盖率那行「缺口 N 件」可点 →
  `ui/organize/gap_sheet.dart`，出口直接是补拍）、相册镜像收进 AppBar ⋯ 菜单、
  进度条/数字卡片/流程说明/换项目全删。**类名 `OrganizePage` 与目录 ui/organize/
  保留未动**（内部仍叫"整理"，只改了用户可见名）。
- ⚠️ **监装部类下不放拍照按钮**：photos.category 默认 precheck，相机没有部类
  参数，在监装页拍会拍出看不见的照片。要彻底修需给 CaptureService.capture
  加 category（牵 5 个文件，属独立需求）。
- 待办：真机复测全部；WebDAV 同步；压测 1200 张/8h。

## 环境
Flutter `D:\dev\flutter`；SDK `D:\dev\Android\SDK`；JDK21=AS jbr；doctor 全绿。
🔴 agent 跑 flutter 必走 `tools/run_unsandboxed.ps1`：签名 `-Command '"<exe>" <args>' -WorkingDirectory -OutFile(%TEMP%) -TimeoutSec`。`EXIT=` 行才权威（外层 exit code 会报假 failed），必须核对产物时间戳；输出 UTF-16LE 转码再读；Write-Host 被吞则落盘再 Read。analyze/test 前台；build 后台；构建中断 `gradlew --stop`；NDK 钉 27.0.12077973。

## 工程铁律
1. UI 禁 import `data/`；UI 需要的类型住 `domain/model/`；改 UI 必跑 check_architecture.ps1。
2. 采集：NewPhoto 无归属；服务不持 BuildContext；缩略图降采样、列表只读缩略图；seq 跨批次连续；captureService autoDispose。
3. Dart：表字段禁 `text`；enum 值禁与实例字段同名；drift 时间 int 毫秒；改表先 build_runner 再判 analyze；可变字段先落局部。
4. confirmGroup 先写 assignments 再改 itemId；matcher 纠偏只留 O/I/L/S；先全角转半角再删分隔符。
5. `Value.absent()`=跳过列、`Value(null)`=清空（撤销类必须 null）。
6. 防并发排队不丢请求；「先删旧再写新」放主循环；同文件禁并行编辑。
7. 交付：三堆一起遍历用 `plan.packagePhotos`；包内撞名加 `_2` 后缀，绝不覆盖。
8. 后台成功≠命令成功，必须核对产物时间戳。
9. `.ps1` 必须 UTF-8 BOM、禁 cp936 外字符（用 `[ OK ] [WARN] [FAIL]`）；验证一律用 powershell.exe 5.1。
10. 测试用 `ProjectPaths` 覆写时 tearDown 顺序：先删目录→再解覆写→最后关库。
11. productlib 前端：main.js 必须侧效应 import 全部特性模块；一个符号只在一处 export；跨层回调走 core 钩子注册表。**代码在 `tools/productlib/`（不是 `productlib/`，后者只有 data/）**：6592 行 Python（store.py 是唯一写入口，关联只能走 store.link()，Web 层禁直接 INSERT links）+ 2331 行 ES module 前端 + 49 端点（routes/ 按 11 域拆）+ checks/ 4 个静态 + 4 个 CDP 实跑。启动 `python -m tools.productlib.server --port 8765`。共享底层复用 `tools/build_library.py` 不另写。🔴 `.gitignore` 的 `productlib/` 无前导斜杠，**同时吞掉 tools/productlib 源码**（git ls-files 命中 0），须改 `/productlib/`。
15. **productlib 关联纪律**：自动关联只认 `mode=='exact'` 且 `score≥0.5`（token 匹配）/ 最终 `≥AUTO_LINK_THRESHOLD 0.70`（写 links）——**错关联比没关联危险**（召回时它会被当证据用出去）。`NO_LINK_KINDS`（packing_list/scene）绝不写关联。`govern_one` 与 `relink_due_to_checklist` 必须共用 `_match_token`，**禁止各写一份判定**（口径漂移是必然的）。
16. **导入顺序无关**（10-02 修）：照片与清单谁先导都能自动关联。清单导入后自动跑 `relink_due_to_checklist()`，用**已落库**的 `ocr_tokens` + `vision_codes` 重匹配，**不重跑 OCR/多模态**。手工兜底 `POST /api/products/relink` / `cli.py relink` / 产品页「补关联」按钮。⚠️ 统计口径：`written` 必须是**净增**（before/after 集合差），不是写入次数 —— 两份清单的 `1000000119` 与 `1000000119.0` 归一后同码会覆盖而非新增。
17. **编码归一化铁律（10-02）**：`_SEP_RE` **含小数点**，`normalize('1000000119.0')` = `10000001190`（多一个 0）。任何「去尾零」处理**必须在 normalize 之前**做，事后来不及。数字型编码的**两种形态都要进 `CodeIndex`**（`variants` 追加 + `__init__` 双建键），只改一侧会漏反向。`tools/verify_library.py` 查 `bindings` 表，**只适用 Flutter 侧 library.db**，productlib 用不了。
18. **提醒数字与详情必须同源（10-04）**：列表的「N 待关」和点开后的详情候选区，判定条件只能有一份 —— 共用 `store._cand_filter_sql(alias)`（排除 `is_dup` + `NO_LINK_KINDS` + `scene`）。各写一份 SQL 必然漂移：实测列表 127 个产品标「待关」、**45 个详情为空**（列表没排除装箱单照）。**数字对不上比没有数字更伤信任**。装箱单上印着整箱编码，拿它关联会把一件货连到几十个产品上。
19. **编辑要显式保存 + 离开拦截（10-04 老板口径）**：失焦即存 = 改错没法撤、也不知道存没存。改「保存/还原」按钮（未改时 disabled）+ 快照比对 + 有未保存改动离开必须 confirm（关闭/遮罩/Esc/切产品都走）；删除类强制关闭才传 force。老板明确不要的提示：**「N 个批次未拍到」**这类噪音（后端字段可留，前端不渲染）。
20. **同组连拍 = 拍照时间间隔，张数上限只作安全阀（10-04）**：`GROUP_GAP_SEC=45s` 是主规则，`GROUP_MAX_PHOTOS=30` 只防失控 —— 主力数据是 0~2 秒一张的连续流，纯按间隔切会出 412 张巨型组（同组推荐一次列 400 张 = 报废），无上限不行；12 张又会切碎真连拍。**改分组口径前必须 dry-run 看组规模分布**（`cli regroup --dry-run` / `POST /api/photos/regroup?dry_run=1`），数字比概念可靠。重算只改 `photos.group_idx`，不动 links/文件/识别；时间缺失的照片各自成组不猜；写库前备份并校验字节数。
21. **「没找到」必须分清「数据缺失」与「筛选范围不符」（10-05）**：任何带范围/批次/条件的检索，空结果都要算两份 —— `base`（不限范围）与 `scoped`（加上范围）。`base` 空才是真缺失；`base` 有而 `scoped` 空必须说清「在其他 N 个批次共 M 张」并**列出批次名 + 给一键修正按钮**。只算一份会把「你筛得太窄」报成「数据没了」—— 老板在别处看得到照片，就会判定系统丢数据（实测 79 个缺口里 17 个是假的）。**提示撒谎比没提示更伤信任**。⚠️ 写这类测试时：`BL.normalize('C1')` **保留大写**，测试数据里的 `code_norm` 必须按归一化后的形态写，写小写会让 links JOIN 全空、测试假红。
12. 别信「0 项检查」的绿：新检查用探针验证真会失败；浏览器实跑监听 `Runtime.exceptionThrown`。
13. **性能铁律（09-29 全 App 排查）**：①**导入路径绝不复制两遍** —— 原生临时目录放 `getExternalFilesDir(null)`（与 `ProjectPaths.filesRoot` 同根），Dart 侧 `rename` 移动，跨分区才回退 copy；②**批量查，别逐张查** —— MediaStore 逐张 query × 2N 是导入慢的隐形大头，用 `IN(...)` 分批 400；③**缩略图必须走原生** `PerfBridge.makeThumbs`（`inSampleSize` + RGB_565），`image` 包只能整图解码（实测 2.4MB 图 685ms/张）；④**重活过 `AsyncLimiter`**（并发按 `DeviceTier` 1/2/3，排队不丢）；⑤`build()` 里**禁同步 IO**（`existsSync`）与 O(n) 遍历，改缓存字段 + errorBuilder；⑥列表 `Image` 必给 `cacheWidth`；⑦耗时流程必须有进度（"没有进度"主观上等于卡死）；⑧**批量文件 IO 一律同步 + 放后台 isolate** —— 每个文件一次 `await`（`File.copy` / `openWrite().addStream` / `ZipFileEncoder.addFile`）在事件循环粗糙时要 **~100–184ms/次**（**与字节数无关**），1000 张=184s 且把 isolate 拖死；同步 `copySync` 只要 ~2ms/张，**不经过事件循环**所以免疫。打包链路 = 同步复制 + 同步 `ZipEncoder.addFile` + 后台 isolate（见 `flutter-perf-audit` 技能「大批量文件 IO：async 才是陷阱」整节）。
14. **滚动定位三铁律（相册选择器血的教训）**：①位置在**滚动中**记录（dispose 时 controller 已 detach，offset 读到 0 → 存成第一张）；②GridView 是懒构建 Sliver，`maxScrollExtent` ≪ 真实内容高，jumpTo 会被静默 clamp —— 必须**逼近式**跳转（跳→等帧→补页→再跳）；③行高公式须与 GridView 严格一致（padding 别算两遍）。改这类功能先写 widget 测试复现（mock MethodChannel + `SharedPreferences.setMockInitialValues`，等待信号用 SnackBar 而非"offset 稳定"）。
15. **加 provider 前先查谁在构建这个页面**（10-04 查重）：往页面塞新的 `FutureProvider`（或任何 loading 态带 `CircularProgressIndicator` 的 widget），**已有** widget 测试会挂在 `pumpAndSettle timed out` —— 一条挂 8 秒、像 flaky 而不像真错。根因：脚手架只 override 自己关心的 provider，新 provider 真去开库/走通道，loading 转圈让帧永不静止。改结构前 `grep -rln "providers.dart" test/` 一次补齐。
16. **探针必须改对行**（10-04 教训）：验证 `AND x IS NOT NULL` 时把 PROBE 注释加在**下一行**的 `GROUP BY` 上，跑完仍 `All tests passed` —— 等于假探针，什么都没验证。判据：**必须出现 `-N` 且失败用例名正是预期那条**；仍全绿先怀疑探针没改到点上。
17. **"还没查完"绝不等于"没问题"**：任何"核查类"功能（查重/校验/扫描），未完成态不许渲染成"无问题"的结论态 —— 那比不提示更糟，用户会以为已经查过了。且**未计算 ≠ 无结果**（NULL 行绝不参与判重/判等）。10-04 查重的横幅首帧就踩了这个坑：provider 在飞时 count=0，渲染成橙色「发现 0 张重复照片」。
18. **drift 迁移铁律（10-05 砖化事故）**：①`onUpgrade` **不在事务里**（`db_base.dart` 的 `beforeOpen` 直接 await），`user_version` 在 `beforeOpen` **返回之后**才写（`engines.dart` 注释："We only update the schema version after migrations ran"）→ 迁移执行到一半被中断（杀进程/回收/崩溃/后一步抛错）就留下「**DDL 已落盘、版本号还是旧的**」，下次启动重跑同一条 ALTER → `duplicate column name` **永久性打不开，重试一万次也不行**。所以**所有 `addColumn` 必须幂等**（`_hasColumn` 走 `PRAGMA table_info` 探测，已存在就跳过）、`createIndex` 前查 `sqlite_master`，让半迁移库重开时自愈。②`Index(entityName, stmt)` 第二参是**完整的 CREATE INDEX 语句**，不是列名 —— 写错 drift 把裸串当整条 SQL 执行，报 `near "xxx": syntax error`。③测试写迁移种子/探查现状**必须用 `NativeDatabase(f, enableMigrations: false)` 裸连接**：`beforeOpen` 在**第一次查询**时触发，"打开库看一眼"本身就是一次迁移，用默认连接会让自己成为被测行为的触发者（种子手工 ADD COLUMN 撞上迁移刚加的列 → 探针红在种子上，看着像产品有 bug）。另：Dart 局部函数**不能前向引用**，探查函数要排在 seed 之前。
19. **提示必须具体到「可操作」，机器不许替用户猜业务（10-05 查重）**：①**含糊提示等于没提示** —— 「发现 N 张重复照片」用户看不出该动哪张，要具体到「几组重复 / 涉及几个组 / 其中几组跨组 / 每张属于第几组」。**展示口径统一「第 {seq} 组」**（`photo_groups.seq`，与 organize_page 组卡片一致）—— 只拿到 `group_id` 就写不出次序，所以查重 SQL 必须 `LEFT JOIN photo_groups`（LEFT 而非 INNER：游离照片 `group_id` 为 NULL 也必须查出来；组被删后残留 `group_id` 查不到次序时 `groupSeq` 为 null，**不谎称「未分组」**）。②**跨组重复默认不预勾** —— 跨组意味着分组本身出了问题，哪张该留取决于业务（也许 A 组属于某个货品、B 组对应另一个），机器按「最早」猜只是猜测，**猜错删掉的是有用的那张**。同组内早/晚无业务含义，保留一键删冗余。③**判「这一组处理完」的正确口径是「删完是否还剩 ≥2 张」**（≥2 才还在重复），**不是 `failed == 0`** —— 用户只勾一部分删时 failed 也是 0，剩下照片仍彼此重复却被标成「已处理完」，与顶部「还剩 N 张待处理」自相矛盾。同理剩 1 张要说「已清干净」，不能说「还剩 1 张重复」（判重要求 ≥2 张，那句话是假话）。④**禁用按钮必须说明下一步**（「请点缩略图选中要删的张」），禁用态不给解释是可用性反模式。⑤**禁空捕获 `catch (_)`**：删 2 张只成 1 张时现场只看得到「1 张失败」，无从自查 —— 记录第一条异常带进提示（截断 40 字）。⑥选中态 `Border.all(width:2)` **画在内容之外**会让 Stack 撑大溢出（62→66 > 外层 SizedBox 4px，widget 测试直接判 fail，真机表现为文字被切掉）→ 缩略图用 `Positioned.fill` 把边框约束在框内。
20. **widget 测试真删/真写库：`runAsync` + `pump` 交替，禁用 `pumpAndSettle`（10-05 栽了三次）**：①`pumpAndSettle` **推不动 drift 事务** —— 表现是「删了 1 张（第一张恰好在同步段完成）、第二张卡住不动」，看着像 `deletePhoto` 抛异常被 `catch(_)` 吞了，**误判过一次**；正解是循环 `runAsync(delay) + pump`。②删完会 invalidate 的 provider（`openGroups`/`supervisionPhotos`/`projectPhotoCount`/`duplicateReport`）**一个都不能漏 override**，否则全进 loading 转圈 → 帧永不静止 → `pumpAndSettle timed out`。③`showDuplicateSheet` 这类要 **`WidgetRef`** 的函数，测试里的触发按钮必须长在 `ConsumerWidget` 上（`Builder` 的 `context` 拿不到 `WidgetRef`）。④**测试前提写错，断言就是一根永远绿的拐杖** —— 想测「还没删干净」却用「2 张删 1 张」，剩 1 张本就不重复，测的是不存在的情况（正解：3 张删 1 张）。
22. **凡展示图片必带拍照时间，且必须到秒（10-05 老板口径）**：范围 = 照片卡 / 分组卡头 / 照片详情 / 同组连拍小卡 / 产品详情候选 / 检索结果 / 发现新产品缩略图 / 大图图注。**到秒是硬要求** —— 现场连拍 0~2 秒一张，到分钟等于没显示；缺时间写「时间未知」不留空（留空会被读成"数据丢了"）。格式化只在 `core.js` 的 `fmtTaken` / `fmtGap` / `diffSec` 里做，**全站禁止再出现 `replace('T',' ').slice(0,16)` 这类各写各的**。间隔（`+3s`）只在同组连拍场景加 —— 它回答的是「这组是不是真连拍」。标准图/合并建议例外：前者是库内生成物（只有 created_at），后者是孤儿模块未挂载。
23. **ESM 两个经典白屏/假红坑**：①同一名字既 `export function` 又写进文件末尾的 `export {}` 块 → `SyntaxError: Duplicate export` → **整个页面白屏**（`node --check`/esm_syntax 能抓到，改完必跑）。②CDP 脚本里 `(()=>expr)` 漏掉末尾 `()` → 返回的是函数本身，`Runtime.evaluate` + `returnByValue` 序列化成 `{}` → 断言读到空对象，看起来像"功能没生效"，其实功能是好的（10-07 的大图图注就白红了一轮）。**断言读到"空"时先怀疑探针，再怀疑产品**；同理 `innerText` 对 `display:none` 元素返回 `''`，要读文本就用 `textContent`。

## 开放问题（需老板）

真实清单/标签照片/作业记录；产品库「按组批量关联」。

## 版本管理（2026-09-29 建立，仓库此前零 commit）
- 规则在 `RELEASE.md`，变更记录在 `CHANGELOG.md`（Keep a Changelog 风格），发版唯一入口 `tools/release.ps1 -Bump patch|minor|major|none`。
- **工作区有别的会话成果时必须加 `-CommitPaths 'app,CHANGELOG.md'`**（10-04 新增参数）：脚本末尾默认 `git add -A` 一条 squash，会把工作区**所有**改动吞进 `chore(release): vX.Y.Z` —— 本仓库 `tools/productlib/` 常处于这种状态。限定路径后剩余改动留在工作区并 `[WARN]` 列出（⚠️ 那个快照取自 add 之后 commit 之前，会把自己刚 add 的文件也列成"未纳入"，属误报，以 `git show --stat` 为准）。
- 版本号 `MAJOR.MINOR.PATCH+BUILD`，**pubspec 是唯一真源**（`android/local.properties` 由构建生成，别手改别入库）。versionCode 严格递增。升位：修复=PATCH，新功能/性能优化=MINOR，schema 或交付格式不兼容=MAJOR，一次发布取最高档。⚠️ 本仓库 MAJOR 的实际含义是 `0.x→1.0.0` **正式上线**（不是 0.10→0.11！）；**交付包内容增删**不升 MAJOR，先例：v0.10.1 去 PDF 联系表=PATCH、v0.11.0 去对照表/缺口=MINOR。
- 当前版本 **v0.15.0+16**（tag `v0.15.0`，commit `6c798d0`，APK 86,071,621 B）。
- 六道门禁：analyze 无 issue / test 全绿 / 架构 PASS / build 成功**且核对产物时间戳** / CHANGELOG 有该版本条目 / 版本号已升。全部由脚本强制。
- 已发布 tag **不可移动**；发错就升一位重发（Android 不允许降级安装）。
- 签名密钥不入库：`keys/*.jks`、`android/key.properties`（含明文密码）均在 .gitignore。新机器发版需自备，见 RELEASE.md 第九节。
- 首个 tag = **v0.7.0**（versionCode 6）。此后每次发版记得回填 CHANGELOG 的「真机验收」勾选。
- ⚠️ 产物命名统一 `集刻-采集_v{versionName}_release.apk`；根目录遗留的 3 个 v0.6.0 APK（内容各不相同）是规则建立前的产物，待老板决定是否清理。

## 已固化技能
`~/.workbuddy/skills/flutter-win-bootstrap/SKILL.md`
`~/.workbuddy/skills/flutter-scroll-position-debug/SKILL.md`
`~/.workbuddy/skills/flutter-perf-audit/SKILL.md`
`~/.workbuddy/skills/flutter-release-automation/SKILL.md`
