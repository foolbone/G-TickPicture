import 'dart:convert';
import 'dart:io';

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
import 'pdf_contact_sheet.dart';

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
/// ├── _对照表.csv                           ← 核心交付物（含箱号列）
/// ├── _清单缺口.txt
/// ├── manifest.json
/// └── 联系表.pdf（可选）
/// ```
/// 同时打一个 ZIP 便于微信直发。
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

    // PDF 用降采样图，经验值约为原图 4~8%（1200px JPEG q78）
    final pdfBytes = options.includePdf
        ? (plan.photoCount *
                (options.litePdf
                    ? AppConst.estimatedPhotoBytes * 0.04
                    : AppConst.estimatedPhotoBytes * 0.08))
            .round()
        : 0;

    // JPEG 已压缩，再压几乎无收益；留 0.5% + 64KB 给文本文件与 ZIP 目录项
    const overheadFloor = 64 * 1024;
    final overhead = (rawBytes * 0.005).round() + overheadFloor;

    return ExportEstimate(
      rawBytes: rawBytes,
      pdfBytes: pdfBytes,
      totalBytes: rawBytes + pdfBytes + overhead,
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
    // 现场要的是"点了就出包"，异常留给报告员在对照表里核对。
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

    // ── 逐个复制照片（按箱号分文件夹或平铺；源文件只读）──
    // fileName 现在是**相对路径**（可能带 `箱号/` 目录前缀），
    // 目标父目录逐张创建 —— 一次 create 换 1200 张的结构化交付，值当。
    final looseCount = options.includeUnused ? plan.unusedPhotos.length : 0;
    final total = plan.packagePhotos.length + looseCount;

    var done = 0;

    for (final ph in plan.packagePhotos) {
      if (cancelled()) throw const ExportCancelled();
      done++;
      tick(
        total == 0 ? 0.5 : 0.5 * (done / total),
        '正在整理照片 $done / $total',
      );
      final src = File(ph.sourcePath);
      if (!await src.exists()) continue;
      final dst = File(p.join(outRoot.path, ph.fileName));
      await dst.parent.create(recursive: true);
      await src.copy(dst.path);
    }

    // ── 未使用照片（`_未使用/`）──
    if (options.includeUnused && looseCount > 0) {
      final looseDir = Directory(p.join(outRoot.path, '_未使用'));
      await looseDir.create(recursive: true);
      final loose = plan.unusedPhotos;
      for (final ph in loose) {
        if (cancelled()) throw const ExportCancelled();
        done++;
        tick(0.5 * (done / (total == 0 ? 1 : total)), '正在整理未使用照片');
        final src = File(ph.sourcePath);
        if (!await src.exists()) continue;
        final dst = File(p.join(looseDir.path, p.basename(ph.fileName)));
        await src.copy(dst.path);
      }
    }

    // ── 对照表（核心交付物）──
    tick(0.62, '正在生成对照表');
    await File(p.join(outRoot.path, '_对照表.csv'))
        .writeAsString(plan.buildCrossReferenceCsv(), encoding: utf8);

    // ── 缺口汇总 ──
    tick(0.68, '正在汇总清单缺口');
    await File(p.join(outRoot.path, '_清单缺口.txt'))
        .writeAsString(plan.buildGapReport(), encoding: utf8);

    // ── manifest.json ──
    tick(0.72, '正在写入清单');
    await File(p.join(outRoot.path, 'manifest.json')).writeAsString(
      const JsonEncoder.withIndent('  ').convert(_manifestOf(plan, options)),
      encoding: utf8,
    );

    if (cancelled()) throw const ExportCancelled();

    // ── PDF 联系表 ──
    String? pdfPath;
    if (options.includePdf && plan.photoCount > 0) {
      tick(0.78, '正在生成联系表');
      pdfPath = p.join(outRoot.path, '联系表.pdf');
      await _writeContactSheet(
        projectId: projectId,
        plan: plan,
        outPath: pdfPath,
        lite: options.litePdf,
        onProgress: (r) => tick(0.78 + 0.12 * r, '正在生成联系表'),
      );
    }

    if (cancelled()) throw const ExportCancelled();

    // ── 完整性自检：包内照片数必须与计划一致 ──
    // 少一张都意味着"计划里有、包内没有"，那是数据交付事故，
    // 不能靠"用户事后发现"来兜底。
    // ⚠️ 必须递归 —— 按箱号分文件夹后照片在子目录里，只数根级
    //    会得到 0，把一次成功的打包误报成"打包中断"。
    final written = (await outRoot.list(recursive: true).toList())
        .whereType<File>()
        .where((f) => f.path.toLowerCase().endsWith('.jpg'))
        .length;
    if (written < plan.photoCount) {
      throw StateError(
        '打包中断：计划 ${plan.photoCount} 张，实际写入 $written 张。'
        '请检查存储空间后重试。',
      );
    }

    // ── 打 ZIP ──
    // 2026-09-30 修复「卡在 92%」：1000+ 张时旧实现把**所有文件
    // readAsBytes 进内存**（2-4GB），`ZipEncoder().encode` 再在内存里
    // 生成整个 ZIP 的完整副本，`writeAsBytes` 又一份 —— Android 应用
    // 堆直接被打爆，系统卡死。改用 `ZipFileEncoder` 流式写盘：
    // 输入/输出都按 1MB 块走磁盘，内存常驻 ~3MB，与照片数无关。
    tick(0.92, '正在打包');
    final zipPath = '${outRoot.path}.zip';
    final int zipBytes;
    try {
      zipBytes = await _zipDirectory(
        outRoot,
        zipPath,
        onProgress: (r) => tick(0.92 + 0.08 * r, '正在打包'),
        isCancelled: cancelled,
      );
    } on ExportCancelled {
      // 取消留下的是不完整的 zip，删掉免得用户误发出去
      final partial = File(zipPath);
      if (await partial.exists()) await partial.delete();
      rethrow;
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
            pdfPath: Value(pdfPath),
            bytes: Value(zipBytes),
            itemCount: Value(plan.itemTotal),
            photoCount: Value(plan.photoCount),
          ),
        );

    return DeliveryResult(
      deliveryId: deliveryId,
      zipPath: zipPath,
      folderPath: outRoot.path,
      pdfPath: pdfPath,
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

  /// 生成 PDF 联系表。
  ///
  /// ⚠️ 只读**缩略图**（256px 降采样），绝不解码原图 ——
  ///    1200 张原图走一遍会把内存打爆（§8.1 长时作业资源约束）。
  ///    缩略图缺失时才退回原图（虽然大，但宁可慢也不能少一页）。
  Future<void> _writeContactSheet({
    required String projectId,
    required DeliveryPlan plan,
    required String outPath,
    required bool lite,
    void Function(double)? onProgress,
  }) async {
    final longEdge =
        lite ? AppConst.litePdfLongEdge : AppConst.contactSheetLongEdge;

    final tiles = <PdfTile>[];
    // 三堆全进联系表 —— 报告员翻的是"这次交付了什么"，
    // 只放已对应的会让监装与未对应的照片在速览里凭空消失。
    final all = plan.packagePhotos;

    for (var i = 0; i < all.length; i++) {
      final ph = all[i];
      onProgress?.call(all.isEmpty ? 1.0 : i / all.length);

      // 缩略图优先
      final thumb = await ProjectPaths.thumbPath(projectId, ph.photoId);
      final bytes = await tryReadBytes(thumb) ??
          await tryReadBytes(ph.sourcePath);
      if (bytes == null) continue;

      final size = readJpegSize(bytes);
      if (size == null) continue;

      // 长边超出目标太多时也照用（PDF 阅读器会缩放），
      // 但要记录：这里刻意不做重编码，重编码 = 解码整图 = 内存峰值。
      tiles.add(
        PdfTile(
          jpegBytes: bytes,
          caption: '${ph.fileName}  ${_shortTime(ph.takenAt)}',
          pixelWidth: size.width,
          pixelHeight: size.height,
        ),
      );
    }

    final pdf = buildContactSheetPdf(
      tiles: tiles,
      layout: ContactSheetLayout(longEdge: longEdge),
      title: '交付照片联系表 - ${_ascii(plan.projectName)}',
      headerLines: [
        '项目: ${_ascii(plan.projectName)}'
            '${plan.client == null ? '' : '   客户: ${_ascii(plan.client!)}'}',
        '货品 ${plan.itemTotal} 件 / 照片 ${plan.photoCount} 张 '
            '/ 缺口 ${plan.gapCount} 件',
        // 预检 / 监装 分开报 —— 报告员一眼知道两大部分各有多少
        '预检 ${plan.precheckPhotoCount} 张 / '
            '监装 ${plan.supervisionPhotos.length} 张',
        '生成: ${_shortTime(plan.generatedAt)}',
      ],
    );
    await File(outPath).writeAsBytes(pdf, flush: true);
    onProgress?.call(1.0);
  }

  /// 流式打 ZIP（2026-09-30 重写，替代整包进内存的旧实现）。
  ///
  /// · `ZipFileEncoder` 逐文件 `addFile` —— 内部按 1MB 块从磁盘读、
  ///   按块写盘，单文件处理完流就关，内存与照片总数**无关**。
  /// · JPEG 已压缩，DEFLATE 几乎无收益（估算代码本来就按 0.5% overhead
  ///   算的）→ 用 STORE 直存，比压缩快一个数量级，低配机不烫手。
  /// · 逐文件报进度、逐文件查取消；取消时关闭编码器（flush 出不完整的
  ///   zip），由调用方负责清理。
  Future<int> _zipDirectory(
    Directory dir,
    String zipPath, {
    void Function(double ratio)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final files = (await dir.list(recursive: true).toList())
        .whereType<File>()
        .toList()
      ..sort((a, b) => a.path.compareTo(b.path));

    final encoder = ZipFileEncoder();
    encoder.create(zipPath);
    try {
      for (var i = 0; i < files.length; i++) {
        if (isCancelled?.call() ?? false) throw const ExportCancelled();
        final f = files[i];
        // ZIP 内用 `/` 作分隔符（ZIP 规范要求，不是 `\`）
        final rel =
            p.relative(f.path, from: dir.path).replaceAll(r'\', '/');
        await encoder.addFile(f, rel, ZipFileEncoder.STORE);
        onProgress?.call(files.isEmpty ? 1.0 : (i + 1) / files.length);
      }
    } finally {
      await encoder.close();
    }
    final out = File(zipPath);
    return out.lengthSync();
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

String _shortTime(int ms) {
  if (ms <= 0) return '';
  final d = DateTime.fromMillisecondsSinceEpoch(ms);
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(d.month)}-${two(d.day)} ${two(d.hour)}:${two(d.minute)}';
}

/// PDF 标准字体不支持中文 → 页眉文字降级为 ASCII。
/// 中文信息不丢：它在 `_对照表.csv` 与 `manifest.json` 里，且那是 UTF-8 全量。
String _ascii(String raw) {
  final b = StringBuffer();
  for (final r in raw.runes) {
    b.writeCharCode(r >= 0x20 && r <= 0x7E ? r : 0x3F);
  }
  return b.toString();
}
