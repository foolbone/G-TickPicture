import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/logger.dart';
import '../../data/fs/project_paths.dart';
import '../../data/fs/storage_space_service.dart';
import '../../data/repo/delivery_repository.dart';
import '../export/delivery_history.dart';
import 'storage_usage.dart';

/// 项目存储统计与安全清理。
///
/// 五条边界：
///  1. `raw/` 永远不进入删除候选；这里没有手工拼接原图路径的入口。
///  2. 交付记录是历史事实，清理只删文件，不删数据库行。
///  3. 默认保留最新一个实际存在的交付包，避免用户还没分享就被清掉；
///     且任何更新包正在引用的 zip 一律不删（同分钟重打会共享文件名）。
///  4. 临时文件只有超过 24 小时才会被选中，正在拍摄/导入的文件不受影响。
///  5. 所有删除目标都必须解析在项目自己的 delivery/collaboration 目录内。
class StorageCleanupService {
  StorageCleanupService(this._deliveries);

  final DeliveryRepository _deliveries;

  static const Duration temporaryRetention = Duration(hours: 24);

  Future<StorageSnapshot> scan(String projectId) async {
    final projectRoot = await ProjectPaths.projectDir(projectId);
    final deliveryRoot = await ProjectPaths.deliveryDir(projectId);
    final sizes = await Isolate.run(
      () => _scanProjectDirectory(projectRoot.path),
    );
    final records = await _deliveries.recentByProject(projectId, limit: 10000);
    final packages = await _scanDeliveryPackages(
      records,
      deliveryRootPath: deliveryRoot.path,
    );
    final removable = packages.fold<int>(
      0,
      (sum, item) => sum + (item.retained ? item.folderBytes : item.bytes),
    );
    final temp = await _scanStaleTemporary(projectId);
    final free = await const StorageSpaceService().usableBytes();

    return StorageSnapshot(
      breakdown: StorageBreakdown(
        originalBytes: sizes['raw'] ?? 0,
        thumbnailBytes: sizes['thumb'] ?? 0,
        ocrBytes: sizes['ocr'] ?? 0,
        deliveryBytes: sizes['delivery'] ?? 0,
        collaborationBytes: sizes['collaboration'] ?? 0,
        temporaryBytes: temp.fold<int>(0, (sum, e) => sum + e.bytes),
        otherProjectBytes: sizes['other'] ?? 0,
      ),
      deliveries: packages,
      removableDeliveryBytes: removable,
      staleTempCount: temp.length,
      freeBytes: free,
    );
  }

  /// 清理旧交付包、遗留独立协作包和过期临时文件。
  ///
  /// 返回的释放量按清理前后实际字节差计算；删除失败会保留在
  /// [StorageCleanupResult.errors] 中，不会把“尝试删除”谎报成“已释放”。
  Future<StorageCleanupResult> cleanupRecommended(String projectId) async {
    final delivery = await cleanupOldDeliveries(projectId);
    final collaboration = await _cleanupCollaboration(projectId);
    final temp = await _scanStaleTemporary(projectId);
    var tempReleased = 0;
    var tempCount = 0;
    final errors = <String>[
      ...delivery.errors,
      ...collaboration.errors,
    ];

    for (final candidate in temp) {
      final before = candidate.bytes;
      final after = await _deleteAndMeasureRemainder(candidate.path);
      final released = before > after ? before - after : 0;
      tempReleased += released;
      if (after == 0) tempCount++;
      if (after > 0) errors.add('部分临时文件未能清理');
    }

    return StorageCleanupResult(
      releasedBytes:
          delivery.releasedBytes + collaboration.releasedBytes + tempReleased,
      deliveryCount: delivery.deletedCount,
      tempCount: tempCount,
      collaborationCount: collaboration.deletedCount,
      errors: errors,
    );
  }

  /// 只保留最新一个还有文件的交付包，旧包和对应的解压目录一起删除。
  ///
  /// 交付页的历史记录仍保留，文件消失后按现有逻辑显示“文件已清理”。
  Future<DeliveryCleanupOutcome> cleanupOldDeliveries(String projectId) async {    final records = await _deliveries.recentByProject(projectId, limit: 10000);
    if (records.isEmpty) return const DeliveryCleanupOutcome();
    final deliveryRoot = await ProjectPaths.deliveryDir(projectId);
    final packages = await _scanDeliveryPackages(
      records,
      deliveryRootPath: deliveryRoot.path,
    );

    var released = 0;
    var deletedCount = 0;
    final errors = <String>[];
    // 保护集：**比当前包更新**的包所占用的 zip 路径。
    //
    // 为什么需要：交付 zip 名精确到分钟（`_stamp` = yyyyMMdd_HHmm），
    // 同一分钟内重打一次会得到同名 zip（直接覆盖写），两条交付记录于是
    // 指向同一个文件。若按「旧记录 = 非保留 → 删它的 zip」执行，删掉的
    // 正是新包刚打好的成果 —— 现场表现：打包成功，点发送却报
    // "The source file doesn't exist."。
    //
    // packages 按 createdAt 降序，最新的（retained）在最前，边遍历边累积
    // 即可保证旧包永远删不掉更新包正在用的文件。
    final newerZips = <String>{};
    for (final item in packages) {
      if (!item.hasFiles) continue;
      final targets = <String>[
        item.folderPath,
        if (!item.retained)
          ...item.volumePaths.where((z) => !newerZips.contains(z)),
      ];
      newerZips.addAll(item.volumePaths);
      final before = item.retained ? item.folderBytes : item.bytes;
      var after = 0;
      for (final target in targets) {
        if (!_isInside(deliveryRoot.path, target)) {
          errors.add('已跳过交付目录之外的文件');
          continue;
        }
        after += await _deleteAndMeasureRemainder(target);
      }
      final actual = before > after ? before - after : 0;
      released += actual;
      if (actual > 0) deletedCount++;
      if (after > 0) errors.add('部分交付产物未能清理');
    }

    return DeliveryCleanupOutcome(
      releasedBytes: released,
      deletedCount: deletedCount,
      errors: errors,
    );
  }

  // ───────────────────────────────────────────────────────────
  // 全局（跨项目）视图（2026-10-26 老板：存储空间属于全局功能）
  // ───────────────────────────────────────────────────────────

  /// 扫描所有项目，汇总成一张总账。
  ///
  /// 为什么需要：现场不止一个项目，一个项目一个存储页看不出"这个 App
  /// 到底占了手机多少"。全局页给出总占用 + 每个项目的明细，点某个
  /// 项目仍能进它的单项目存储页做精细清理。
  ///
  /// 串行扫描：项目数量是十几个量级，每个项目的扫描主体是文件 IO，
  /// 并发只会让低端机更卡（这台设备上做并发扫描已验证会掉帧）。
  Future<StorageOverview> scanAll(List<ProjectStorageRef> projects) async {
    final entries = <ProjectStorageEntry>[];
    var total = 0;
    var reclaimable = 0;
    int? free;

    for (final p in projects) {
      final StorageSnapshot snap;
      try {
        snap = await scan(p.id);
      } catch (e) {
        Log.w('Storage', 'scan project ${p.id} failed: $e');
        continue;
      }
      final bytes = snap.breakdown.phoneFootprintBytes;
      final rec = snap.reclaimableBytes;
      total += bytes;
      reclaimable += rec;
      free ??= snap.freeBytes;
      entries.add(
        ProjectStorageEntry(
          projectId: p.id,
          projectName: p.name,
          bytes: bytes,
          reclaimableBytes: rec,
          deliveryCount: snap.deliveries.length,
        ),
      );
    }

    entries.sort((a, b) => b.bytes.compareTo(a.bytes));
    return StorageOverview(
      projects: entries,
      totalBytes: total,
      reclaimableBytes: reclaimable,
      freeBytes: free,
    );
  }

  /// 清理所有项目的旧交付包 / 旧协作包 / 过期临时文件。
  ///
  /// 原始照片**永远不会**被删（`raw/` 不在删除候选里）——
  /// 现场照片是证据，清理只动可再生的产物。
  Future<StorageCleanupResult> cleanupAll(List<ProjectStorageRef> projects) async {
    var released = 0;
    var deliveryCount = 0;
    var tempCount = 0;
    var collaborationCount = 0;
    final errors = <String>[];

    for (final p in projects) {
      final StorageCleanupResult r;
      try {
        r = await cleanupRecommended(p.id);
      } catch (e) {
        Log.w('Storage', 'cleanup project ${p.id} failed: $e');
        errors.add('${p.name} 清理失败');
        continue;
      }
      released += r.releasedBytes;
      deliveryCount += r.deliveryCount;
      tempCount += r.tempCount;
      collaborationCount += r.collaborationCount;
      errors.addAll(r.errors);
    }

    return StorageCleanupResult(
      releasedBytes: released,
      deliveryCount: deliveryCount,
      tempCount: tempCount,
      collaborationCount: collaborationCount,
      errors: errors,
    );
  }

  /// 旧版独立协作包的生成目录。统一交付包上线后不再使用，可整体清理。
  Future<DeliveryCleanupOutcome> _cleanupCollaboration(
    String projectId,
  ) async {
    final projectRoot = await ProjectPaths.projectDir(projectId);
    final dir = await ProjectPaths.collaborationDir(projectId);
    if (!_isInside(projectRoot.path, dir.path) || !await dir.exists()) {
      return const DeliveryCleanupOutcome();
    }

    final size = await Isolate.run(() => _sizeOfPath(dir.path));
    if (size <= 0) return const DeliveryCleanupOutcome();
    var after = 0;
    try {
      await dir.delete(recursive: true);
    } catch (e) {
      Log.w('Storage', 'legacy collaboration cleanup failed: $e');
      after = await Isolate.run(() => _sizeOfPath(dir.path));
    }
    final released = size > after ? size - after : 0;
    return DeliveryCleanupOutcome(
      releasedBytes: released,
      deletedCount: released > 0 ? 1 : 0,
      errors: after > 0 ? const <String>['旧协作包未能完全清理'] : const <String>[],
    );
  }

  Future<List<StorageDeliveryItem>> _scanDeliveryPackages(
    List<DeliveryHistoryItem> records, {
    required String deliveryRootPath,
  }) async {
    final groups = <String, List<String>>{};
    final packageMeta = <String, DeliveryHistoryItem>{};
    final allPaths = <String>{};

    for (final record in records) {
      if (record.zipPath.isEmpty) continue;
      final folder = _folderForZip(record.zipPath);
      final paths = <String>[
        if (_isInside(deliveryRootPath, folder)) folder,
        for (final zip in record.volumePaths)
          if (_isInside(deliveryRootPath, zip)) zip,
      ];
      if (paths.isEmpty) continue;
      groups[record.id] = paths.toSet().toList();
      packageMeta[record.id] = record;
      allPaths.addAll(paths);
    }

    if (allPaths.isEmpty) return const <StorageDeliveryItem>[];
    final sizes = await Isolate.run(
      () => _measurePaths(allPaths.toList()),
    );

    final scanned = <StorageDeliveryItem>[];
    for (final entry in groups.entries) {
      final record = packageMeta[entry.key]!;
      final bytes =
          entry.value.fold<int>(0, (sum, path) => sum + (sizes[path] ?? 0));
      if (bytes <= 0) continue;
      final folder = _folderForZip(record.zipPath);
      final volumePaths =
          entry.value.where((e) => e.toLowerCase().endsWith('.zip')).toList();
      final folderBytes = sizes[folder] ?? 0;
      final zipBytes =
          volumePaths.fold<int>(0, (sum, path) => sum + (sizes[path] ?? 0));
      scanned.add(
        StorageDeliveryItem(
          id: record.id,
          createdAt: record.createdAt,
          folderName: p.basename(folder),
          folderPath: folder,
          volumePaths: volumePaths,
          folderBytes: folderBytes,
          zipBytes: zipBytes,
          bytes: bytes,
          retained: false,
        ),
      );
    }

    scanned.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    if (scanned.isEmpty) return scanned;
    return <StorageDeliveryItem>[
      StorageDeliveryItem(
        id: scanned.first.id,
        createdAt: scanned.first.createdAt,
        folderName: scanned.first.folderName,
        folderPath: scanned.first.folderPath,
        volumePaths: scanned.first.volumePaths,
        folderBytes: scanned.first.folderBytes,
        zipBytes: scanned.first.zipBytes,
        bytes: scanned.first.bytes,
        retained: true,
      ),
      ...scanned.skip(1),
    ];
  }

  Future<List<_TempCandidate>> _scanStaleTemporary(String projectId) async {
    final filesRoot = await ProjectPaths.filesRoot();
    final projectRoot = await ProjectPaths.projectDir(projectId);
    final roots = <String>{};
    try {
      roots.add((await getTemporaryDirectory()).path);
    } catch (_) {}
    roots.add(Directory.systemTemp.path);

    final jobs = <Map<String, Object>>[
      <String, Object>{
        'kind': 'directFiles',
        'path': p.join(filesRoot.path, 'gt_temp'),
        'suffix': '.jpg',
      },
      for (final root in roots) ...<Map<String, Object>>[
        <String, Object>{
          'kind': 'recursiveFiles',
          'path': p.join(root, 'gallery_import'),
        },
        <String, Object>{
          'kind': 'directFiles',
          'path': root,
          'prefix': 'CAP',
          'suffix': '.jpg',
        },
        <String, Object>{
          'kind': 'prefixDirs',
          'path': root,
          'prefix': 'gt_collab_',
        },
      ],
      <String, Object>{
        'kind': 'projectTemps',
        'path': projectRoot.path,
      },
    ];
    final cutoff =
        DateTime.now().subtract(temporaryRetention).millisecondsSinceEpoch;
    final raw = await Isolate.run(() => _findStaleTemporary(jobs, cutoff));
    final candidates = <_TempCandidate>[];
    final seen = <String>{};
    for (final map in raw) {
      final path = map['path']! as String;
      if (!seen.add(path)) continue;
      candidates.add(
        _TempCandidate(
          path: path,
          bytes: map['bytes']! as int,
          isDirectory: map['directory'] == true,
        ),
      );
    }

    // 目录候选已经包含其中全部文件；不要再逐个删子文件。
    final dirs = candidates.where((e) => e.isDirectory).toList();
    return candidates.where((candidate) {
      if (candidate.isDirectory) return true;
      return !dirs.any((dir) => _isInside(dir.path, candidate.path));
    }).toList();
  }

  static String _folderForZip(String zipPath) {
    final name = p.basename(zipPath);
    final split =
        RegExp(r'_第\d+卷-共\d+卷\.zip$', caseSensitive: false).firstMatch(name);
    final stem = split != null
        ? name.substring(0, split.start)
        : name.toLowerCase().endsWith('.zip')
            ? name.substring(0, name.length - 4)
            : name;
    return p.join(p.dirname(zipPath), stem);
  }

  static bool _isInside(String root, String target) {
    final a = p.normalize(p.absolute(root)).toLowerCase();
    final b = p.normalize(p.absolute(target)).toLowerCase();
    return a == b || p.isWithin(a, b);
  }

  static Future<int> _deleteAndMeasureRemainder(String path) async {
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return 0;
    try {
      if (type == FileSystemEntityType.directory) {
        await Directory(path).delete(recursive: true);
      } else {
        await File(path).delete();
      }
    } catch (e) {
      Log.w('Storage', 'cleanup failed for $path: $e');
    }
    return Isolate.run(() => _sizeOfPath(path));
  }
}

class DeliveryCleanupOutcome {
  const DeliveryCleanupOutcome({
    this.releasedBytes = 0,
    this.deletedCount = 0,
    this.errors = const <String>[],
  });

  final int releasedBytes;
  final int deletedCount;
  final List<String> errors;
}

class _TempCandidate {
  const _TempCandidate({
    required this.path,
    required this.bytes,
    required this.isDirectory,
  });

  final String path;
  final int bytes;
  final bool isDirectory;
}

Map<String, int> _scanProjectDirectory(String rootPath) {
  final out = <String, int>{
    'raw': 0,
    'thumb': 0,
    'ocr': 0,
    'delivery': 0,
    'collaboration': 0,
    'other': 0,
  };
  final root = Directory(rootPath);
  if (!root.existsSync()) return out;
  try {
    for (final entity in root.listSync(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      try {
        final length = entity.lengthSync();
        final rel = p.relative(entity.path, from: rootPath);
        final head = p.split(rel).first;
        final key = out.containsKey(head) ? head : 'other';
        out[key] = (out[key] ?? 0) + length;
      } catch (_) {}
    }
  } catch (_) {}
  return out;
}

Map<String, int> _measurePaths(List<String> paths) {
  return <String, int>{for (final path in paths) path: _sizeOfPath(path)};
}

int _sizeOfPath(String path) {
  final type = FileSystemEntity.typeSync(path, followLinks: false);
  if (type == FileSystemEntityType.notFound) return 0;
  if (type == FileSystemEntityType.file) {
    try {
      return File(path).lengthSync();
    } catch (_) {
      return 0;
    }
  }
  if (type != FileSystemEntityType.directory) return 0;

  var total = 0;
  try {
    for (final entity
        in Directory(path).listSync(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      try {
        total += entity.lengthSync();
      } catch (_) {}
    }
  } catch (_) {}
  return total;
}

List<Map<String, Object>> _findStaleTemporary(
  List<Map<String, Object>> jobs,
  int cutoffMs,
) {
  final out = <Map<String, Object>>[];
  final seen = <String>{};

  bool isOld(FileSystemEntity entity) {
    try {
      return entity.statSync().modified.millisecondsSinceEpoch < cutoffMs;
    } catch (_) {
      return false;
    }
  }

  void addFile(File file) {
    if (!seen.add(file.path) || !isOld(file)) return;
    try {
      out.add(<String, Object>{
        'path': file.path,
        'bytes': file.lengthSync(),
        'directory': false,
      });
    } catch (_) {}
  }

  void addDirectory(Directory dir) {
    if (!seen.add(dir.path) || !isOld(dir)) return;
    final bytes = _sizeOfPath(dir.path);
    if (bytes <= 0) return;
    out.add(<String, Object>{
      'path': dir.path,
      'bytes': bytes,
      'directory': true,
    });
  }

  for (final job in jobs) {
    final kind = job['kind'] as String;
    final base = Directory(job['path'] as String);
    if (!base.existsSync()) continue;
    try {
      switch (kind) {
        case 'directFiles':
          final prefix = (job['prefix'] as String?)?.toLowerCase();
          final suffix = (job['suffix'] as String?)?.toLowerCase();
          for (final entity
              in base.listSync(recursive: false, followLinks: false)) {
            if (entity is! File) continue;
            final name = p.basename(entity.path).toLowerCase();
            if (prefix != null && !name.startsWith(prefix)) continue;
            if (suffix != null && !name.endsWith(suffix)) continue;
            addFile(entity);
          }
        case 'recursiveFiles':
          for (final entity
              in base.listSync(recursive: true, followLinks: false)) {
            if (entity is File) addFile(entity);
          }
        case 'prefixDirs':
          final prefix = job['prefix'] as String;
          for (final entity
              in base.listSync(recursive: false, followLinks: false)) {
            if (entity is Directory &&
                p.basename(entity.path).startsWith(prefix)) {
              addDirectory(entity);
            }
          }
        case 'projectTemps':
          for (final entity
              in base.listSync(recursive: true, followLinks: false)) {
            if (entity is! File) continue;
            final name = p.basename(entity.path).toLowerCase();
            if (name.endsWith('.part') ||
                name.endsWith('.repair') ||
                name == '.space_probe') {
              addFile(entity);
            }
          }
      }
    } catch (_) {}
  }
  return out;
}
