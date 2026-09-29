# 更新日志

记录每个**发布版本**的用户可见变更。发版规则见 [`RELEASE.md`](RELEASE.md)。
格式参考 Keep a Changelog，条目按 `新增 / 修复 / 性能` 分组。

> 仓库 2026-09-29 才纳入版本管理。此前的 0.4.0 / 0.5.0 / 0.6.0 无变更记录。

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
