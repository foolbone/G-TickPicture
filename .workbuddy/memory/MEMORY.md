# 项目：G-TickPicture（集刻-采集）

## 定位与环境
- 仓库预检监装 Android 取证工具（Flutter 3.29 + Riverpod + drift，minSdk26）+ Web 端 productlib（FastAPI+SQLite+PyInstaller 绿色包，tools/productlib/，零 App 发版）。细节看当日 daily log。
- Flutter `D:\dev\flutter`；SDK `D:\dev\Android\SDK`；JDK21；agent 跑 flutter 必走 tools/run_unsandboxed.ps1（EXIT= 行才权威）。
- Python `C:/Users/Bone/.workbuddy/binaries/python/versions/3.13.12/python.exe`；productlib 源码服务 8765。
- productlib 双安装：主装版 `D:\集刻产品库\集刻产品库.exe`（端口 8766，老板实际用，data=`D:\集刻产品库\data`）与验证测试版 `D:\集刻产品库_验证测试版\`（8765）；端口避让做在 exe 内（8765 占用则落 8766）。**agent 沙箱留不住常驻服务**（schtasks 拉黑/Start-Process 被挡/cmd start 随命令回收）——最终验证要「拉活+校验」写在同一条命令里，常驻只能用户双击启动。
- **多会话同工作树**：别人的分支切换会把未提交改动卷进自动 checkpoint 提交（2026-10-22 实证，改动在 `dcd2940` 找回）——**小步快提交**，长任务动手前先 `git log`/`git status` 确认 HEAD 没被别人动过。

## 核心原则
- 三段式物理隔离（采集→对应→交付）；采集期零智能；归属 itemId 只 AssignService 写。
- **分组口径（2026-10-23 起 v0.28.0）**：**普通拍摄默认留在「未分组」**，不自动成组；只有**相册导入**按「一次导入一组」自动成组；组内补拍直接写入目标组。`regroupPending(projectId, {includeCamera})` 默认 true 保留显式整理旧行为，App 自动整理入口一律传 false；自动补组信号用 `watchPendingAlbumPhotoCount`（只算 album 来源），`watchPendingPhotoCount` 仅作诊断。原始文件永不改名；措辞禁「现场未见」。
- **App 照片命名 = 连拍判据第一手证据**：`yyyyMMdd_HHmmss_000NN.jpg`（时间戳=快门时刻，末段=会话连拍序号），交付结构 `预检/<箱号>/xxx.jpg`。同件货照片 = 同箱号目录 + 秒级~分钟级时间窗 + 连拍序号相邻。三条硬教训：
  ① `import_seq` 是文件扫描顺序、跨箱号跳跃，禁取「邻居」；按目录键建索引（carton_no > dirname(path)，import_standard_folder 的 file 列只有 basename，靠它判目录=全库同目录）。
  ② 时间窗按文件名形态分档，不看 `time_src` 列——App 命名也是 'filename' 但快门时刻可信（300s），微信命名/mtime 才放宽（1800s）。看秒差用 `time_trustworthy()`。
  ③ k 条上限必须在过滤之后；候选函数带 `anchor`（当前照片）。
- group_idx：import_standard_folder 曾写成自增序号（每张自成一组，连拍功能全死），已改导入后调 `regroup_photos_by_time`（目录强制切组）；改口径后清 `_cand_cache.json`（_cand_stamp 不含 group_idx 维度）。

## 工程铁律（App 端）
0. **进下一层必须 `context.push` 不能 `go`**：go 是替换栈，系统返回直接退 App；返回按钮 `canPop ? pop : go` 兜底。
0b. 交付记录在 `deliveries` 表；「历史交付包」读 `DeliveryRepository.recentByProject`，多卷从文件名 `_第NN卷-共MM卷.zip` 还原；drift 行不外泄 UI（domain/export/delivery_history.dart 纯模型）。
0c. **交付默认不压缩**（ExportOptions.compressPhotos=false，2026-10-20 老板拍板）；改默认值要扫所有相关测试——靠默认值走目标路径的用例会假绿。
1. UI 禁 import data/；采集 NewPhoto 无归属；服务不持 BuildContext。
2. drift：时间 int 毫秒；改表先 build_runner；迁移幂等（PRAGMA 探测）。
3. 拍照流水线：`_capturing` 只锁取帧，落盘/入库走 core/serial_queue.dart；dispose 前 `await _sink.drain()`；失败走 CaptureService.errorStream 禁静默。
4. confirmGroup 先写 assignments 再改 itemId；Value.absent()=跳列、Value(null)=清空。
5. 「按下瞬间干事」用 Listener.onPointerDown（onTapDown 被手势竞技场吞）。
6. 改 Kotlin 先 `gradlew :app:compileReleaseKotlin`；发版中断续跑 `-Bump none`。
7. 性能：批量 IN(...) 分批400；缩略图原生 PerfBridge；写原图走 isolate；build() 禁同步 IO。
8. MediaStore 列名下划线前缀（`_display_name`）；分桶禁 GROUP BY；**selection 禁 SQL 表达式/函数**（真机成功返回却 0 行，v0.21.1）——过滤一律 cursor 遍历内存做，selection 只许「裸列 = ? AND」。

## productlib 铁律（Web 端）
- store.py 唯一写入口；路径唯一真源 paths.py；打包 build_portable.py --clean。
- **数字同源**：统计/徽章与列表共用同一 SQL；慢聚合绝不挂列表主查询。
- **④选图自动值同源铁律**（2026-10-25）：④呈现的自动值必须与后端 `loading_report_data(picks=None)` 逐一致——`condition_photos` 与④候选**同一个池子**（usage=监装 + `_src_ok` + 排无效，同排序），⑦自动组合同样补 src 过滤；缺 usage/缺文件的 tagged 照混进报告 = 真 bug（真实库 MIEU2012616 实证）。回归 `sup_auto_base.py` G 组 + 打包实测 D2 全柜核对锁死。
- **facet 计数必须排除自身维度**（2026-10-19）：同一份 WHERE 同时 GROUP BY 用途和分类 → 选了 A 后 A 维度只剩 A 一项，树上其他项消失。数用途只带 kind、数分类只带 usage。
- **async 里 TypeError 是静默的**：rejected promise 不触发 CDP exceptionThrown，表现「列表空、无报错」；结构改字段必须全局搜引用点，取值防御式 `(x || []).length`。
- **报错里出现 `No item with that key` 一定是 `sqlite3.Row` 取错列名**（不是网关/第三方文案）：SELECT 列表里没有该列就抛 `IndexError`。现场案例 pl-0.18.19 试调端点 `SELECT path` 却取 `r['id']`，被误判成「key 无效」反复换 key。顺带排查：连接是否在 finally 里提前 close（同函数的第二个坑）。
- **连通性试调/健康检查类端点绝不能复用「会降级」的业务函数**：`vision.classify/describe` 为保治理管道不中断会把异常吞成 None → 试调「key 填错也报调用成功」。要单写不吞异常的底层探测（`vision.probe`），成功弹模型原话、失败抛真实原因。试调选图也要挑**源文件真在**的，别固定取第一行（第一张缺失就永远测不了）。
- 柜号解析：container_id→containers.container_no 权威 + batches.container_no 老库兜底；两路命中取 max 不相加。
- 路由：字面量端点排在 `{pid}`/`{cid}` 前；新端点登记 checks/routes.py。
- **部类双口径坑**（v0.22.2）：预检墙查「组」、监装墙查「照片行」——改部类必须组+行同步改（setGroupCategory 事务两写）；改回预检还要摘组（group_id=null）。
- 测试：不写真实库；造 UI 数据必须真生成 jpg；别断言「各柜之和==总数」；**入库按内容 hash 去重——同色 PIL 图只进 1 张，段数/张数断言会假绿**。
- **单测 exit 2 = SKIP 不是失败**（2026-10-25 起批量跑法铁律）：`cond_multi`/`loading_report`/`report_paths` 缺真实客户清单（`9.13 5x40HQ\MIEU2012616.xlsx`，不随仓库分发）时设计为 exit 2；全套 41 文件真绿口径 = 38 PASS + 3 SKIP + 0 FAIL，非零一律当红会连报三轮假失败（真实清单还会被外部会话增删）。
- **docx 媒体按平均色验「报告到底出了哪几张」**：fixture 纯色 jpg（R 通道 seed 区分），解压 `word/media/*` 算 1x1 平均色，TOL=12—— picks 三态/改判的强证据。
- **testWidgets 三坑**：① FakeAsync 不 flush 真实事件循环——IO/drift await 必须包 `tester.runAsync`；② `overrideWithValue` 在 pumpWidget 时封对象，fake 要同对象改内容；③ mock makeThumbs 必须真写非空目标文件。
- **readonly database 报错先探可写性**：强杀 8765 后立刻重启，WAL 恢复窗口首条写报一次 readonly，等几秒即恢复；真只读才持续 500。
- ESM/CDP：静态检查抓不到运行期环 import，必跑 cdp_regress；CDP 打 8765=旧进程假绿，用 PL_PORT 隔离实例。ES module 函数不挂 window，Runtime.evaluate 调用抛 ReferenceError 且被忽略。
- 报告分页每页 6 张（2×3）；**纸型必须显式设 A4**（python-docx 默认 Letter，10-11 事故）。
- 选图（④）：picks 新格式 {codes, trucks, conds}；trucks 缺键=自动、[]=明确留空。
- **柜作业时长**：按 `(batch_id, group_idx)` 作业段算，绝不取全柜 MIN/MAX(taken_at)（EMCU 跨 334h 实为多次作业）；净时长=段区间并集长度；零散判据只看宽段（单段>12h）。文案口径 core.js 的 fmtDur/workRange/workDur。
- 命名：产品库/照片库/柜作业；`标准产品库` 是真实目录名永别改。
- **编码检索**：现场记编码是后几位/中间几位，matchKind 分级 精确>后缀>前缀>包含；匹配在 Dart 侧做，零迁移；归一只在 domain/search/code_norm.dart；最近搜索 SP 10 条。
- **待关联口径**：「只有产品需要关联」——只有产品图（label=0201/product=0202）进待关联；真源 schema.LINKABLE_KINDS 白名单 + usage<>'监装'；八处同源（_UNLINKED_SQL 列表/徽章/树/箱号/工作台/stats/discovered/merge + _cand_filter_sql + pipeline）；UI 显示「待关联」不是「未关联」；未识别（kind=NULL）不进队列。
- 现场升级双击 `升级助手.cmd`。
- **报告 ④/⑦ 槽位唯一真源** `schema.CONDITION_SLOTS` / `TRUCK_SLOTS`（顺序+cap+来源标签+英文图注）：④四槽各 cap1、柜侧槽=带柜号/其他侧面/未分侧三档并集；⑦固定叙事 车头1→带柜号1→**其他侧面2**→空柜3→装柜过程(不限,时间升序)→其他(不限)→锁门1，缺档不留位（0.18.21 起其他侧面 1→2，老板口径「有柜号1张＋两个其他侧面」）。**老照片只标了「柜侧」也不用重标**（④当选、⑦归其他侧面）——真实库 MRSU6143915 实证 带柜号0/其他侧面4。cap 只有这一处：两个前端都从接口读，别再写第二份常量。打包级回归 `checks/pkg_verify_slots.py`（22 项，解 docx 用 media 平均色认图验顺序，版本号自动取 server.py），真实库只读查 `checks/probe_realdata_slots.py`。
- **agent 环境跑打包版 exe 三坑**：① 程序**目录**含中文 → PyInstaller 报 `Could not load embedded PKG archive`（路径被按 ANSI 写成 ????），复制到纯 ASCII 目录即可（exe 文件名带中文无妨）；② 本机 `http_proxy=127.0.0.1:9752` 会把 localhost 也代理掉 → 全套请求 502「积极拒绝」，脚本 pop proxy + `ProxyHandler({})`、curl 加 `--noproxy '*'`；③ 沙箱留不住常驻进程，拉活+查询必须同一个进程跑完。
- **升级验证测试版时 data 在程序目录内**（exe 同级 `data/`，2026-10-27 实测 998M）：整目录改名前要先把 data 挪回新目录，否则新程序起来是个空库。
- **照片落地唯一去处 = `data/origin/`**（2026-10-27 压缩包导入事故）：`uploads/zips`、`uploads/<id>` 都是**临时目录，导完即删**，所以导入必须 `force_copy=True` 把照片复制进 origin 再删源；**绝不能用「源在不在 data 内」判断生命周期**（临时目录也在库里 → 不复制 → path 指向马上被删的目录 → 图全打不开）。`import_standard_folder` 返回 `copy_failed` 时禁止删临时目录。回归：`tests/zip_import.py`（14 项）、`checks/pkg_verify_zip.py`（8 项，打包版）。
- **原生 `<input type="file">` 必须自己造「清除」**：框架变量清空不影响 DOM 显示值，且同文件重选不触发 change —— 现场症状「选过就锁死、关掉重开还挂着」。清的时候 `input.value=''` 一起清。
- **编码形态**：真实库 399/400 是数字+字母混合（2030BG0000098），`_LOOKS_CODE_RE`=`^[1-9][0-9A-Z]{7,17}$`（store/vision 同步）；OCR 读出的前缀（PN:）统一走 `store.strip_code_prefix` 剥。
- **photo_ignored 列 ≠ is_invalid**：忽略只退本次关联队列，后续柜 relink 仍捞回；改队列口径时 _UNLINKED_SQL/_cand_filter_sql/discovered A/B 四处带 `IFNULL(photo_ignored,0)=0`，_cand_stamp/_np_stamp 缓存戳必须含忽略维度；set_photo_ignored 幂等要先查后改。
- 照片库选项卡：全部/已关联/待关联/已忽略/无效图片。
- **分类体系**：photo_usage 01 监装/02 预检/03 其他 → photo_kind 0201–0205 / supervision_tag 0101–0107；键是存储口径永不变，改只改显示文案（core.js KIND_LABELS + drawer.js SUPTAGS）；**编号不上 UI**。
- **性能缓存**：cand_code_map 内存 TTL + 落盘 `_cand_cache.json`，内容戳带逻辑版本号 + photo_usage 维度 + threading 锁；invalidate 同步清盘。预览图慢主成本是 PIL thumbnail 解码大图。
- CSS 陷阱：flex 容器包 img 会裂开——容器高度跟着受限图片走就用 `display:block;line-height:0` + img `margin:0 auto`，改前用 CDP 量盒模型。
- **功能入口禁止用数据状态当 v-if / disabled 条件**（2026-10-23 两连翻车）。① 按钮 `v-if="miss.missing"` 只在有缺失时才渲染 → 健康机器上整个功能「不存在」，老板报「没看到一键补拷功能」；② 主按钮禁用条件含 `srcDirty || !scan || !scan.name_hit` → 扫描慢/无命中/扫描报错三种情况按钮永久灰，报「选了目录点不了」。正确口径：**入口常驻**（无问题时退成中性文案，如「照片体检」），**禁用只看「有没有前置输入 + 是否正在忙」**，辅助统计一律不做闸门（后端动作自己要能独立跑完）。同理：统计/预检失败必须显示原因，不能 catch 静默置 null。
- **界面验完之后要对「正在跑的实例」再取一次证**：单测和 e2e 都跑在自己造的隔离库里，全绿也不代表用户那台机器看得见。有 `checks/probe_missing_ui.py` 这类只读探针（查实际加载的 js 名 / 接口返回 / DOM 文案 / JS 异常 / 截图），现场说「没看到」时先用它。

## App 端系统相机拍照收图（v0.24.17+ v2 架构，feat/system-camera-v2）
- **v2 = 同步契约 + 拉模式**（12~16 的「返回即回 App + native→Dart 反向推送」连续四版真机翻车后推倒重来）：launchSession 相机返回后同步收首批（≤2s）随结果返回；晚到照片 Dart 每 700ms 调 collectLate 拉差集（changed=true 走修复重拷）；连续 3 空轮且 ≥5s 或 30s 上限收口；endCollect 释放上下文（120s 自清兜底）。**无推送、无会话状态机、无广播流**；结局 missed（大概率拍了但 0 收到，必须明说）。
- **媒体库来源免 EOI（v0.24.18）**：IS_PENDING=0 就是 OS 的「已写完」信号；EOI 末 16 字节窗会把「EOI 后带私有数据段」（三星 SEF 尾巴）的 JPEG **永久否决**（真机实锤：快照 1 张连续 4 轮 usable=0）。fs 来源保留 EOI 但尾窗 512 字节。交早了有 changed 修复兜底——**宽容比误杀安全**。
- **collectLate 差集必须含媒体库增量**，不能只看 fs 扫描（相机写到没扫到的目录时晚到永远收不到）。
- **onActivityResult 对称分支的清理必须成对审查（v0.24.18）**：会话分支漏清 pendingResult → 首场之后所有 launch/launchSession 永远 ALREADY_RUNNING，「拍照按钮永远进不去」且 Dart 降级单张也死。
- diag 三数口径「媒体库 可用/快照/fs」+ EOI 豁免张数，随 launchSession/recoverSession 回传落「关于」面板——现场排障截图即可定位。
- ingest：move:false、galleryMirror:false；一次性服务 dispose(awaitDerived:false)；并发上限 3 且前置 startSession（5min resumable = 同一批次的续接窗口；注意 2026-10-23 起普通拍摄不再自动成组）。
- **进程被杀恢复**：收图三要素写原生 SP("syscam_pending")，启动 recoverSession 全量重收，DB 账本 system_capture_shots 按 source_path 过滤防重复。
- **native→Dart 反向 invoke 必须主线程**（v0.24.13 教训，v2 已无推送通道但规则仍在）：FlutterJNI.dispatchPlatformMessage 有 ensureRunningOnMainThread 硬断言；线程前提要落到引擎源码，不能信注释。
- **卓易通（鸿蒙 NEXT 兼容层）不受支持**：相机桥写不进 App 私有目录；现场取证用普通 Android 手机。
- Kotlin 坑：跨线程上下文先捕获成局部变量再清字段；`map[k]?["x"]` 非法（用 .get()）；`val x = try { if (c) continue } catch` 报「if 缺 else」。

## 版本管理
- tools/release.ps1 -Bump（内部已调 run_unsandboxed，外面别再包）；六道门禁；签名密钥不入库。
- **接「打包发版」先核对基线（2026-10-23 重大事故）**：`git tag --sort=-creatordate | head` 与 `app/pubspec.yaml` 的 version 必须同代。仓库曾被重置成 **v0.24.19 快照**，pubspec 落后于已发 v0.27.0+58；从旧快照构建直接覆盖掉 v0.25~v0.27 共 30 个文件/1400 行（含「拍监装照」）→ 只能靠 v0.28.2 全量 checkout v0.27.0 的 app/ 恢复。**pubspec 与最新 tag 不一致时先问以哪个为准，绝不在落后基线上构建。**
- **release 中止后重发先回滚 pubspec 到上一版**（中止前已改写，直接重跑会跳号）。
- **构建必须在版本号写入之后**：先手改 pubspec → 构建 → release.ps1 `-Bump none` → 手动归档 APK。先 build 后发版=APK 内部还是旧版本号（踩两次）。
- **-CommitPaths 别用宽目录**；提交前核对 `git diff --cached --name-only`。
- run_unsandboxed 等待逻辑=轮询 OutFile 里任务自写的 `EXIT=` 行；禁用「大小稳定+任务状态」启发式（flutter test 有 224s 静默段会误判）。**计划任务名固定，两个并行调用互相覆盖输出丢失——只能串行。**
- **长任务一律 `run_in_background: true`**：前台跑全量 flutter test 会被 `^C` 杀；PowerShell 工具跑 release.ps1 会被 600s 回收——要么后台，要么门禁手动跑完后 `-SkipGates -SkipBuild` 续跑。
- tag：App 端 v0.x，productlib 用 pl-v 前缀。
- 打包版验证铁律：源码测试全绿 ≠ 打包版能跑；现场发版必须实测打包版。
