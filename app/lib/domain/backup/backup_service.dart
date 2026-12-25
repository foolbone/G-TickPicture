import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../app/providers.dart';
import '../../core/logger.dart';
import '../../data/db/database.dart';
import '../../data/fs/project_paths.dart';
import 'backup_manifest.dart';
import 'backup_store.dart';
import 'backup_zip.dart';
import 'photo_archive.dart';

/// 备份运行结果。
class BackupRunResult {
  const BackupRunResult({
    required this.entry,
    required this.zipBytes,
    required this.fileCount,
  });

  final BackupEntry entry;
  final int zipBytes;
  final int fileCount;
}

/// 恢复结果。
class RestoreResult {
  const RestoreResult({
    required this.appliedBackups,
    required this.restoredFiles,
    required this.dbRestored,
    this.photosTotal = 0,
    this.photosRestored = 0,
    this.photosMissing = 0,
    this.missingPhotoNames = const [],
  });

  final int appliedBackups;
  final int restoredFiles;

  /// 数据库是否已替换（true 时必须重启 App 才生效）。
  final bool dbRestored;

  /// 备份里记着的照片总数。
  final int photosTotal;

  /// 已从手机相册找回并落盘的照片数。
  final int photosRestored;

  /// 相册里也找不到的照片数（用户删过相册 / 权限被拒）。
  final int photosMissing;

  final List<String> missingPhotoNames;
}

/// 备份页要展示的全部状态。
class BackupStatus {
  const BackupStatus({
    required this.supported,
    required this.dir,
    required this.manifest,
    required this.dbBytes,
    required this.projectCount,
    required this.photoCount,
  });

  final bool supported;
  final BackupDirInfo? dir;
  final BackupManifest manifest;

  /// 本机数据库大小（数据备份的体积基准 —— 照片不进备份）。
  final int dbBytes;
  final int projectCount;
  final int photoCount;

  bool get hasBackup => manifest.backups.isNotEmpty;
  int get backupBytes => manifest.totalBytes;
}

/// 备份 / 恢复的编排（2026-10-25「卸载后数据要还在」）。
///
/// ── 设计约束 ─────────────────────────────────────────────
/// ① 运行时数据仍全部在 App 私有目录（性能、稳定性零改动）；
/// ② 备份 = **只打数据库快照**（2026-10-26 老板拍板「不备份图片」）。
///    项目、清单、分组、归属、备注、识别结果全在里面，一份几 MB；
///    卸载 App 后照片本来就还在手机相册里，没必要再抄一遍；
/// ③ 恢复 = 套用 db 快照 → 从手机相册按「文件名 / 字节数 / 指纹」
///    把照片认回来（见 photo_archive.dart）→ 替换 sqlite 主库。
///    替换前必须 close 连接并清掉 -wal/-shm，否则旧 WAL 会重放到
///    新库上，拿到一份错乱的数据。
class BackupService {
  BackupService(this._store, this._db, {PhotoRecoveryService? photoRecovery})
    : _photoRecovery = photoRecovery;

  final BackupStore _store;
  final AppDatabase _db;

  /// null = 不找回照片（测试 / 非 Android）。生产环境由 provider 注入。
  final PhotoRecoveryService? _photoRecovery;

  static const manifestRel = 'manifest.json';
  static const _tmpDirName = 'backup_tmp';
  static const _snapshotName = 'db_snapshot.sqlite';

  // ── 状态 ────────────────────────────────────────────────

  Future<BackupStatus> status() async {
    final dir = _store.isSupported ? await _store.savedDir() : null;
    _rememberDir(dir);
    final manifest = await _readManifest();
    final counts = await _counts();
    return BackupStatus(
      supported: _store.isSupported,
      dir: dir,
      manifest: manifest,
      dbBytes: await _dbBytes(),
      projectCount: counts.projectCount,
      photoCount: counts.photoCount,
    );
  }

  static const _previous = 'manifest.previous.json';
  static bool _working = false;

  Future<T> _exclusive<T>(Future<T> Function() run) async {
    if (_working) throw StateError('备份或恢复正在运行，请稍后再试');
    _working = true;
    try {
      return await run();
    } finally {
      _working = false;
    }
  }

  Future<BackupManifest> _readManifest({bool primaryOnly = false}) async {
    for (final key in [manifestRel, if (!primaryOnly) _previous]) {
      final bytes = await _store.readFile(key);
      if (bytes == null || bytes.isEmpty) continue;
      try {
        final raw = jsonDecode(utf8.decode(bytes));
        if (raw is! Map || raw['backups'] is! List) continue;
        final result = BackupManifest.parse(raw);
        if (result.backups.length == (raw['backups'] as List).length &&
            result.backups.every(
              (b) =>
                  p.basename(b.file) == b.file &&
                  !b.file.contains('\\') &&
                  b.file.endsWith('.zip'),
            )) {
          return result;
        }
      } on TypeError {
        continue;
      } on FormatException {
        continue;
      }
    }
    return const BackupManifest.empty();
  }

  Future<void> _writeIndex(String path, BackupManifest value) async {
    final encoded = value.encode();
    final ok = await _store.writeFile(
      path,
      Uint8List.fromList(utf8.encode(encoded)),
    );
    final actual = await _store.readFile(path);
    if (!ok || actual == null || utf8.decode(actual) != encoded) {
      throw StateError('备份索引写入或回读失败，已保留原备份');
    }
  }

  /// 公开的 manifest 读取（自动备份的节流判据要用）。
  Future<BackupManifest> readManifest() => _readManifest();

  /// 是否已授权备份目录（同步判定，给自动备份做第一道闸门）。
  ///
  /// 只查内存态不查 SAF：授权状态由原生侧持久化，进程启动后第一次
  /// `status()` 才会拿到真值 —— 所以这里允许「没查过就当没有」，
  /// 最坏结果就是本次不自动备份，下次拍照会补上。
  bool get hasAuthorizedDir => _authorizedDir != null;

  BackupDirInfo? _authorizedDir;

  /// 让 [status] / [pickDir] 记住授权态，供 [hasAuthorizedDir] 读。
  void _rememberDir(BackupDirInfo? dir) => _authorizedDir = dir;

  /// 本机数据库大小（page_count × page_size）。
  ///
  /// 不用文件长度：库跑在 WAL 模式，最近的写入还在 -wal 里，主库文件
  /// 长度会偏小。page_count 是当前连接实际看到的页数。
  Future<int> _dbBytes() async {
    try {
      final pages = (await _db.customSelect('PRAGMA page_count').getSingle())
          .read<int>('page_count');
      final size = (await _db.customSelect('PRAGMA page_size').getSingle())
          .read<int>('page_size');
      return pages * size;
    } catch (_) {
      return 0;
    }
  }

  // ── 目录授权 ──────────────────────────────────────────

  Future<BackupDirInfo?> pickDir() async {
    final dir = await _store.pickDir();
    _rememberDir(dir);
    return dir;
  }

  Future<void> forgetDir() async {
    _authorizedDir = null;
    await _store.forgetDir();
  }

  /// 删除指定的一份备份。
  ///
  /// 恢复只认最新的一份，但仍然保留逐份删除 —— 用户可能想清掉旧的
  /// 占空间，或者确认某一份是坏的后把它删掉。
  Future<bool> deleteBackup(int seq) => _exclusive(() async {
    final manifest = await _readManifest();
    final targets = manifest.backups.where((b) => b.seq == seq).toList();
    if (targets.isEmpty) return false;
    final remaining = manifest.backups.where((b) => b.seq != seq).toList();
    final next = BackupManifest(backups: remaining, index: manifest.index);
    if ((await _readManifest(primaryOnly: true)).backups.isNotEmpty) {
      await _writeIndex(_previous, manifest);
    }
    await _writeIndex(manifestRel, next);
    await _writeIndex(_previous, next);
    for (final b in targets) {
      if (!await _store.deleteFile(b.file)) throw StateError('备份文件未能删除');
    }
    return true;
  });

  // ── 备份 ────────────────────────────────────────────────

  /// 生成一份完整的数据备份。
  ///
  /// 只打包数据库快照 —— 照片在系统相册里有原件，恢复时认回来即可
  /// （老板 2026-10-26 拍板）。好处是包从 GB 级降到 MB 级，
  /// 自动备份也不再是个重活。
  Future<BackupRunResult> createBackup({
    void Function(double ratio, String stage)? onProgress,
    bool Function()? isCancelled,
  }) => _exclusive(
    () => _createBackup(onProgress: onProgress, isCancelled: isCancelled),
  );

  Future<BackupRunResult> _createBackup({
    void Function(double ratio, String stage)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final cancelled = isCancelled ?? () => false;
    final dir = await _store.savedDir();
    if (dir == null) throw StateError('尚未选择备份目录');

    onProgress?.call(0.0, '正在读取备份记录');
    final manifest = await _readManifest();

    onProgress?.call(0.05, '正在生成数据库快照');
    final dbSnapshot = await _snapshotDatabase();

    final tmpDir = await _tmpDir();
    var seq = manifest.nextSeq;
    String name(int n) => 'backup_${n.toString().padLeft(3, '0')}_full.zip';
    while (await _store.fileExists(name(seq))) {
      seq++;
    }
    final fileName = name(seq);
    final zipPath = p.join(tmpDir.path, fileName);

    final counts = await _counts();
    final dbBytes = dbSnapshot.lengthSync();
    final entry = BackupEntry(
      seq: seq,
      type: 'full',
      file: fileName,
      bytes: 0,
      createdAtMs: DateTime.now().millisecondsSinceEpoch,
      projectCount: counts.projectCount,
      photoCount: counts.photoCount,
      fileCount: 1,
      dbBytes: dbBytes,
    );

    final zipManifest = jsonEncode({
      'seq': seq,
      'type': 'full',
      'createdAtMs': entry.createdAtMs,
      'projectCount': entry.projectCount,
      'photoCount': entry.photoCount,
      'fileCount': entry.fileCount,
      'dbName': _snapshotName,
      'photosIncluded': false,
    });

    onProgress?.call(0.15, '正在打包数据库');
    final zipBytes = await BackupZip.packIsolate(
      outPath: zipPath,
      manifestJson: zipManifest,
      inputs: [BackupZipInput(rel: 'db/$_snapshotName', abs: dbSnapshot.path)],
      isCancelled: cancelled,
      onProgress: (done, total) {
        final ratio = total == 0 ? 1.0 : done / total;
        onProgress?.call(0.15 + 0.65 * ratio, '正在写入备份包');
      },
    );
    if (cancelled()) throw const BackupCancelled();

    onProgress?.call(0.85, '正在写入备份目录');
    final copied = await _store.copyIn(fileName, zipPath);
    if (cancelled()) throw const BackupCancelled();

    final verify = File(p.join(tmpDir.path, 'verified.zip'));
    if (copied != zipBytes ||
        await _store.copyOut(fileName, verify.path) != zipBytes ||
        (await sha256.bind(verify.openRead()).first) !=
            (await sha256.bind(File(zipPath).openRead()).first)) {
      throw StateError('备份文件回读校验失败，原备份仍可用');
    }
    if (cancelled()) throw const BackupCancelled();
    final finalEntry = BackupEntry(
      seq: entry.seq,
      type: entry.type,
      file: entry.file,
      bytes: copied,
      createdAtMs: entry.createdAtMs,
      projectCount: entry.projectCount,
      photoCount: entry.photoCount,
      fileCount: entry.fileCount,
      dbBytes: entry.dbBytes,
    );

    // 保存上一份完整链，先核验两个索引，再清理更早的历史。
    final old = manifest.restoreOrder;
    final base = old.lastIndexWhere((b) => b.type == 'full');
    final keep = base < 0 ? old : old.sublist(base);
    final previous = BackupManifest(backups: keep, index: manifest.index);
    final updated = previous.withBackup(finalEntry);
    if ((await _readManifest(primaryOnly: true)).backups.isNotEmpty) {
      await _writeIndex(_previous, previous);
    }
    await _writeIndex(manifestRel, updated);
    if (old.isEmpty) await _writeIndex(_previous, updated);
    for (final b in old) {
      if (!keep.contains(b) && b.type == 'full') {
        try {
          await _store.deleteFile(b.file);
        } catch (e) {
          Log.w('Backup', '旧文件保留：$e');
        }
      }
    }

    await _cleanTmp();
    onProgress?.call(1.0, '备份完成');

    return BackupRunResult(entry: finalEntry, zipBytes: zipBytes, fileCount: 1);
  }

  Future<_Counts> _counts() async {
    final pRow =
        await _db
            .customSelect('SELECT COUNT(*) AS c FROM projects')
            .getSingle();
    final fRow =
        await _db.customSelect('SELECT COUNT(*) AS c FROM photos').getSingle();
    return _Counts(
      projectCount: pRow.read<int>('c'),
      photoCount: fRow.read<int>('c'),
    );
  }

  /// `VACUUM INTO` 生成一致性快照。
  ///
  /// 为什么不用直接拷文件：库跑在 WAL 模式，主库文件不等于库的内容，
  /// 直接拷会丢最近的写入。VACUUM INTO 由 sqlite 自己保证一致，
  /// 且目标必须不存在 —— 所以每次先删。
  Future<File> _snapshotDatabase() async {
    final tmpDir = await _tmpDir();
    final snap = File(p.join(tmpDir.path, _snapshotName));
    if (snap.existsSync()) snap.deleteSync();
    await _db.customStatement("VACUUM INTO '${snap.path}'");
    if (!snap.existsSync() || snap.lengthSync() <= 0) {
      throw StateError('数据库快照生成失败');
    }
    return snap;
  }

  // ── 恢复 ────────────────────────────────────────────────

  /// 套用备份 → 从相册找回照片 → 替换 sqlite 主库。
  ///
  /// ⚠️ 调用后 App 必须重启：主库文件已被替换，而当前进程里的
  /// sqlite 连接还开着。所以本方法**内部会 close 数据库**，
  /// 之后任何 db 查询都会抛错 —— UI 必须紧接着引导重启。
  Future<RestoreResult> restore({
    void Function(double ratio, String stage)? onProgress,
    bool Function()? isCancelled,
  }) => _exclusive(
    () => _restore(onProgress: onProgress, isCancelled: isCancelled),
  );

  Future<RestoreResult> _restore({
    void Function(double ratio, String stage)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final cancelled = isCancelled ?? () => false;
    final dir = await _store.savedDir();
    if (dir == null) throw StateError('尚未选择备份目录');

    final manifest = await _readManifest();
    final all = manifest.restoreOrder;
    final base = all.lastIndexWhere((b) => b.type == 'full');
    final order = base < 0 ? all : all.sublist(base);
    if (order.isEmpty) throw StateError('备份目录里没有可用的备份');

    final root = await ProjectPaths.filesRoot();
    final stageDir = Directory(p.join((await _tmpDir()).path, 'restore'));
    if (stageDir.existsSync()) stageDir.deleteSync(recursive: true);
    stageDir.createSync(recursive: true);

    // ① 下载 + 解包（老备份里带的照片文件也会一起解出来）
    var applied = 0;
    var restoredFiles = 0;
    final unpacked = Directory(p.join(stageDir.path, 'unpacked'))..createSync();
    for (var i = 0; i < order.length; i++) {
      if (cancelled()) throw const BackupCancelled();
      final entry = order[i];
      final base = 0.05 + 0.60 * i / order.length;
      onProgress?.call(base, '正在下载备份 ${entry.seq} / ${order.length}');
      final localZip = p.join(stageDir.path, entry.file);
      final size = await _store.copyOut(entry.file, localZip);
      if (size <= 0 || (entry.bytes > 0 && size != entry.bytes)) {
        throw StateError('备份 ${entry.file} 读取失败（文件不存在？）');
      }
      onProgress?.call(base + 0.03, '正在解包备份 ${entry.seq}');
      final files = await BackupZip.unpackIsolate(
        zipPath: localZip,
        dstDir: unpacked.path,
        isCancelled: cancelled,
        onProgress: (done, total) {
          if (total == 0) return;
          final r = done / total;
          onProgress?.call(base + 0.03 + 0.04 * r, '正在解包 $done / $total');
        },
      );
      restoredFiles += files.length;
      applied++;
    }
    if (cancelled()) throw const BackupCancelled();

    // ② 从快照读照片清单 → 相册找回 → 修正库里的路径
    onProgress?.call(0.68, '正在读取照片清单');
    final snap = File(p.join(unpacked.path, 'db', _snapshotName));
    var photosTotal = 0;
    var photosRestored = 0;
    var photosMissing = 0;
    var missingNames = const <String>[];
    AppDatabase? snapshotDb;
    // 同一进程里同时开着主库与快照库是**故意**的（不同文件、不同连接）。
    // drift 的「多实例」警告只按类名判断，这里会误报，先关掉。
    final warnFlag = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    try {
      if (snap.existsSync() && snap.lengthSync() > 0) {
        snapshotDb = AppDatabase.forTesting(NativeDatabase(snap));
        final check =
            await snapshotDb.customSelect('PRAGMA integrity_check').get();
        if (check.length != 1 || check.single.data.values.first != 'ok') {
          throw StateError('备份库完整性检查失败，已中止恢复');
        }
        final rows = await snapshotDb.select(snapshotDb.photos).get();
        photosTotal = rows.length;

        // 项目目录骨架先建好：重装后 projects/ 整棵树都没了，
        // 照片落盘、缩略图重生成都依赖这些目录存在。
        for (final projectId in {for (final row in rows) row.projectId}) {
          await ProjectPaths.ensureProject(projectId);
        }

        final archived = <ArchivedPhoto>[];
        for (final row in rows) {
          final rel = _toRelative(row.filePath);
          if (rel == null) continue;
          archived.add(
            ArchivedPhoto(
              relPath: rel,
              contentHash: row.contentHash,
              bytes: row.bytes,
            ),
          );
        }

        // 旧版包只补快照中列明且本机不存在的照片，禁止覆盖已有文件。
        for (final photo in archived) {
          if (cancelled()) throw const BackupCancelled();
          final source = p.normalize(p.join(unpacked.path, photo.relPath));
          final dest = p.normalize(p.join(root.path, photo.relPath));
          if (!p.isWithin(p.join(unpacked.path, 'projects'), source) ||
              !p.isWithin(p.join(root.path, 'projects'), dest)) {
            throw StateError('备份照片路径无效');
          }
          if (File(source).existsSync() && !File(dest).existsSync()) {
            await File(dest).parent.create(recursive: true);
            await File(source).copy(dest);
          }
        }
        // 只补「本机确实缺文件」的那些 —— 本机已有的不动。
        final missing = [
          for (final ph in archived)
            if (!File(p.join(root.path, ph.relPath)).existsSync()) ph,
        ];

        if (_photoRecovery != null && missing.isNotEmpty) {
          final rec = await _photoRecovery.recover(
            missing,
            onProgress: (ratio, stage) {
              onProgress?.call(0.70 + 0.15 * ratio, stage);
            },
            isCancelled: cancelled,
          );
          if (rec == null) throw const BackupCancelled();
          photosRestored = rec.restored;
          photosMissing = rec.missing;
          missingNames = rec.missingNames;
        } else {
          photosMissing = missing.length;
          missingNames = [for (final ph in missing.take(5)) ph.fileName];
        }

        // 修正库里的绝对路径 + 清掉已不存在的缩略图路径。
        //
        // 为什么要改路径：photos.file_path 存的是**绝对路径**，
        // 重装后 App 数据根的上一级可能变了（尤其换机/换 ROM）。
        // 不改的话恢复出来的每张照片都是碎图。
        await _relocateDbPaths(snapshotDb, root.path, photosTotal);
      } else {
        throw StateError('备份中没有数据库快照');
      }
    } finally {
      driftRuntimeOptions.dontWarnAboutMultipleDatabases = warnFlag;
      await snapshotDb?.close();
    }

    if (cancelled()) throw const BackupCancelled();
    onProgress?.call(0.88, '正在恢复数据库');
    if (cancelled()) throw const BackupCancelled();
    final dbRestored = await _restoreDatabase(unpacked, cancelled);

    await _cleanTmp();
    onProgress?.call(1.0, dbRestored ? '恢复完成，请重启 App' : '恢复完成');

    return RestoreResult(
      appliedBackups: applied,
      restoredFiles: restoredFiles,
      dbRestored: dbRestored,
      photosTotal: photosTotal,
      photosRestored: photosRestored,
      photosMissing: photosMissing,
      missingPhotoNames: missingNames,
    );
  }

  /// 把快照里 photos 的 `file_path` / `thumb_path` 指到当前数据根。
  ///
  /// - 路径里找不到 `/projects/`（异常数据）→ 原样保留；
  /// - 缩略图文件不存在 → 置 NULL，交给 `backfillThumbnails` 重生成
  ///   （写一个不存在的路径 = 永久碎图，那条路 2026-09-29 走过了）。
  Future<void> _relocateDbPaths(
    AppDatabase db,
    String rootPath,
    int total,
  ) async {
    if (total == 0) return;
    final rows = await db.select(db.photos).get();
    final updates = <String, (String, String?)>{};
    for (final row in rows) {
      final rel = _toRelative(row.filePath);
      if (rel == null) continue;
      final newPath = p.join(rootPath, rel);
      String? newThumb;
      final thumbRaw = row.thumbPath;
      if (thumbRaw != null && thumbRaw.isNotEmpty) {
        final thumbRel = _toRelative(thumbRaw);
        if (thumbRel != null) {
          final thumbAbs = p.join(rootPath, thumbRel);
          if (File(thumbAbs).existsSync()) newThumb = thumbAbs;
        }
      }
      if (newPath != row.filePath || newThumb != row.thumbPath) {
        updates[row.id] = (newPath, newThumb);
      }
    }
    if (updates.isEmpty) return;

    await db.batch((b) {
      updates.forEach((id, v) {
        b.customStatement(
          'UPDATE photos SET file_path = ?, thumb_path = ? WHERE id = ?',
          [v.$1, v.$2, id],
        );
      });
    });
  }

  /// 绝对路径 → `projects/...` 相对路径（重装后根目录可能变）。
  ///
  /// 找不到 `/projects/` 时返回 null —— 这种数据本来就不对，
  /// 不动它比瞎猜一个路径安全。
  static String? _toRelative(String absPath) {
    final norm = absPath.replaceAll('\\', '/');
    final idx = norm.indexOf('/projects/');
    if (idx < 0) return null;
    return norm.substring(idx + 1); // projects/...
  }

  /// 把备份里的 db 快照盖到本机主库上。
  ///
  /// 快照在 zip 里的路径是 `db/db_snapshot.sqlite`，解包后落在
  /// 隔离的解包目录 [root] 下。
  Future<bool> _restoreDatabase(
    Directory root,
    bool Function() cancelled,
  ) async {
    // 直接询问当前连接，避免误选上次的回滚文件或 ROM 上同名的其他库。
    final databases = await _db.customSelect('PRAGMA database_list').get();
    final path =
        databases.singleWhere((r) => r.data['name'] == 'main').data['file'];
    if (path is! String || path.isEmpty || !File(path).existsSync()) {
      throw StateError('无法定位当前数据库，已中止恢复');
    }
    final main = File(path);

    // 解包出来的快照
    final snap = File(p.join(root.path, 'db', _snapshotName));
    if (!snap.existsSync() || snap.lengthSync() <= 0)
      throw StateError('备份中缺少数据库快照');

    // 同目录暂存和原子替换。快照关闭后才复制；不碰其他库的日志。
    final next = File('${main.path}.restore-next');
    final previous = File('${main.path}.before-restore');
    await snap.copy(next.path);
    if (await next.length() != await snap.length()) throw StateError('快照复制不完整');
    final rollback = File('${previous.path}.tmp');
    if (rollback.existsSync()) rollback.deleteSync();
    final escaped = rollback.path.replaceAll("'", "''");
    await _db.customStatement("VACUUM INTO '$escaped'");
    rollback.renameSync(previous.path);
    if (cancelled()) throw const BackupCancelled();
    await _db.close();
    for (final suffix in ['-wal', '-shm', '-journal']) {
      final f = File(main.path + suffix);
      if (f.existsSync()) f.deleteSync();
    }
    try {
      next.renameSync(main.path);
    } catch (_) {
      previous.copySync(main.path);
      rethrow;
    }

    // 解包出来的快照副本留着没有意义（下一次恢复会重新解），删掉。
    try {
      Directory(p.join(root.path, 'db')).deleteSync(recursive: true);
    } catch (_) {}
    return true;
  }

  // ── 工具 ────────────────────────────────────────────────

  Future<Directory> _tmpDir() async {
    final root = await ProjectPaths.filesRoot();
    final d = Directory(p.join(root.path, _tmpDirName));
    if (!d.existsSync()) d.createSync(recursive: true);
    return d;
  }

  Future<void> _cleanTmp() async {
    try {
      final d = await _tmpDir();
      if (d.existsSync()) d.deleteSync(recursive: true);
    } catch (_) {
      // 临时目录删不掉不影响备份结果
    }
  }
}

class _Counts {
  const _Counts({required this.projectCount, required this.photoCount});

  final int projectCount;
  final int photoCount;
}

/// 备份存储的实现来源。测试 override 成内存版即可覆盖全部编排逻辑。
final backupStoreProvider = Provider<BackupStore>((ref) => createBackupStore());

/// 从相册找回照片的来源（测试 override 成内存版）。
final gallerySourceProvider = Provider<GallerySource>(
  (ref) => const NativeGallerySource(),
);

final photoRecoveryProvider = Provider<PhotoRecoveryService>((ref) {
  return PhotoRecoveryService(ref.watch(gallerySourceProvider));
});

/// Riverpod provider。
///
/// store 走 [backupStoreProvider] 以便测试注入内存实现；
/// 真机上默认是 Android 的 SAF 实现。
final backupServiceProvider = Provider<BackupService>((ref) {
  return BackupService(
    ref.watch(backupStoreProvider),
    ref.watch(appDatabaseProvider),
    photoRecovery: ref.watch(photoRecoveryProvider),
  );
});
