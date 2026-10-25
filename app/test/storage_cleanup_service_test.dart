import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:g_tick_picture/data/db/database.dart';
import 'package:g_tick_picture/data/fs/project_paths.dart';
import 'package:g_tick_picture/data/repo/delivery_repository.dart';
import 'package:g_tick_picture/data/repo/project_repository.dart';
import 'package:g_tick_picture/domain/storage/storage_cleanup_service.dart';
import 'package:path/path.dart' as p;

void main() {
  late AppDatabase db;
  late ProjectRepository projects;
  late DeliveryRepository deliveries;
  late StorageCleanupService storage;
  late Directory tmpRoot;
  late String projectId;

  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    projects = ProjectRepository(db);
    deliveries = DeliveryRepository(db);
    storage = StorageCleanupService(deliveries);
    tmpRoot = await Directory.systemTemp.createTemp('gt_storage_cleanup_');
    ProjectPaths.overrideRootForTest(tmpRoot);
    projectId = await projects.create(name: '空间测试');
    await ProjectPaths.ensureProject(projectId);
  });

  tearDown(() async {
    ProjectPaths.overrideRootForTest(null);
    await db.close();
    if (tmpRoot.existsSync()) await tmpRoot.delete(recursive: true);
  });

  Future<String> createPackage({
    required String stamp,
    required int folderBytes,
    required int zipBytes,
    required int createdAt,
  }) async {
    final root = await ProjectPaths.deliveryDir(projectId);
    final base = p.join(root.path, '集刻交付_空间测试_$stamp');
    final folder = Directory(base);
    await folder.create(recursive: true);
    await File(p.join(folder.path, 'manifest.json'))
        .writeAsBytes(List<int>.filled(folderBytes, 1));
    final zip = File('$base.zip');
    await zip.writeAsBytes(List<int>.filled(zipBytes, 2));
    await db.into(db.deliveries).insert(
          DeliveriesCompanion.insert(
            id: 'delivery-$stamp',
            projectId: projectId,
            createdAt: createdAt,
            optionsJson: '{}',
            zipPath: Value(zip.path),
            bytes: Value(zipBytes),
            itemCount: const Value(1),
            photoCount: const Value(1),
          ),
        );
    return zip.path;
  }

  test('统计分类正确，原始照片不会被列入清理候选', () async {
    final rawDir = await ProjectPaths.rawDir(projectId, 'session');
    final thumbDir = await ProjectPaths.thumbDir(projectId);
    final ocrDir = await ProjectPaths.ocrDir(projectId);
    await File(p.join(rawDir.path, 'original.jpg'))
        .writeAsBytes(List<int>.filled(700, 1));
    await File(p.join(thumbDir.path, 'thumb.jpg'))
        .writeAsBytes(List<int>.filled(30, 2));
    await File(p.join(ocrDir.path, 'ocr.json'))
        .writeAsBytes(List<int>.filled(20, 3));

    await createPackage(
      stamp: 'older',
      folderBytes: 300,
      zipBytes: 150,
      createdAt: 1000,
    );
    await createPackage(
      stamp: 'newer',
      folderBytes: 200,
      zipBytes: 100,
      createdAt: 2000,
    );

    final snapshot = await storage.scan(projectId);
    expect(snapshot.breakdown.originalBytes, 700);
    expect(snapshot.breakdown.thumbnailBytes, 30);
    expect(snapshot.breakdown.ocrBytes, 20);
    expect(snapshot.deliveries.length, 2);
    expect(snapshot.deliveries.first.retained, isTrue);
    expect(snapshot.deliveries.first.folderName, contains('newer'));
    // 旧包整份 + 最新包解压目录。最新 ZIP 必须保留。
    expect(snapshot.removableDeliveryBytes, 300 + 150 + 200);
    expect(snapshot.reclaimableBytes, greaterThanOrEqualTo(650));
  });

  test('推荐清理保留最新 ZIP、删除旧包/旧目录/旧协作与过期临时文件', () async {
    final rawDir = await ProjectPaths.rawDir(projectId, 'session');
    final original = File(p.join(rawDir.path, 'original.jpg'));
    final part = File(p.join(rawDir.path, 'original.jpg.part'));
    await original.writeAsBytes(List<int>.filled(700, 1));
    await part.writeAsBytes(List<int>.filled(60, 1));
    final oldTime = DateTime.now().subtract(const Duration(days: 2));
    part.setLastModifiedSync(oldTime);

    final thumbDir = await ProjectPaths.thumbDir(projectId);
    final thumb = File(p.join(thumbDir.path, 'thumb.jpg'));
    await thumb.writeAsBytes(List<int>.filled(30, 2));
    final ocrDir = await ProjectPaths.ocrDir(projectId);
    final ocr = File(p.join(ocrDir.path, 'ocr.json'));
    await ocr.writeAsBytes(List<int>.filled(20, 3));

    final oldZip = await createPackage(
      stamp: 'older',
      folderBytes: 300,
      zipBytes: 150,
      createdAt: 1000,
    );
    final newZip = await createPackage(
      stamp: 'newer',
      folderBytes: 200,
      zipBytes: 100,
      createdAt: 2000,
    );

    final collaboration = await ProjectPaths.collaborationDir(projectId);
    await File(p.join(collaboration.path, 'legacy.zip'))
        .writeAsBytes(List<int>.filled(80, 4));

    final filesRoot = await ProjectPaths.filesRoot();
    final tempDir = Directory(p.join(filesRoot.path, 'gt_temp'));
    await tempDir.create(recursive: true);
    final oldTemp = File(p.join(tempDir.path, 'gt_shot_old.jpg'));
    final recentTemp = File(p.join(tempDir.path, 'gt_shot_recent.jpg'));
    await oldTemp.writeAsBytes(List<int>.filled(40, 5));
    await recentTemp.writeAsBytes(List<int>.filled(50, 6));
    oldTemp.setLastModifiedSync(oldTime);

    final result = await storage.cleanupRecommended(projectId);
    expect(result.releasedBytes, greaterThan(0));
    expect(result.deliveryCount, 2);
    expect(result.tempCount, greaterThanOrEqualTo(2));

    expect(await File(oldZip).exists(), isFalse);
    expect(await File(newZip).exists(), isTrue, reason: '最新交付包 ZIP 必须仍可分享');
    expect(await Directory(oldZip.substring(0, oldZip.length - 4)).exists(),
        isFalse);
    expect(
      await Directory(newZip.substring(0, newZip.length - 4)).exists(),
      isFalse,
      reason: '最新包也只保留 ZIP，不保留可重新生成的解压目录',
    );

    expect(await original.exists(), isTrue, reason: '原始照片绝不能删除');
    expect(await thumb.exists(), isTrue);
    expect(await ocr.exists(), isTrue);
    expect(await part.exists(), isFalse);
    expect(await collaboration.exists(), isFalse);
    expect(await oldTemp.exists(), isFalse);
    expect(await recentTemp.exists(), isTrue, reason: '24 小时内的临时照片可能仍在使用');

    final rows = await db.select(db.deliveries).get();
    expect(rows.length, 2, reason: '清文件不删交付历史记录');
  });
}
