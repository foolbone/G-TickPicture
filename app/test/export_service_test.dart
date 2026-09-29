// hide isNull / isNotNull：drift 的列扩展与 matcher 的断言重名 —— 测试里要的是断言
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:g_tick_picture/core/naming.dart';
import 'package:g_tick_picture/data/db/database.dart';
import 'package:g_tick_picture/data/fs/project_paths.dart';
import 'package:g_tick_picture/data/repo/capture_repository.dart';
import 'package:g_tick_picture/data/repo/project_repository.dart';
import 'package:g_tick_picture/domain/assign/assign_service.dart';
import 'package:g_tick_picture/domain/export/delivery_plan_builder.dart';
import 'package:g_tick_picture/domain/export/export_service.dart';
import 'package:g_tick_picture/domain/export/export_service_impl.dart';
import 'package:g_tick_picture/domain/export/pdf_contact_sheet.dart';
import 'package:g_tick_picture/domain/model/enums.dart';
import 'package:path/path.dart' as p;

/// 交付模块契约测试 —— M5。
///
/// 断言的是**交付包的形状**，不是实现细节。三件事必须有断言：
///   1. **平铺命名自带身份**：`{3位货品序号}_{编码}_{2位张序}.jpg`
///      —— 老板 09-23 拍板的"全平铺 + 对照表"结构下，
///      文件名一旦退化成 `001.jpg`，报告员就失去了唯一线索。
///   2. **归属完整性异常留痕**（老板 09-26 拍板：交付不设限制条件）：
///      orphan > 0 不再拒绝打包，manifest 记录异常数。
///   3. **覆盖率不是闸门**：缺口照样能交付，只汇总进 `_清单缺口.txt`。
void main() {
  late AppDatabase db;
  late CaptureRepository capture;
  late AssignService assign;
  late ProjectRepository projects;
  late DeliveryPlanBuilder builder;
  late String projectId;
  late Directory tmpRoot;

  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    capture = CaptureRepository(db);
    assign = AssignService(db, deviceName: '测试机');
    projects = ProjectRepository(db);
    builder = DeliveryPlanBuilder(db);
    projectId = await projects.create(name: '交付测试');

    // ProjectPaths 走磁盘 —— 测试里指到临时目录
    tmpRoot = await Directory.systemTemp.createTemp('gt_delivery_test_');
    ProjectPaths.overrideRootForTest(tmpRoot);
  });

  tearDown(() async {
    ProjectPaths.overrideRootForTest(null);
    await db.close();
    if (await tmpRoot.exists()) {
      await tmpRoot.delete(recursive: true);
    }
  });

  // ── 夹具 ────────────────────────────────────────────────

  DateTime t(int sec) => DateTime(2026, 9, 23, 10, 0, sec);

  /// 导入货品清单。返回 itemId 列表（顺序与传入一致）。
  ///
  /// 直接插库而不是走 ChecklistImporter —— 这里测的是交付，
  /// 不该把导入逻辑的错误混进来。
  ///
  /// ⚠️ `seq` 从 **1** 起（不是 0）—— 它是"清单行序"，
  ///    也是平铺命名里 3 位序号的来源。用 0 会得到 `000_` 前缀，
  ///    看起来"能用"但语义是错的（见 ItemRepository.nextSeq 的初值）。
  Future<List<String>> importItems(List<(String code, String name)> defs) async {
    final ids = <String>[];
    for (var i = 0; i < defs.length; i++) {
      final id = 'item-$i';
      await db.into(db.items).insert(
            ItemsCompanion.insert(
              id: id,
              projectId: projectId,
              seq: i + 1,
              code: defs[i].$1,
              codeSafe: safeFileName(defs[i].$1),
              name: Value(defs[i].$2),
            ),
          );
      ids.add(id);
    }
    return ids;
  }

  /// 拍 [n] 张照片（真的落文件，打包会 copy），返回 photoId 列表。
  Future<List<String>> shoot(int n, {String filePrefix = 'p'}) async {
    final s = await capture.startSession(projectId);
    final photos = [
      for (var i = 0; i < n; i++)
        NewPhoto(
          sessionId: s,
          filePath: p.join(tmpRoot.path, '$filePrefix${i + 1}.jpg'),
          seq: i + 1,
          takenAt: t(i * 10),
          bytes: 1024,
        ),
    ];
    final ids = await capture.insertPhotos(projectId, photos);
    await capture.endSession(s);
    for (final ph in photos) {
      await File(ph.filePath).writeAsBytes(List<int>.filled(64, 0xFF));
    }
    return ids;
  }

  /// 确认归属（走 AssignService —— 唯一合法写入口）。
  Future<void> confirmPhoto(String photoId, String itemId) =>
      assign.confirmPhoto(
        photoId,
        itemId: itemId,
        source: AssignSource.manual,
      );

  /// 带箱号的货品夹具（containerSummary 直插库）。
  ///
  /// 与 importItems 分开的原因：seq 必须由测试显式给出并保持唯一，
  /// 它同时决定平铺名里的 3 位序号。
  Future<String> importItemCarton(
    String code,
    String name,
    String? carton, {
    required int seq,
  }) async {
    final id = 'item-c$seq';
    await db.into(db.items).insert(
          ItemsCompanion.insert(
            id: id,
            projectId: projectId,
            seq: seq,
            code: code,
            codeSafe: safeFileName(code),
            name: Value(name),
            containerSummary: Value(carton),
          ),
        );
    return id;
  }

  /// 直接改库制造"无据可查的归属"（绕过 AssignService 的损坏态）。
  Future<void> corruptItemId(String photoId, String ghostItemId) =>
      (db.update(db.photos)..where((x) => x.id.equals(photoId)))
          .write(PhotosCompanion(itemId: Value(ghostItemId)));

  // ── M6 夹具（老板 2026-09-27 拍板）─────────────────────────

  /// 模拟「整理时给这组照片指定箱号」—— 造一个组并把 carton 挂上去。
  ///
  /// ⚠️ 分箱只认**组上的 carton**（人输入的），不认清单的
  /// containerSummary —— 这是 09-27 的语义反转，测试必须走这条路径，
  /// 否则测的还是旧语义。
  Future<void> setCarton(List<String> photoIds, String? carton) async {
    final s = await capture.startSession(projectId);
    final gid = 'grp-${photoIds.join('_')}';
    await db.into(db.photoGroups).insert(
          PhotoGroupsCompanion.insert(
            id: gid,
            projectId: projectId,
            sessionId: s,
            seq: 1,
            createdAt: t(0).millisecondsSinceEpoch,
            carton: Value(carton),
          ),
        );
    await capture.endSession(s);
    await (db.update(db.photos)..where((x) => x.id.isIn(photoIds)))
        .write(PhotosCompanion(groupId: Value(gid)));
  }

  /// 模拟「整理时把这张/这些照片标为监装」。
  Future<void> markSupervision(List<String> photoIds) =>
      (db.update(db.photos)..where((x) => x.id.isIn(photoIds))).write(
            PhotosCompanion(category: Value(PhotoCategory.supervision.code)),
          );

  /// 模拟「这张不用」。
  Future<void> markUnused(List<String> photoIds) =>
      (db.update(db.photos)..where((x) => x.id.isIn(photoIds)))
          .write(const PhotosCompanion(state: Value('unused')));

  // ═════════════════════════════════════════════════════════
  // 1. 平铺命名
  // ═════════════════════════════════════════════════════════

  group('平铺命名', () {
    test('flatDeliveryName 格式为 {3位货品序号}_{编码}_{2位张序}.jpg', () {
      expect(
        flatDeliveryName(itemSeq: 7, codeSafe: '103010013345AMX', index: 2),
        '007_103010013345AMX_02.jpg',
      );
      expect(
        flatDeliveryName(itemSeq: 1, codeSafe: 'BOX-M11', index: 1),
        '001_BOX-M11_01.jpg',
      );
      // 超过 999 件也不截断（补零只保证最小宽度）
      expect(
        flatDeliveryName(itemSeq: 1234, codeSafe: 'X', index: 10),
        '1234_X_10.jpg',
      );
    });

    test('相册导入的 unsafe 字符已被 safeFileName 清掉，平铺名合法', () {
      // 原始编码保留在 items.code（用于显示与匹配），
      // 文件名只用 codeSafe（§5.1 硬性要求：两者都要留）
      const raw = 'A/B:C*D?E"F<G>H|I';
      final safe = safeFileName(raw);
      expect(safe, 'A_B_C_D_E_F_G_H_I');
      final name = flatDeliveryName(itemSeq: 1, codeSafe: safe, index: 1);
      for (final ch in AppConstTestHelper.unsafeChars) {
        expect(name.contains(ch), isFalse, reason: '文件名不得含 $ch');
      }
    });
  });

  // ═════════════════════════════════════════════════════════
  // 2. 计划构建
  // ═════════════════════════════════════════════════════════

  group('DeliveryPlanBuilder', () {
    test('按货品归拢照片，平铺名与张序正确', () async {
      final itemIds = await importItems([
        ('BOX-M11', '底板'),
        ('BOX-M12', '侧板'),
      ]);

      final photoIds = await shoot(3, filePrefix: 'a');
      await confirmPhoto(photoIds[0], itemIds[0]);
      await confirmPhoto(photoIds[1], itemIds[0]);
      await confirmPhoto(photoIds[2], itemIds[1]);

      final plan = await builder.build(projectId);

      expect(plan.itemTotal, 2);
      expect(plan.photoCount, 3);
      expect(plan.itemDone, 2);
      expect(plan.gapCount, 0);

      // 09-27 起包内先分「预检 / 监装」，所以命名带 预检/ 前缀
      final first = plan.items.firstWhere((i) => i.code == 'BOX-M11');
      expect(first.photos.length, 2);
      expect(first.photos[0].fileName, '预检/001_BOX-M11_01.jpg');
      expect(first.photos[1].fileName, '预检/001_BOX-M11_02.jpg');

      final second = plan.items.firstWhere((i) => i.code == 'BOX-M12');
      expect(second.photos.single.fileName, '预检/002_BOX-M12_01.jpg');
    });

    test('没有照片的货品进缺口，且不会出现在照片列表里', () async {
      final itemIds = await importItems([
        ('A-1', '有照片'),
        ('A-2', '没照片'),
        ('A-3', '也没照片'),
      ]);
      final photoIds = await shoot(1, filePrefix: 'b');
      await confirmPhoto(photoIds[0], itemIds[0]);

      final plan = await builder.build(projectId);

      expect(plan.itemTotal, 3);
      expect(plan.itemDone, 1);
      expect(plan.gapCount, 2);
      expect(plan.gaps.map((g) => g.code).toList(), ['A-2', 'A-3']);
      expect(plan.photoCount, 1);
      // 覆盖率 = 1/3
      expect(plan.coverage, closeTo(1 / 3, 0.001));
    });

    test('覆盖率是业务指标，缺口不阻断交付', () async {
      final itemIds = await importItems([('A-1', '甲'), ('A-2', '乙')]);
      final photoIds = await shoot(1, filePrefix: 'c');
      // 只确认一张 → 覆盖率 50%，低于 80% 达标线
      await confirmPhoto(photoIds[0], itemIds[0]);

      final plan = await builder.build(projectId);
      expect(plan.coverage, lessThan(0.8));
      // ★ 关键断言：覆盖率不达标 ≠ 不能交付
      expect(plan.canDeliver, isTrue);
      expect(plan.orphanCount, 0);
    });

    test('没对上编码的预检照片照样进包，用原始文件名（老板 09-27）', () async {
      await importItems([('A-1', '甲')]);
      await shoot(2, filePrefix: 'd'); // 一张都不确认

      final plan = await builder.build(projectId);
      // ★ 关键断言：未对应 ≠ 不交付。它们进包、不算缺口、也不丢。
      expect(plan.photoCount, 2);
      expect(plan.unmatchedPhotos.length, 2);
      expect(plan.photos.length, 0);
      expect(plan.gaps.length, 1);
      // 保留原始文件名（含扩展名），报告员还能按时间/相册顺序对照
      expect(plan.unmatchedPhotos[0].originalName, 'd1.jpg');
      expect(plan.unmatchedPhotos[0].fileName, '预检/d1.jpg');
    });

    test('照片按拍摄时间升序排列，张序稳定可复现', () async {
      final itemIds = await importItems([('A-1', '甲')]);
      // 三张不同时间戳，插入顺序打乱
      final s = await capture.startSession(projectId);
      final paths = [
        p.join(tmpRoot.path, 'ord1.jpg'),
        p.join(tmpRoot.path, 'ord2.jpg'),
        p.join(tmpRoot.path, 'ord3.jpg'),
      ];
      final ids = await capture.insertPhotos(projectId, [
        NewPhoto(
          sessionId: s,
          filePath: paths[0],
          seq: 1,
          takenAt: t(30),
          bytes: 10,
        ),
        NewPhoto(
          sessionId: s,
          filePath: paths[1],
          seq: 2,
          takenAt: t(10),
          bytes: 10,
        ),
        NewPhoto(
          sessionId: s,
          filePath: paths[2],
          seq: 3,
          takenAt: t(20),
          bytes: 10,
        ),
      ]);
      await capture.endSession(s);
      for (final id in ids) {
        await confirmPhoto(id, itemIds[0]);
      }

      final plan = await builder.build(projectId);
      final photos = plan.items.single.photos;
      // 时间序：t(10), t(20), t(30)
      expect(photos[0].takenAt, t(10).millisecondsSinceEpoch);
      expect(photos[1].takenAt, t(20).millisecondsSinceEpoch);
      expect(photos[2].takenAt, t(30).millisecondsSinceEpoch);
      // 张序即时间序
      expect(photos.map((x) => x.indexInItem).toList(), [1, 2, 3]);
      expect(photos[0].fileName, '预检/001_A-1_01.jpg');
      expect(photos[2].fileName, '预检/001_A-1_03.jpg');
    });
  });

  // ═════════════════════════════════════════════════════════
  // 3. 归属完整性闸门
  // ═════════════════════════════════════════════════════════

  group('归属完整性（§6.3 自检 · 老板 09-26 拍板不拦截交付）', () {
    test('正常路径下 orphanCount 恒为 0', () async {
      final itemIds = await importItems([('A-1', '甲')]);
      final photoIds = await shoot(1, filePrefix: 'e');
      await confirmPhoto(photoIds[0], itemIds[0]);

      final plan = await builder.build(projectId);
      expect(plan.orphanCount, 0);
      expect(plan.canDeliver, isTrue);
    });

    test('照片有 itemId 但无 assignment 记录 → 判定为孤儿（提示，不拦截）', () async {
      final itemIds = await importItems([('A-1', '甲')]);
      final photoIds = await shoot(1, filePrefix: 'f');
      await confirmPhoto(photoIds[0], itemIds[0]);

      await corruptItemId(photoIds[0], 'ghost-item');

      final plan = await builder.build(projectId);
      expect(plan.orphanCount, greaterThan(0));
      expect(plan.canDeliver, isFalse);
    });

    test('有 itemId 但 state 不是 confirmed → 判定为异常（提示，不拦截）', () async {
      final itemIds = await importItems([('A-1', '甲')]);
      final photoIds = await shoot(1, filePrefix: 'g');
      await confirmPhoto(photoIds[0], itemIds[0]);

      await (db.update(db.photos)..where((x) => x.id.equals(photoIds[0])))
          .write(const PhotosCompanion(state: Value('unassigned')));

      final plan = await builder.build(projectId);
      expect(plan.canDeliver, isFalse);
    });

    test('orphan 存在时仍可打包（老板 09-26 拍板），manifest 记录异常数', () async {
      final itemIds = await importItems([('A-1', '甲')]);
      final photoIds = await shoot(1, filePrefix: 'h');
      await confirmPhoto(photoIds[0], itemIds[0]);
      await corruptItemId(photoIds[0], 'ghost');

      final svc = ExportServiceImpl(db);
      // ★ 关键断言：不再抛异常 —— 打包照常完成
      final result = await svc.build(
        projectId: projectId,
        options: const ExportOptions(),
      );
      expect(result, isA<DeliveryResult>());

      // manifest 里留痕：summary.orphanCount > 0 且 canDeliver=false
      final manifest = File(p.join(result.folderPath, 'manifest.json'));
      expect(manifest.existsSync(), isTrue);
      final json = jsonDecode(manifest.readAsStringSync()) as Map<String, dynamic>;
      final summary = json['summary'] as Map<String, dynamic>;
      expect((summary['orphanCount'] as num).toInt(), greaterThan(0));
      expect(summary['canDeliver'], false);
      // ghost 指向不存在的货品 → 不进正片，但**也不许凭空消失**：
      // 按"没对上编码"走原始文件名进包（丢了照片没人知道，比放错位置糟得多）
      expect(result.photoCount, 1);
      expect(
        File(p.join(result.folderPath, '预检', 'h1.jpg')).existsSync(),
        isTrue,
      );
    });
  });

  // ═════════════════════════════════════════════════════════
  // 4. 交付文本产物
  // ═════════════════════════════════════════════════════════

  group('缺口汇总与对照表', () {
    test('缺口报告：只出现「缺口」，绝不出现「现场未见」', () async {
      // 这是措辞纪律（原则 13）—— 替业务下判断会被报告员误读
      final itemIds = await importItems([('A-1', '甲'), ('A-2', '乙')]);
      final photoIds = await shoot(1, filePrefix: 'i');
      await confirmPhoto(photoIds[0], itemIds[0]);

      final plan = await builder.build(projectId);
      final report = plan.buildGapReport();

      expect(report, contains('缺口'));
      expect(report, isNot(contains('现场未见')));
      expect(report, contains('A-2'));
      expect(report, contains('报告员'));
    });

    test('缺口报告在零缺口时给出明确的正向结论', () async {
      final itemIds = await importItems([('A-1', '甲')]);
      final photoIds = await shoot(1, filePrefix: 'j');
      await confirmPhoto(photoIds[0], itemIds[0]);

      final report = (await builder.build(projectId)).buildGapReport();
      expect(report, contains('没有缺口'));
    });

    test('对照表 CSV 的行数与照片数一致，且首行是表头', () async {
      final itemIds = await importItems([('A-1', '甲'), ('A-2', '乙')]);
      final photoIds = await shoot(3, filePrefix: 'k');
      await confirmPhoto(photoIds[0], itemIds[0]);
      await confirmPhoto(photoIds[1], itemIds[0]);
      await confirmPhoto(photoIds[2], itemIds[1]);

      final csv = (await builder.build(projectId)).buildCrossReferenceCsv();
      final lines = csv.trim().split('\n');

      expect(lines.first, startsWith('文件名,箱号,货品序号,编码,品名'));

      // 3 张照片 + 1 表头 = 4 行（无缺口）
      final dataLines = lines.where((l) => !l.startsWith('#')).toList();
      expect(dataLines.length, 4);
      expect(dataLines[1], contains('001_A-1_01.jpg'));
      expect(dataLines[3], contains('002_A-2_01.jpg'));
    });

    test('对照表把缺口也列出来（报告员需要看到"少了什么"）', () async {
      final itemIds = await importItems([('A-1', '甲'), ('A-2', '乙')]);
      final photoIds = await shoot(1, filePrefix: 'l');
      await confirmPhoto(photoIds[0], itemIds[0]);

      final csv = (await builder.build(projectId)).buildCrossReferenceCsv();
      expect(csv, contains('# 以下为缺口'));
      expect(csv, contains('A-2'));
      expect(csv, contains('(无照片)'));
    });

    test('CSV 字段含逗号时被正确转义', () async {
      final itemIds = await importItems([('A-1', '甲,乙,丙')]);
      final photoIds = await shoot(1, filePrefix: 'm');
      await confirmPhoto(photoIds[0], itemIds[0]);

      final csv = (await builder.build(projectId)).buildCrossReferenceCsv();
      final dataLine = csv
          .split('\n')
          .firstWhere((l) => l.contains('001_A-1_01.jpg'));
      expect(dataLine, contains('"甲,乙,丙"'));
    });
  });

  // ═════════════════════════════════════════════════════════
  // 4.5 按箱号分文件夹（老板 09-26 拍板：打包时按箱号分文件夹）
  // ═════════════════════════════════════════════════════════

  group('预检 / 监装 分流 + 按箱号分文件夹（老板 09-27）', () {
    test('primaryCartonOf / cartonDirName 仍服务清单信息展示', () {
      expect(primaryCartonOf('箱A、箱B'), '箱A');
      expect(primaryCartonOf('箱A'), '箱A');
      expect(primaryCartonOf(' 箱A '), '箱A');
      expect(primaryCartonOf(null), isNull);
      expect(primaryCartonOf(''), isNull);
      expect(primaryCartonOf('   '), isNull);
      expect(primaryCartonOf('、、'), isNull);
      expect(cartonDirName('箱A、箱B'), '箱A');
      expect(cartonDirName(null), '_未分箱');
      expect(cartonDirName('A/B:C'), 'A_B_C');
    });

    test('userCartonDir：用户箱号本身就是一个箱号，不需要拆', () {
      expect(userCartonDir('箱A'), '箱A');
      expect(userCartonDir(' 箱A '), '箱A');
      expect(userCartonDir('A/B:C'), 'A_B_C');
      // 返回 null（而不是 _未分箱）让构建器决定"整体平铺"还是"归 _未分箱"
      expect(userCartonDir(null), isNull);
      expect(userCartonDir(''), isNull);
      expect(userCartonDir('   '), isNull);
    });

    test('监装照片进 监装/ 一个文件夹，用原始文件名', () async {
      await importItems([('A-1', '甲')]);
      final ids = await shoot(2, filePrefix: 's');
      await markSupervision(ids);

      final plan = await builder.build(projectId);
      expect(plan.supervisionPhotos.length, 2);
      expect(plan.photos.length, 0);
      expect(plan.unmatchedPhotos.length, 0);
      // ★ 与清单无关 → 一个文件夹、原始文件名，不按箱号再分
      expect(plan.supervisionPhotos[0].fileName, '监装/s1.jpg');
      expect(plan.supervisionPhotos[1].fileName, '监装/s2.jpg');
      expect(plan.precheckPhotoCount, 0);
      expect(plan.photoCount, 2);
    });

    test('预检按**用户指定**的箱号分文件夹', () async {
      final itemIds = await importItems([('A-1', '甲'), ('A-2', '乙')]);
      final ids = await shoot(2, filePrefix: 'u');
      await confirmPhoto(ids[0], itemIds[0]);
      await confirmPhoto(ids[1], itemIds[1]);
      await setCarton([ids[0]], '箱A');
      await setCarton([ids[1]], null);

      final plan = await builder.build(projectId);
      expect(plan.hasCartonData, isTrue);
      expect(plan.photos[0].fileName, '预检/箱A/001_A-1_01.jpg');
      expect(plan.photos[1].fileName, '预检/_未分箱/002_A-2_01.jpg');
    });

    test('清单写了箱号但用户没指定 → 不参与分箱（语义反转）', () async {
      final idA = await importItemCarton('A-1', '甲', '清单箱', seq: 1);
      final ids = await shoot(1, filePrefix: 'v');
      await confirmPhoto(ids[0], idA);

      final plan = await builder.build(projectId);
      // ★ 分箱只认人指定的：清单箱号再全也不生效
      expect(plan.hasCartonData, isFalse);
      expect(plan.photos[0].fileName, '预检/001_A-1_01.jpg');
      // 但清单信息不丢 —— 对照表里还能看到
      expect(plan.items[0].containerSummary, '清单箱');
    });

    test('没对上编码的预检照片跟着箱号走（原始文件名）', () async {
      final ids = await shoot(2, filePrefix: 'w');
      await setCarton([ids[0]], '箱A');

      final plan = await builder.build(projectId);
      expect(plan.unmatchedPhotos[0].fileName, '预检/箱A/w1.jpg');
      expect(plan.unmatchedPhotos[1].fileName, '预检/_未分箱/w2.jpg');
    });

    test('一个箱号都没指定 → 预检内部平铺（不造 _未分箱）', () async {
      final itemIds = await importItems([('A-1', '甲')]);
      final ids = await shoot(1, filePrefix: 'c3');
      await confirmPhoto(ids[0], itemIds[0]);

      final plan = await builder.build(projectId);
      expect(plan.hasCartonData, isFalse);
      expect(plan.photos[0].fileName, '预检/001_A-1_01.jpg');
    });

    test('groupByCarton=false → 预检内部平铺，即使指定过箱号', () async {
      final itemIds = await importItems([('A-1', '甲')]);
      final ids = await shoot(1, filePrefix: 'c4');
      await confirmPhoto(ids[0], itemIds[0]);
      await setCarton([ids[0]], '箱A');

      final plan = await builder.build(projectId, groupByCarton: false);
      expect(plan.photos[0].fileName, '预检/001_A-1_01.jpg');
    });

    test('原始文件名撞车时自动加后缀，绝不静默覆盖', () async {
      final dirA =
          await Directory(p.join(tmpRoot.path, 'dupA')).create(recursive: true);
      final dirB =
          await Directory(p.join(tmpRoot.path, 'dupB')).create(recursive: true);
      final s = await capture.startSession(projectId);
      final paths = [
        p.join(dirA.path, 'same.jpg'),
        p.join(dirB.path, 'same.jpg'),
      ];
      await capture.insertPhotos(projectId, [
        for (var i = 0; i < 2; i++)
          NewPhoto(
            sessionId: s,
            filePath: paths[i],
            seq: i + 1,
            takenAt: t(i),
            bytes: 8,
          ),
      ]);
      await capture.endSession(s);
      for (final pp in paths) {
        await File(pp).writeAsBytes(List<int>.filled(8, 0xFF));
      }

      final plan = await builder.build(projectId);
      expect(plan.unmatchedPhotos.length, 2);
      // ★ 覆盖 = 交付少一张照片。撞名必须可见地错开。
      expect(plan.unmatchedPhotos[0].fileName, '预检/same.jpg');
      expect(plan.unmatchedPhotos[1].fileName, '预检/same_2.jpg');
    });

    test('对照表 CSV 文件名列带目录，箱号列是用户指定的那个', () async {
      final itemIds = await importItems([('A-1', '甲')]);
      final ids = await shoot(1, filePrefix: 'c5');
      await confirmPhoto(ids[0], itemIds[0]);
      await setCarton([ids[0]], '箱A');

      final csv = (await builder.build(projectId)).buildCrossReferenceCsv();
      expect(csv, startsWith('文件名,箱号,'));
      final line =
          csv.split('\n').firstWhere((l) => l.contains('001_A-1_01.jpg'));
      expect(line.split(',')[0], '预检/箱A/001_A-1_01.jpg');
      expect(line.split(',')[1], '箱A');
    });

    test('打包：预检/监装两个目录落地，manifest layout=by-part', () async {
      final itemIds = await importItems([('A-1', '甲')]);
      final ids = await shoot(3, filePrefix: 'c6');
      await confirmPhoto(ids[0], itemIds[0]); // → 预检/箱A/
      await setCarton([ids[0]], '箱A');
      await markSupervision([ids[1]]); // → 监装/
      // ids[2]：没对上编码、没指定箱号 → 预检/_未分箱/ 原始名

      final result = await ExportServiceImpl(db).build(
        projectId: projectId,
        options: const ExportOptions(includePdf: false),
      );

      expect(
        File(p.join(result.folderPath, '预检', '箱A', '001_A-1_01.jpg'))
            .existsSync(),
        isTrue,
      );
      expect(
        File(p.join(result.folderPath, '预检', '_未分箱', 'c63.jpg'))
            .existsSync(),
        isTrue,
      );
      expect(
        File(p.join(result.folderPath, '监装', 'c62.jpg')).existsSync(),
        isTrue,
      );
      expect(result.photoCount, 3);

      final manifest = jsonDecode(
            File(p.join(result.folderPath, 'manifest.json'))
                .readAsStringSync(),
          )
          as Map<String, dynamic>;
      expect(manifest['layout'], 'by-part');
      expect(manifest['precheckLayout'], 'by-carton');
      final items = manifest['items'] as List<dynamic>;
      expect((items.first as Map)['carton'], '箱A');
      expect((manifest['supervision'] as List).length, 1);
      expect((manifest['unmatched'] as List).length, 1);
    });
  });

  // ═════════════════════════════════════════════════════════
  // 5. PDF 生成器
  // ═════════════════════════════════════════════════════════

  group('PDF 联系表', () {
    /// 造一个含真实 SOF0 段的 JPEG 头 + 任意载荷 + EOI。
    Uint8List fakeJpeg({
      required int width,
      required int height,
      List<int> payload = const [],
    }) =>
        Uint8List.fromList([
          0xFF, 0xD8, // SOI
          0xFF, 0xC0, 0x00, 0x11, 0x08, // SOF0, len=17, precision=8
          (height >> 8) & 0xFF, height & 0xFF,
          (width >> 8) & 0xFF, width & 0xFF,
          0x03, // 3 components
          ...List<int>.filled(9, 0),
          ...payload,
          0xFF, 0xD9, // EOI
        ]);

    test('readJpegSize 从 SOF 段读出宽高（不解码像素）', () {
      final size = readJpegSize(fakeJpeg(width: 400, height: 300));
      expect(size, isNotNull);
      expect(size!.width, 400);
      expect(size.height, 300);
    });

    test('非 JPEG 字节返回 null（不崩）', () {
      expect(readJpegSize(Uint8List.fromList([1, 2, 3])), isNull);
      expect(readJpegSize(Uint8List.fromList([])), isNull);
      expect(readJpegSize(Uint8List.fromList([0xFF, 0xD8])), isNull);
    });

    test('生成合法 PDF 骨架：头 / 对象 / xref / trailer 齐备', () {
      final pdf = buildContactSheetPdf(
        tiles: [
          PdfTile(
            jpegBytes: fakeJpeg(width: 150, height: 100),
            caption: '001_A-1_01.jpg',
            pixelWidth: 150,
            pixelHeight: 100,
          ),
        ],
        layout: const ContactSheetLayout(),
        title: 'Test Sheet',
        headerLines: const ['line one'],
      );

      final text = String.fromCharCodes(pdf);
      expect(text, startsWith('%PDF-1.4'));
      expect(text, contains('/Type /Catalog'));
      expect(text, contains('/Type /Pages'));
      expect(text, contains('/Type /Page '));
      expect(text, contains('/Filter /DCTDecode'));
      expect(text, contains('xref'));
      expect(text, contains('trailer'));
      expect(text, contains('startxref'));
      expect(text, endsWith('%%EOF\n'));
      expect(text, contains('Test Sheet'));
    });

    test('中文标题被 ASCII 兜底（不产生乱码字节）', () {
      // 中文只出现在 title + headerLines 里，两者都过 _esc（非 ASCII → '?'）。
      // 断言：整个 PDF 里不出现中文字节，且确实替换成了 '?'。
      final pdf = buildContactSheetPdf(
        tiles: const [],
        layout: const ContactSheetLayout(),
        title: '预检照片联系表',
        headerLines: const ['项目: 测试'],
      );
      final all = String.fromCharCodes(pdf);
      expect(all, contains('?'));
      expect(all, isNot(contains('预')));
      expect(all, isNot(contains('测')));
    });

    test('零图也产出 1 页 PDF（不能是空文件）', () {
      final pdf = buildContactSheetPdf(
        tiles: const [],
        layout: const ContactSheetLayout(),
        title: 'Empty',
      );
      expect(pdf.length, greaterThan(200));
      expect(String.fromCharCodes(pdf), contains('/Count 1'));
    });

    test('JPEG 字节被原样嵌入（不被字符串往返破坏）', () {
      // 这些字节里含 NUL、高位、括号、反斜杠 —— 字符串往返必坏
      final marker = <int>[0x00, 0x80, 0xFF, 0x28, 0x29, 0x5C];
      final pdf = buildContactSheetPdf(
        tiles: [
          PdfTile(
            jpegBytes: fakeJpeg(width: 10, height: 10, payload: marker),
            caption: 'x',
            pixelWidth: 10,
            pixelHeight: 10,
          ),
        ],
        layout: const ContactSheetLayout(),
        title: 't',
      );

      var found = false;
      for (var i = 0; i + marker.length <= pdf.length; i++) {
        var ok = true;
        for (var k = 0; k < marker.length; k++) {
          if (pdf[i + k] != marker[k]) {
            ok = false;
            break;
          }
        }
        if (ok) {
          found = true;
          break;
        }
      }
      expect(found, isTrue, reason: 'JPEG 原始字节必须逐字节保留');
    });

    test('多图跨页：每页 /Count 与 Kids 数量一致', () {
      final tiles = [
        for (var i = 0; i < 40; i++)
          PdfTile(
            jpegBytes: fakeJpeg(width: 100, height: 75),
            caption: 'tile $i',
            pixelWidth: 100,
            pixelHeight: 75,
          ),
      ];
      final pdf = buildContactSheetPdf(
        tiles: tiles,
        layout: const ContactSheetLayout(),
        title: 'Multi',
      );
      final text = String.fromCharCodes(pdf);

      final m = RegExp(r'/Count (\d+)').firstMatch(text);
      expect(m, isNotNull);
      final declared = int.parse(m!.group(1)!);
      // Kids 数组里的 Page 对象数应与 /Count 一致
      final kids = RegExp(r'/Kids \[([^\]]*)\]').firstMatch(text);
      expect(kids, isNotNull);
      final kidCount = kids!
          .group(1)!
          .trim()
          .split(RegExp(r'\s+'))
          .where((s) => s == 'R')
          .length;
      expect(kidCount, declared);
      expect(declared, greaterThan(1), reason: '40 张图必须多于 1 页');
    });
  });

  // ═════════════════════════════════════════════════════════
  // 6. 端到端打包
  // ═════════════════════════════════════════════════════════

  group('ExportServiceImpl 端到端', () {
    test('产出目录含平铺照片 + 对照表 + 缺口 + manifest + ZIP', () async {
      final itemIds = await importItems([
        ('BOX-M11', '底板'),
        ('BOX-M12', '侧板'),
        ('BOX-M13', '顶板'),
      ]);
      final photoIds = await shoot(3, filePrefix: 'z');
      await confirmPhoto(photoIds[0], itemIds[0]);
      await confirmPhoto(photoIds[1], itemIds[0]);
      await confirmPhoto(photoIds[2], itemIds[1]);
      // BOX-M13 留作缺口

      final result = await ExportServiceImpl(db).build(
        projectId: projectId,
        options: const ExportOptions(includePdf: false),
      );

      final out = Directory(result.folderPath);
      expect(await out.exists(), isTrue);

      final entries = await out.list().toList();
      final names = entries.map((e) => p.basename(e.path)).toSet();

      // 09-27 起照片先分「预检 / 监装」；本例全是预检 → 只有一个子目录
      expect(names, contains('预检'));
      expect(names, isNot(contains('监装')));
      final preDir = Directory(p.join(out.path, '预检'));
      final photoNames =
          (await preDir.list().toList()).map((e) => p.basename(e.path)).toSet();
      // 预检内部平铺（没指定过箱号），文件名自带身份
      expect(photoNames, contains('001_BOX-M11_01.jpg'));
      expect(photoNames, contains('001_BOX-M11_02.jpg'));
      expect(photoNames, contains('002_BOX-M12_01.jpg'));
      // 三个文本产物
      expect(names, contains('_对照表.csv'));
      expect(names, contains('_清单缺口.txt'));
      expect(names, contains('manifest.json'));
      // 预检内部没有再套子目录（平铺的含义）
      expect(
        (await preDir.list().toList()).whereType<Directory>().length,
        0,
        reason: '没指定箱号时预检内部应平铺',
      );

      // ZIP 存在且非空
      expect(await File(result.zipPath).exists(), isTrue);
      expect(result.bytes, greaterThan(0));

      // 缺口内容
      final gapText =
          await File(p.join(out.path, '_清单缺口.txt')).readAsString();
      expect(gapText, contains('BOX-M13'));
      expect(gapText, contains('缺口'));
      expect(gapText, isNot(contains('现场未见')));

      // manifest 记录了分部类布局
      final manifest =
          await File(p.join(out.path, 'manifest.json')).readAsString();
      expect(manifest, contains('"layout": "by-part"'));
      expect(manifest, contains('"precheckLayout": "flat"'));
      expect(manifest, contains('BOX-M11'));
    });

    test('includePdf 时产出联系表 PDF 且非空', () async {
      final itemIds = await importItems([('A-1', '甲')]);
      final photoIds = await shoot(2, filePrefix: 'pd');
      await confirmPhoto(photoIds[0], itemIds[0]);
      await confirmPhoto(photoIds[1], itemIds[0]);

      final result = await ExportServiceImpl(db).build(
        projectId: projectId,
        options: const ExportOptions(includePdf: true),
      );

      expect(result.pdfPath, isNotNull);
      final pdf = File(result.pdfPath!);
      expect(await pdf.exists(), isTrue);
      expect(await pdf.length(), greaterThan(300));
      final head = String.fromCharCodes((await pdf.readAsBytes()).take(8));
      expect(head, startsWith('%PDF-1.4'));
    });

    test('生成前后不修改任何原始文件（永不改名）', () async {
      final itemIds = await importItems([('A-1', '甲')]);
      final photoIds = await shoot(1, filePrefix: 'orig');
      await confirmPhoto(photoIds[0], itemIds[0]);

      final srcPath = (await (db.select(db.photos)
                ..where((x) => x.id.equals(photoIds[0])))
              .getSingle())
          .filePath;
      final before = await File(srcPath).readAsBytes();
      final beforeStat = await File(srcPath).stat();

      await ExportServiceImpl(db).build(
        projectId: projectId,
        options: const ExportOptions(includePdf: false),
      );

      expect(await File(srcPath).exists(), isTrue);
      expect(await File(srcPath).readAsBytes(), before);
      expect(
        (await File(srcPath).stat()).modified,
        beforeStat.modified,
        reason: '原始文件的时间戳都不该被碰到',
      );
    });

    test('进度回调单调不减，最终到 1.0', () async {
      final itemIds = await importItems([('A-1', '甲')]);
      final photoIds = await shoot(2, filePrefix: 'prog');
      await confirmPhoto(photoIds[0], itemIds[0]);
      await confirmPhoto(photoIds[1], itemIds[0]);

      final ratios = <double>[];
      await ExportServiceImpl(db).build(
        projectId: projectId,
        options: const ExportOptions(includePdf: false),
        onProgress: (r, _) => ratios.add(r),
      );

      expect(ratios, isNotEmpty);
      expect(ratios.last, 1.0);
      for (var i = 1; i < ratios.length; i++) {
        expect(ratios[i], greaterThanOrEqualTo(ratios[i - 1]));
      }
    });

    test('isCancelled 为 true 时立即抛 ExportCancelled', () async {
      final itemIds = await importItems([('A-1', '甲')]);
      final photoIds = await shoot(1, filePrefix: 'cancel');
      await confirmPhoto(photoIds[0], itemIds[0]);

      await expectLater(
        ExportServiceImpl(db).build(
          projectId: projectId,
          options: const ExportOptions(includePdf: false),
          isCancelled: () => true,
        ),
        throwsA(isA<ExportCancelled>()),
      );
    });

    test('estimate 在无照片时返回兜底而非 0 体积', () async {
      await importItems([('A-1', '甲')]);
      final est = await ExportServiceImpl(db)
          .estimate(projectId, const ExportOptions());
      expect(est.photoCount, 0);
      expect(est.totalBytes, greaterThan(0), reason: '文本产物仍有体积');
    });

    test('标记「不用」的照片进 _未使用/ 子目录（且不进预检）', () async {
      final itemIds = await importItems([('A-1', '甲')]);
      final photoIds = await shoot(2, filePrefix: 'un');
      await confirmPhoto(photoIds[0], itemIds[0]);
      // ★ 09-27 起「未对应」照样交付；只有显式标记「不用」才排除
      await markUnused([photoIds[1]]);

      final result = await ExportServiceImpl(db).build(
        projectId: projectId,
        options: const ExportOptions(includePdf: false, includeUnused: true),
      );

      expect(result.photoCount, 1, reason: '「不用」的照片不算进交付数');
      final looseDir = Directory(p.join(result.folderPath, '_未使用'));
      expect(await looseDir.exists(), isTrue);
      final looseFiles = await looseDir.list().toList();
      expect(looseFiles.whereType<File>().length, 1);
    });

    test('未对应的预检照片默认就进包（不勾 includeUnused 也在）', () async {
      await importItems([('A-1', '甲')]);
      await shoot(2, filePrefix: 'un2');

      final result = await ExportServiceImpl(db).build(
        projectId: projectId,
        options: const ExportOptions(includePdf: false),
      );

      // 老板 09-27：去掉检查，直接按分组打包 —— 未对应的照样交付
      expect(result.photoCount, 2);
      final preDir = Directory(p.join(result.folderPath, '预检'));
      expect(
        (await preDir.list().toList()).whereType<File>().length,
        2,
      );
    });
  });

  // ═════════════════════════════════════════════════════════
  // 7. precheck
  // ═════════════════════════════════════════════════════════

  group('precheck', () {
    test('把缺口/未指派汇总成 warning，但不阻断', () async {
      final itemIds = await importItems([
        ('A-1', '甲'),
        ('A-2', '乙'),
        ('A-3', '丙'),
      ]);
      final photoIds = await shoot(2, filePrefix: 'pre');
      await confirmPhoto(photoIds[0], itemIds[0]);
      await confirmPhoto(photoIds[1], itemIds[1]);

      final pre = await ExportServiceImpl(db)
          .precheck(projectId, const ExportOptions());

      expect(pre.blocked, isFalse, reason: '缺口不阻断交付');
      expect(pre.warnings, isNotEmpty);
      expect(
        pre.warnings.any((w) => w.contains('没有照片')),
        isTrue,
        reason: '应提示缺口',
      );
    });

    test('归属异常时 blocked 为 true', () async {
      final itemIds = await importItems([('A-1', '甲')]);
      final photoIds = await shoot(1, filePrefix: 'pre2');
      await confirmPhoto(photoIds[0], itemIds[0]);
      await corruptItemId(photoIds[0], 'ghost');

      final pre = await ExportServiceImpl(db)
          .precheck(projectId, const ExportOptions());
      expect(pre.blocked, isTrue);
    });
  });
}

/// 测试用的不安全字符表（与 AppConst.unsafeFilenameChars 同源，
/// 但从测试侧重复声明 —— 这样常量被误改时测试会红，不会跟着一起错）。
class AppConstTestHelper {
  const AppConstTestHelper._();
  static const List<String> unsafeChars = <String>[
    '/', '\\', ':', '*', '?', '"', '<', '>', '|',
  ];
}
