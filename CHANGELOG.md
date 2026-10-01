# 更新日志

记录每个**发布版本**的用户可见变更。发版规则见 [`RELEASE.md`](RELEASE.md)。
格式参考 Keep a Changelog，条目按 `新增 / 修复 / 性能` 分组。

> 仓库 2026-09-29 才纳入版本管理。此前的 0.4.0 / 0.5.0 / 0.6.0 无变更记录。

---

## [0.13.0] - 2026-10-01

版本串 `0.13.0+14`（versionCode 14）。老板反馈：**四个 Tab 里有两页几乎没用**
——「采集」页里只有一个按钮，「概览」页全是装饰。本次按老板拍板做结构收敛，
**工作台从 4 个 Tab 变成 2 个** → 升 MINOR。

### 变更

- **「采集」Tab 下线，拍照入口并入整理页** —— 整理页顶部常驻
  「拍照入库」（实心主按钮）+「相册导入」，拍完直接回到这一页继续对应货品，
  不再需要在 Tab 之间来回切。相机本身仍是**独立全屏路由**（取景必须占满屏）。
- **整理页改名「照片」** —— 它现在同时管「往里加照片」和「把照片对上货品」，
  原来的名字只覆盖一半。
- **「概览」Tab 下线**，内容按价值分流：
  - **清单缺口**（唯一能可靠回答"漏拍了哪件"的地方）**搬进照片页** ——
    覆盖率那行「缺口 N 件」可点，打开缺口面板列出漏拍货品，
    底部直接给「去补拍」出口，而不是看一眼就完；
  - **拍照同步到手机相册** 收进 AppBar 的 ⋯ 菜单（底部抽屉）；
  - 三段式进度条、四个数字卡片、作业流程说明、换项目入口 —— **删除**
    （照片页的覆盖率头部已经承担了进度职责）。
- 监装部类下不再显示拍照按钮，改给一句明话：
  「监装照片在『预检』里拍 —— 拍完回到预检列表，把整组标为监装即可。」
  入库照片固定是预检，在监装页按快门会拍出这里看不见的照片。

### 测试

- 新增 `console_tabs_test.dart`：钉住底部只有「照片 / 交付」两个目的地、
  概览与采集已消失、拍照入口点了真的进相机路由。
- 新增 `gap_sheet_test.dart`：缺口面板列出漏拍货品（编码/名称/箱号），
  出口指向补拍。

## [0.12.0] - 2026-09-30

版本串 `0.12.0+13`（versionCode 13）。真机反馈：**微信单文件上限 1GB**，
1000 张原图打出的交付包 3GB+ 发不出去。老板拍板「压缩画质 + 超限自动分卷」，
并补充口径：**压缩不能丢关键信息（标签、箱号必须依然可读）** → 升 MINOR。

### 新增

- **交付照片压缩（默认开，可关）** —— 原生 BitmapFactory 两段解码
  （`inSampleSize` 降采样 → 精确缩放），长边 **2560px / JPEG 质量 85**，
  专门保证标签、箱号文字清晰。三条安全线：
  - **原图绝不改写**：压缩只发生在交付输出，App 内原图是取证底稿，
    压得不满意随时用原图重打；
  - **原图够小就直出**：长边不超目标的原图直接复制，零画质损失；
  - **压缩失败不丢照片**：单张失败（文件损坏/通道异常）自动回退复制原图。
- **交付包自动分卷（默认开，可关）** —— 超过 **500MB** 自动切成多个独立 ZIP
  （`…_第01卷-共03卷.zip`），每卷都含 manifest.json、独立可解压；按交付顺序
  整文件装卷，绝不把一张照片拆进两卷。关掉就出单包（走网盘场景）。
  顺带修复：**ZIP 里此前没有 manifest.json**，现在每卷都打进去。
- 交付页新增「压缩画质（微信传输）」「自动分卷」两个开关；完成卡片显示卷数，
  「发送交付包」一次带上全部卷。
- 预检新增提醒：关闭分卷且预计超 1GB 时，提前告知「微信发不出去」。

### 性能 / 修复

- 压缩走平台通道（原生串行，一张 12MP 位图 48MB，不并发顶爆低配机），
  按 8 张/块回进度；复制 + manifest + 分卷 ZIP 仍在后台 isolate 全同步执行
  （v0.11.0 的「零 await」纪律不变）。

## [0.11.0] - 2026-09-30

版本串 `0.11.0+12`（versionCode 12）。打包卡死/崩溃的**真正根因**终于定位并修掉
（v0.10.0 的流式 ZIP、v0.10.1 的去 PDF 都没打中），同时按老板要求把交付包里的
`_对照表.csv` / `_清单缺口.txt` 拿掉。含**性能修复 + 交付包内容变更** → 升 MINOR。
（未升 MAJOR：RELEASE.md 里 MAJOR 对应 `0.x → 1.0.0` 正式上线；包内少两个文本文件
不动 App 侧契约、无需迁移，且 v0.10.1 移除 PDF 联系表同样按包内容变更处理、只升了 PATCH。）

### 性能 / 修复

- **修复「打交付包卡死 / 崩溃（1000+ 张、70+ 组）」** —— 这一轮不再靠猜，而是把耗时**按阶段插桩**
  量出来，才看到真根因：整条链路**每个文件一次 `await`**。

  | 阶段 | 旧写法 | 每次是否 await |
  |---|---|---|
  | 汇总待复制清单 | `await File(src).exists()` | 是（跑在**主 isolate** 上） |
  | 复制照片 | `await File.copy()` / `openWrite().addStream(openRead())` | 是 |
  | 打 ZIP | `await ZipFileEncoder.addFile()`（内部 `await stream.close()`） | 是 |

  实测（同一台机器、同样 1000 张 64KB）：
  - 异步「每文件一 await」复制 = **184 秒**；同步复制 = **9～21 秒**。
  - 「发起异步文件 IO → 等事件循环回投完成事件」这一趟往返，在事件循环粗糙的环境要
    **约 100～184ms**。慢的**不是**字节吞吐 —— `openRead()` 纯读只要 1.1ms/文件 —— 而是**那一次 await**。
  - 1000+ 张时主 isolate 被这种等待长期占住 → 真机判定无响应，杀进程（表现为「一点打包就崩溃退出」）。

  修复（三处，缺一不可）：
  1. **打包链路全同步、零 await**：复制 `File.copySync`、清单 `writeAsStringSync`、ZIP 改用
     **同步**的 `ZipEncoder.addFile` + `InputFileStream`/`OutputFileStream`
     （`ZipFileEncoder.addFile` 是 async 的，不能用）。同步系统调用在调用线程直接完成，
     **完全不经过事件循环**，因此对事件循环抖动免疫。
  2. **整条重 IO 链路搬进后台 isolate**（复制 → manifest → ZIP）。UI 线程全程不阻塞，
     进度照跳、取消可点，不会「一点打包 App 就假死」；进度回传做节流（约 100 条/阶段），
     避免上千次 setState。取消时会清理不完整的 zip（isolate 句柄未释放时删不掉也不报错）。
  3. **汇总清单与自检也去 await**：`existsSync()` 取代逐张 `await exists()`；打包后的
     「照片数自检」不再用 `outRoot.list(recursive: true)` 异步遍历，改用已知的复制清单长度
     （`copySync` 失败即抛，长度即实际张数）。

  > ⚠️ 本机（Windows + Defender）文件 IO 计时波动极大 —— 同一段代码在 9s～82s 之间都出现过，
  > 所以**绝对耗时不可跨机器比较**。本次真正修掉的是两个**结构性**缺陷：
  > 「每文件一次 await」与「重 IO 占住 UI isolate」。

### 变更

- **交付包不再产出 `_对照表.csv` 与 `_清单缺口.txt`**（老板 09-30 拍板「这些都可以不要」）。
  交付包现在只含：`预检/`、`监装/`、`_未使用/`（勾选「含未使用」才有）、`manifest.json`，以及同名 ZIP。
  缺口 / 未对应 / 逐件照片映射等信息仍**完整保留在 `manifest.json`**（机器可读），报告员直接翻照片即可。
  - 删除 `DeliveryPlan.buildCrossReferenceCsv()` / `buildGapReport()` 及配套的 CSV、时间格式化辅助函数。
  - 交付页、整理页、`naming.dart`、`tables.dart`、`delivery_plan_builder.dart` 等处与
    「对照表 / 清单缺口」相关的文案、注释同步清理。
  - 测试改为**断言这两类文件不再出现**，并删掉仅为其存在的用例。

### 验证

- `flutter analyze` → **No issues found!** (57.1s)
- `flutter test` → **327 项 All tests passed**（含「大项目压力（1000+ 张 / 70+ 组）」：
  真跑 1000 张、ZIP 真解压、条目数完整、内存增量有界）
- `tools/check_architecture.ps1` → **RESULT: PASS**

### 真机验收

- [ ] 1000+ 张照片、70+ 组的项目生成交付包：**进度持续前进、UI 不假死、能取消、最终产出 zip**
- [ ] 包内只有 `预检/` `监装/` `manifest.json`（+ ZIP），**没有** `_对照表.csv`、`_清单缺口.txt`
- [ ] zip 可正常解压，照片张数与项目一致
- [ ] 打包过程中切换后台再回来，App 不被杀

---

## [0.10.1] - 2026-09-30

版本串 `0.10.1+11`（versionCode 11）。修复 1000+ 张 / 70+ 组项目打交付包时 APP 直接崩溃退出的问题，按老板要求移除 PDF 联系表，升 PATCH。

### 修复

- **修复「打交付包时 APP 直接崩溃退出」** —— v0.10.0 的流式 ZIP 修复没有解决问题，真机在 1000+ 张 / 70+ 组时依旧卡死并崩溃。真正的根因是 **PDF 联系表**（`ExportOptions.includePdf` 默认 `true`，人人都会生成）：
  - `_writeContactSheet` 把所有照片的 JPEG 字节攒进 `List<PdfTile>`；缩略图缺失时退到**读原图**（2-4MB/张），1000+ 张 = 2-4GB 常驻内存。
  - `buildContactSheetPdf` 用 `List<int>[...head, ...jpegBytes, ...tail]` 把每张图**展开复制**（boxed list，内存放大 8-10 倍），`_assemble` 的 `BytesBuilder` 再攒一份、`toBytes()` 又一份。
  - 三者叠加，1000+ 张规模下必然 OOM，Android 直接杀进程。

### 变更

- **移除 PDF 联系表**（老板 09-30 拍板「不需要 PDF 联系表」）—— 交付选项、生成逻辑、`pdf_contact_sheet.dart` 模块与相关测试整体删除。交付包现在只含：预检/监装 照片 + `_对照表.csv` + `_清单缺口.txt` + `manifest.json` + ZIP。
  - `ExportOptions` 去掉 `includePdf` / `litePdf`；`ExportEstimate` 去掉 `pdfBytes`；`DeliveryResult` 去掉 `pdfPath`。交付页不再有「照片联系表（PDF）」勾选框。
  - （`deliveries.pdf_path` 列保留不动，避免 DB schema 迁移。）

### 验证

- `flutter analyze` → **No issues found!** (32.4s)
- `flutter test` → **332 项 All tests passed**
- `tools/check_architecture.ps1` → **RESULT: PASS**

### 真机验收

- [ ] 1000+ 张照片、70+ 组的项目生成交付包：不再卡死、不再崩溃，进度走完并产出 zip
- [ ] 交付页不再有「照片联系表（PDF）」勾选框
- [ ] zip 可正常解压，含 预检/ 监装/ _对照表.csv / _清单缺口.txt / manifest.json

---

## [0.10.0] - 2026-09-30

版本串 `0.10.0+10`（versionCode 10）。一项卡死级性能修复 + 两项整理页体验升级（老板 09-30 拍板），最高档为新功能，升 MINOR。

### 性能

- **修复「生成交付包卡在 92%」** —— 实测 1000+ 张照片、70+ 组时打包阶段系统卡死。根因：旧 ZIP 实现把**所有照片 `readAsBytes` 进内存**（2-4GB），`ZipEncoder().encode` 再在内存里生成整个 ZIP 的完整副本 —— Android 应用堆直接被打爆。改为 `ZipFileEncoder` 流式写盘：输入/输出都按 1MB 块走磁盘，内存常驻约 3MB，与照片总数无关；JPEG 用 STORE 直存（再压只有 0.5% 收益），比 DEFLATE 快一个量级。打包进度现在按文件粒度推进（92% 后仍在动），支持逐文件取消，取消时清理不完整的 zip。

### 新增

- **组内添加照片** —— 整理页待处理组卡片新增「添加照片」：可从相册选择，或调相机补拍；拍/导完的照片自动挂进该组（相机补拍时取景框顶部有「补拍：照片将在退出后加入第 N 组」横幅提示）。
  实现上照片先照常入库，再由 `OrganizeRepository.attachPhotosToGroup` 挂组 —— 移动语义（照片即便已被自动分组抢先收走也能搬回来、空壳临时组自动清理），竞态免疫。已指派的组不提供此入口（confirmGroup 按组回填照片 itemId，事后加进来的照片会漏出交付计划），要补先撤销归属。
- 新增挂组链路测试 3 项（游离挂组 + photoCount 同步 / 临时组搬移清理 / 已指派组拒绝收人）。

### 变更

- **弱化低频入口**（老板 09-30）—— ① 组卡片「指派货品」从整行主按钮降为半宽描边按钮，腾出的位置给「添加照片」；② 未导入清单时工作台顶栏的「导入清单」从常驻文字按钮收进 ⋯ 溢出菜单（未导入清单时主流程是先拍先整理，清单随时能补）。

### 验证

- `flutter analyze` → **No issues found!** (4.7s)
- `flutter test` → **340 项 All tests passed**
- `tools/check_architecture.ps1` → **RESULT: PASS**

### 真机验收

- [ ] 1000+ 张照片、70+ 组的项目生成交付包：进度持续推进不再卡死，完成后 zip 可正常解压
- [ ] 待处理组卡片点「添加照片」→ 从相册选 2 张 → 照片出现在该组内
- [ ] 待处理组卡片点「添加照片」→ 相机拍摄 2 张（顶部有补拍横幅）→ 退出后照片出现在该组内
- [ ] 工作台顶栏「导入清单」收进 ⋯ 菜单仍可用（未导入清单的项目）
- [ ] 指派货品功能正常（按钮变描边样式）

---

## [0.9.0] - 2026-09-30

版本串 `0.9.0+9`（versionCode 9）。两项照片查看体验升级（老板 09-30 拍板），均为新功能，升 MINOR。

### 新增

- **相册选择器大图预览支持双指缩放** —— 现场要核对标签小字 / 封条号，
  一张 fit 屏宽的静态图看不清。长按格子进预览后：双指缩放（最大 5 倍）、
  拖动平移、双击复位，底部有操作提示。
  解码宽度从 1 倍屏宽提到 **2 倍屏宽** —— 1 倍的图放大 2 倍就糊（像素
  不够）；2 倍 = 放大 2 倍依然清晰，内存只多花约 14MB，单张预览页可接受。
- **监装照片可点看大图** —— 监装墙格子点按进入全屏查看页，与待处理 /
  已指派组同一套交互（双指缩放、左右翻页、右上角删除）。监装照片没有
  "组"的概念，构建影子组复用 `PhotoViewerPage`，页脚「第 0 组」覆盖为
  「监装照片 · 拍摄于 hh:mm:ss」。

### 变更

- **缩放手势抽公用组件 `ZoomableImage`**（`ui/widgets/zoomable_image.dart`）
  —— 之前这套 InteractiveViewer + 双击复位动画只住在
  `PhotoViewerPage._FullPhoto`，现在相册预览与全屏查看共用同一套，
  行为一致（现场人员不用学两种手势）。

### 验证

- `flutter analyze` → **No issues found!** (6.8s)
- `flutter test` → **337 项 All tests passed**
- `tools/check_architecture.ps1` → **RESULT: PASS**

### 真机验收

- [ ] 相册选择器长按任意照片 → 双指放大能看清标签小字 → 双击复位
- [ ] 整理页「监装」页签 → 点任意照片 → 全屏大图可缩放、可左右翻
- [ ] 全屏查看监装照片时右上角删除可用，删完回到照片墙且少一张

---

## [0.8.1] - 2026-09-30

版本串 `0.8.1+8`（versionCode 8）。修 v0.8.0 真机反馈「从相册导入后组内缩略图还是显示不出来」。

### 修复

- **从相册导入后组内缩略图显示不出来**（v0.8.0 真机反馈）：
  根因是 v0.8.0 的 backfill 只挂在 `OrganizePage.initState`，而
  `OrganizePage` 是 `IndexedStack` 子页 —— **进项目那一刻就 initState**，
  此时项目里还没刚导入的照片，backfill 找不到 missing 项；等用户点
  「从相册导入」完成后，initState 不会再触发，新照片的 `thumbPath`
  永远是 null，UI 显示空图标。
  修法：在 `import_paths.dart` 的 `importPaths` 尾段（导入落库后、
  SnackBar 之前），**后台** `unawaited` 启动 `backfillThumbnails`，
  补完 `ref.invalidate(openGroups / assignedGroups / supervisionPhotos)`
  让整理页三个流重读新 thumbPath。用 `unawaited` 而非 `await`：
  ①不阻塞 SnackBar 反馈（用户立刻看到「已导入 N 张」）；②不在测试场景
  （测试调 `svc.importFromGallery` 不调本函数），无 path_provider
  channel race 风险。`try/catch` 兜底 widget dispose 后 invalidate 抛错。

### 验证

- `flutter analyze` → **No issues found!** (5.3s)
- `flutter test` → **337 项 All tests passed**

### 真机验收

- [ ] 相册导入 N 张 → 立刻看到 SnackBar → 几秒后整理页组内缩略图出来
- [ ] 历史项目（v0.8.0 装的，有缺缩略图照片）进整理页 → initState backfill 兜底救回（v0.8.0 已修，复测）

---

## [0.8.0] - 2026-09-30

版本串 `0.8.0+7`（versionCode 7）。含「整理页缩略图回归修复」+「相册导入入口迁移」+「OCR 入口移除」三项，按 RELEASE.md「多类变更取最高档」升 MINOR。

### 修复

- **整理页缩略图显示不出来**（v0.7.0 引入的回归，三层叠加）：
  1. **失败时写了不存在的 thumbPath** —— 列表拿着它去显示永远是碎图；
     更坏的是 `photosMissingThumb` 只挑 `thumbPath IS NULL` 的照片，写上去
     之后这张照片**再也不会被补齐捞到**，缩略图等于永久报废。
     改法：失败时 `thumbPath` 留空，下一轮 backfill 还会救它。
  2. **生成时机错位** —— 缩略图是入库后**逐张**异步 `_enrich` 排队，列表
     不刷新，用户导入上百张立刻进整理页 = 一片空白等候队列慢慢排完。
     改法：新增 `backfillThumbnails` 批量补齐（一次原生往返 20 张），整理页
     initState 跑一次，补完 `ref.invalidate` 让列表重读。
  3. **历史项目缺图救不回** —— 旧逻辑只补"刚入库的"，老照片因失败 / 中断
     留下的 thumbPath=null 永远空白。`backfillThumbnails` 扫的就是
     `photosMissingThumb`，历史缺图一并救回。

### 新增

- **「从相册导入」按钮搬到整理页** —— 老板 2026-09-29 拍板：整理页就是
  「本项目已有的照片」的总入口，从相册补图天然属于这里，采集页只管拍。
  原采集页的「相册导入 / 微信导入」两个入口同时撤销。

### 变更

- **删除微信聊天记录导入功能** —— 文件级删除：`wechat_import_service.dart`
  与 `wechat_import_page.dart` 全部清掉。原入口被相册导入替代。
- **移除 OCR 识别入口** —— 实地多轮真机识别从未成功过。按老板「只关入口、
  代码保留」的决定：整理页移除 OCR 触发、进度横幅、设置面板、建议条、
  重跑 / 接受 / 证据按钮；归属改回纯手动指派。`domain/ocr`、`domain/suggest`
  及原生 PP-OCR 桥接、onnxruntime 依赖、DB 列**全部保留**，日后要恢复只需
  重新接回入口。

### 验证

- `flutter analyze` → **No issues found!**（ran in 7.4s）
- `flutter test` → **337 项 All tests passed**（`perf_optimization_test.dart`
  已按新验货逻辑修正 mock）
- `tools/check_architecture.ps1` → **RESULT: PASS**

### 真机验收

- [ ] 装包启动无崩溃
- [ ] 相册导入 → 立刻进整理页 → 缩略图 100% 显示出来（不再一片空）
- [ ] 整理页底部「从相册导入」可用，原采集页入口已消失
- [ ] 整理页内能指派货品（不再看到 OCR 建议 / 设置 / 重跑按钮）
- [ ] 历史项目（有缺缩略图照片）进整理页 → 缺图自动补齐

---

## [0.7.0] - 2026-09-29

版本串 `0.7.0+6`（versionCode 6）。含「相册位置记忆修复」+「全 App 性能优化」两项。

### 修复

- **相册选择：退出再进入回到顶部** —— 不是一个 bug，是三个叠在一起，缺一个就还是回到顶部：
  1. **保存侧**：只在 `dispose()` 按 `ScrollController.offset` 反算位置，但路由拆除时
     controller 常已 detach（`hasClients=false`），offset 取到 **0** → 存下**列表第一张**。
     实测退出位置 12895px，prefs 里存下的 `savedId=1`。
     改法：滚动过程中就记录顶部那张照片，dispose 只落盘、不再用失效的 offset 重算。
  2. **恢复侧**：GridView 是懒构建 Sliver，`maxScrollExtent` 远小于真实内容高度
     （加载 240 张时 max 仅 10332px，真实 20552px），`jumpTo` 被静默截断在中途，
     UI 却提示"已回到上次浏览位置"。改法：跳跃—等帧—补页—再跳的逼近式跳转。
  3. **行高公式**：padding 算了两遍（左右各 8 写成 `pad*2`），每行差约 5px，越深越偏。
- 时间轴"跳到指定日期"走同一条逼近式跳转（原本被同一个 clamp 砍着）。
- 切相册无效：`_init()` 每次都重载 `gallery.last_bucket`，把新选的相册用旧值盖回去。

### 性能

- **原图不再复制两遍**：原生复制到临时目录 → Dart 再 `copy` 进项目目录，选 100 张多写约 500MB。
  临时目录搬到与项目目录同根，改 `rename` 原子移动（跨分区自动回退 copy）。
- **MediaStore 查询从 2N 次降到 N/400**：文件名 + 拍摄时刻改成一条 `IN(...)` 批量取。
- **缩略图**：N 个 `Isolate.run` **同时**并发整图解码（低配机内存触顶的直接原因）。
  改并发闸门（按机型 1/2/3，**排队不丢任务**）+ 原生 `BitmapFactory.inSampleSize`
  解码期降采样 + RGB_565。实测 2.4MB 真实微信图：isolate 路径 **685ms/张**。
- **相册页**：`build()` 里现算时间轴 min/max（滚到深处就是每帧 O(n) 上千条）改缓存字段；
  滚动时改个时间轴就整页 `setState` 重建网格，改 `ValueNotifier` 局部重建；
  缩略图缓存改**有界 LRU(240)** + 同 id 共用 future（旧 static Map 只增不减，
  且 inFlight 时新 tile 会永久空白）。
- **列表**：`build()` 里的 `File.existsSync()` 全部去掉（几百格 = 每帧几百次同步 IO），
  交给 `errorBuilder` 兜底；各尺寸格子补 `cacheWidth`，不再按原图尺寸解码。

### 新增

- **设备分级 `DeviceTier`**（low / mid / high）：新增原生 `PerfBridge`（`gtick/perf`）
  取设备画像（memoryClass / totalMem / lowRam / 核数），据此给预算 —— 缩略图并发 1/2/3、
  相册分页 60/90/120、缩略图 192/224/256px、图片缓存 32/64/96MB、网格预构建 200/400/600px、
  导入分批 15/25/40。画像在启动时后台取（**不 await**），取不到按中档。
- **导入进度反馈**：相册页分批读取显示「正在读取 x/N」；落库阶段弹不可取消进度框
  （≥8 张才弹）。耗时没变，但"点了没反应"和"系统还在动"是两回事。

### 验证

- `flutter analyze` → **No issues found!**
- `flutter test` → **337 项 All tests passed**（新增 `perf_optimization_test.dart` 9 项、
  `gallery_picker_position_test.dart` 3 项）
- `tools/check_architecture.ps1` → **RESULT: PASS**
- `flutter build apk --release` → **EXIT=0**，产物时间戳已核对

### 真机验收

- [ ] 装包启动无崩溃
- [ ] 相册选 50 张以上导入（记录耗时）
- [ ] 相册翻到深处 → 退出 → 再进入 → 回到上次那一行
- [ ] 低配机（2–3GB RAM）跑一遍上面两条
