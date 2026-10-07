# 项目：G-TickPicture（集刻-采集）

## 定位
仓库预检监装 Android 取证工具：按清单拍照 → 对应货品 → 按柜号出报告。仅 Android（minSdk 26）免登录；Flutter 3.29.0/Dart 3.7.0 + Riverpod + go_router + drift；包名 `g_tick_picture`。规模：货品几百~上千件×2张、作业1天、覆盖率≥80%。

## 核心原则
- 三段式（采集→对应→交付）物理隔离；采集期零智能（禁 OCR/联网/弹窗）。
- 归属 `itemId` 只能 AssignService 写；OCR 只落 `suggested_item_id`。部类/箱号与归属正交，OrganizeRepository 直接写。
- **分组 = 按批次一组**（09-29）：整批不拆，时序聚类/间隔/上限全退场（grouping_service 已删）；5min 续接窗口定「连续拍摄」边界。
- 原始文件永不改名；缺口不阻塞交付；措辞禁「现场未见」。已否决：先选货再拍、拍完即自动归档、按时序分组。
- M6 采集三入口（相机/相册/微信）；预检按人指定箱号（`photo_groups.carton` 唯一依据）。M7 删除：项目软删+回收站。
- 相册回存：只有 App 内拍的（source=camera）进 `Pictures/集刻-采集/<项目>`。

## 相册选择器（取代 file_picker）
- 原生 `GalleryBridge.kt` 直读 MediaStore；Dart 侧 `native_gallery_photo.dart` + `native_gallery_service.dart`（channel `gtick/gallery`）。
- **SQL 铁律**：列名用 SDK 常量拼（`DATE_TAKEN` 底层是 `datetaken`，裸写 `Invalid token`）；排序只写「列+方向」（这台 vivo 连 LIMIT/OFFSET 都拒），分页在 cursor 端做窗口；COALESCE→裸列三级降级。
- **版本铁律**：`is_pending`/`BUCKET_DISPLAY_NAME` 是 API 29+ 列，须版本分支；分桶禁 GROUP BY，单列查询+内存计数。
- 权限口径以原生 `galleryStatus` 为准（Android 14 部分授权只减行不报错；partial=granted&&!full），UI 橙色横幅。
- 查询异常原样露出（`_BrokenStateBox`+重试/去设置），**禁止把失败渲染成空态**。
- 底部贴边 UI 必查 SafeArea（edgeToEdge 常态 + Android 15 强制）。
- 记忆/恢复滚动：①dispose 禁碰 `MediaQuery`；②restore 须 await 帧回调 + hasClients 重试；③行高公式与 GridView 严格一致。位置记忆存 MediaStore id（`gallery.last_viewed_id`）+ 时间兜底，恢复三阶段（已加载→翻页≤30页找 id→按时间退化），保存 clamp 到末行绝不丢，`restoreArmed` 首次 _init 闸门。

## 进度
- M1~M7、P1~P7 完成。v0.16.0+18（tag v0.16.0）。
- v0.11.0 打包卡死（每文件一 await）修复；v0.12.0 压缩（原生 2560/q85，原图永不改写）+ 500MB 分卷；v0.13.0 工作台 4Tab→2（照片/交付），整理页改名**照片**（类名 `OrganizePage` 保留）；v0.14.0 指派 UI 全拆 + 项目列表重写。
- **v0.15.0 查重**：`photos.content_hash`（大小+前64KB SHA-256 前 8 字节，非全文件）；schema 3→4 只加列不回填，`backfillHashes` 分批 20 张有失败就停；橙色横幅+底部面板，**刻意不自动删**；NULL=还没算过，判重 SQL 必带 `IS NOT NULL`。
- **v0.15.1 砖化修复**（`duplicate column name: content_hash`）：5 处 `addColumn` + 1 处 `createIndex` 改幂等 + 自愈；9 条迁移幂等测试。可覆盖安装。
- **v0.16.0 查重交互**：`findDuplicates` 改 `LEFT JOIN photo_groups` 取 `gseq`；`DuplicatePhoto`（`groupLabel`/`isFloating`）+ `groupSummary()`/`crossGroupCount`；跨组默认一张都不预勾。查重测试 45 条。
- **候选「标记为无关联」**：`cand_reject(code_norm, photo_id)` 表；**四处都要挡**（读码候选/同组候选/列表角标/**自动关联**）；粒度是「产品×照片」；`link()` 与 `unlink()` 都清同对否决；`INSERT OR IGNORE` 保留首次理由。
- ⚠️ 监装部类下不放拍照按钮（`photos.category` 默认 precheck，相机无部类参数）。待办：真机复测、WebDAV、压测 1200 张/8h。

## 环境
Flutter `D:\dev\flutter`；SDK `D:\dev\Android\SDK`；JDK21=AS jbr；doctor 全绿。
🔴 agent 跑 flutter 必走 `tools/run_unsandboxed.ps1`：签名 `-Command '"<exe>" <args>' -WorkingDirectory -OutFile(%TEMP%) -TimeoutSec`。`EXIT=` 行才权威，必须核对产物时间戳；输出 UTF-16LE 转码再读。analyze/test 前台；build 后台；构建中断 `gradlew --stop`；NDK 钉 27.0.12077973。

## 工程铁律
1. UI 禁 import `data/`；UI 需要的类型住 `domain/model/`；改 UI 必跑 check_architecture.ps1。
2. 采集：NewPhoto 无归属；服务不持 BuildContext；列表只读缩略图；seq 跨批次连续；captureService autoDispose。
3. Dart：表字段禁 `text`（用 `named('text')`）；drift 时间 int 毫秒；改表先 build_runner 再判 analyze；Dart 局部函数不能前向引用。
4. confirmGroup 先写 assignments 再改 itemId；先全角转半角再删分隔符。
5. `Value.absent()`=跳过列、`Value(null)`=清空（撤销类必须 null）。
6. 防并发排队不丢请求；同文件禁并行编辑。
7. 交付：只认 `plan.packagePhotos`（三堆一起遍历）；包内撞名加 `_2` 后缀，绝不覆盖。
8. 后台成功≠命令成功，必须核对产物时间戳。
9. `.ps1` 必须 UTF-8 BOM、禁 cp936 外字符（用 `[ OK ] [WARN] [FAIL]`）；验证一律用 powershell.exe 5.1。
10. 测试用 `ProjectPaths` 覆写时 tearDown：先删目录→再解覆写→最后关库。flaky 两坑：Windows 删临时目录偶发 errno 32；`@Timeout` 只能标 library/group/test。
11. productlib 代码在 `tools/productlib/`（不是 `productlib/`，后者只有 data/）。store.py 是唯一写入口，关联只能走 `store.link()`。启动 `python -m tools.productlib.server --port 8765`。🔴 `.gitignore` 的 `productlib/` 缺前导斜杠，会吞掉 tools/productlib 源码，须改 `/productlib/`。
12. 别信「0 项检查」的绿：新检查用探针验证真会失败（判据：必须出现 `-N` 且失败用例名正是预期那条）。
13. **性能铁律**：①导入路径绝不复制两遍（原生临时目录放 `getExternalFilesDir(null)`，Dart 侧 `rename`）；②批量查别逐张查（`IN(...)` 分批 400）；③缩略图必须走原生 `PerfBridge.makeThumbs`（`image` 包整图解码 685ms/张）；④重活过 `AsyncLimiter`；⑤`build()` 里禁同步 IO 与 O(n) 遍历；⑥列表 `Image` 必给 `cacheWidth`；⑦耗时流程必须有进度；⑧**批量文件 IO 一律同步 + 放后台 isolate**（每文件一 await 要 100–184ms/次，1000 张=184s；`copySync` 只要 ~2ms/张）。见 `flutter-perf-audit` 技能整节。
14. **滚动定位三铁律**：①位置在滚动中记录；②GridView 懒构建，`maxScrollExtent` ≪ 内容高，jumpTo 会被静默 clamp → 逼近式跳转（跳→等帧→补页→再跳）；③行高公式与 GridView 严格一致。改这类功能先写 widget 测试复现。
15. **加 provider 前先 `grep -rln "providers.dart" test/`**：往页面塞新 `FutureProvider` 会让已有 widget 测试挂 `pumpAndSettle timed out`（脚手架只 override 自己关心的 provider，loading 转圈让帧永不静止）。
16. **提示必须具体到「可操作」，机器不许替用户猜业务**：①含糊提示等于没提示（「发现 N 张重复」用户看不出该动哪张），要具体到「几组/涉及几个组/每张属于第几组」；②跨组重复默认不预勾（机器按「最早」猜保留，猜错删的是有用的那张）；③判「处理完」的正确口径是「删完是否还剩 ≥2 张」，不是 `failed == 0`；④禁用按钮必须说明下一步；⑤禁空捕获 `catch (_)`，记录第一条异常带进提示；⑥选中态边框用 `Positioned.fill` 约束在框内（`Border.all` 画在内容外会撑大 Stack 溢出）。
17. **"还没查完" ≠ "没问题"**：核查类功能未完成态不许渲染成结论态；未计算 ≠ 无结果。
18. **drift 迁移铁律**：①`onUpgrade` 不在事务里，`user_version` 在 `beforeOpen` 返回后才写 → 迁移中断留下「DDL 已落盘、版本号旧」，重开重跑 ALTER 永久砖化。**所有 `addColumn` 必须幂等**（`PRAGMA table_info` 探测），`createIndex` 前查 `sqlite_master`。②`Index(entityName, stmt)` 第二参是**完整 CREATE INDEX 语句**。③测试迁移种子必须用 `NativeDatabase(f, enableMigrations: false)` 裸连接（用默认连接会让自己成为迁移的触发者）。
19. **人工否决类功能**：标记必须落库（不能用前端隐藏，候选每次重算）；粒度是「实体×照片」不是「照片」；**标记后会在多处复活，每处单独挡**（含自动关联）；必须可反悔且路径顺（人工 link/unlink 都清否决）；缓存不能只靠行数戳，写后直接 invalidate。
20. **ESM/CDP 两个经典假象**：①`window.xxx` 拿不到 ES module 内部函数 → 一片 `0 == 0` 假绿，开头必须有「面板真的打开了吗」前置闸门；②`(()=>expr)` 漏末尾 `()` → 序列化成 `{}`；`innerText` 对 `display:none` 返回 `''`，读文本用 `textContent`。headless 下真 `confirm()` 会阻塞 → 先覆盖 `window.confirm`。验新代码用干净端口（8790）。
21. **凡展示图片必带拍照时间且到秒**：格式化只在 `core.js` 的 `fmtTaken`/`fmtGap`/`diffSec` 做，全站禁 `replace('T',' ').slice(0,16)` 这类各写各的。
22. **编码归一化**：`_SEP_RE` 含小数点，`normalize('1000000119.0')` = `10000001190`。去尾零必须在 normalize **之前**。数字型编码两种形态都要进 `CodeIndex`。
23. **提醒数字与详情必须同源**：共用一份判定 SQL（productlib 的 `store._cand_filter_sql`）。各写一份必然漂移。数字对不上比没有数字更伤信任。
24. **「没找到」必须分清「数据缺失」与「筛选范围不符」**：带范围的检索空结果要算 `base`/`scoped` 两份。`base` 有而 `scoped` 空必须说清「在其他 N 个批次共 M 张」+ 列批次名 + 一键修正。只算一份会把「筛得太窄」报成「数据丢了」。
25. **编辑要显式保存 + 离开拦截**：快照比对 + 未保存离开 confirm（关闭/遮罩/Esc/切产品都走）。老板不要「N 个批次未拍到」这类噪音提示。
26. **同组连拍 = 拍照时间间隔**：`GROUP_GAP_SEC=45s` 主规则，`GROUP_MAX_PHOTOS=30` 只作安全阀。改口径前必须 dry-run 看组规模分布。
27. productlib 关联纪律：自动关联只认 `mode=='exact'` 且 `score≥0.5`，最终 `≥AUTO_LINK_THRESHOLD 0.70` 才写 links（错关联比没关联危险）；`NO_LINK_KINDS`（packing_list/scene）绝不写关联；`govern_one` 与 `relink_due_to_checklist` 必须共用 `_match_token`。

## productlib（Web 端，零 App 发版）
- **顶栏必须永远一行**（2026-10-07）：「设置」曾在 1440/1366/1280 掉到第二行压出底边框，根因是 `nav{flex-wrap:wrap}` + `.hrow` 高度写死 56px。让位优先级 = **品牌 > 导航 > 当前柜 > 状态胶囊**：`nav` 不换行也**不许收缩**（收缩即换行），`.spacer` 先塌，`#topStat/#visionPill` 截断（ellipsis + `title` 兜全文），装饰性文字（副标题、模型名 `.vm`）≤1400px 才藏。回归检查 `checks/cdp_header.py`（6 档宽度 + 带真实柜号测最长文案）。
- **路径唯一真源 = `paths.py`**（2026-10-06）：冻结时资源在 `sys._MEIPASS`、数据在 exe 同级 `data/`；`PL_HOME`/`PL_DB` 可覆写。改路径只改这里，别再各处算 ROOT。🔴 store.py 里 `import build_library` 需要 **`<仓库根>/tools`（上溯两级）**，仓库根与 tools/ 两层都得在 sys.path 里 —— 改错层数会让 11 套测试全挂。
- **打包绿色程序**：`python tools/productlib/build_portable.py --clean [--zip]`（onedir，~240MB，产物 `dist/集刻产品库/`）。spec 里 datas 要把 `tools/productlib/web` 映射成 `web`（冻结分支少两级前缀）；hiddenimports 必须列全 `tools.productlib.*`（动态 `include_router` 漏一个 = 整页 404）。**不开 onefile**（冷启 10~20s + 杀毒误报）、**不开 UPX**。
- 🔴 **柜实体必须先由人建，导入照片永不自动建柜**（2026-10-06 老板指正）：标准格式目录名带柜号也不行 —— 自动建出来的柜没有封条号/到离柜时间/Inspector，是残缺数据源。Web 走 `store._require_container()`（不存在就报错，多柜目录一次报全缺的）；`store._ensure_container` 只留给 CLI/迁移（无界面场景）。实现 v3 方案时别用「目录名确定无疑」这类便利理由绕过程序闸门。
- **手动上传标准图**：`standard_images.origin`（crop/upload）+ `orig_name`；upload 的 `src_photo_id` 存哨兵 `schema.UPLOAD_SENTINEL`（表约束 NOT NULL，不重建表）→ **所有按 src_photo_id 查的地方必须 `AND IFNULL(origin,'crop')='crop'`**，否则哨兵会匹配到别的照片。
- 🔴 **开发机绝对路径不能进产品代码**：`pc_ocr_probe.ASSETS` 曾硬编码 `D:\...\ppocr` → 换电脑 OCR 100% 失败。已改 `_find_assets()` 多路径探测（PL_OCR_ASSETS env > exe 同级 `ocr\` > `_MEIPASS/ocr` > 仓库内）。**改完必须用正则查「行首 ASSETS = 引号绝对路径」还有没有残留赋值**——我第一版留了一行旧的把探测结果覆盖回去，是测试抓到的。OCR 模型 30MB 已在 spec 的 datas（映射成 `ocr`），`post_build` 再拷一份到 exe 同级供用户替换。
- 🔴 **测试绝不能写真实配置/真实库**：我用 `os.environ['PL_HOME']=临时目录` 测「换目录」，但 vision 模块早已 import、其路径常量（当时是模块级）仍指向真实 `data/` → `save_config()` **覆盖了老板的 API Key（不可恢复）**。要写写临时目录 + finally 复原；并加「真实配置里不得出现测试假值」的硬断言。配置路径一律用 `vision.config_path()` **惰性求值**，别做成模块级常量。
- **治理失败必须给原因**：`pipeline._err_kind()` 分七类 + `govern_all` 返回 `errors`/`error_samples`/`vision_on`/`ocr_on`，前端 `#gErrBox` 逐类显示数量**并给下一步动作**。只报「失败 N 张」等于把排查成本全推给用户。
- 🔴 **改数据后必须重启 8765**（路由在进程启动时加载，静态文件每请求现读 → 「页面是新的、接口 404」先怀疑旧进程）。
- 🔴 **起服务用工具原生 run_in_background**：bash `&` 起的进程对工作区 DB 只读（`attempt to write a readonly database`）。
- 🔴 **端口避让必须做进 exe（server._pick_port），不能只写在 .ps1**：老板最常见用法是直接双击 exe，那条路不经脚本。日志一律走 `_say()`（`print(..., flush=True)`）—— stdout 块缓冲会让黑窗口「假死」。
- 🔴 **构建产物用新目录，别清空旧目录**：`dist/<时间戳>/`。有删除保护钩子时 PyInstaller 的 rmtree 会被拦（812 文件 → 构建返回 1），改名归档也可能 WinError 5。
- 🔴 **清理测试数据必须限定到自己造的记录**（如 orig_name 前缀），别按业务字段一刀切 —— 我曾把老板上传的标准图删掉且不可恢复。
- 🔴 **测试绝不能写真实配置/真实库**：我用  测「换目录」，
  但模块早已 import、其路径常量仍指向真实 data/ →  覆盖了老板的
  **API Key（不可恢复）**。要写写临时目录 + finally 复原，并加「真实配置里不得出现
  测试假值」的硬断言。
- 🔴 **开发机绝对路径不能进产品代码**： 硬编码
   → 换电脑 OCR 100% 失败。已改多路径探测（exe 同级 ocr\ /
  _MEIPASS/ocr / PL_OCR_ASSETS env）。模型 30MB 已在 spec 的 datas 里。
- **治理失败必须给原因**（ 七类 +  面板逐类给动作），
  只报「失败 N 张」等于把排查成本全推给用户。
- 🔴 **ESM 的导出错误只有 CDP 走查能抓**：`esm_syntax`（node --check）只查单文件语法，
  查不出「A import 了 B 的某个名字而 B 没导出」—— 那种会让**整个模块图挂掉、全站白屏**，
  静态三检全绿。凡新增 `export`/改 import 列表，必跑 `checks/cdp_regress.py`（它监听
  `Runtime.exceptionThrown`）。同一函数**既在定义处 `export` 又写进末尾 `export {}` 列表 = Duplicate export**。
- 🔴 **grid 容器里塞「分组段」必须先摘掉容器的 grid**：`.lsec` 会变成 grid item，
  每段只占一列宽 → 组头被压成竖排。照片页用 `_applyViewClass` 控制，向导③用
  `box.classList.remove/add('grid')`。断言用「段宽/容器宽 > 0.9 + 组头高 10~40px」。
- 🔴 **照片分组一律用选项卡（`photos.js` 的 `loadPhotoTabs`），不用上下分段**：
  五档（全部/已关联/未关联/待确认关联/新产品确认）**互相重叠**（后两档是「未关联」的子集），
  分段要求两两互斥做不到，且会把照片区竖向撑开。两处共用同一份实现，别各写一套。
- 🔴 **「待确认关联 / 新产品确认」必须复用既有口径**：`cand_photo_ids` 直接取
  `cand_code_map()` 的键值、`newprod_photo_map` 直接取 `discovered_products()` 的
  photo_ids —— **重写一遍 OCR/模糊匹配必然与既有页面漂移**。
- 🔴 **计数徽章与列表条数必须共用 `store.photo_where_sql()`**：各写一份 WHERE，
  加一个筛选条件就漂一位（铁律 23）。拼 SQL 时两个高频坑：
  ① 无筛选条件时 frag 为空，直接接 `' AND ...'` 会 `near "AND"` 语法错，要补 `WHERE`；
  ② `base = 'FROM photos p' + join + where`，**漏 join 会 `no such column: b.container_id`**。
- 🔴 **慢聚合绝不挂列表主查询**：角标要全库模糊匹配（2738 张冷缓存 6.6s / 热 0.3s），
  做成 `/api/photos?mark=1` 会把首屏从 0.3s 拖成 6.6s。做成**独立端点**
  `/api/photo-flags?ids=`，前端渲染后异步补 —— 角标没到就不显示，别画成 0。
- 🔴 **`localStorage['plCid']` 跨库共用**（按 origin 存，不按库）：换机器/换库后
  浏览器还留着旧柜号 → `progress` 端点把「柜不存在」冒成 500，整页崩。
  修法两条都得有：① `routes/progress.py` 接 `ContainerError` → **400（不是 404，
  前端已用 404 表示「服务进程旧的」）**；② `containers.js loadContainerOptions()`
  拿柜列表时自愈脏锚点 + `wizard.js loadProgress()` 兜底。
  提示要挂**常驻条**（toast 会被递归重载清掉，铁律 16）。
- 🔴 **重依赖缺失不能静默**：`pc_ocr_probe` 顶层裸 import cv2/onnxruntime，
  而调用点都在 try/except 里 → 缺包时整条本地 OCR 瘫掉、用户只看到「读不出编码」。
  已加 `OCR_AVAILABLE` / `OCR_MISSING`，并把两者写进 `build_portable.REQUIRED`
  —— **缺依赖要在打包这步就炸**，不能打一个 OCR 废掉的包发出去。
- 🔴 **检查脚本别硬编码工具的小版本**：`esm_syntax` / `web_contract` 曾写死
  `node/versions/22.22.2-3/node.exe`，workbuddy 升到 `-6` 后双双 FileNotFoundError，
  **报错完全指不到「版本号变了」**。扫目录取最新。
- 报告分页：每页 6 张（2 列×3 行）**显式切表 + 分页符**，不让 Word 自己流长表（它按行高硬断，每页 4~7 张浮动）；
  章节另起一页。`report_gen.page_budget_ok()` 是护栏（标题 0.40 + 3×2.97 ≤ 版心 9.69）——
  装不下会**静默**变成 4 张/页。改格高/页边距/每页张数前先跑它。测试见 `tests/report_paging.py`（探针法验证过会红）。
- 数 docx 里「每页几张图」要数 `w:tbl` 里的 `a:blip` **引用数**，不是 `word/media/` 文件数
  —— python-docx 按图片字节 sha1 复用 image part，14 张一样的图只落 1 个文件。

## 版本管理（`RELEASE.md` + `CHANGELOG.md`，入口 `tools/release.ps1 -Bump patch|minor|major|none`）
- **工作区有别的会话成果时必须加 `-CommitPaths`**，否则默认 `git add -A` 会把工作区所有改动吞进 release commit。
- `MAJOR.MINOR.PATCH+BUILD`，pubspec 是唯一真源。修复=PATCH，新功能=MINOR，schema/交付格式不兼容=MAJOR（本仓库 MAJOR = `1.0.0` 正式上线）。**交付包内容增删不升 MAJOR**。
- 六道门禁：analyze / test / 架构 / build（核对产物时间戳）/ CHANGELOG / 版本号。已发布 tag 不可移动。
- 签名密钥不入库（`keys/*.jks`、`android/key.properties`）。产物命名 `集刻-采集_v{versionName}_release.apk`。

## 已固化技能
`~/.workbuddy/skills/` 下：flutter-win-bootstrap / flutter-scroll-position-debug / flutter-perf-audit / flutter-release-automation
