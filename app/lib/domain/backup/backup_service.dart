import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../app/providers.dart';
import '../../data/db/database.dart';
import '../../data/fs/project_paths.dart';
import 'backup_manifest.dart';
import 'backup_store.dart';
import 'backup_zip.dart';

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
  });

  final int appliedBackups;
  final int restoredFiles;

  /// 数据库是否已替换（true 时必须重启 App 才生效）。
  final bool dbRestored;
}

/// 备份页要展示的全部状态。
class BackupStatus {
  const BackupStatus({
    required this.supported,
    required this.dir,
    required this.manifest,
    required this.localBytes,
    required this.localFileCount,
  });

  final bool supported;
  final BackupDirInfo? dir;
  final BackupManifest manifest;
  final int localBytes;
  final int localFileCount;

  bool get hasBackup => manifest.backups.isNotEmpty;
  int get backupBytes => manifest.totalBytes;
}

/// 备份 / 恢复的编排（2026-10-25「卸载后数据要还在」）。
///
/// ── 设计约束 ─────────────────────────────────────────────
/// ① 运行时数据仍全部在 App 私有目录（性能、稳定性零改动）；
/// ② 备份 = 「db 快照 + 照片文件」打成 zip，经 SAF 拷进用户选定的
///    公共目录。App 私有目录卸载即删，公共目录不删 —— 这就是全部
///    意义所在；
/// ③ 增量判定只看 `manifest.json` 里的 `[size, mtimeMs]` 指纹表
///    （纯函数 `selectForIncremental`，可单测）；
/// ④ 恢复 = 按 seq 升序套用 full + inc，最后替换 sqlite 主库。
///    替换前必须 close 连接并清掉 -wal/-shm，否则旧 WAL 会重放到
///    新库上，拿到一份错乱的数据。
class BackupService {
  BackupService(this._store, this._db);

  final BackupStore _store;
  final AppDatabase _db;

  static const manifestRel = 'manifest.json';
  static const _tmpDirName = 'backup_tmp';

  /// 增量链上限。超过就自动转全量。
  ///
  /// 为什么必须有上限：恢复要按 seq 逐个解包，链越长恢复越慢、
  /// 中间任何一份丢了整条链就废了。8 份是一个「恢复时间可接受」
  /// 与「重复备份的浪费」之间的折中。
  static const maxIncChain = 8;

  // ── 状态 ────────────────────────────────────────────────

  Future<BackupStatus> status() async {
    final dir = _store.isSupported ? await _store.savedDir() : null;
    _rememberDir(dir);
    final manifest = await _readManifest();
    final locals = await _scanLocal();
    final bytes = locals.fold<int>(0, (s, f) => s + f.size);
    return BackupStatus(
      supported: _store.isSupported,
      dir: dir,
      manifest: manifest,
      localBytes: bytes,
      localFileCount: locals.length,
    );
  }

  Future<BackupManifest> _readManifest() async {
    final bytes = await _store.readFile(manifestRel);
    if (bytes == null || bytes.isEmpty) return const BackupManifest.empty();
    try {
      return BackupManifest.parse(jsonDecode(utf8.decode(bytes)));
    } catch (_) {
      // manifest 损坏 = 备份链不可信。回空（下次备份重做全量），
      // 而不是让整个备份入口崩掉。
      return const BackupManifest.empty();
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

  // ── 本地扫描 ────────────────────────────────────────────

  /// 收集可备份文件。
  ///
  /// 只收 `raw`（原图，永不改名）/ `thumb`（缩略图）/ `ocr`（识别缓存）。
  /// **不收** `delivery` / `collaboration` —— 那是生成区，交付分享后
  /// 就可整体清理，备份它只会白占一倍空间。
  Future<List<LocalFile>> _scanLocal() async {
    final root = await ProjectPaths.filesRoot();
    final projectsDir = Directory(p.join(root.path, 'projects'));
    if (!projectsDir.existsSync()) return const [];

    final files = <LocalFile>[];
    await for (final entity
        in projectsDir.list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final rel =
          p.relative(entity.path, from: root.path).replaceAll(r'\', '/');
      final segs = rel.split('/');
      // projects/<pid>/{raw|thumb|ocr}/...
      if (segs.length < 4) continue;
      if (segs[0] != 'projects') continue;
      if (segs[2] != 'raw' && segs[2] != 'thumb' && segs[2] != 'ocr') continue;
      final st = entity.statSync();
      if (st.size <= 0) continue;
      files.add(LocalFile(
        rel: rel,
        abs: entity.path,
        size: st.size,
        mtimeMs: st.modified.millisecondsSinceEpoch,
      ));
    }
    files.sort((a, b) => a.rel.compareTo(b.rel));
    return files;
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
  /// ⚠️ inc 依赖它之前的备份：删掉一份 inc 只是少一次增量，
  /// 删掉一份 full 会让它后面的 inc 全部失去基准。这里只删文件并
  /// 从序列里摘掉，**不重排** —— 恢复按 seq 套用，缺的那一份
  /// 会让 restoreOrder 出现空洞，UI 上必须让人看见。
  Future<bool> deleteBackup(int seq) async {
    final manifest = await _readManifest();
    final target = manifest.backups.where((b) => b.seq == seq).toList();
    if (target.isEmpty) return false;
    var removed = false;
    for (final b in target) {
      if (await _store.deleteFile(b.file)) removed = true;
    }
    if (!removed) return false;
    final remaining = manifest.backups
        .where((b) => b.seq != seq)
        .toList(growable: false);
    await _store.writeFile(
      manifestRel,
      Uint8List.fromList(utf8.encode(
          BackupManifest(backups: remaining, index: manifest.index).encode())),
    );
    return true;
  }

  // ── 备份 ────────────────────────────────────────────────

  Future<BackupRunResult> createBackup({
    required bool full,
    void Function(double ratio, String stage)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final cancelled = isCancelled ?? () => false;
    final dir = await _store.savedDir();
    if (dir == null) throw StateError('尚未选择备份目录');

    onProgress?.call(0.0, '正在读取备份记录');
    final manifest = await _readManifest();
    final locals = await _scanLocal();

    // 链太长了自动转全量：恢复要按 seq 逐个解包，链越长越慢、
    // 中间任何一份丢了整条链就废了。
    final incCount = manifest.backups.where((b) => !b.isFull).length;
    final asFull = full || incCount >= maxIncChain;

    final selected =
        asFull ? locals : selectForIncremental(manifest.index, locals);

    onProgress?.call(0.05, '正在生成数据库快照');
    final dbSnapshot = await _snapshotDatabase();

    final tmpDir = await _tmpDir();
    final seq = manifest.nextSeq;
    final type = asFull ? 'full' : 'inc';
    final fileName = 'backup_${seq.toString().padLeft(3, '0')}_$type.zip';
    final zipPath = p.join(tmpDir.path, fileName);

    final counts = await _counts();
    final entry = BackupEntry(
      seq: seq,
      type: type,
      file: fileName,
      bytes: 0,
      createdAtMs: DateTime.now().millisecondsSinceEpoch,
      projectCount: counts.projectCount,
      photoCount: counts.photoCount,
      fileCount: selected.length,
      dbBytes: dbSnapshot.lengthSync(),
    );

    final zipManifest = jsonEncode({
      'seq': seq,
      'type': type,
      'createdAtMs': entry.createdAtMs,
      'projectCount': entry.projectCount,
      'photoCount': entry.photoCount,
      'fileCount': entry.fileCount,
      'dbName': p.basename(dbSnapshot.path),
      'files': [for (final f in selected) f.rel],
    });

    onProgress?.call(0.10, '正在打包 $type · ${selected.length} 个文件');
    final zipBytes = await BackupZip.packIsolate(
      outPath: zipPath,
      manifestJson: zipManifest,
      inputs: [
        BackupZipInput(rel: 'db/${p.basename(dbSnapshot.path)}', abs: dbSnapshot.path),
        for (final f in selected) BackupZipInput(rel: f.rel, abs: f.abs),
      ],
      isCancelled: cancelled,
      onProgress: (done, total) {
        final ratio = total == 0 ? 1.0 : done / total;
        onProgress?.call(0.10 + 0.70 * ratio, '正在打包 $done / $total');
      },
    );
    if (cancelled()) throw const BackupCancelled();

    onProgress?.call(0.82, '正在写入备份目录');
    final copied = await _store.copyIn(fileName, zipPath);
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

    // manifest 后写：它崩了顶多少一份索引，绝不能先写后拷（那样会
    // 记录一个并不存在的备份，恢复时找不到文件）。
    //
    // 全量备份 = 新起点：写完 manifest 就把旧 zip 删掉。留着它们只会
    // 白占一倍空间，而且恢复时还要逐个解包已经没意义的旧链。
    var updated = manifest.withBackup(
      finalEntry,
      {for (final f in selected) f.rel: f},
    );
    if (finalEntry.isFull) {
      for (final old in manifest.backups) {
        if (old.seq == finalEntry.seq) continue;
        try {
          await _store.deleteFile(old.file);
        } catch (_) {
          // 旧 zip 删不掉不影响本次备份的正确性
        }
      }
      updated = BackupManifest(
        backups: [finalEntry],
        index: updated.index,
      );
    }
    await _store.writeFile(
      manifestRel,
      Uint8List.fromList(utf8.encode(updated.encode())),
    );

    await _cleanTmp();
    onProgress?.call(1.0, '备份完成');

    return BackupRunResult(
      entry: finalEntry,
      zipBytes: zipBytes,
      fileCount: selected.length,
    );
  }

  Future<_Counts> _counts() async {
    final pRow = await _db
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
    final snap = File(p.join(tmpDir.path, 'db_snapshot.sqlite'));
    if (snap.existsSync()) snap.deleteSync();
    await _db.customStatement("VACUUM INTO '${snap.path}'");
    if (!snap.existsSync() || snap.lengthSync() <= 0) {
      throw StateError('数据库快照生成失败');
    }
    return snap;
  }

  // ── 恢复 ────────────────────────────────────────────────

  /// 按 seq 升序套用 full + inc，然后替换 sqlite 主库。
  ///
  /// ⚠️ 调用后 App 必须重启：主库文件已被替换，而当前进程里的
  /// sqlite 连接还开着。所以本方法**内部会 close 数据库**，
  /// 之后任何 db 查询都会抛错 —— UI 必须紧接着引导重启。
  Future<RestoreResult> restore({
    void Function(double ratio, String stage)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final cancelled = isCancelled ?? () => false;
    final dir = await _store.savedDir();
    if (dir == null) throw StateError('尚未选择备份目录');

    final manifest = await _readManifest();
    final order = manifest.restoreOrder;
    if (order.isEmpty) throw StateError('备份目录里没有可用的备份');

    final root = await ProjectPaths.filesRoot();
    final stageDir = Directory(p.join((await _tmpDir()).path, 'restore'));
    if (stageDir.existsSync()) stageDir.deleteSync(recursive: true);
    stageDir.createSync(recursive: true);

    var applied = 0;
    var restoredFiles = 0;
    for (var i = 0; i < order.length; i++) {
      if (cancelled()) throw const BackupCancelled();
      final entry = order[i];
      final base = 0.05 + 0.75 * i / order.length;
      onProgress?.call(base, '正在下载备份 ${entry.seq} / ${order.length}');
      final localZip = p.join(stageDir.path, entry.file);
      final size = await _store.copyOut(entry.file, localZip);
      if (size <= 0) {
        throw StateError('备份 ${entry.file} 读取失败（文件不存在？）');
      }
      onProgress?.call(base + 0.05, '正在解包备份 ${entry.seq}');
      final files = await BackupZip.unpackIsolate(
        zipPath: localZip,
        dstDir: root.path,
        isCancelled: cancelled,
        onProgress: (done, total) {
          if (total == 0) return;
          final r = done / total;
          onProgress?.call(base + 0.05 + 0.05 * r, '正在解包 $done / $total');
        },
      );
      restoredFiles += files.length;
      applied++;
    }
    if (cancelled()) throw const BackupCancelled();

      onProgress?.call(0.85, '正在恢复数据库');
      final dbRestored = await _restoreDatabase(root);

    await _cleanTmp();
    onProgress?.call(1.0, dbRestored ? '恢复完成，请重启 App' : '恢复完成');

    return RestoreResult(
      appliedBackups: applied,
      restoredFiles: restoredFiles,
      dbRestored: dbRestored,
    );
  }

  /// 把备份里的 db 快照盖到本机主库上。
  ///
  /// 快照在 zip 里的路径是 `db/db_snapshot.sqlite`，解包后落在
  /// [root] 下（不是 stageDir —— stageDir 只放下载来的 zip）。
  Future<bool> _restoreDatabase(Directory root) async {
    final dbFiles = await _store.databaseFiles();
    final main = dbFiles.firstWhere(
      (f) => f.isMainDatabase,
      orElse: () => const DbFileInfo(name: '', path: '', size: 0),
    );
    if (main.path.isEmpty) return false;

    // 解包出来的快照
    final snap = File(p.join(root.path, 'db', 'db_snapshot.sqlite'));
    if (!snap.existsSync() || snap.lengthSync() <= 0) return false;

    // ⚠️ 顺序至关重要：先关连接，再清 WAL，最后覆盖主库。
    //    反过来的话，close 时 sqlite 会把旧 WAL 重写进"新"主库，
    //    恢复出来的就是一份错乱数据。
    await _db.close();

    final dbDir = File(main.path).parent;
    if (dbDir.existsSync()) {
      for (final f in dbDir.listSync()) {
        if (f is! File) continue;
        if (f.path == main.path) continue;
        if (f.path.endsWith('-wal') ||
            f.path.endsWith('-shm') ||
            f.path.endsWith('-journal')) {
          f.deleteSync();
        }
      }
    }
    snap.copySync(main.path);
    return true;
  }

  // ── 清理旧备份 ──────────────────────────────────────────

  // 链的收敛策略（2026-10-25 定稿）：
  //   · 全量备份成功后**删掉全部旧 zip** —— 全量就是新起点，
  //     留着旧链只会白占一倍空间、拖慢恢复；
  //   · 增量链超过 [maxIncChain] 自动升级为全量，于是链长天然有界；
  //   · 手动删单份走 [deleteBackup]（UI 上有明确警告）。
  //
  // 早先的 pruneOldBackups(keep: N) 已删除：它删不掉序列头部的
  // full（删了后面 inc 全失去基准），结果旧链永远清不掉。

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

/// Riverpod provider。
///
/// store 走 [backupStoreProvider] 以便测试注入内存实现；
/// 真机上默认是 Android 的 SAF 实现。
final backupServiceProvider = Provider<BackupService>((ref) {
  return BackupService(
    ref.watch(backupStoreProvider),
    ref.watch(appDatabaseProvider),
  );
});
