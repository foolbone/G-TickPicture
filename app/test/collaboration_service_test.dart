import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:g_tick_picture/data/db/database.dart';
import 'package:g_tick_picture/data/fs/project_paths.dart';
import 'package:g_tick_picture/data/repo/capture_repository.dart';
import 'package:g_tick_picture/data/repo/project_repository.dart';
import 'package:g_tick_picture/domain/collaboration/collaboration_service.dart';
import 'package:g_tick_picture/domain/export/export_service.dart';
import 'package:g_tick_picture/domain/export/export_service_impl.dart';
import 'package:g_tick_picture/domain/model/enums.dart';
import 'package:path/path.dart' as p;

void main() {
  late AppDatabase db;
  late CollaborationService service;
  late ProjectRepository projects;
  late CaptureRepository capture;
  late Directory temp;

  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    service = CollaborationService(db);
    projects = ProjectRepository(db);
    capture = CaptureRepository(db);
    temp = await Directory.systemTemp.createTemp('gt_collab_test_');
    ProjectPaths.overrideRootForTest(temp);
  });

  tearDown(() async {
    ProjectPaths.overrideRootForTest(null);
    await db.close();
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  Future<String> addPhoto(
    String projectId,
    String sessionId,
    String groupId,
    int seq,
    List<int> bytes,
  ) async {
    final path = p.join(temp.path, 'source_${projectId}_$seq.jpg');
    await File(path).writeAsBytes(bytes, flush: true);
    final hash = await contentFingerprint(path);
    await db.into(db.photos).insert(
          PhotosCompanion.insert(
            id: 'photo-$projectId-$seq',
            projectId: projectId,
            sessionId: sessionId,
            groupId: Value(groupId),
            filePath: path,
            seq: seq,
            takenAt: DateTime(2026, 10, 23, 10, seq).millisecondsSinceEpoch,
            bytes: Value(bytes.length),
            contentHash: Value(hash),
            createdAt: DateTime.now().millisecondsSinceEpoch,
          ),
        );
    return 'photo-$projectId-$seq';
  }

  Future<(String, String)> seedSource() async {
    final projectId = await projects.create(
      name: '协同测试',
      client: '客户甲',
    );
    final sessionId = await capture.startSession(projectId);
    await db.into(db.photoGroups).insert(
          PhotoGroupsCompanion.insert(
            id: 'group-source',
            projectId: projectId,
            sessionId: sessionId,
            seq: 1,
            photoCount: const Value(2),
            origin: const Value('camera'),
            category: const Value('precheck'),
            carton: const Value('BOX-01'),
            createdAt: DateTime.now().millisecondsSinceEpoch,
          ),
        );
    await addPhoto(projectId, sessionId, 'group-source', 1, [1, 2, 3, 4]);
    await addPhoto(projectId, sessionId, 'group-source', 2, [5, 6, 7, 8]);
    await capture.endSession(sessionId);
    return (projectId, sessionId);
  }

  test('标准交付包可直接导入，并保留组、箱号、部类与拍摄时间', () async {
    final (sourceId, _) = await seedSource();
    final targetId = await projects.create(name: '主项目');

    final exported = await ExportServiceImpl(
      db,
      retainStagingDirectory: true,
      enforceDeliveryRetention: false,
    ).build(
      projectId: sourceId,
      options: const ExportOptions(),
    );
    final volumePaths = [for (final v in exported.volumes) v.path];
    expect(volumePaths, hasLength(1));
    expect(await File(volumePaths.single).exists(), isTrue);
    expect(exported.photoCount, 2);

    final preview = await service.previewPackages(
      zipPaths: volumePaths,
      targetProjectId: targetId,
    );
    expect(preview.single.newPhotoCount, 2);
    expect(preview.single.manifest.operator, '交付包');

    final imported = await service.importPackages(
      zipPaths: volumePaths,
      targetProjectId: targetId,
    );
    expect(imported.newPhotoCount, 2);
    expect(imported.groupCount, 1);

    final groups = await (db.select(db.photoGroups)
          ..where((g) => g.projectId.equals(targetId)))
        .get();
    expect(groups, hasLength(1));
    expect(groups.single.carton, 'BOX-01');
    expect(groups.single.category, PhotoCategory.precheck.code);
    expect(groups.single.origin, GroupOrigin.collaboration.code);

    final photos = await (db.select(db.photos)
          ..where((photo) => photo.projectId.equals(targetId))
          ..orderBy([(photo) => OrderingTerm.asc(photo.takenAt)]))
        .get();
    expect(photos, hasLength(2));
    expect(photos.every((photo) => photo.groupId == groups.single.id), isTrue);
    expect(
      photos.map((photo) => photo.takenAt).toList(),
      [
        DateTime(2026, 10, 23, 10, 1).millisecondsSinceEpoch,
        DateTime(2026, 10, 23, 10, 2).millisecondsSinceEpoch,
      ],
    );
  });

  test('同一卷重复导入不新增；同内容照片从另一包导入也会跳过', () async {
    final (sourceId, _) = await seedSource();
    final targetId = await projects.create(name: '主项目');
    final exported = await service.exportProject(
      projectId: sourceId,
      operator: '李四',
    );

    await service.importPackages(
      zipPaths: exported.volumes,
      targetProjectId: targetId,
    );
    final again = await service.importPackages(
      zipPaths: exported.volumes,
      targetProjectId: targetId,
    );
    expect(again.newPhotoCount, 0);
    expect(again.alreadyImportedParts, 1);

    // 再导出一份新协作包（新 bundleId / partId），内容仍与目标项目里的
    // 两张照片相同：应全部按内容指纹去重。
    final second = await service.exportProject(
      projectId: sourceId,
      operator: '李四',
    );
    final duplicate = await service.importPackages(
      zipPaths: second.volumes,
      targetProjectId: targetId,
    );
    expect(duplicate.newPhotoCount, 0);
    expect(duplicate.duplicateCount, 2);

    final count = await db.customSelect(
      'SELECT COUNT(*) AS c FROM photos WHERE project_id = ?',
      variables: [Variable.withString(targetId)],
    ).getSingle();
    expect(count.read<int>('c'), 2);
  });

  test('分卷后同一来源组可在目标项目中合并', () async {
    final (sourceId, _) = await seedSource();
    final targetId = await projects.create(name: '主项目');
    final exported = await service.exportProject(
      projectId: sourceId,
      operator: '王五',
      volumeLimitBytes: 100,
    );
    expect(exported.volumes.length, greaterThan(1));

    final imported = await service.importPackages(
      zipPaths: exported.volumes,
      targetProjectId: targetId,
    );
    expect(imported.newPhotoCount, 2);
    expect(imported.groupCount, 1);
    final groups = await (db.select(db.photoGroups)
          ..where((g) => g.projectId.equals(targetId)))
        .get();
    expect(groups, hasLength(1));
    expect(groups.single.photoCount, 2);
  });

  test('标准交付包多卷也可直接导入并合并回同一组', () async {
    final sourceId = await projects.create(name: '分卷交付协作');
    final targetId = await projects.create(name: '主项目');
    final sessionId = await capture.startSession(sourceId);
    await db.into(db.photoGroups).insert(
          PhotoGroupsCompanion.insert(
            id: 'group-vol',
            projectId: sourceId,
            sessionId: sessionId,
            seq: 1,
            origin: const Value('camera'),
            category: const Value('precheck'),
            carton: const Value('BOX-VOL'),
            createdAt: DateTime.now().millisecondsSinceEpoch,
          ),
        );
    await addPhoto(
      sourceId,
      sessionId,
      'group-vol',
      1,
      List<int>.filled(140 * 1024, 21),
    );
    await addPhoto(
      sourceId,
      sessionId,
      'group-vol',
      2,
      List<int>.filled(140 * 1024, 22),
    );
    await capture.endSession(sessionId);

    final delivery = await ExportServiceImpl(
      db,
      retainStagingDirectory: true,
      enforceDeliveryRetention: false,
    ).build(
      projectId: sourceId,
      options: const ExportOptions(volumeLimitBytes: 180 * 1024),
    );
    expect(delivery.volumes.length, greaterThan(1));

    final imported = await service.importPackages(
      zipPaths: [for (final v in delivery.volumes) v.path],
      targetProjectId: targetId,
    );
    expect(imported.newPhotoCount, 2);
    final groups = await (db.select(db.photoGroups)
          ..where((g) => g.projectId.equals(targetId)))
        .get();
    expect(groups, hasLength(1));
    expect(groups.single.carton, 'BOX-VOL');
    expect(groups.single.photoCount, 2);
  });

  test('交付包无内容指纹或经过压缩时仍可正常导入', () async {
    final (sourceId, _) = await seedSource();
    final targetId = await projects.create(name: '主项目');
    await db.customUpdate(
      'UPDATE photos SET content_hash = NULL WHERE project_id = ?',
      variables: [Variable.withString(sourceId)],
    );

    final delivery = await ExportServiceImpl(
      db,
      retainStagingDirectory: true,
      enforceDeliveryRetention: false,
    ).build(
      projectId: sourceId,
      options: const ExportOptions(compressPhotos: true),
    );
    final preview = await service.previewPackages(
      zipPaths: [for (final v in delivery.volumes) v.path],
      targetProjectId: targetId,
    );
    expect(preview.single.newPhotoCount, 2);

    final imported = await service.importPackages(
      zipPaths: [for (final v in delivery.volumes) v.path],
      targetProjectId: targetId,
    );
    expect(imported.newPhotoCount, 2);
    final targetPhotos = await (db.select(db.photos)
          ..where((p) => p.projectId.equals(targetId)))
        .get();
    expect(targetPhotos, hasLength(2));
    expect(targetPhotos.every((p) => (p.contentHash ?? '').isNotEmpty), isTrue);
  });

  test('同一成员后续再次导出，组的新增照片会合并到已有本地组', () async {
    final (sourceId, sourceSessionId) = await seedSource();
    final targetId = await projects.create(name: '主项目');
    final first = await service.exportProject(
      projectId: sourceId,
      operator: '赵六',
    );
    await service.importPackages(
      zipPaths: first.volumes,
      targetProjectId: targetId,
    );

    await addPhoto(
      sourceId,
      sourceSessionId,
      'group-source',
      3,
      [9, 10, 11, 12],
    );
    final second = await service.exportProject(
      projectId: sourceId,
      operator: '赵六',
    );
    final imported = await service.importPackages(
      zipPaths: second.volumes,
      targetProjectId: targetId,
    );
    expect(imported.newPhotoCount, 1);

    final groups = await (db.select(db.photoGroups)
          ..where((g) => g.projectId.equals(targetId)))
        .get();
    expect(groups, hasLength(1), reason: '增量协作不应产生重复来源组');
    expect(groups.single.photoCount, 3);
  });
}
