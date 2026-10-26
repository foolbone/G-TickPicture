import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:g_tick_picture/data/db/database.dart';
import 'package:g_tick_picture/data/fs/project_paths.dart';
import 'package:g_tick_picture/data/repo/delivery_repository.dart';
import 'package:g_tick_picture/data/repo/project_repository.dart';
import 'package:g_tick_picture/domain/storage/storage_cleanup_service.dart';
import 'package:g_tick_picture/domain/storage/storage_usage.dart';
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
    String? id,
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
            id: id ?? 'delivery-$stamp',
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

  // ── 同分钟重打（2026-10-25 老板实测回归）──────────────────────
  //
  // 真机现象：16:22 打包成功，16:24 点发送却报
  // "The source file doesn't exist."。
  // 根因：zip 名精确到分钟（_stamp = yyyyMMdd_HHmm），同一分钟内重打
  // 一次会得到**同名 zip**（覆盖写），两条交付记录指向同一个文件；
  // 旧记录被判「非保留」后按老逻辑删它的 zip —— 删掉的正是新包刚写好
  // 的那一个。本用例钉住：任何更新包正在用的 zip，旧包清理无权删。

  test('同分钟重打：旧记录的清理不能删掉新包共用的 zip', () async {
    // 两次打包落在同一分钟 → 同一个 zip 路径（与真机一致）
    final zip = await createPackage(
      stamp: 'same_minute',
      folderBytes: 100,
      zipBytes: 500,
      createdAt: 1000,
      id: 'delivery-same-1',
    );
    final second = await createPackage(
      stamp: 'same_minute',
      folderBytes: 100,
      zipBytes: 500,
      createdAt: 2000,
      id: 'delivery-same-2',
    );
    expect(zip, second, reason: '同一分钟内的两次打包共享同一个 zip 文件');

    final result = await storage.cleanupRecommended(projectId);

    expect(await File(zip).exists(), isTrue,
        reason: '新包刚打好的 zip 必须还在，否则点发送就报文件不存在');
    // 共用的解压目录仍按语义清理（可重新生成），释放量不为 0
    expect(result.releasedBytes, greaterThan(0));
  });

  test('同分钟三连打：只有最新的 zip 活着，中间的互不牵连', () async {
    final first = await createPackage(
      stamp: 'triple',
      folderBytes: 50,
      zipBytes: 100,
      createdAt: 1000,
      id: 'delivery-triple-1',
    );
    final second = await createPackage(
      stamp: 'triple',
      folderBytes: 50,
      zipBytes: 100,
      createdAt: 2000,
      id: 'delivery-triple-2',
    );
    final third = await createPackage(
      stamp: 'triple',
      folderBytes: 50,
      zipBytes: 100,
      createdAt: 3000,
      id: 'delivery-triple-3',
    );

    await storage.cleanupRecommended(projectId);

    expect(await File(first).exists(), isTrue);
    expect(first, second);
    expect(second, third);
  });

  // ── 全局（跨项目）视图（2026-10-26 老板：存储空间属于全局功能）──

  test('scanAll 汇总所有项目的占用与可释放量', () async {
    final other = await projects.create(name: '另一个项目');
    await ProjectPaths.ensureProject(other);

    final zipA = await createPackage(
      stamp: 'all_a',
      folderBytes: 100,
      zipBytes: 200,
      createdAt: 1000,
      id: 'delivery-all-a',
    );
    final zipB = await createPackage(
      stamp: 'all_b',
      folderBytes: 100,
      zipBytes: 300,
      createdAt: 2000,
      id: 'delivery-all-b',
    );

    final overview = await storage.scanAll([
      ProjectStorageRef(id: projectId, name: '空间测试'),
      ProjectStorageRef(id: other, name: '另一个项目'),
    ]);

    expect(overview.projectCount, 2);
    expect(overview.totalBytes, greaterThan(0));
    // freeBytes 在桌面测试环境拿不到（平台没返回）→ null 是合法的
    expect(overview.freeBytes, anyOf(isNull, greaterThan(0)));
    // 两个项目都出现在汇总里
    expect(overview.projects.map((p) => p.projectName), containsAll(['空间测试', '另一个项目']));
    // 占大的排在前面
    expect(overview.projects.first.bytes,
        greaterThanOrEqualTo(overview.projects.last.bytes));
    expect(overview.reclaimableBytes, greaterThan(0));
    expect(zipA, isNot(zipB));
  });

  test('cleanupAll 清掉所有项目的旧交付包，原始照片不动', () async {
    final other = await projects.create(name: '另一个项目');
    await ProjectPaths.ensureProject(other);

    final rawDir = await ProjectPaths.rawDir(projectId, 's1');
    final original = File(p.join(rawDir.path, 'original.jpg'));
    await original.writeAsBytes(List<int>.filled(700, 1));

    await createPackage(
      stamp: 'old1',
      folderBytes: 100,
      zipBytes: 200,
      createdAt: 1000,
      id: 'delivery-old-1',
    );
    await createPackage(
      stamp: 'new1',
      folderBytes: 100,
      zipBytes: 200,
      createdAt: 2000,
      id: 'delivery-new-1',
    );

    final result = await storage.cleanupAll([
      ProjectStorageRef(id: projectId, name: '空间测试'),
      ProjectStorageRef(id: other, name: '另一个项目'),
    ]);

    expect(result.releasedBytes, greaterThan(0));
    expect(await original.exists(), isTrue, reason: '原始照片绝不能删除');
  });
}
