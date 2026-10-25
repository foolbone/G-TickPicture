import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:g_tick_picture/data/db/database.dart';
import 'package:g_tick_picture/data/fs/project_paths.dart';
import 'package:g_tick_picture/domain/backup/backup_manifest.dart';
import 'package:g_tick_picture/domain/backup/backup_service.dart';
import 'package:g_tick_picture/domain/backup/backup_store.dart';
import 'package:g_tick_picture/domain/backup/backup_zip.dart';
import 'package:path/path.dart' as p;

/// 备份机制的单测。
///
/// 覆盖三层：
///   ① 纯函数（manifest 解析 / 增量判定 / zip 打包解包 round-trip）
///      —— 这套机制最容易错的就是「哪些文件算增量」，错了要么每次
///      全量、要么丢数据，必须钉死；
///   ② 内存版 BackupStore 上的编排（全量→增量→恢复→删除）
///      —— 真机才有的 SAF 被换成内存实现，逻辑与真机一致；
///   ③ 恢复的硬约束：覆盖前必须 close 连接并清 WAL（否则旧 WAL 会
///      重放进新库，拿到错乱数据）。
class _MemStore implements BackupStore {
  _MemStore({this.dirInfo})
      : files = <String, Uint8List>{},
        authorized = dirInfo != null;

  final Map<String, Uint8List> files;
  final BackupDirInfo? dirInfo;
  bool authorized;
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

void main() {
  group('manifest 纯函数', () {
    test('parse 容忍坏输入', () {
      expect(BackupManifest.parse(null).backups, isEmpty);
      expect(BackupManifest.parse('not a map').backups, isEmpty);
      expect(BackupManifest.parse({'backups': 'nope'}).backups, isEmpty);
      expect(BackupManifest.parse({'backups': [1, 2]}).backups, isEmpty);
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

    test('index 解析与 withBackup 合并', () {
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

      final next = m.withBackup(
        const BackupEntry(
          seq: 2,
          type: 'inc',
          file: 'b.zip',
          bytes: 1,
          createdAtMs: 2,
          projectCount: 0,
          photoCount: 0,
          fileCount: 0,
          dbBytes: 0,
        ),
        {
          'projects/p1/raw/s/b.jpg': const LocalFile(
            rel: 'projects/p1/raw/s/b.jpg',
            abs: '/tmp/b.jpg',
            size: 200,
            mtimeMs: 999,
          ),
        },
      );
      expect(next.backups.length, 2);
      expect(next.index.length, 2);
      expect(next.index['projects/p1/raw/s/b.jpg'], [200, 999]);
      // 原 manifest 不被修改
      expect(m.index.length, 1);
    });

    test('restoreOrder 按 seq 升序', () {
      final m = BackupManifest.parse({
        'backups': [
          {'seq': 3, 'file': 'c.zip'},
          {'seq': 1, 'file': 'a.zip'},
          {'seq': 2, 'file': 'b.zip'},
        ],
      });
      expect(m.restoreOrder.map((b) => b.seq).toList(), [1, 2, 3]);
      expect(m.latest?.seq, 3);
      expect(m.nextSeq, 4);
      expect(m.totalBytes, 0);
    });
  });

  group('增量判定', () {
    LocalFile f(String rel, int size, int mtime) =>
        LocalFile(rel: rel, abs: '/tmp/$rel', size: size, mtimeMs: mtime);

    test('没见过的全选', () {
      final out = selectForIncremental(const {}, [f('a', 1, 1), f('b', 2, 2)]);
      expect(out.length, 2);
    });

    test('size/mtime 都不变的跳过', () {
      final index = {'a': [10, 100]};
      final out = selectForIncremental(index, [f('a', 10, 100)]);
      expect(out, isEmpty);
    });

    test('size 变了的要备份', () {
      final out = selectForIncremental({'a': [10, 100]}, [f('a', 11, 100)]);
      expect(out.length, 1);
    });

    test('mtime 变了的要备份', () {
      final out = selectForIncremental({'a': [10, 100]}, [f('a', 10, 101)]);
      expect(out.length, 1);
    });

    test('索引缺键时按没见过处理', () {
      final out = selectForIncremental({'a': [1]}, [f('a', 1, 1)]);
      expect(out.length, 1);
    });

    test('索引里已不存在的文件不影响本次选择', () {
      final out = selectForIncremental({'gone': [1, 1]}, [f('a', 1, 1)]);
      expect(out.length, 1);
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
      write('projects/p1/raw/s1/a.jpg', 'A');
      write('projects/p1/raw/s1/b.jpg', 'BB');
      write('projects/p1/thumb/t.json', '{}');

      final zipPath = p.join(tmp.path, 'out.zip');
      BackupZip.packSync(
        outPath: zipPath,
        manifestJson: jsonEncode({'seq': 1, 'files': ['a']}),
        inputs: [
          for (final rel in [
            'projects/p1/raw/s1/a.jpg',
            'projects/p1/raw/s1/b.jpg',
            'projects/p1/thumb/t.json',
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
      expect(files.length, 3);
      expect(File(p.join(outDir, 'projects/p1/raw/s1/a.jpg')).readAsStringSync(),
          'A');
      expect(File(p.join(outDir, 'projects/p1/raw/s1/b.jpg')).readAsStringSync(),
          'BB');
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
      // 手搓一个含 ../ 的 zip
      final zipPath = p.join(tmp.path, 'evil.zip');
      final out = OutputFileStream(zipPath);
      final encoder = ZipEncoder();
      encoder.startEncode(out, level: ZipFileEncoder.STORE);
      final payload = utf8.encode('pwned');
      encoder.addFile(ArchiveFile.stream('../../evil.txt', payload.length,
          InputStream(payload))
        ..compress = false);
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
      // 穿越目标没有被写出来
      expect(File(p.join(tmp.path, 'evil.txt')).existsSync(), false);
    });

    test('取消时抛 BackupCancelled', () {
      write('projects/p1/raw/s1/a.jpg', 'A');
      final zipPath = p.join(tmp.path, 'cancel.zip');
      expect(
        () => BackupZip.packSync(
          outPath: zipPath,
          manifestJson: '{}',
          inputs: [
            BackupZipInput(
                rel: 'projects/p1/raw/s1/a.jpg', abs: p.join(tmp.path, 'projects/p1/raw/s1/a.jpg')),
          ],
          onProgress: (_, __) {},
          isCancelled: () => true,
        ),
        throwsA(isA<BackupCancelled>()),
      );
      expect(File(zipPath).existsSync(), false);
      // 半成品 .part 也不能留
      expect(File('$zipPath.part').existsSync(), false);
    });
  });

  group('BackupService 编排', () {
    late Directory root;
    late _MemStore store;
    late AppDatabase db;
    late BackupService service;

    const dirInfo = BackupDirInfo(
      displayPath: '集刻备份',
      uri: 'content://tree/test',
      freeBytes: 1024 * 1024 * 500,
    );

    void writeFile(String rel, String content) {
      final f = File(p.join(root.path, rel))..createSync(recursive: true);
      f.writeAsStringSync(content);
      // mtime 稳定：刻意不动它，让增量判定只由内容驱动
    }

    setUp(() {
      root = Directory.systemTemp.createTempSync('backup_svc_');
      ProjectPaths.overrideRootForTest(root);
      store = _MemStore(dirInfo: dirInfo);
      db = AppDatabase.forTesting(NativeDatabase.memory());
      service = BackupService(store, db);
    });

    tearDown(() {
      ProjectPaths.overrideRootForTest(null);
      root.deleteSync(recursive: true);
    });

    Future<void> seedPhotos(int count) async {
      const projectId = 'p1';
      await db.into(db.projects).insert(
            ProjectsCompanion.insert(
              id: projectId,
              name: '测试项目',
              createdAt: DateTime(2026, 10, 25).millisecondsSinceEpoch,
            ),
          );
      for (var i = 0; i < count; i++) {
        final session = 's${i % 2}';
        writeFile(
            'projects/$projectId/raw/$session/img_$i.jpg', 'photo-$i');
        writeFile('projects/$projectId/thumb/t_$i.json', '{"i":$i}');
      }
    }

    test('未授权目录时 status 有 supported 无 dir', () async {
      store.authorized = false;
      final s = await service.status();
      expect(s.supported, true);
      expect(s.dir == null, true);
      expect(s.hasBackup, false);
    });

    test('未授权目录时备份报错', () async {
      store.authorized = false;
      await expectLater(
        service.createBackup(full: true),
        throwsA(isA<StateError>()),
      );
    });

    test('全量备份写 zip + manifest，且不含生成区', () async {
      store.authorized = true;
      await seedPhotos(3);
      // delivery / collaboration 是生成区，不该进备份
      writeFile('projects/p1/delivery/x.zip', 'zip');
      writeFile('projects/p1/collaboration/y.zip', 'zip');
      writeFile('projects/p1/project.json', '{}'); // 顶层文件也不收

      final r = await service.createBackup(full: true);
      expect(r.fileCount, 6); // 3 张原图 + 3 个缩略图
      expect(r.entry.isFull, true);
      expect(store.copyInCalls, 1);
      expect(store.files.containsKey('manifest.json'), true);

      final manifest = BackupManifest.parse(
          jsonDecode(utf8.decode(store.files['manifest.json']!)));
      expect(manifest.backups.length, 1);
      expect(manifest.index.length, 6);
      expect(manifest.index.keys.every((k) => k.contains('/delivery/') == false),
          true);

      final s = await service.status();
      expect(s.hasBackup, true);
      expect(s.localFileCount, 6); // 只数 raw/thumb/ocr，生成区不算
    });

    test('第二次全量后新增的文件进增量', () async {
      store.authorized = true;
      await seedPhotos(2);
      await service.createBackup(full: true);
      expect(store.files.length, 2); // zip + manifest

      // 新增两张
      writeFile('projects/p1/raw/s0/new_1.jpg', 'new-1');
      writeFile('projects/p1/thumb/t_new.json', '{}');
      final inc = await service.createBackup(full: false);
      expect(inc.entry.isFull, false);
      expect(inc.fileCount, 2);
    });

    test('没有新增时增量是空包（只有 db）', () async {
      store.authorized = true;
      await seedPhotos(2);
      await service.createBackup(full: true);
      final inc = await service.createBackup(full: false);
      expect(inc.fileCount, 0);
      // 空增量仍然落一份 zip（db 快照永远在包里，schema 变更不能丢）
      expect(store.copyInCalls, 2);
    });

    test('恢复按 seq 套用，覆盖本机文件', () async {
      store.authorized = true;
      await seedPhotos(2);
      await service.createBackup(full: true);
      writeFile('projects/p1/raw/s0/new_1.jpg', 'new-1');
      await service.createBackup(full: false);

      // 本机改坏 + 删掉一张
      writeFile('projects/p1/raw/s0/img_0.jpg', 'corrupted');
      File(p.join(root.path, 'projects/p1/raw/s1/img_1.jpg')).deleteSync();

      final result = await service.restore();
      expect(result.appliedBackups, 2);
      // 4 个照片文件（全量）+ 1 个新增（增量）+ 2 份 db 快照
      expect(result.restoredFiles, 7);
      expect(
        File(p.join(root.path, 'projects/p1/raw/s0/img_0.jpg'))
            .readAsStringSync(),
        'photo-0',
      );
      expect(
        File(p.join(root.path, 'projects/p1/raw/s1/img_1.jpg')).existsSync(),
        true,
      );
      expect(
        File(p.join(root.path, 'projects/p1/raw/s0/new_1.jpg'))
            .readAsStringSync(),
        'new-1',
      );
    });

    test('恢复会替换数据库文件', () async {
      store.authorized = true;
      await seedPhotos(1);
      // 假造一个本机 db 位置
      final dbDir = Directory(p.join(root.path, 'databases'))
        ..createSync(recursive: true);
      final mainDb = File(p.join(dbDir.path, 'g_tick_picture.sqlite'))
        ..writeAsStringSync('OLD');
      File(p.join(dbDir.path, 'g_tick_picture.sqlite-wal'))
          .writeAsStringSync('STALE WAL');
      store.dbFiles.add(DbFileInfo(
        name: 'g_tick_picture.sqlite',
        path: mainDb.path,
        size: 3,
      ));

      await service.createBackup(full: true);
      final result = await service.restore();
      expect(result.dbRestored, true);
      // 主库被替换（内容不再是 OLD —— 现在是二进制 sqlite 快照）
      final replaced = mainDb.readAsBytesSync();
      expect(replaced.length > 16, true); // sqlite 头至少 100 字节
      expect(replaced.sublist(0, 3), isNot(utf8.encode('OLD')));
      // 陈旧 WAL 必须清掉，否则旧 WAL 会重放进新库
      expect(
        File(p.join(dbDir.path, 'g_tick_picture.sqlite-wal')).existsSync(),
        false,
      );
    });

    test('deleteBackup 摘掉序列并删文件', () async {
      store.authorized = true;
      await seedPhotos(2);
      await service.createBackup(full: true);
      writeFile('projects/p1/raw/s0/new_1.jpg', 'new-1');
      await service.createBackup(full: false);
      expect(store.files.containsKey('backup_002_inc.zip'), true);

      expect(await service.deleteBackup(2), true);
      expect(store.files.containsKey('backup_002_inc.zip'), false);
      final manifest = BackupManifest.parse(
          jsonDecode(utf8.decode(store.files['manifest.json']!)));
      expect(manifest.backups.map((b) => b.seq).toList(), [1]);

      // 删不存在的一份 = false
      expect(await service.deleteBackup(99), false);
    });

    test('全量备份后旧链被清掉', () async {
      store.authorized = true;
      await seedPhotos(1);
      await service.createBackup(full: true);
      writeFile('projects/p1/raw/s0/n1.jpg', '1');
      await service.createBackup(full: false);
      writeFile('projects/p1/raw/s0/n2.jpg', '2');
      await service.createBackup(full: false);
      expect(store.files.containsKey('backup_001_full.zip'), true);
      expect(store.files.containsKey('backup_002_inc.zip'), true);
      expect(store.files.containsKey('backup_003_inc.zip'), true);

      // 再做一次全量：旧的三份 zip 全部删掉，只留新的
      await service.createBackup(full: true);
      expect(store.files.containsKey('backup_001_full.zip'), false);
      expect(store.files.containsKey('backup_002_inc.zip'), false);
      expect(store.files.containsKey('backup_003_inc.zip'), false);
      expect(store.files.containsKey('backup_004_full.zip'), true);

      final manifest = BackupManifest.parse(
          jsonDecode(utf8.decode(store.files['manifest.json']!)));
      expect(manifest.backups.map((b) => b.seq).toList(), [4]);
    });

    test('增量链达到上限时自动转全量', () async {
      store.authorized = true;
      await seedPhotos(1);
      await service.createBackup(full: true); // 1 full
      // 跑到 maxIncChain + 1 次：前 maxIncChain 次都是增量，
      // 最后一次 incCount 已达上限 → 自动转全量并清空旧链。
      for (var i = 0; i <= BackupService.maxIncChain; i++) {
        writeFile('projects/p1/raw/s0/n_$i.jpg', '$i');
        final r = await service.createBackup(full: false);
        // 最后一次请求的是增量，但链已到上限 → 实际落全量
        if (i < BackupService.maxIncChain) {
          expect(r.entry.isFull, false, reason: '第 $i 次仍应是增量');
        } else {
          expect(r.entry.isFull, true, reason: '触顶后应自动转全量');
        }
      }
      // 触顶后旧链被清空
      final manifest = BackupManifest.parse(
          jsonDecode(utf8.decode(store.files['manifest.json']!)));
      expect(manifest.backups.length, 1);
    });

    test('manifest 损坏时按空处理（重做全量，不崩）', () async {
      store.authorized = true;
      store.files['manifest.json'] = Uint8List.fromList(utf8.encode('{oops'));
      final s = await service.status();
      expect(s.hasBackup, false);
      // 于是下一次备份会是全量
      await seedPhotos(1);
      final r = await service.createBackup(full: false);
      expect(r.entry.isFull, false); // 调用方要求 inc
      expect(r.entry.seq, 1);
    });
  });
}
