import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:g_tick_picture/data/db/database.dart';
import 'package:g_tick_picture/data/repo/capture_repository.dart';
import 'package:g_tick_picture/data/repo/project_repository.dart';
import 'package:g_tick_picture/domain/capture/camera_capture_service.dart';
import 'package:g_tick_picture/domain/model/duplicate_photos.dart';
import 'package:g_tick_picture/ui/organize/duplicate_sheet.dart';

/// 照片查重（2026-10-04 老板「同一组间照片和不同分组间的照片不能重复」）。
///
/// 这套功能的**全部价值**在于两件事，所以测试也只钉这两件：
///  ① **不漏报**：同一张图重复出现（不论同组还是跨组）必须被查出来 ——
///     重复照片混进交付包是甲方的质量问题，漏报等于功能没做；
///  ② **不骗人**：没查完的时候不许显示"无重复"。老照片的指纹是
///     NULL（v4 迁移只加列不回填），若把 NULL 当成"同一个值"，
///     上千张老照片会被误报成彼此重复；反过来，若没算完就说
///     "没有重复"，用户会以为已经查过了。
///
/// 指纹算法本身（原生 64KB SHA-256）不在这里测 —— 那是 Kotlin 侧，
/// Dart 单测跑不到；这里用**直接写 content_hash** 的方式测 SQL 与
/// 判定逻辑，算法对不对靠真机双击同一张图肉眼验证。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late CaptureRepository repo;
  late String projectId;
  late String sessionId;

  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    repo = CaptureRepository(db);
    projectId = await ProjectRepository(db).create(name: '查重测试');
    sessionId = await repo.startSession(projectId);
  });

  tearDown(() async {
    await db.close();
  });

  /// 塞照片：hash 传 null = 模拟"还没算过指纹"（v4 迁移后的老照片）。
  Future<List<String>> seed(
    List<String?> hashes, {
    Map<int, String> groupOf = const {},
    String? otherProjectSession,
  }) async {
    var seq = 0;
    final ids = <String>[];
    for (final h in hashes) {
      seq++;
      final id = (await repo.insertPhotos(projectId, [
        NewPhoto(
          sessionId: sessionId,
          filePath: '/tmp/dup_$seq.jpg',
          seq: seq,
          takenAt: DateTime(2026, 10, 4, 9, 0, seq),
          bytes: 100,
        ),
      ]))
          .single;
      ids.add(id);
      if (h != null) await repo.patchContentHash(id, h);
      final g = groupOf[seq - 1];
      if (g != null) {
        await (db.update(db.photos)..where((p) => p.id.equals(id)))
            .write(PhotosCompanion(groupId: Value(g)));
      }
    }
    // 让第二个项目也有照片（验证查重不跨项目）
    if (otherProjectSession != null) {
      final other = await ProjectRepository(db).create(name: '别的项目');
      var oseq = 0;
      for (final h in hashes) {
        if (h == null) continue;
        oseq++;
        await repo.insertPhotos(other, [
          NewPhoto(
            sessionId: otherProjectSession,
            filePath: '/tmp/other_$oseq.jpg',
            seq: oseq,
            takenAt: DateTime(2026, 10, 4, 10, 0, oseq),
            bytes: 100,
          ),
        ]);
      }
    }
    return ids;
  }

  // ═══════════════════════════════════════════════════════════
  group('findDuplicates —— 判定口径', () {
    test('相同指纹的两张被查出，且只报一组', () async {
      await seed(['h1', 'h1', 'h2']);

      final sets = await repo.findDuplicates(projectId);

      expect(sets, hasLength(1), reason: 'h1 重复一次 = 一组；h2 唯一不该出现');
      expect(sets.first.hash, 'h1');
      expect(sets.first.photoIds, hasLength(2));
      expect(sets.first.duplicateCount, 2);
    });

    test('指纹全不同 → 空结果（不误报）', () async {
      await seed(['h1', 'h2', 'h3']);

      expect(await repo.findDuplicates(projectId), isEmpty,
          reason: '连拍两张角度不同的照片字节不同，绝不能算重复');
    });

    test('三张同指纹 → 一组，冗余 2 张', () async {
      await seed(['h1', 'h1', 'h1']);

      final sets = await repo.findDuplicates(projectId);
      expect(sets, hasLength(1));
      expect(sets.first.photoIds, hasLength(3));
      expect(sets.first.redundantCount, 2);
      expect(sets.first.redundantIds, hasLength(2));
    });

    test('两组各自重复 → 报两组，互不串味', () async {
      await seed(['h1', 'h1', 'h2', 'h2']);

      final sets = await repo.findDuplicates(projectId);
      expect(sets, hasLength(2));
      expect(sets.map((s) => s.hash).toSet(), {'h1', 'h2'});
      for (final s in sets) {
        expect(s.photoIds, hasLength(2));
      }
    });

    test('保留的是最早那张（seq 最小），其余标冗余', () async {
      final ids = await seed(['h1', 'h1', 'h1']);

      final s = (await repo.findDuplicates(projectId)).single;
      expect(s.earliestPhotoId, ids.first);
      expect(s.redundantIds, ids.sublist(1),
          reason: '第一张才是用户真正按下快门的那次，后面的都是重复选择');
    });

    test('不跨项目判重：A 项目的重复不会牵连 B 项目', () async {
      // 另一个项目里也放两张同指纹 —— 若 SQL 漏了 project_id 过滤，
      // 这里会变成 4 张一组
      final other = await ProjectRepository(db).create(name: '对照项目');
      final otherSession = await repo.startSession(other);
      await seed(['h1', 'h1'], otherProjectSession: otherSession);

      final sets = await repo.findDuplicates(projectId);
      expect(sets, hasLength(1));
      expect(sets.single.photoIds, hasLength(2),
          reason: '判重只在当前项目内进行');
    });
  });

  // ═══════════════════════════════════════════════════════════
  group('NULL 指纹语义（"还没算过" ≠ "重复"）', () {
    test('多张 NULL 不算重复', () async {
      await seed([null, null, null]);

      expect(await repo.findDuplicates(projectId), isEmpty,
          reason: '把 NULL 当同一组会把上千张老照片误报成彼此重复');
    });

    test('NULL 与有指纹的混在一起，也只报真有重复的那些', () async {
      await seed([null, 'h1', 'h1', null]);

      final sets = await repo.findDuplicates(projectId);
      expect(sets, hasLength(1));
      expect(sets.single.photoIds, hasLength(2));
    });

    test('hashCoverage：已算 / 未算分开计数', () async {
      await seed(['h1', 'h1', null, null, null]);

      final cov = await repo.hashCoverage(projectId);
      expect(cov.hashed, 2);
      expect(cov.pending, 3);
    });

    test('hashCoverage：全算完时 pending = 0（横幅据此显示"无重复"）', () async {
      await seed(['h1', 'h2']);
      final cov = await repo.hashCoverage(projectId);
      expect(cov.pending, 0);
      expect(cov.hashed, 2);
    });

    test('空项目不炸（COUNT/SUM 皆 NULL 的老坑）', () async {
      final cov = await repo.hashCoverage(projectId);
      expect(cov.hashed, 0);
      expect(cov.pending, 0);
      expect(await repo.findDuplicates(projectId), isEmpty);
    });
  });

  // ═══════════════════════════════════════════════════════════
  group('跨组 vs 同组', () {
    test('两张分属不同组 → crossesGroups = true', () async {
      await seed(['h1', 'h1'], groupOf: {0: 'g-a', 1: 'g-b'});

      final s = (await repo.findDuplicates(projectId)).single;
      expect(s.crossesGroups, isTrue,
          reason: '同一张图出现在两个组，意味着分组本身出了问题，必须显眼提示');
      expect(s.groupIds, ['g-a', 'g-b']);
    });

    test('两张同属一组 → crossesGroups = false', () async {
      await seed(['h1', 'h1'], groupOf: {0: 'g-a', 1: 'g-a'});

      final s = (await repo.findDuplicates(projectId)).single;
      expect(s.crossesGroups, isFalse);
    });

    test('还没进组的游离照片不算"跨组"', () async {
      // 一张在组里、一张游离 —— 只有 1 个真实组，不该报"跨组"
      await seed(['h1', 'h1'], groupOf: {0: 'g-a'});

      final s = (await repo.findDuplicates(projectId)).single;
      expect(s.crossesGroups, isFalse);
      expect(s.groupIds, ['g-a', '']);
    });
  });

  // ═══════════════════════════════════════════════════════════
  group('photosMissingHash —— 补算的取数顺序', () {
    test('只取指纹为空的，按 seq 升序，遵守 limit', () async {
      final ids = await seed(['h1', null, 'h3', null]);

      final missing = await repo.photosMissingHash(projectId, limit: 1);
      expect(missing.map((p) => p.id).toList(), [ids[1]],
          reason: 'limit=1 时只能拿到最靠前的那张没算的');

      final all = await repo.photosMissingHash(projectId);
      expect(all.map((p) => p.id).toList(), [ids[1], ids[3]],
          reason: '已算指纹的永远不该被捞回来重算');
    });

    test('全部算完时返回空', () async {
      await seed(['h1', 'h2']);
      expect(await repo.photosMissingHash(projectId), isEmpty);
    });
  });

  // ═══════════════════════════════════════════════════════════
  group('DuplicateReport 派生量', () {
    DuplicateSetWithGroups setOf(List<String> ids, List<String> groups) =>
        DuplicateSetWithGroups(
          hash: ids.join(),
          photoIds: ids,
          earliestPhotoId: ids.first,
          groupIds: groups,
          thumbPaths: List<String?>.filled(ids.length, null),
        );

    test('空报告：无重复、不在核查', () {
      const r = DuplicateReport.empty();
      expect(r.hasDuplicate, isFalse);
      expect(r.isScanning, isFalse);
      expect(r.redundantTotal, 0);
      expect(r.affectedGroupCount, 0);
    });

    test('有重复：冗余总数与涉及组数正确', () {
      final r = DuplicateReport(
        sets: [
          setOf(['a1', 'a2', 'a3'], ['g1', 'g2', '']), // 冗余 2，跨 2 组
          setOf(['b1', 'b2'], ['g2', 'g2']), // 冗余 1，1 组
        ],
        hashedCount: 5,
        pendingCount: 0,
      );
      expect(r.hasDuplicate, isTrue);
      expect(r.redundantTotal, 3);
      // g1 + g2（空串不计）
      expect(r.affectedGroupCount, 2);
    });

    test('pendingCount > 0 → isScanning（此时不许显示"无重复"）', () {
      const r = DuplicateReport(
        sets: [],
        hashedCount: 10,
        pendingCount: 7,
      );
      expect(r.isScanning, isTrue);
    });
  });

  // ═══════════════════════════════════════════════════════════
  group('backfillHashes —— 分批补算 + 有失败就停', () {
    const perfChannel = MethodChannel('gtick/perf');

    /// 装一个假的 hashFiles：按 [plan] 决定每个路径返回什么。
    /// [calls] 记录被调了几次（验证不死循环）。
    void mockHashes(
      List<String?> Function(List<String> paths) plan, {
      List<int>? calls,
    }) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(perfChannel, (call) async {
        if (call.method != 'hashFiles') return null;
        calls?.add(1);
        final args = (call.arguments as Map)['paths'] as List;
        return plan(args.cast<String>());
      });
    }

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(perfChannel, null);
    });

    test('老照片（NULL）被一次补齐，之后再调返回 0', () async {
      await seed([null, null, null]);
      mockHashes((paths) => [for (final p in paths) 'h_${p.hashCode}']);

      final svc = CameraCaptureService(repo);
      expect(await svc.backfillHashes(projectId), 3);
      expect((await repo.hashCoverage(projectId)).pending, 0);
      // 第二轮没有可补的了 —— 幂等
      expect(await svc.backfillHashes(projectId), 0);
    });

    test('超过一批（25 张）时按批走完，不漏张', () async {
      await seed(List<String?>.filled(25, null));
      final calls = <int>[];
      mockHashes((paths) {
        // 同内容 → 同指纹，制造一大组重复
        return [for (final _ in paths) 'same'];
      }, calls: calls);

      final done = await CameraCaptureService(repo).backfillHashes(projectId);
      expect(done, 25);
      expect((await repo.hashCoverage(projectId)).pending, 0);
      expect(calls.length, 2, reason: 'batchSize=20 → 20 + 5 两轮');
    });

    test('有文件读不到就停：已成功的写下，读不到的那张留 NULL', () async {
      // 25 张 = 2 批。第 1 批里第 4 张（index 3）读不到。
      await seed(List<String?>.filled(25, null));
      final calls = <int>[];
      mockHashes((paths) => [
        for (var i = 0; i < paths.length; i++) i == 3 ? null : 'h$i',
      ], calls: calls);

      final done = await CameraCaptureService(repo).backfillHashes(projectId);
      expect(done, 19, reason: '第 1 批 20 张里成功 19 张');
      expect(calls.length, 1,
          reason: '第 2 批不能跑 —— 失败不 break 就是死循环');

      final cov = await repo.hashCoverage(projectId);
      expect(cov.pending, 6, reason: '1 张读不到 + 第 2 批 5 张没轮到');
      final stillMissing =
          await repo.photosMissingHash(projectId, limit: 50);
      expect(stillMissing, hasLength(6));
    });

    test('通道整个挂掉：一张都不写，也不死循环', () async {
      await seed([null, null]);
      final calls = <int>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(perfChannel, (call) async {
        calls.add(1);
        throw PlatformException(code: 'HASH_ERROR');
      });

      final done = await CameraCaptureService(repo).backfillHashes(projectId);
      expect(done, 0);
      expect(calls.length, 1);
      expect((await repo.hashCoverage(projectId)).pending, 2,
          reason: '宁可一直"正在核查"，也不谎报无重复');
    });
  });

  // ═══════════════════════════════════════════════════════════
  group('DuplicateBanner 三形态（显眼提示）', () {
    Future<void> pump(
      WidgetTester tester, {
      required bool loading,
      required int duplicateCount,
      required int scanning,
      VoidCallback? onOpen,
    }) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: DuplicateBanner(
            loading: loading,
            duplicateCount: duplicateCount,
            onScanning: scanning,
            onOpen: onOpen ?? () {},
          ),
        ),
      ));
    }

    testWidgets('一切正常 → 完全不占空间', (tester) async {
      await pump(tester, loading: false, duplicateCount: 0, scanning: 0);
      expect(find.textContaining('重复'), findsNothing);
    });

    testWidgets('有重复 → 橙色横幅直接写出张数', (tester) async {
      await pump(tester, loading: false, duplicateCount: 3, scanning: 0);
      expect(find.text('发现 3 张重复照片'), findsOneWidget);
    });

    testWidgets('有重复时可点开处理面板', (tester) async {
      var opened = 0;
      await pump(tester,
          loading: false, duplicateCount: 2, scanning: 0, onOpen: () => opened++);
      await tester.tap(find.text('发现 2 张重复照片'));
      expect(opened, 1);
    });

    testWidgets('还在核查 → 显示剩余张数，且绝不出现"发现 0 张"', (tester) async {
      await pump(tester, loading: false, duplicateCount: 0, scanning: 8);
      expect(find.textContaining('正在核查'), findsOneWidget);
      expect(find.textContaining('还剩 8 张'), findsOneWidget);
      expect(find.textContaining('发现'), findsNothing);
    });

    testWidgets('首帧加载中 → 显示"正在核查"，不是"发现 0 张"',
        (tester) async {
      // 这一条是 2026-10-04 修出来的真缺陷：provider 在飞时
      // duplicateCount 还是 0，旧逻辑直接渲染橙色「发现 0 张重复照片」——
      // 还没查就宣布"没有"，比不提示更糟。
      await pump(tester, loading: true, duplicateCount: 0, scanning: 0);
      expect(find.textContaining('正在核查'), findsOneWidget);
      expect(find.textContaining('发现'), findsNothing);
    });

    testWidgets('核查中不可点（避免打开一个还不全的面板）', (tester) async {
      var opened = 0;
      await pump(tester,
          loading: true,
          duplicateCount: 0,
          scanning: 5,
          onOpen: () => opened++);
      await tester.tap(find.textContaining('正在核查'));
      expect(opened, 0);
    });
  });
}
