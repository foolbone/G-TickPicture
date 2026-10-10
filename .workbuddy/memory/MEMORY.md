# 项目：G-TickPicture（集刻-采集）

## 定位
仓库预检监装 Android 取证工具：拍照→对应货品→按柜号出报告。Android(minSdk26)免登录；Flutter 3.29.0 + Riverpod + go_router + drift；Web 端 productlib（FastAPI+SQLite+PyInstaller 绿色包）零 App 发版。规模：货品几百~上千件×2张、作业1天。

## 核心原则
- 三段式（采集→对应→交付）物理隔离；采集期零智能（禁 OCR/联网/弹窗）。归属 itemId 只 AssignService 写；OCR 只落 suggested_item_id。
- 分组=按批次一组（整批不拆，5min 续接窗口定连续拍摄边界）；原始文件永不改名；缺口不阻塞交付；措辞禁「现场未见」。
- M6 采集三入口（相机/相册/微信）；预检按人指定箱号（photo_groups.carton 唯一依据）。

## 相册选择器（原生 GalleryBridge 直读 MediaStore，channel gtick/gallery）
- SQL 铁律：列名用 SDK 常量拼；排序只写「列+方向」，分页在 cursor 端做窗口；COALESCE→裸列三级降级。
- 版本铁律：is_pending/BUCKET_DISPLAY_NAME 是 API29+ 列须分支；分桶禁 GROUP BY，单列查+内存计数。
- 权限以原生 galleryStatus 为准（Android14 部分授权只减行）；异常原样露出禁渲染成空态；底部 UI 必查 SafeArea。
- 滚动记忆：dispose 禁碰 MediaQuery；restore 须 await 帧+hasClients 重试；行高公式与 GridView 严格一致。

## 进度
- M1~M7、P1~P7 完成，v0.17.0。v0.15 查重(content_hash=大小+前64KB SHA-256前8字节)、v0.15.1 迁移幂等砖化修复、v0.16 查重交互、v0.17 真机反馈9条（相册列名 `_display_name` 修复、补拍归组保护锁=①②同根因、项目合并/组跨项目移动、0.6x广角+快门声、缩略图即时刷新、箱号自然序排序）。待办：真机复测 v0.17、WebDAV、压测1200张/8h。

## 环境
- Flutter `D:\dev\flutter`；SDK `D:\dev\Android\SDK`；JDK21。agent 跑 flutter 必走 tools/run_unsandboxed.ps1（EXIT= 行才权威，UTF-16LE 转码）。
- Python `C:/Users/Bone/.workbuddy/binaries/python/versions/3.13.12/python.exe`；源码服务 8765。

## 工程铁律
1. UI 禁 import data/；类型住 domain/model/；改 UI 跑 check_architecture.ps1。
2. 采集：NewPhoto 无归属；服务不持 BuildContext；列表只读缩略图；seq 跨批次连续。
3. Dart 表字段禁 text(named('text'))；drift 时间 int 毫秒；改表先 build_runner 再 analyze。
4. confirmGroup 先写 assignments 再改 itemId；先全角转半角再删分隔符。
5. Value.absent()=跳过列、Value(null)=清空（撤销类必须 null）。
6. 防并发排队不丢请求；同文件禁并行编辑。**拍照流水线同理**：`_capturing` 只锁相机取帧，落盘/入库走 `core/serial_queue.dart`（串行保 seq 顺序，错误不掐断链）；`endSession`/`dispose` 前必须 `await _sink.drain()`，否则最后几张在关批次后才落库 = 文件在、库里没有 = 交付缺口。落盘/入库失败一律走 `CaptureService.errorStream` 上报，**禁止只记日志**（静默失败在采集现场等于"照片凭空少了"）。
7. 交付只认 plan.packagePhotos（三堆一起遍历）；包内撞名加 _2 后缀绝不覆盖。
8. 后台成功≠命令成功，必须核对产物时间戳。
9. .ps1 必须 UTF-8 BOM、禁 cp936 外字符；验证用 powershell.exe 5.1。
10. 测试 tearDown 顺序：删目录→解覆写→关库；@Timeout 只标 library/group/test。
11. productlib 代码在 tools/productlib/；store.py 是唯一写入口；启动 `python -m tools.productlib.server --port 8765`。.gitignore 的 productlib/ 缺前导斜杠须改 /productlib/。
12. 别信「0 项检查」的绿：新检查用探针验证真会失败。
13. 性能铁律：导入路径不复制两遍；批量查用 IN(...) 分批400；缩略图走原生 PerfBridge.makeThumbs；重活过 AsyncLimiter；build() 禁同步 IO/O(n)；Image 必给 cacheWidth；批量文件 IO 同步+后台 isolate（copySync ~2ms/张）。**写原图同理**：`PhotoFileSink.writeRaw` 走 `Isolate.run(() => …writeAsBytesSync…)`（主 isolate 写 4~8MB 会卡 UI 几百 ms）；`File.writeAsBytesSync` 返回 **void**，不是 File（异步版才返回 File）。
14. 滚动定位三铁律：位置滚动中记；GridView 懒构建 jumpTo 被 clamp→逼近式跳转；行高公式严格一致。
15. 加 provider 前先 grep providers.dart test/（新 FutureProvider 让 pumpAndSettle 超时）。
16. 提示必须可操作：含糊=没提示；跨组重复默认不预勾；判「处理完」=删完剩≥2张；禁用按钮说明下一步；禁空 catch(_)；选中边框用 Positioned.fill 约束。
17. 「还没查完」≠「没问题」；未计算≠无结果。
18. drift 迁移铁律：onUpgrade 不在事务里，user_version 在 beforeOpen 后才写→中断会砖化；addColumn 必须幂等(PRAGMA table_info 探测)，createIndex 前查 sqlite_master；Index 第二参是完整 CREATE INDEX 语句；迁移种子用 NativeDatabase(enableMigrations:false)。
19. 人工否决类：标记落库（粒度实体×照片）；四处挡（含自动关联）；link/unlink 都清否决；INSERT OR IGNORE 留首次理由；写后直接 invalidate。
20. ESM/CDP 假象：window.xxx 拿不到 module 内部函数→假绿要有前置闸门；(()=>expr) 漏()→{}；display:none 读 textContent 非 innerText；headless 先覆盖 window.confirm；验新代码用干净端口8790。
21. 展示图片必带拍照时间且到秒：只在 core.js 的 fmtTaken/fmtGap/diffSec 做。
22. 编码归一化：_SEP_RE 含小数点；去尾零在 normalize 之前；数字型编码两形态都进 CodeIndex。
23. 提醒数字与详情必须同源：共用 store._cand_filter_sql。
24. 「没找到」分清「数据缺失」与「筛选范围不符」：base/scoped 两份，base有 scoped空要说明在哪些批次。
25. 编辑显式保存+离开拦截（关闭/遮罩/Esc/切产品）；老板不要「N批次未拍到」噪音。
26. 同组连拍=拍照间隔：GROUP_GAP_SEC=45s 主规则，GROUP_MAX_PHOTOS=30 安全阀；改口径先 dry-run 看组规模。
27. 🔴 「按下瞬间就要干事」的回调必须走 `Listener.onPointerDown`，不能挂 `GestureDetector.onTapDown`：按钮若同时认单击/长按/横滑，手势竞技场未分胜负前 onTapDown 不回调，要等抬手才触发 —— 半按对焦就是这么被废掉的（静态检查全绿，只有 widget 测试 startGesture+pump 能抓）。
27. productlib 关联：自动关联只认 mode=='exact' 且 score≥0.5，最终≥0.70 才写；NO_LINK_KINDS(packing_list/scene) 绝不写；govern_one 与 relink 共用 _match_token。
28. MediaStore 列名必须带下划线前缀：`_display_name` / `_size`（10-08 真机 `Invalid token` 事故）——写 `display_name`/`size` 旧机能跑、新版媒体模块直接 SQL 分词拒绝；GalleryBridge 的去重查询是尽力而为，失败不挡保存。补拍流程必须 protectGroupFromRegroup/unprotectGroup 包裹（regroup 单张组回收 vs 补拍天然相撞=①②同根因）。

## productlib（Web 端，零 App 发版）铁律
- 顶栏永远一行：nav 不换行不收缩，spacer 先塌，topStat/visionPill 截断+title；装饰文字≤1400px 才藏。回归 checks/cdp_header.py。
- 路径唯一真源 paths.py：冻结资源 sys._MEIPASS、数据 exe 同级 data/；PL_HOME/PL_DB 可覆写。store.py import build_library 需 <根>/tools 两层 sys.path。
- 打包：build_portable.py --clean [--zip]（onedir~240MB，不开 onefile/UPX）；datas 映射 tools/productlib/web→web；hiddenimports 列全 tools.productlib.*；产物用 dist/<时间戳>/。
- 🔴 柜必须先由人建，导入照片永不自动建柜（Web 走 _require_container 报错，_ensure_container 只给 CLI/迁移）。
- 🔴 手动上传标准图：src_photo_id 存哨兵 UPLOAD_SENTINEL→按 src 查必须 AND IFNULL(origin,'crop')='crop'。
- 🔴 **标准图落盘布局 = 一个产品一个文件夹**：`data/standard/<code_norm>/<类别>[_n].jpg`（`code_norm` 归一化编码做文件夹名，`KIND_FILE_LABEL` 取中文类别名；同类第2张起加 `_n`）。`add_standard_image`/`add_standard_upload` 都走此布局；删图清掉空产品目录。`connect()` 里的 `_migrate_standard_layout` 把**历史扁平 `<sid>.jpg`** 幂等搬进对应产品文件夹（曾在子目录的跳过；失败不抛、不阻断启动）。导出给客户的目录仍平铺 `{编码}_{类别}.jpg`（老板习惯，不变）。
- 🔴 开发机绝对路径不能进产品代码：OCR 资产改 _find_assets() 多路径探测（PL_OCR_ASSETS>exe同级ocr\>_MEIPASS/ocr>仓库内）；改完正则查残留绝对路径赋值。
- 🔴 测试绝不能写真实配置/真实库：用临时目录+finally 复原，加「真实配置不得出现测试假值」硬断言；配置路径用 vision.config_path() 惰性求值。
- 🔴 治理失败必须给原因：pipeline._err_kind() 分七类+#gErrBox 逐类给动作。
- 🔴 重依赖缺失不能静默：pc_ocr_probe 加 OCR_AVAILABLE/OCR_MISSING，写入 build_portable.REQUIRED 让缺依赖在打包步炸。
- 🔴 ESM 导出错误只有 CDP 走查能抓：esm_syntax 只查语法查不出未导出名致全站白屏；新增 export 必跑 checks/cdp_regress.py；同函数别既 export 又写进 export{} 列表。
- 🔴 grid 容器塞分组段先摘 grid 类（.lsec 才不被压成竖排）；断言段宽/容器宽>0.9+组头高10~40px。
- 🔴 照片五档（全部/已关联/未关联/待确认关联/新产品确认）互相重叠，一律用选项卡 loadPhotoTabs，别各写两套；待确认取 cand_code_map 键值、新产品取 discovered_products photo_ids（复用既有口径防漂移）。
- 🔴 计数徽章与列表条数共用 store.photo_where_sql()：无筛选补 WHERE；base='FROM photos p'+join+where 漏 join 报 no such column。
- 🔴 慢聚合（角标全库模糊匹配）绝不挂列表主查询：独立端点 /api/photo-flags?ids= 前端异步补，没到就不显示别画成0。
- 🔴 localStorage['plCid'] 跨库共用：progress 接 ContainerError→400（非404）；containers.js 自愈脏锚点+wizard.js 兜底；提示挂常驻条（toast 被递归重载清掉）。
- 🔴 检查脚本别硬编码工具小版本：扫目录取最新（node 升 -6 曾 FileNotFoundError）。
- 报告分页：每页6张(2列×3行)显式切表+分页符；章节另起页；page_budget_ok() 护栏（装不下静默变4张/页）；数 docx 每页图数要数 w:tbl 里 a:blip 引用数非 media 文件数。
- **命名**：产品库页签/标题 = 「产品库」（原「标准产品库」，10-07 改，18 处）；照片页 = 「照片库」（原「预检照片库」）；**作业向导 = 「柜作业」**（10-08 老板选的，五步都围绕一个柜）。🔴 `settings.js` 的 `D:\G-TickPicture\标准产品库` 是**真实目录**，与界面名无关，**永远别改**。
- **做 PPT 别用 slidep**（10-09）：tencent-pptx 的 `slidep` 要联网下 56MB 演示引擎，本机网络受限、目录都建不出来。改用 **python-pptx 直接生成**（`outputs/集刻产品库培训手册/build_ppt.py`）。**生成后必须回读渲染看版式** —— 坐标是手算的，算错 python-pptx 不报错、打开才炸；本机无 PowerPoint/LibreOffice，用 `render_preview.py` 从 pptx 读回真实坐标重画 PNG（它抓出过深色块里文字掉出框、页脚压线、截图缩太小）。
- **抓界面截图的纪律**（`tools/productlib/checks/shot_for_ppt.py`）：①拍前关掉所有浮层，判据用「有没有 `.on` 类」**别用 display**（抽屉靠 transform 隐藏，display 恒可见）；浮层不止一套，产品详情是 `#pDetail` 不是 `#drawer`；要拍弹窗/抽屉本身得 `keep_modal=True`，否则守卫先把它关了。②步骤→截图映射写死，别用 `SHOTS[i+2]` 算术（有 continue 就全错位）。③裁底部空白要**排除右侧滚动条**，否则每行都算有内容、永远裁不动。
- **柜作业已并进柜页**（10-08）：`<section id="tab-wizard">` 没了，变成 `#tab-containers` 里的 `#ctListView`（柜列表）/ `#ctWizView`（柜作业）两个视图；导航无「作业向导」项，默认落在「柜」。入口三条：柜列表每行「柜作业 →」、作业里顶部「当前柜」下拉切柜、建柜后的**常驻**进入条。🔴 `showWizView/inWizView/enterWizard` **必须放 core.js** —— wizard.js 已 import containers.js，反向 import 就是 ESM 环（运行期 undefined，静态检查全绿看不出）。🔴 脏柜锚点提示条 `#wizWarn` 是**页面级**（柜列表顶部），别放回作业视图（视图默认隐藏=没人看得到）；`onTab('containers')` 要**无条件**跑 loadProgress（锚点自愈路径）。改**。
- 🔴 **柜号解析唯一真源 = `store._container_filter_sql` / `_container_list_sql`**（10-07 修）：口径 ①`container_id`→`containers.container_no`（柜实体，权威）②`batches.container_no` 直接相等（**老库兜底**，没挂 container_id 的批次不能消失）。**`batches.container_no` 是 v3 前的冗余列、早停更**（真实库 13/22 个批次是 NULL，曾让「未分柜」少算 257 件）；三处各写一份必然漂移（铁律 23）。下拉要**列柜实体表每个柜含 0 件空柜**（否则查不了「这柜为什么一件都没有」）；两路命中同柜取 max **不相加**。⚠️ **别断言「各柜之和==总数」**：同产品可属多柜（真实库 447+785，并集 786），正确不变量是「并集 == 总数 - 无归属数」。
- **监装细分 = AI 建议 + 人工确认**（10-07，commit 01c5f88）：细分挂在治理**已有的那次** vision.classify 上（零额外 API 成本），提示词带 4 组易混对照。🔴 **AI 建议绝不自动生效**：`supervision_tag`=人工确认值（报告唯一依据），`sup_tag_ai/_conf/_reason`=建议+置信度+理由，`sup_tag_confirmed`=人工是否表态（防重跑治理冲掉人工结果）。理由：报告区块④的 4 张柜况代表图从 supervision_tag 挑，**贴错的图会直接印进给客户的正式报告**，比留空危害大。枚举外/自造值丢弃且置信度+理由一起清空（不许「编的值+0.9 高分」）；用途非监装不给细分；三件套同生共死（「算过了不知多准」≠「没算过」）。
- 🔴 **路由顺序吃掉字面量端点**：`/api/photos/{pid}` 注册在前会把 `'supervision-tags'` 当 pid 吞掉 —— 端点写对、`checks/routes.py` 也绿，但返回的是**照片详情的形状**。字面量路由必须排在 `{pid}` 之前，且要在测试里写死顺序断言（**routes.py 只校验端点存在，抓不到顺序错位**）。
- 造 productlib 测试数据两条坑：①**必须用 `paths.db_path()`**，别自己拼路径；②服务端会清掉 `path` 指向文件已不存在的照片 → 造 UI 数据必须**真的生成 jpg**，否则缩略图 404、抽屉打不开，每条断言都假失败。
- 🔴 **升级助手.cmd 是现场双击入口**（10-10）：绿色包不含 Python，现场机双击 `.py` 打不开；`升级助手.cmd` 双击即调 `集刻产品库.exe --upgrade`（exe 自带 Python，spec hiddenimports 已收 `tools.productlib.upgrade`）。`.py` 只给开发机 `python upgrade.py` 用。说明书/培训手册第21页/STORY/README 口径一律写「双击 升级助手.cmd」，**别再写**「双击 .py」或「双击 exe --upgrade」(双击无法传参数)。升级引擎本身（备份→升级库结构→逐表核行数→冒烟）在 `tools/productlib/upgrade.py`，`server.py --upgrade` 接到它，`--data` 默认 exe 同级 data/ = 「把老 data\\ 拷进新目录」后的位置。

## 版本管理
- RELEASE.md/CHANGELOG.md，入口 tools/release.ps1 -Bump；工作区有别成果必须加 -CommitPaths。🔴 **release.ps1 内部已调 run_unsandboxed**（固定任务名 GtUnsandboxedRun），**外面不要再包一层** —— 内层重注册同名任务会让外层 78s 就误判完成退出，发版只跑到 4/8（pubspec 已升、没 commit/tag/APK）。直接用 PowerShell 工具后台跑 release.ps1 本体。MAJOR.MINOR.PATCH+BUILD，pubspec 真源。六道门禁：analyze/test/架构/build/CHANGELOG/版本号。签名密钥不入库。
- 已固化技能：flutter-win-bootstrap / flutter-scroll-position-debug / flutter-perf-audit / flutter-release-automation。
