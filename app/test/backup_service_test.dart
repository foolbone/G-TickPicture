import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:g_tick_picture/data/db/database.dart';
import 'package:g_tick_picture/data/fs/project_paths.dart';
import 'package:g_tick_picture/domain/backup/backup_manifest.dart';
import 'package:g_tick_picture/domain/backup/backup_service.dart';
import 'package:g_tick_picture/domain/backup/backup_store.dart';
import 'package:g_tick_picture/domain/backup/backup_zip.dart';
import 'package:g_tick_picture/domain/backup/photo_archive.dart';
import 'package:path/path.dart' as p;

/// 备份机制的单测。
///
/// 覆盖四层：
///   ① 纯函数（manifest 解析 / 相册匹配）—— 判定错了要么恢复错图、
///      要么把整库数据弄丢，必须钉死；
///   ② zip 打包解包（round-trip / 目录穿越 / 取消）；
///   ③ 照片找回（相册三级匹配 → 落盘）；
///   ④ 内存版 BackupStore 上的编排（备份 → 恢复 → 删除），
///      以及恢复的硬约束：覆盖前必须 close 连接并清 WAL。
///
/// 2026-10-26 起备份**只含数据库快照**，照片恢复靠相册。
class _MemStore implements BackupStore {
  _MemStore({this.dirInfo})
    : files = <String, Uint8List>{},
      authorized = dirInfo != null;

  final Map<String, Uint8List> files;
  final BackupDirInfo? dirInfo;
  bool authorized;
  bool failIndex = false;
  int copyInCalls = 0;
  int copyOutCalls = 0;
  final List<DbFileInfo> dbFiles = [];

  @override
  bool get isSupported => true;

  @override
  Future<BackupDirInfo?> savedDir() async => authorized ? dirInfo : null;

  @override
  Future<BackupDirInfo?> pickDir() async {
    authorized = true;
    return dirInfo;
  }

  @override
  Future<void> forgetDir() async => authorized = false;

  @override
  Future<bool> writeFile(String rel, Uint8List bytes) async {
    if (failIndex && rel == 'manifest.json') {
      files.remove(rel);
      return false;
    }
    files[rel] = bytes;
    return true;
  }

  @override
  Future<Uint8List?> readFile(String rel) async => files[rel];

  @override
  Future<bool> fileExists(String rel) async => files.containsKey(rel);

  @override
  Future<int> fileSize(String rel) async => files[rel]?.length ?? -1;

  @override
  Future<bool> deleteFile(String rel) async => files.remove(rel) != null;

  @override
  Future<List<String>> listDir(String rel) async =>
      files.keys.where((k) => k.startsWith('$rel/')).toList();

  @override
  Future<int> copyIn(String rel, String srcPath) async {
    copyInCalls++;
    files[rel] = File(srcPath).readAsBytesSync();
    return files[rel]!.length;
  }

  @override
  Future<int> copyOut(String rel, String dstPath) async {
    copyOutCalls++;
    final data = files[rel];
    if (data == null) return 0;
    File(dstPath).parent.createSync(recursive: true);
    File(dstPath).writeAsBytesSync(data);
    return data.length;
  }

  @override
  Stream<BackupCopyProgress> get progress => const Stream.empty();

  @override
  Future<List<DbFileInfo>> databaseFiles() async => dbFiles;
}

/// 内存版相册：`id → 本地已有文件`。
class _FakeGallery implements GallerySource {
  _FakeGallery(this.files, this.tempDir);

  /// 相册条目（id → 一份可读的真实文件）。
  final Map<int, String> files;
  final Directory tempDir;
  int copyOutCalls = 0;

  @override
  Future<List<GalleryEntry>> entries() async => [
    for (final e in files.entries)
      if (File(e.value).existsSync())
        GalleryEntry(
          id: e.key,
          name: p.basename(e.value),
          bytes: File(e.value).lengthSync(),
        ),
  ];

  @override
  Future<Map<int, String>> copyOut(List<int> ids) async {
    copyOutCalls++;
    final out = <int, String>{};
    for (final id in ids) {
      final src = files[id];
      if (src == null || !File(src).existsSync()) continue;
      final dst = File(p.join(tempDir.path, 'gallery_$id.jpg'));
      File(src).copySync(dst.path);
      out[id] = dst.path;
    }
    return out;
  }

  /// 指纹 = 文件内容（测试里不跑原生 SHA-256，语义等价）。
  @override
  Future<List<String?>> hashes(List<String> paths) async => [
    for (final path in paths)
      path.isEmpty || !File(path).existsSync()
          ? null
          : File(path).readAsStringSync(),
  ];
}

void main() {
  group('manifest 纯函数', () {
    test('parse 容忍坏输入', () {
      expect(BackupManifest.parse(null).backups, isEmpty);
      expect(BackupManifest.parse('not a map').backups, isEmpty);
      expect(BackupManifest.parse({'backups': 'nope'}).backups, isEmpty);
      expect(
        BackupManifest.parse({
          'backups': [1, 2],
        }).backups,
        isEmpty,
      );
    });

    test('parse 缺字段的条目被丢弃', () {
      final m = BackupManifest.parse({
        'backups': [
          {'seq': 1}, // 没有 file
          {'file': 'x.zip'}, // 没有 seq
          {'seq': 2, 'file': 'b.zip', 'type': 'weird'},
        ],
      });
      expect(m.backups.length, 1);
      expect(m.backups.single.seq, 2);
      expect(m.backups.single.isFull, true); // 未知类型按 full 处理
    });

    test('旧版 index 仍能解析（不丢老 manifest 的信息）', () {
      final m = BackupManifest.parse({
        'backups': [
          {'seq': 1, 'file': 'a.zip'},
        ],
        'index': {
          'projects/p1/raw/s/a.jpg': [100, 12345],
          'bad': 'x',
          'projects/p1/thumb/t.jpg': [1],
        },
      });
      expect(m.index.length, 1);
      expect(m.index['projects/p1/raw/s/a.jpg'], [100, 12345]);
    });

    test('withBackup 追加条目，不改原 manifest', () {
      final m = BackupManifest.parse({
        'backups': [
          {'seq': 1, 'file': 'a.zip'},
        ],
      });
      final next = m.withBackup(
        const BackupEntry(
          seq: 2,
          type: 'full',
          file: 'b.zip',
          bytes: 1,
          createdAtMs: 2,
          projectCount: 0,
          photoCount: 0,
          fileCount: 1,
          dbBytes: 0,
        ),
      );
      expect(next.backups.length, 2);
      expect(next.latest?.seq, 2);
      expect(m.backups.length, 1);
    });

    test('restoreOrder 按 seq 升序（兼容旧版 full + inc 链）', () {
      final m = BackupManifest.parse({
        'backups': [
          {'seq': 3, 'file': 'c.zip', 'type': 'inc'},
          {'seq': 1, 'file': 'a.zip', 'type': 'full'},
          {'seq': 2, 'file': 'b.zip', 'type': 'inc'},
        ],
      });
      expect(m.restoreOrder.map((b) => b.seq).toList(), [1, 2, 3]);
      expect(m.latest?.seq, 3);
      expect(m.nextSeq, 4);
    });
  });

  group('zip 打包 / 解包', () {
    late Directory tmp;

    setUp(() => tmp = Directory.systemTemp.createTempSync('backup_zip_'));
    tearDown(() => tmp.deleteSync(recursive: true));

    void write(String rel, String content) {
      final f = File(p.join(tmp.path, rel))..createSync(recursive: true);
      f.writeAsStringSync(content);
    }

    test('round-trip 保内容与相对路径', () {
      write('db/db_snapshot.sqlite', 'SQLITE');
      write('projects/p1/raw/s1/a.jpg', 'A');

      final zipPath = p.join(tmp.path, 'out.zip');
      BackupZip.packSync(
        outPath: zipPath,
        manifestJson: jsonEncode({
          'seq': 1,
          'files': ['a'],
        }),
        inputs: [
          for (final rel in [
            'db/db_snapshot.sqlite',
            'projects/p1/raw/s1/a.jpg',
          ])
            BackupZipInput(rel: rel, abs: p.join(tmp.path, rel)),
        ],
        onProgress: (_, __) {},
        isCancelled: () => false,
      );

      final outDir = p.join(tmp.path, 'unpacked');
      final files = BackupZip.unpackSync(
        zipPath: zipPath,
        dstDir: outDir,
        onProgress: (_, __) {},
        isCancelled: () => false,
      );
      expect(files.length, 2);
      expect(
        File(p.join(outDir, 'db/db_snapshot.sqlite')).readAsStringSync(),
        'SQLITE',
      );
      // manifest.json 是元信息，不计入恢复文件
      expect(files.any((f) => f.endsWith('manifest.json')), false);
    });

    test('空包也 round-trip', () {
      final zipPath = p.join(tmp.path, 'empty.zip');
      BackupZip.packSync(
        outPath: zipPath,
        manifestJson: '{}',
        inputs: const [],
        onProgress: (_, __) {},
        isCancelled: () => false,
      );
      final outDir = p.join(tmp.path, 'unpacked_empty');
      final files = BackupZip.unpackSync(
        zipPath: zipPath,
        dstDir: outDir,
        onProgress: (_, __) {},
        isCancelled: () => false,
      );
      expect(files, isEmpty);
    });

    test('目录穿越条目被拒', () {
      final zipPath = p.join(tmp.path, 'evil.zip');
      final out = OutputFileStream(zipPath);
      final encoder = ZipEncoder();
      encoder.startEncode(out, level: ZipFileEncoder.STORE);
      final payload = utf8.encode('pwned');
      encoder.addFile(
        ArchiveFile.stream(
          '../../evil.txt',
          payload.length,
          InputStream(payload),
        )..compress = false,
      );
      encoder.endEncode();
      out.closeSync();
      final outDir = p.join(tmp.path, 'unpacked_evil');
      final files = BackupZip.unpackSync(
        zipPath: zipPath,
        dstDir: outDir,
        onProgress: (_, __) {},
        isCancelled: () => false,
      );
      expect(files, isEmpty);
      expect(File(p.join(outDir, '../../evil.txt')).existsSync(), false);
      expect(File(p.join(tmp.path, 'evil.txt')).existsSync(), false);
    });

    test('取消时抛 BackupCancelled', () {
      write('db/db_snapshot.sqlite', 'S');
      final zipPath = p.join(tmp.path, 'cancel.zip');
      expect(
        () => BackupZip.packSync(
          outPath: zipPath,
          manifestJson: '{}',
          inputs: [
            BackupZipInput(
              rel: 'db/db_snapshot.sqlite',
              abs: p.join(tmp.path, 'db/db_snapshot.sqlite'),
            ),
          ],
          onProgress: (_, __) {},
          isCancelled: () => true,
        ),
        throwsA(isA<BackupCancelled>()),
      );
      expect(File(zipPath).existsSync(), false);
      expect(File('$zipPath.part').existsSync(), false);
    });
  });

  group('相册匹配（纯函数）', () {
    ArchivedPhoto ph(String rel, {String? hash, int? bytes}) =>
        ArchivedPhoto(relPath: rel, contentHash: hash, bytes: bytes);

    test('文件名相同优先命中（App 拍的照片保留原名）', () {
      final plan = planPhotoMatches(
        photos: [ph('projects/p1/raw/s1/a.jpg', bytes: 10)],
        gallery: [
          const GalleryEntry(id: 1, name: 'a.jpg', bytes: 10),
          const GalleryEntry(id: 2, name: 'b.jpg', bytes: 10),
        ],
      );
      expect(plan.matches.single.hit?.id, 1);
    });

    test('文件名对不上时按字节数唯一命中', () {
      final plan = planPhotoMatches(
        photos: [
          ph('projects/p1/raw/s1/20260101_120000_00001.jpg', bytes: 777),
        ],
        gallery: [
          const GalleryEntry(id: 9, name: 'mmexport123.jpg', bytes: 777),
          const GalleryEntry(id: 10, name: 'other.jpg', bytes: 888),
        ],
      );
      expect(plan.matches.single.hit?.id, 9);
    });

    test('字节数也撞车时留候选，等指纹确认', () {
      final plan = planPhotoMatches(
        photos: [ph('projects/p1/raw/s1/x.jpg', bytes: 100)],
        gallery: [
          const GalleryEntry(id: 1, name: 'a.jpg', bytes: 100),
          const GalleryEntry(id: 2, name: 'b.jpg', bytes: 100),
        ],
      );
      expect(plan.matches.single.resolved, false);
      expect(plan.matches.single.candidates.length, 2);
    });

    test('相册里连字节数都对不上 → 记缺失', () {
      final plan = planPhotoMatches(
        photos: [ph('projects/p1/raw/s1/x.jpg', bytes: 100)],
        gallery: [const GalleryEntry(id: 1, name: 'a.jpg', bytes: 999)],
      );
      expect(plan.missingCount, 1);
    });

    test('同一个相册条目不会被两张照片重复认领', () {
      final plan = planPhotoMatches(
        photos: [
          ph('projects/p1/raw/s1/x.jpg', bytes: 50),
          ph('projects/p1/raw/s1/y.jpg', bytes: 50),
        ],
        gallery: [const GalleryEntry(id: 1, name: 'a.jpg', bytes: 50)],
      );
      expect(plan.resolvedCount, 1);
      expect(plan.missingCount, 1);
    });
  });

  group('照片找回', () {
    late Directory tmp;
    late Directory root;
    late Directory tempDir;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('photo_recovery_');
      root = Directory(p.join(tmp.path, 'files'))..createSync(recursive: true);
      tempDir = Directory(p.join(tmp.path, 'temp'))
        ..createSync(recursive: true);
      ProjectPaths.overrideRootForTest(root);
    });

    tearDown(() {
      ProjectPaths.overrideRootForTest(null);
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    String makeFile(String name, String content) {
      final f = File(p.join(tmp.path, 'src', name))
        ..createSync(recursive: true);
      f.writeAsStringSync(content);
      return f.path;
    }

    test('按文件名把相册照片放回项目目录', () async {
      final src = makeFile('img_0.jpg', 'photo-0-content');
      final gallery = _FakeGallery({1: src}, tempDir);
      final service = PhotoRecoveryService(gallery);

      final result = await service.recover([
        const ArchivedPhoto(relPath: 'projects/p1/raw/s1/img_0.jpg', bytes: 15),
      ]);
      expect(result!.total, 1);
      expect(result.restored, 1);
      expect(result.missing, 0);
      expect(
        File(
          p.join(root.path, 'projects/p1/raw/s1/img_0.jpg'),
        ).readAsStringSync(),
        'photo-0-content',
      );
    });

    test('文件名不同时按指纹认领', () async {
      final a = makeFile('IMG_0001.jpg', 'same-bytes-A');
      final b = makeFile('IMG_0002.jpg', 'same-bytes-B');
      // 两个候选字节数相同 → 走指纹
      final gallery = _FakeGallery({1: a, 2: b}, tempDir);
      final service = PhotoRecoveryService(gallery);

      final result = await service.recover([
        const ArchivedPhoto(
          relPath: 'projects/p1/raw/s1/x.jpg',
          contentHash: 'same-bytes-B',
          bytes: 12,
        ),
      ]);
      expect(result!.restored, 1);
      expect(
        File(p.join(root.path, 'projects/p1/raw/s1/x.jpg')).readAsStringSync(),
        'same-bytes-B',
      );
    });

    test('相册里没有 → 如实报缺失，不抛', () async {
      final gallery = _FakeGallery(const {}, tempDir);
      final service = PhotoRecoveryService(gallery);
      final result = await service.recover([
        const ArchivedPhoto(relPath: 'projects/p1/raw/s1/gone.jpg', bytes: 10),
      ]);
      expect(result!.restored, 0);
      expect(result.missing, 1);
      expect(result.missingNames, ['gone.jpg']);
    });

    test('本机已有的文件不被覆盖', () async {
      final dst =
          File(p.join(root.path, 'projects/p1/raw/s1/img_0.jpg'))
            ..createSync(recursive: true)
            ..writeAsStringSync('local-version');
      final src = makeFile('img_0.jpg', 'gallery-version');
      final service = PhotoRecoveryService(_FakeGallery({1: src}, tempDir));

      await service.recover([
        const ArchivedPhoto(relPath: 'projects/p1/raw/s1/img_0.jpg', bytes: 15),
      ]);
      expect(dst.readAsStringSync(), 'local-version');
    });
  });

  group('BackupService 编排', () {
    late Directory root;
    late File dbFile;
    late _MemStore store;
    late _FakeGallery gallery;
    late Directory tempDir;
    late AppDatabase db;
    late BackupService service;

    const dirInfo = BackupDirInfo(
      displayPath: '集刻备份',
      uri: 'content://tree/test',
      freeBytes: 1024 * 1024 * 500,
    );

    setUp(() {
      root = Directory.systemTemp.createTempSync('backup_svc_');
      ProjectPaths.overrideRootForTest(root);
      final dbDir = Directory(p.join(root.path, 'databases'))
        ..createSync(recursive: true);
      dbFile = File(p.join(dbDir.path, 'g_tick_picture.sqlite'));
      tempDir = Directory(p.join(root.path, 'gallery_temp'))
        ..createSync(recursive: true);
      gallery = _FakeGallery({}, tempDir);
      store = _MemStore(dirInfo: dirInfo);
      store.dbFiles.add(
        DbFileInfo(name: 'g_tick_picture.sqlite', path: dbFile.path, size: 0),
      );
      db = AppDatabase.forTesting(NativeDatabase(dbFile));
      service = BackupService(
        store,
        db,
        photoRecovery: PhotoRecoveryService(gallery),
      );
    });

    tearDown(() async {
      ProjectPaths.overrideRootForTest(null);
      try {
        await db.close();
      } catch (_) {}
      if (root.existsSync()) root.deleteSync(recursive: true);
    });

    /// 建项目 + N 张照片记录（文件落在 raw/ 下，缩略图落 thumb/ 下）。
    Future<List<String>> seedPhotos(int count) async {
      const projectId = 'p1';
      await db
          .into(db.projects)
          .insert(
            ProjectsCompanion.insert(
              id: projectId,
              name: '测试项目',
              createdAt: DateTime(2026, 10, 25).millisecondsSinceEpoch,
            ),
          );
      await db
          .into(db.captureSessions)
          .insert(
            CaptureSessionsCompanion.insert(
              id: 's1',
              projectId: projectId,
              startedAt: DateTime(2026, 10, 25).millisecondsSinceEpoch,
            ),
          );
      final ids = <String>[];
      for (var i = 0; i < count; i++) {
        final id = 'ph$i';
        final raw =
            File(p.join(root.path, 'projects/$projectId/raw/s1/img_$i.jpg'))
              ..createSync(recursive: true)
              ..writeAsStringSync('photo-$i');
        final thumb =
            File(p.join(root.path, 'projects/$projectId/thumb/$id.jpg'))
              ..createSync(recursive: true)
              ..writeAsStringSync('thumb-$i');
        await db
            .into(db.photos)
            .insert(
              PhotosCompanion.insert(
                id: id,
                projectId: projectId,
                sessionId: 's1',
                filePath: raw.path,
                thumbPath: Value(thumb.path),
                bytes: Value(raw.lengthSync()),
                contentHash: Value('photo-$i'),
                takenAt: DateTime(2026, 10, 25).millisecondsSinceEpoch,
                seq: i + 1,
                createdAt: DateTime(2026, 10, 25).millisecondsSinceEpoch,
              ),
            );
        ids.add(id);
      }
      return ids;
    }

    /// 往「相册」里放一份与项目照片同内容、但名字不同的副本。
    int putInGallery(String content, {String name = 'IMG_9999.jpg'}) {
      final f =
          File(p.join(root.path, 'gallery_src', name))
            ..createSync(recursive: true)
            ..writeAsStringSync(content);
      final id = 1000 + gallery.files.length;
      gallery.files[id] = f.path;
      return id;
    }

    Future<AppDatabase> reopenDb() async =>
        AppDatabase.forTesting(NativeDatabase(dbFile));

    test('未授权目录时 status 有 supported 无 dir', () async {
      store.authorized = false;
      final s = await service.status();
      expect(s.supported, true);
      expect(s.dir == null, true);
      expect(s.hasBackup, false);
    });

    test('未授权目录时备份报错', () async {
      store.authorized = false;
      await expectLater(service.createBackup(), throwsA(isA<StateError>()));
    });

    test('备份只打数据库快照，照片不进包', () async {
      store.authorized = true;
      await seedPhotos(3);

      final r = await service.createBackup();
      expect(r.fileCount, 1);
      expect(r.entry.isFull, true);
      expect(r.entry.photoCount, 3);
      expect(store.files.containsKey('manifest.json'), true);

      // zip 里只有 db 快照 —— 没有 projects/ 下的照片
      final zipBytes = store.files['backup_001_full.zip']!;
      final zipTmp = File(p.join(root.path, 'check.zip'))
        ..writeAsBytesSync(zipBytes);
      final unpacked = Directory(p.join(root.path, 'check'))
        ..createSync(recursive: true);
      final files = BackupZip.unpackSync(
        zipPath: zipTmp.path,
        dstDir: unpacked.path,
        onProgress: (_, __) {},
        isCancelled: () => false,
      );
      expect(files.length, 1);
      expect(files.single.replaceAll('\\', '/'), 'db/db_snapshot.sqlite');

      // 状态页的数字：数据大小 + 项目/照片计数
      final s = await service.status();
      expect(s.hasBackup, true);
      expect(s.projectCount, 1);
      expect(s.photoCount, 3);
      expect(s.dbBytes > 0, true);
    });

    test('新索引写失败，上一份仍能读取', () async {
      store.authorized = true;
      await seedPhotos(1);
      await service.createBackup();
      store.failIndex = true;
      await expectLater(service.createBackup(), throwsStateError);
      expect((await service.readManifest()).backups.single.seq, 1);
      expect(store.files.containsKey('backup_001_full.zip'), true);
    });

    test('保留两代备份，索引损坏时回退上一代', () async {
      store.authorized = true;
      await seedPhotos(1);
      for (var i = 0; i < 3; i++) {
        await service.createBackup();
      }
      expect(store.files.containsKey('backup_001_full.zip'), false);
      expect(store.files.containsKey('backup_002_full.zip'), true);
      expect((await service.readManifest()).backups.map((b) => b.seq), [2, 3]);
      store.files['manifest.json'] = Uint8List(0);
      expect((await service.readManifest()).backups.last.seq, 2);
    });

    test('替换前取消恢复，原数据库仍可读取', () async {
      store.authorized = true;
      await seedPhotos(1);
      await service.createBackup();
      var abort = false;
      await expectLater(
        service.restore(
          onProgress: (ratio, _) {
            if (ratio >= 0.88) abort = true;
          },
          isCancelled: () => abort,
        ),
        throwsA(isA<BackupCancelled>()),
      );
      expect((await service.status()).hasBackup, true);
    });

    test('恢复：数据库替换 + 照片从相册找回 + 缩略图置空重生成', () async {
      store.authorized = true;
      final ids = await seedPhotos(2);
      await service.createBackup();

      // 模拟"卸载重装"：项目文件全没了，只剩备份目录
      Directory(p.join(root.path, 'projects')).deleteSync(recursive: true);
      // 相册里还留着两份副本（名字被系统改过，只能靠指纹认）
      putInGallery('photo-0', name: 'IMG_0001.jpg');
      putInGallery('photo-1', name: 'IMG_0002.jpg');

      final result = await service.restore();
      expect(result.dbRestored, true);
      expect(result.photosTotal, 2);
      expect(result.photosRestored, 2);
      expect(result.photosMissing, 0);

      // 原图被放回原路径
      expect(
        File(
          p.join(root.path, 'projects/p1/raw/s1/img_0.jpg'),
        ).readAsStringSync(),
        'photo-0',
      );
      // 缩略图文件不在了 → thumb_path 置 NULL，交给 backfill 重生成
      final reopened = await reopenDb();
      final rows = await reopened.select(reopened.photos).get();
      expect(rows.length, 2);
      for (final row in rows) {
        expect(row.thumbPath == null, true);
        expect(
          row.filePath,
          p.join(root.path, 'projects/p1/raw/s1/img_${row.seq - 1}.jpg'),
          reason: '绝对路径要指到当前数据根',
        );
      }
      expect(rows.map((r) => r.id).toList(), ids);
      await reopened.close();
    });

    test('恢复：相册里也没有的照片如实报数，不挡住数据恢复', () async {
      store.authorized = true;
      await seedPhotos(2);
      await service.createBackup();
      Directory(p.join(root.path, 'projects')).deleteSync(recursive: true);
      putInGallery('photo-0', name: 'IMG_0001.jpg'); // 只留一张

      final result = await service.restore();
      expect(result.dbRestored, true);
      expect(result.photosRestored, 1);
      expect(result.photosMissing, 1);
      expect(result.missingPhotoNames.length, 1);

      final reopened = await reopenDb();
      expect((await reopened.select(reopened.photos).get()).length, 2);
      await reopened.close();
    });

    test('恢复会清掉陈旧 WAL，避免旧 WAL 重放进新库', () async {
      store.authorized = true;
      await seedPhotos(1);
      await service.createBackup();

      File('${dbFile.path}-wal').writeAsStringSync('STALE WAL');
      await service.restore();
      expect(File('${dbFile.path}-wal').existsSync(), false);
    });

    test('deleteBackup 摘掉序列并删文件', () async {
      store.authorized = true;
      await seedPhotos(1);
      await service.createBackup();
      expect(store.files.containsKey('backup_001_full.zip'), true);

      expect(await service.deleteBackup(1), true);
      expect(store.files.containsKey('backup_001_full.zip'), false);
      final manifest = BackupManifest.parse(
        jsonDecode(utf8.decode(store.files['manifest.json']!)),
      );
      expect(manifest.backups, isEmpty);

      expect(await service.deleteBackup(99), false);
    });

    test('manifest 损坏时按空处理（重做备份，不崩）', () async {
      store.authorized = true;
      store.files['manifest.json'] = Uint8List.fromList(utf8.encode('{oops'));
      final s = await service.status();
      expect(s.hasBackup, false);
      await seedPhotos(1);
      final r = await service.createBackup();
      expect(r.entry.seq, 1);
    });
  });
}
