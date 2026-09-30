import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../core/constants.dart';
import '../../core/logger.dart';
import '../../data/db/database.dart';
import '../../data/fs/project_paths.dart';
import '../model/delivery_plan.dart';
import '../model/delivery_readiness.dart';
import 'delivery_plan_builder.dart';
import 'export_service.dart';

/// 打包导出服务的真实实现 —— M5，09-27 升级为「预检 / 监装」两大部分。
///
/// ── 交付结构（老板 09-27 拍板）─────────────────────────────────
///   ① 照片先分**预检 / 监装**两大部分（整理时人归的类）。
///   ② 监装与货品清单无关 → 全部进 `监装/` 一个文件夹，用原始文件名。
///   ③ 预检按**整理时人指定的箱号**分文件夹 → `预检/箱A/`；
///      对应上编码的用交付命名，没对应上的用原始文件名，同一个箱号目录里。
///   ④ 整份交付一个箱号都没指定 → 预检内部保持平铺（不造 `_未分箱/`）。
///
/// 包内布局：
/// ```
/// 集刻交付_<项目名>_<日期>/
/// ├── 预检/
/// │   ├── 箱A/
/// │   │   ├── 007_103010013345AMX_01.jpg   ← 对应上了：交付命名
/// │   │   └── P_20260927_101234.jpg        ← 没对应上：原始文件名
/// │   └── _未分箱/                          ← 没指定箱号的（若有箱号时）
/// ├── 监装/
/// │   └── P_20260927_110000.jpg            ← 与清单无关，一个文件夹
/// ├── _未使用/                              ← 勾选「含未使用」才有
/// └── manifest.json                         ← 机器可读的交付清单
/// ```
/// 同时打一个 ZIP 便于微信直发。
///
/// 2026-09-30（老板）：包内不再产出 `_对照表.csv` 与 `_清单缺口.txt`，
/// 交付包只留照片 + manifest —— 报告员直接翻照片即可。
///
/// ── 三条硬约束（不要为了"快一点"破坏）───────────────────────
///   1. **原始文件永不改名**。包内照片是**副本**，源文件只读。
///      §6.4 的底线：现场照片是证据，任何重命名都是篡改风险。
///      （包内改名只发生在副本上，且只针对"对应上了"的照片。）
///   2. **交付不设检查**（老板 09-27）。归属完整性异常只 Log + 写
///      manifest，不拦截、不弹框；覆盖率从来不是闸门。
///   3. **进包的必须是 packagePhotos 全量**（已对应 + 预检未对应 + 监装）。
///      三堆分散在三个字段里，循环时漏一堆就等价于"少交付一批照片"。
class ExportServiceImpl implements ExportService {
  ExportServiceImpl(this._db);

  final AppDatabase _db;
  static const _uuid = Uuid();

  @override
  Future<ExportPrecheck> precheck(
    String projectId,
    ExportOptions options,
  ) async {
    final plan = await DeliveryPlanBuilder(_db)
        .build(projectId, groupByCarton: options.groupByCarton);
    final est = _estimate(plan, options);

    // 老板 2026-09-27 拍板：「交付时，去掉原来的检查，直接按分组打包」。
    // 所以这里列出的都只是**告知**，没有任何一条会阻止打包。
    final warnings = <String>[];
    if (plan.gapCount > 0) {
      warnings.add('有 ${plan.gapCount} 件货品没有照片（缺口不会阻止交付）');
    }
    if (plan.unmatchedPhotos.isNotEmpty) {
      warnings.add(
        '有 ${plan.unmatchedPhotos.length} 张预检照片没对应上编码，'
        '会按原始文件名跟着箱号一起交付',
      );
    }
    if (plan.underShot.isNotEmpty) {
      warnings.add('有 ${plan.underShot.length} 件货品的照片张数没达到要求');
    }
    if (est.shouldPreferWebdav) {
      warnings.add('交付包较大，建议改走网盘发送');
    }

    return ExportPrecheck(
      readiness: DeliveryReadiness(
        orphanPhotoAssignments: plan.orphanCount,
        orphanGroupAssignments: 0, // 已在 builder 里合并计数，见 orphanCount 口径
        itemTotal: plan.itemTotal,
        itemGap: plan.gapCount,
        // 09-27 起「未对应」不再等于「不进包」——它们照样交付，
        // 只是用原始文件名。所以这个数现在是**知情项**，不是拦截项。
        photoUnassigned: plan.unmatchedPhotos.length,
        photoConfirmed: plan.photoCount,
        photoUnused: plan.unusedPhotos.length,
      ),
      estimatedBytes: est.totalBytes,
      freeBytes: await _freeBytes(projectId),
      warnings: warnings,
    );
  }

  @override
  Future<ExportEstimate> estimate(
    String projectId,
    ExportOptions options,
  ) async {
    final plan = await DeliveryPlanBuilder(_db)
        .build(projectId, groupByCarton: options.groupByCarton);
    return _estimate(plan, options);
  }

  ExportEstimate _estimate(DeliveryPlan plan, ExportOptions options) {
    // 进包的是三堆：已对应 + 预检未对应 + 监装（见 plan.packagePhotos）。
    // 少算一堆 → 体积估算偏小 → 打包中途才发现空间不够，那是最糟的顺序。
    var rawBytes = 0;
    for (final ph in plan.packagePhotos) {
      rawBytes += _fileSizeOr(ph.sourcePath, AppConst.estimatedPhotoBytes);
    }
    if (options.includeUnused) {
      for (final ph in plan.unusedPhotos) {
        rawBytes += _fileSizeOr(ph.sourcePath, AppConst.estimatedPhotoBytes);
      }
    }

    // JPEG 已压缩，再压几乎无收益；留 0.5% + 64KB 给文本文件与 ZIP 目录项
    const overheadFloor = 64 * 1024;
    final overhead = (rawBytes * 0.005).round() + overheadFloor;

    return ExportEstimate(
      rawBytes: rawBytes,
      totalBytes: rawBytes + overhead,
      photoCount: plan.photoCount,
      itemCount: plan.itemTotal,
    );
  }

  @override
  Future<DeliveryResult> build({
    required String projectId,
    required ExportOptions options,
    void Function(double ratio, String stage)? onProgress,
    bool Function()? isCancelled,
  }) async {
    void tick(double r, String s) => onProgress?.call(r, s);
    bool cancelled() => isCancelled?.call() ?? false;

    tick(0.0, '正在统计照片');

    final plan = await DeliveryPlanBuilder(_db)
        .build(projectId, groupByCarton: options.groupByCarton);

    // ── 归属完整性（老板 09-26 + 09-27 两次拍板：交付不设任何检查）──
    // orphan > 0 意味着归属数据被绕开 AssignService 改过（正常操作造不出来）。
    // 行为：只 Log + 写进 manifest，不提示、不拦截、不弹确认。
    // 现场要的是"点了就出包"，异常只写进 manifest 备查。
    if (!plan.canDeliver) {
      Log.w('Export',
          '归属完整性异常 orphanCount=${plan.orphanCount}，按拍板继续打包（留痕）');
    }

    if (cancelled()) throw const ExportCancelled();

    // ── 输出目录：复用 ProjectPaths 的 delivery 区（§6.4）──
    final stamp = _stamp(DateTime.now());
    final folderName = '集刻交付_${_safe(plan.projectName)}_$stamp';
    final base = await ProjectPaths.deliveryDir(projectId);
    final outRoot = Directory(p.join(base.path, folderName));
    if (await outRoot.exists()) {
      await outRoot.delete(recursive: true);
    }
    await outRoot.create(recursive: true);

    // ── 汇总「要复制哪些文件」（src → dst 绝对路径）──
    //
    // ⚠️ 性能（2026-09-30 第三轮定位，最终结论）：**这里也一个 await 都不能有**。
    //    每个 async 文件操作在事件循环粗糙的环境要 ~100-184ms（详见 `_copyFile`），
    //    1000 张照片光 `await src.exists()` 就要 100+ 秒 —— 它跑在**主 isolate**
    //    上，比后台 isolate 里的复制更致命（直接把 UI 拖死）。
    //    所以一律 `existsSync()`；真正的重 IO 在 [_packEntry] 里同步完成。
    final looseCount = options.includeUnused ? plan.unusedPhotos.length : 0;

    final files = <List<String>>[];
    for (final ph in plan.packagePhotos) {
      final src = File(ph.sourcePath);
      if (!src.existsSync()) continue;
      files.add([src.path, p.join(outRoot.path, ph.fileName)]);
    }
    if (options.includeUnused && looseCount > 0) {
      final looseDir = p.join(outRoot.path, '_未使用');
      for (final ph in plan.unusedPhotos) {
        final src = File(ph.sourcePath);
        if (!src.existsSync()) continue;
        files.add([src.path, p.join(looseDir, p.basename(ph.fileName))]);
      }
    }

    // ── 重 IO（复制 + manifest + ZIP）放到**后台 isolate** ──
    //
    // 为什么不留在主 isolate：这三步是纯粹的磁盘读写（1000+ 次文件创建 /
    // 读取 / 写入），在低端机或「文件操作昂贵」的环境下累计可达数十秒。
    // 放到后台 isolate 后：① UI 线程全程不阻塞 —— 进度照跳、取消可点，
    // 不会出现「点了打包 App 就假死」；② 重 IO 的临时缓冲不进 UI 堆。
    // 见 [_packEntry]。
    tick(0.05, '正在整理照片 0 / ${files.length}');
    final zipPath = '${outRoot.path}.zip';
    final manifestJson =
        const JsonEncoder.withIndent('  ').convert(_manifestOf(plan, options));

    final int zipBytes;
    try {
      zipBytes = await _packIo(
        outRoot: outRoot.path,
        zipPath: zipPath,
        manifestPath: p.join(outRoot.path, 'manifest.json'),
        manifestJson: manifestJson,
        files: files,
        onProgress: tick,
        isCancelled: cancelled,
      );
    } on ExportCancelled {
      // 取消留下的是不完整的 zip，删掉免得用户误发出去。
      // ⚠️ 被 kill 的 isolate 可能还没来得及释放文件句柄（Windows 上会
      // 删不掉）——删不掉就算了，绝不能因此把「已取消」变成别的异常。
      try {
        final partial = File(zipPath);
        if (partial.existsSync()) partial.deleteSync();
      } catch (_) {/* 忽略：句柄未释放时删不掉 */}
      rethrow;
    }

    // ── 完整性自检：包内照片数必须与计划一致 ──
    // 少一张都意味着"计划里有、包内没有"，那是数据交付事故。
    // 判定口径：`files` 是**逐张经过 `existsSync()` 过滤后**的复制清单，
    // 而 `_packEntry` 里每张都用 `copySync`（失败即抛，不会静默跳过）——
    // 所以「复制清单长度」就等价于「包里实际照片数」，无需再遍历目录。
    // （旧实现用 `outRoot.list(recursive:true)` 异步遍历，在事件循环粗糙的
    //   环境里又是一次上百毫秒的往返 —— 见 `_copyFile`。同步遍历虽可行，
    //   但这里用已知长度更省一次全盘 stat。）
    if (files.length < plan.photoCount) {
      throw StateError(
        '打包中断：计划 ${plan.photoCount} 张，可读取的源文件只有 ${files.length} 张。'
        '请检查存储空间后重试。',
      );
    }

    tick(1.0, '完成');

    // ── 落库（交付记录）──
    final deliveryId = _uuid.v4();
    await _db.into(_db.deliveries).insert(
          DeliveriesCompanion.insert(
            id: deliveryId,
            projectId: projectId,
            createdAt: DateTime.now().millisecondsSinceEpoch,
            optionsJson: jsonEncode(options.toJson()),
            zipPath: Value(zipPath),
            bytes: Value(zipBytes),
            itemCount: Value(plan.itemTotal),
            photoCount: Value(plan.photoCount),
          ),
        );

    return DeliveryResult(
      deliveryId: deliveryId,
      zipPath: zipPath,
      folderPath: outRoot.path,
      bytes: zipBytes,
      itemCount: plan.itemTotal,
      photoCount: plan.photoCount,
    );
  }

  // ───────────────────────────────────────────────────────────
  // 内部
  // ───────────────────────────────────────────────────────────

  Map<String, Object?> _manifestOf(DeliveryPlan plan, ExportOptions options) =>
      {
        'generator': '集刻-采集',
        // 2 = 09-27 起包内先分「预检 / 监装」两大部分，预检再按箱号分
        'formatVersion': 2,
        'layout': 'by-part',
        // 预检内部：指定过箱号 → by-carton；一个箱号都没指定 → flat
        'precheckLayout': (options.groupByCarton && plan.hasCartonData)
            ? 'by-carton'
            : 'flat',
        'parts': {
          'precheck': plan.precheckPhotoCount,
          'supervision': plan.supervisionPhotos.length,
        },
        'summary': plan.toSummaryJson(),
        'options': options.toJson(),
        'items': [
          for (final it in plan.items)
            {
              'seq': it.seq,
              'code': it.code,
              'name': it.name,
              'spec': it.spec,
              // 交付目录用的箱号 = 整理时**人指定**的那个
              'carton': it.carton,
              // 清单里写的箱号汇总（可能没有），仅作清单信息保留
              'containerSummary': it.containerSummary,
              'state': it.state,
              'requiredPhotos': it.requiredPhotos,
              'photoCount': it.photos.length,
              'isGap': it.isGap,
              'photos': [
                for (final ph in it.photos)
                  {
                    'fileName': ph.fileName,
                    'takenAt': ph.takenAt,
                    'index': ph.indexInItem,
                  },
              ],
            },
        ],
        // 预检里没对上编码的照片：跟着箱号走、用原始文件名
        'unmatched': [
          for (final ph in plan.unmatchedPhotos)
            {
              'fileName': ph.fileName,
              'originalName': ph.originalName,
              'carton': ph.carton,
              'takenAt': ph.takenAt,
            },
        ],
        // 监装：一个文件夹，与清单无关
        'supervision': [
          for (final ph in plan.supervisionPhotos)
            {
              'fileName': ph.fileName,
              'originalName': ph.originalName,
              'takenAt': ph.takenAt,
            },
        ],
      };

  /// 在**后台 isolate** 里完成「照片复制 + manifest + ZIP」（2026-09-30）。
  ///
  /// 只传纯数据（绝对路径 / JSON 字符串），isolate 里只做 `dart:io`，
  /// 不碰 db、不碰平台通道 —— 所以不需要任何 isolate 初始化。
  ///
  /// 进度：复制映射到 `[0..0.5]`、打包映射到 `[0.9..1.0]`；
  /// 取消：kill isolate（不完整的 zip 由调用方删除）。
  ///
  /// 为什么值得多这一层：这三步是 1000+ 次文件创建 / 读取 / 写入，
  /// 在低端机上累计可达数十秒。放在后台 isolate 后，UI 线程全程不阻塞，
  /// 不会出现「一点打包 App 就假死/被判无响应」。
  Future<int> _packIo({
    required String outRoot,
    required String zipPath,
    required String manifestPath,
    required String manifestJson,
    required List<List<String>> files,
    required void Function(double ratio, String stage) onProgress,
    required bool Function() isCancelled,
  }) async {
    final rp = ReceivePort();
    final completer = Completer<int>();
    Isolate? iso;
    late final StreamSubscription<dynamic> sub;

    void finish(Object? error, int? value) {
      if (completer.isCompleted) return;
      sub.cancel();
      rp.close();
      if (error != null) {
        completer.completeError(error);
      } else {
        completer.complete(value!);
      }
    }

    sub = rp.listen((dynamic msg) {
      if (completer.isCompleted) return;
      if (isCancelled()) {
        iso?.kill(priority: Isolate.immediate);
        finish(const ExportCancelled(), null);
        return;
      }
      final m = msg as List<dynamic>;
      switch (m[0] as String) {
        case 'copy':
          // 复制占 [0.05 .. 0.90]
          final i = m[1] as int;
          final n = m[2] as int;
          onProgress(
            n == 0 ? 0.05 : 0.05 + 0.85 * i / n,
            '正在整理照片 $i / $n',
          );
          break;
        case 'zip':
          // 打包占 [0.90 .. 1.00]
          final i = m[1] as int;
          final n = m[2] as int;
          onProgress(
            n == 0 ? 1.0 : 0.90 + 0.10 * i / n,
            '正在打包 $i / $n',
          );
          break;
        case 'done':
          finish(null, m[1] as int);
          break;
        case 'error':
          finish(StateError('打包失败：${m[1]}'), null);
          break;
      }
    });

    iso = await Isolate.spawn(
      _packEntry,
      _PackReq(
        send: rp.sendPort,
        outRoot: outRoot,
        zipPath: zipPath,
        manifestPath: manifestPath,
        manifestJson: manifestJson,
        files: files,
      ),
    );

    try {
      return await completer.future;
    } finally {
      // 无论成功 / 失败 / 取消，都不让 isolate 滞留
      iso.kill(priority: Isolate.beforeNextEvent);
    }
  }

  /// 剩余空间。
  ///
  /// Dart 没有跨平台 statvfs。用一个 4MB 写探针判"能不能写"，
  /// 与采集期的 `storage_service` **同一口径**（§8.2：查不到就沉默）。
  /// 能写 → 返回 -1 表示"未知但不拦人"；写失败 → 0。
  Future<int> _freeBytes(String projectId) async {
    try {
      final dir = await ProjectPaths.deliveryDir(projectId);
      final probe = File(
        p.join(dir.path, '.probe_${DateTime.now().microsecondsSinceEpoch}'),
      );
      await probe.writeAsBytes(Uint8List(AppConst.storageProbeBytes), flush: true);
      await probe.delete();
      return -1;
    } catch (_) {
      return 0;
    }
  }

  int _fileSizeOr(String path, int fallback) {
    try {
      final f = File(path);
      return f.existsSync() ? f.lengthSync() : fallback;
    } catch (_) {
      return fallback;
    }
  }
}

/// 打包被用户取消。调用方应当**静默忽略**（不是错误）。
class ExportCancelled implements Exception {
  const ExportCancelled();
  @override
  String toString() => '打包已取消';
}

String _stamp(DateTime d) {
  String two(int n) => n.toString().padLeft(2, '0');
  return '${d.year}${two(d.month)}${two(d.day)}_'
      '${two(d.hour)}${two(d.minute)}';
}

/// 目录名安全化。中文保留（Android / ZIP 都支持 UTF-8 名）。
String _safe(String raw) {
  var s = raw.trim().replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
  s = s.replaceAll(RegExp(r'[ .]+$'), '');
  return s.isEmpty ? '未命名' : s;
}

/// 复制一个文件 —— **同步**，且**绝不要 await**（2026-09-30 第三轮定位）。
///
/// ── 为什么是 sync + 不能用 async ───────────────────────────────
/// 实测（bench4 + 测试内插桩）：
///   · `File.copySync` 在**任何**环境都 ~2ms/文件（无事件循环参与）。
///   · `await File.copy` / `await encoder.addFile` 在事件循环精细时 ~2ms，
///     但在**事件循环粗糙**的环境（`flutter test`/`flutter_tester`，
///     以及主 isolate 被占满时）每个 await 往返要 **~100-184ms** ——
///     1000 张照片 = 184 秒，真机上就是「打包卡死」，且**每个版本都中招**
///     （v0.10.0 的 File.copy、v0.10.1 的 addStream 都是一 await 一文件）。
///
/// 机制：慢的不是字节吞吐（`openRead` 纯读只要 1.1ms/文件），而是
/// **「发起异步 IO → 等事件循环回投完成事件」这一趟往返**。同步 API 直接
/// 在调用线程完成系统调用，**完全不经过事件循环**，因此对事件循环抖动免疫。
///
/// 结论：整条打包链路（复制 / manifest / ZIP）一律用 `*Sync`，
/// 彻底消灭「每文件一次 await」。**写这个文件时不要再引入任何 await。**
/// ──────────────────────────────────────────────────────────────
void _copyFile(File src, String dstPath) {
  src.copySync(dstPath);
}

/// 后台 isolate 的打包请求（只含可发送的纯数据）。
class _PackReq {
  const _PackReq({
    required this.send,
    required this.outRoot,
    required this.zipPath,
    required this.manifestPath,
    required this.manifestJson,
    required this.files,
  });

  final SendPort send;
  final String outRoot;
  final String zipPath;
  final String manifestPath;
  final String manifestJson;

  /// 每项 `[源绝对路径, 目标绝对路径]`。
  final List<List<String>> files;
}

/// 后台 isolate 入口：复制照片 → 写 manifest → 打 ZIP。
///
/// 只做 `dart:io`，不碰 db / path_provider / 平台通道 —— 因此不需要
/// `BackgroundIsolateBinaryMessenger` 之类的初始化。
///
/// ⚠️ **本函数刻意保持「零 await」**（见 `_copyFile` 的长注释）：
///    每个 await 往返在事件循环粗糙的环境要 ~100-184ms，1000 张就是 184s。
///    复制用 `copySync`、manifest 用 `writeAsStringSync`、ZIP 用同步
///    `ZipEncoder.addFile` —— 全同步，系统调用在调用线程直接完成。
///    代价：这个后台 isolate 的线程会被占满（这正是我们想要的：
///    主 isolate / UI 线程完全不受影响）。取消粒度 = 一个文件（~2ms）。
///
/// 消息协议：`['copy'|'zip', 已完成, 总数]` / `['done', zipBytes]` /
/// `['error', message]`。
void _packEntry(_PackReq req) {
  final send = req.send;
  try {
    // 目标目录一次性建好（避免逐张 create 的重复 stat）
    final dirs = <String>{for (final f in req.files) p.dirname(f[1])};
    for (final dir in dirs) {
      Directory(dir).createSync(recursive: true);
    }

    final n = req.files.length;
    // 进度节流：最多回 ~100 条/阶段，避免 UI 端被上千次 setState 淹没
    final step = n <= 100 ? 1 : n ~/ 100;

    // 复制照片：**同步**（`File.copySync`，~2ms/文件）
    for (var i = 0; i < n; i++) {
      final f = req.files[i];
      _copyFile(File(f[0]), f[1]);
      if ((i + 1) % step == 0 || i + 1 == n) send.send(['copy', i + 1, n]);
    }

    // manifest.json（机器可读的交付清单）—— 同步写
    File(req.manifestPath).writeAsStringSync(req.manifestJson);

    // ZIP：同步 STORED 直存（JPEG 再压几乎无收益，且省掉一次 deflate）
    //
    // 用 `ZipEncoder` 而不是 `ZipFileEncoder`：后者的 `addFile` 是 async
    // （内部 `await fileStream.close()`），一文件一 await —— 正是慢源。
    // `ZipEncoder.addFile` 是同步的，配合 `InputFileStream`/`ArchiveFile.stream`
    // 逐文件读→写，内存与照片总量无关（现场 2-4MB 照片安全）。
    final output = OutputFileStream(req.zipPath);
    final encoder = ZipEncoder();
    encoder.startEncode(output, level: ZipFileEncoder.STORE);
    try {
      for (var i = 0; i < n; i++) {
        final f = req.files[i];
        // ZIP 内用 `/` 作分隔符（ZIP 规范要求，不是 `\`）
        final rel = p.relative(f[1], from: req.outRoot).replaceAll(r'\', '/');
        final stat = File(f[1]).statSync();
        final input = InputFileStream(f[1]);
        try {
          final af = ArchiveFile.stream(rel, input.length, input)
            ..compress = false // STORE：不压缩
            ..lastModTime = stat.modified.millisecondsSinceEpoch ~/ 1000
            ..mode = stat.mode;
          encoder.addFile(af);
        } finally {
          input.closeSync();
        }
        if ((i + 1) % step == 0 || i + 1 == n) send.send(['zip', i + 1, n]);
      }
    } finally {
      encoder.endEncode();
      output.closeSync();
    }

    send.send(['done', File(req.zipPath).lengthSync()]);
  } catch (e) {
    send.send(['error', '$e']);
  }
}
