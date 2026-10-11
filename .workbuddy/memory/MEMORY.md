# 项目：G-TickPicture（集刻-采集）

## 定位与环境
- 仓库预检监装 Android 取证工具（Flutter 3.29 + Riverpod + drift，minSdk26）+ Web 端 productlib（FastAPI+SQLite+PyInstaller 绿色包，tools/productlib/，零 App 发版）。细节看当日 daily log。
- Flutter `D:\dev\flutter`；SDK `D:\dev\Android\SDK`；JDK21；agent 跑 flutter 必走 tools/run_unsandboxed.ps1（EXIT= 行才权威）。
- Python `C:/Users/Bone/.workbuddy/binaries/python/versions/3.13.12/python.exe`；productlib 源码服务 8765。

## 核心原则
- 三段式物理隔离（采集→对应→交付）；采集期零智能；归属 itemId 只 AssignService 写。
- 分组=按批次一组（5min 续接窗口）；原始文件永不改名；措辞禁「现场未见」。

## 工程铁律（App 端）
1. UI 禁 import data/；采集 NewPhoto 无归属；服务不持 BuildContext。
2. drift：时间 int 毫秒；改表先 build_runner；迁移幂等（PRAGMA 探测）、onUpgrade 事务坑见 daily log。
3. 拍照流水线：`_capturing` 只锁取帧，落盘/入库走 core/serial_queue.dart；dispose 前 `await _sink.drain()`；失败走 CaptureService.errorStream 禁静默。
4. confirmGroup 先写 assignments 再改 itemId；Value.absent()=跳列、Value(null)=清空。
5. 「按下瞬间干事」必须 Listener.onPointerDown（GestureDetector.onTapDown 会被手势竞技场吞）。
6. 改 Kotlin 先 `gradlew :app:compileReleaseKotlin` 再发版；发版中断续跑用 `-Bump none`。
7. 性能：批量 IN(...) 分批400；缩略图原生 PerfBridge；写原图走 isolate；build() 禁同步 IO。
8. MediaStore 列名必须下划线前缀（`_display_name`）；分桶禁 GROUP BY。

## productlib 铁律（Web 端）
- store.py 唯一写入口；路径唯一真源 paths.py；打包 build_portable.py --clean。
- **数字同源**：统计/徽章与列表共用同一 SQL（photo_where_sql / _container_filter_sql / _cand_filter_sql）；慢聚合绝不挂列表主查询。
- **柜号解析**：container_id→containers.container_no 权威 + batches.container_no 老库兜底；两路命中取 max 不相加。
- **路由**：字面量端点排在 `{pid}`/`{cid}` 前；新端点必须登记 checks/routes.py。
- 照片五档一律 loadPhotoTabs；监装细分=AI 建议不自动生效（supervision_tag 人工确认才生效）。
- 测试：不写真实库；造 UI 数据必须真生成 jpg；别断言「各柜之和==总数」（并集==总数-无归属）。
- ESM/CDP：静态检查抓不到运行期环 import，必跑 cdp_regress；CDP 打 8765=旧进程假绿，用 PL_PORT 起隔离实例。
- 报告分页：每页 6 张（2×3）显式切表+分页符；page_budget_ok() 护栏；**纸型必须显式设 A4**（python-docx 默认 Letter，版式常量与产物实际值要闭环校验，10-11 事故）。
- 选图（④）：编码核对照 + 监装照两块；picks 新格式 {codes, trucks, conds} 兼容旧平铺；trucks 缺键=自动、[]=明确留空（10-11）。
- 命名：产品库/照片库/柜作业；`标准产品库` 是真实目录名永别改。
- 现场升级双击 `升级助手.cmd`（exe --upgrade）；别写「双击 .py」。
- 做培训 PPT 用 python-pptx（别用 slidep）+ render_preview 回读版式。
- CDP 环境坑：shell 有 http_proxy → urllib 要 no_proxy、Edge 要 --no-proxy-server；/json/list 第一个 page 可能是 sync-confirmation-dialog，必须按 URL 挑页。

## 版本管理
- tools/release.ps1 -Bump（内部已调 run_unsandboxed，外面别再包）；六道门禁；签名密钥不入库。
- tag：App 端占用 v0.x，productlib 用 **pl-v** 前缀（pl-v0.7.0，2026-10-11）。
- 打包版验证铁律：源码测试全绿 ≠ 打包版能跑（裸连接 row_factory 事故）；现场发版必须实测打包版。
