/// 连拍会话 ingest → 挂组全链测试（2026-10-15 v0.24.4）。
///
/// 钉两个真机反馈的修复：
///  ① 「一次拍多张，很久才进 App」—— owned 一次性会话服务 ingest 完
///     dispose **不等派生**（缩略图/指纹在后台继续跑完并落库，
///     不阻塞返回）；
///  ② 「组内补拍没成功，但系统相册里有」—— 原生侧媒体库索引重试
///     （Kotlin 侧，本测试覆盖 Dart 侧契约）+ 会话收图 →
///     attachPhotosToGroup 全链闭环：收得回、挂得上。
///
/// ⚠️ testWidgets 的 FakeAsync zone 不 flush 真实事件循环：IO
/// （File.stat/copy）与 drift 内存库的 await 必须包在
/// [WidgetTester.runAsync] 里，否则挂到 10 分钟超时。
library;

import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:g_tick_picture/app/providers.dart';
import 'package:g_tick_picture/data/db/database.dart';
import 'package:g_tick_picture/data/fs/project_paths.dart';
import 'package:g_tick_picture/data/repo/capture_repository.dart';
import 'package:g_tick_picture/data/repo/organize_repository.dart';
import 'package:g_tick_picture/data/repo/project_repository.dart';
import 'package:g_tick_picture/domain/capture/camera_capture_service.dart';
import 'package:g_tick_picture/domain/capture/camera_preferences.dart';
import 'package:g_tick_picture/domain/capture/gallery_service.dart';
import 'package:g_tick_picture/domain/capture/system_camera_service.dart';
import 'package:g_tick_picture/domain/model/gallery_photo.dart';
import 'package:g_tick_picture/ui/capture/system_camera_actions.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// 假系统相机服务：返回预置 shots（模拟原生收图，含索引重试后的结果）。
///
/// **同一个对象改内容**（不换实例）—— ProviderScope 的 override 在
/// pumpWidget 时就把对象封进了 provider，测试里重新赋值局部变量它看不见。
class _FakeSystemCamera extends SystemCameraService {
  List<SystemSessionShot> shots = const [];
  int sessionCalls = 0;

  /// recoverSession 的预置返回。null = 原生没有挂起上下文（默认）。
  List<SystemSessionShot>? recoveryShots;

  @override
  Future<(List<SystemSessionShot>, String, bool, String)> launchSession() async {
    sessionCalls++;
    return (shots, '测试桩：媒体库 ${shots.length} 张', sweeping, sessionId);
  }

  /// 首批为空时原生是否已在后台 sweep（2026-10-21 collecting 钉子用）。
  bool sweeping = false;

  /// 会话身份（2026-10-21）。测试里固定一个，晚到推送默认不带 id 时
  /// 协调器会在「只有一场会话」的情况下回退到它。
  String sessionId = 'test-session';

  @override
  Future<SessionRecovery> recoverSession() async {
    final r = recoveryShots;
    return SessionRecovery(
      shots: r ?? const [],
      hasContext: r != null,
      diag: r == null ? '' : '测试桩：恢复 ${r.length} 张',
    );
  }
}

/// 假相册服务：记录 save 调用，不碰平台通道。
class _RecordingGallery extends GalleryService {
  final List<Map<String, Object?>> saves = [];

  @override
  Future<bool> get isEnabled async => true;

  @override
  Future<GallerySaveResult> save({
    required String srcPath,
    required String album,
    String? displayName,
    DateTime? takenAt,
  }) async {
    saves.add({'srcPath': srcPath, 'album': album, 'takenAt': takenAt});
    return const GallerySaveResult(saved: 1, failed: 0);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late CaptureRepository capture;
  late OrganizeRepository organize;
  late ProjectRepository projects;
  late _RecordingGallery gallery;
  late CameraCaptureService svc;
  late String projectId;
  late Directory projRoot; // ProjectPaths 覆盖根
  late Directory tempDir; // 系统相册（DCIM 的同构替身）
  late _FakeSystemCamera fake;

  /// perf 通道 mock：缩略图/指纹的后台派生不该把测试拖进平台依赖。
  ///
  /// makeThumbs **必须真的写一个非空目标文件** —— makeThumbnails 对原生
  /// 结果要「验货」（stat dstPath 非空），不写就回退 isolate 真实生成，
  /// 而 isolate 在 runAsync 里的完成时序不可靠（钉子测试会假挂）。
  /// [thumbDelay] 供慢派生场景钉「dispose 不阻塞」。
  void mockPerf({Duration thumbDelay = Duration.zero}) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('gtick/perf'),
            (call) async {
      switch (call.method) {
        case 'makeThumbs':
          if (thumbDelay > Duration.zero) {
            await Future<void>.delayed(thumbDelay);
          }
          final jobs = (call.arguments as Map)['jobs'] as List;
          for (final j in jobs) {
            final dst = (j as Map)['dstPath'] as String;
            final dir = Directory(p.dirname(dst));
            if (!dir.existsSync()) dir.createSync(recursive: true);
            File(dst).writeAsBytesSync(const [1, 2, 3], flush: true);
          }
          return [
            for (var i = 0; i < jobs.length; i++)
              {'ok': true, 'w': 32, 'h': 24, 'luma': 0.42}
          ];
        case 'hashFiles':
          final paths = (call.arguments as Map)['paths'] as List;
          return [for (var i = 0; i < paths.length; i++) 'h$i'];
        default:
          return null;
      }
    });
  }

  setUp(() async {
    // 全文件统一 mock SP（v0.24.11 起 ingest 会登记已入库路径到 SP，
    // 挂起标记的清理由 sweep 收尾接力 —— 没有这行 MissingPluginException
    // 会把不关心 SP 的老用例一起炸掉）。
    SharedPreferences.setMockInitialValues({});
    // 进程级会话状态单测之间必须清（sweeping 的用例不都会收到 final）。
    debugResetSystemSessions();
    db = AppDatabase.forTesting(NativeDatabase.memory());
    capture = CaptureRepository(db);
    organize = OrganizeRepository(db);
    projects = ProjectRepository(db);
    gallery = _RecordingGallery();
    svc = CameraCaptureService(capture, gallery: gallery);
    projectId = await projects.create(name: '会话收图测试');
    projRoot = await Directory.systemTemp.createTemp('gt_sess_proj_');
    tempDir = await Directory.systemTemp.createTemp('gt_sess_dcim_');
    ProjectPaths.overrideRootForTest(projRoot);
    fake = _FakeSystemCamera();
    mockPerf();
  });

  tearDown(() async {
    await svc.dispose();
    await db.close();
    ProjectPaths.overrideRootForTest(null);
    for (final d in [projRoot, tempDir]) {
      for (var i = 0; i < 5; i++) {
        try {
          if (!d.existsSync()) break;
          await d.delete(recursive: true);
          break;
        } on FileSystemException {
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
      }
    }
  });

  /// 造一张「相机 App 写进相册的」JPEG（会话原图，只复制不移动）。
  ///
  /// [width]/[height] 用来造**内容不同**的图（v0.24.11 修复路径测试要
  /// 断言「换成了新版字节」，同内容图分辨不出谁是谁）。
  Future<File> makeShot(
    String name, {
    int width = 8,
    int height = 8,
  }) async {
    final image = img.Image(width: width, height: height);
    final f = File('${tempDir.path}${Platform.pathSeparator}$name');
    await f.writeAsBytes(img.encodeJpg(image, quality: 80), flush: true);
    return f;
  }

  /// 挂上 provider override 的 WidgetRef（runSystemCameraSession 的 ref
  /// 只用于读 provider；权限确认在测试平台非 Android/iOS 直接放行，
  /// 无需 mock）。
  ///
  /// 2026-10-21：一并 override db/gallery —— 会话收尾会读
  /// `captureRepositoryProvider` 结束批次，不能让它去开真库。
  Future<WidgetRef> warmRef(WidgetTester tester) async {
    late WidgetRef got;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          systemCameraServiceProvider.overrideWithValue(fake),
          appDatabaseProvider.overrideWithValue(db),
          galleryServiceProvider.overrideWithValue(gallery),
        ],
        child: Consumer(
          builder: (context, r, _) {
            got = r;
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    return got;
  }

  /// 晚批 ingest（[_ingestLateBatch]）与恢复路径自建一次性服务 —— 要读
  /// db / gallery / prefs 三个 provider，override 必须与真实装配同构。
  Future<WidgetRef> warmFullRef(WidgetTester tester) async {
    late WidgetRef got;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          systemCameraServiceProvider.overrideWithValue(fake),
          appDatabaseProvider.overrideWithValue(db),
          galleryServiceProvider.overrideWithValue(gallery),
        ],
        child: Consumer(
          builder: (context, r, _) {
            got = r;
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    return got;
  }

  testWidgets('会话 ingest 全链：N 张收得回、入库、原图不动、不写相册镜像',
      (tester) async {
    final ref = await warmRef(tester);
    await tester.runAsync(() async {
      final a = await makeShot('ok_a.jpg');
      final b = await makeShot('ok_b.jpg');
      final c = await makeShot('ok_c.jpg');
      fake.shots = [
        SystemSessionShot(
            path: a.path, takenAt: DateTime(2026, 10, 15, 10, 0, 1)),
        SystemSessionShot(
            path: b.path, takenAt: DateTime(2026, 10, 15, 10, 0, 2)),
        SystemSessionShot(
            path: c.path, takenAt: DateTime(2026, 10, 15, 10, 0, 3)),
      ];

      fake.sweeping = true; // 真实原生：首批非空即启动 sweep，批次保持 open
      final (outcome, ids, shotCount) = await runSystemCameraSession(
        ref: ref,
        projectId: projectId,
        svc: svc,
      );

      expect(outcome, SystemShotOutcome.shot);
      expect(ids, hasLength(3));
      expect(shotCount, 3, reason: '原生收图张数要如实报出（v0.24.5）');
      // move:false —— DCIM 归相册管，「原始文件永不改名」的边界在项目外
      expect(await a.exists(), isTrue);
      expect(await b.exists(), isTrue);
      expect(await c.exists(), isTrue);
      // galleryMirror:false —— 照片本来就在相册里，不写镜像
      expect(gallery.saves, isEmpty);
      // takenAt 用 MediaStore DATE_TAKEN 覆盖（不是 now，也不是文件 mtime）
      for (var i = 0; i < ids.length; i++) {
        final p = await capture.getPhoto(ids[i]);
        expect(
          DateTime.fromMillisecondsSinceEpoch(p!.takenAt),
          DateTime(2026, 10, 15, 10, 0, i + 1),
        );
      }
      // 同一批次、photoCount 同步、seq 不重复（并发 ingest 的正确性）
      final rows = await db.select(db.photos).get();
      expect(rows, hasLength(3));
      expect(rows.map((p) => p.seq).toSet(), hasLength(3));
      final session = await capture.getSession(rows.first.sessionId);
      expect(session!.photoCount, 3);
      expect(session.endedAt, isNull, reason: '会话批次保持 open，后续还能续拍');
    });
  });

  testWidgets('组内补拍闭环：会话收图 → attachPhotosToGroup 挂得上',
      (tester) async {
    // 问题 2 的用户场景钉子：补拍的照片要能挂进目标组。
    final ref = await warmRef(tester);
    await tester.runAsync(() async {
      final a = await makeShot('grp_a.jpg');
      final b = await makeShot('grp_b.jpg');
      fake.shots = [
        SystemSessionShot(
            path: a.path, takenAt: DateTime(2026, 10, 15, 10, 5, 1)),
        SystemSessionShot(
            path: b.path, takenAt: DateTime(2026, 10, 15, 10, 5, 2)),
      ];

      final (outcome, ids, shotCount) = await runSystemCameraSession(
        ref: ref,
        projectId: projectId,
        svc: svc,
      );
      expect(outcome, SystemShotOutcome.shot);
      expect(ids, hasLength(2));

      // 整理页已有一个开放组（补拍的目标）
      final sessionId = (await capture.getPhoto(ids.first))!.sessionId;
      final groupId = await organize.createGroup(projectId, sessionId);
      final moved = await organize.attachPhotosToGroup(projectId, groupId, ids);
      expect(moved, 2);

      final rows = await (db.select(db.photos)
            ..where((p) => p.id.isIn(ids)))
          .get();
      for (final r in rows) {
        expect(r.groupId, groupId, reason: '补拍照片必须挂进目标组');
      }
    });
  });

  testWidgets('组内补拍：传 intoGroupId 时首批自动挂组（返回即回 App 路径）',
      (tester) async {
    // v0.24.12 起收图入口不再把 ids 带回页面（首批也走后台推送），
    // 挂组必须由会话状态自己完成，否则组内补拍会变成"照片进了项目但没进组"。
    final ref = await warmFullRef(tester);
    await tester.runAsync(() async {
      final sid = await capture.startSession(projectId);
      final groupId = await organize.createGroup(projectId, sid);
      final a = await makeShot('grp_auto.jpg');
      fake.shots = [
        SystemSessionShot(
            path: a.path, takenAt: DateTime(2026, 10, 15, 10, 6, 1)),
      ];
      fake.sweeping = true;

      final (outcome, ids, _) = await runSystemCameraSession(
        ref: ref,
        projectId: projectId,
        svc: svc,
        intoGroupId: groupId,
      );
      expect(outcome, SystemShotOutcome.shot);
      expect(ids, hasLength(1));
      final row = await capture.getPhoto(ids.single);
      expect(row!.groupId, groupId, reason: '首批照片必须自动挂进目标组');
    });
  });

  testWidgets('一张没拍就返回：cancelled 静默，且不建空批次', (tester) async {
    final ref = await warmRef(tester);
    await tester.runAsync(() async {
      final (outcome, ids, shotCount) = await runSystemCameraSession(
        ref: ref,
        projectId: projectId,
        svc: svc,
      );

      expect(outcome, SystemShotOutcome.cancelled);
      expect(ids, isEmpty);
      expect(shotCount, 0);
      // 空批次会被 5 分钟窗续上添乱 —— cancelled 不许建批
      final sessions = await db.select(db.captureSessions).get();
      expect(sessions, isEmpty);
      expect(fake.sessionCalls, 1);
    });
  });

  testWidgets('单张坏路径不拖垮整批：有序回填剩下的', (tester) async {
    final ref = await warmRef(tester);
    await tester.runAsync(() async {
      final a = await makeShot('bad_a.jpg');
      final b = await makeShot('bad_b.jpg');
      fake.shots = [
        SystemSessionShot(
            path: a.path, takenAt: DateTime(2026, 10, 15, 10, 9, 1)),
        SystemSessionShot(path: '${tempDir.path}/gone.jpg'), // 索引给了条不存在的
        SystemSessionShot(
            path: b.path, takenAt: DateTime(2026, 10, 15, 10, 9, 3)),
      ];

      final (outcome, ids, shotCount) = await runSystemCameraSession(
        ref: ref,
        projectId: projectId,
        svc: svc,
      );

      expect(outcome, SystemShotOutcome.shot);
      expect(ids, hasLength(2));
      // ⚠️ v0.24.5 钉子：原生收到 3 张、只存下 2 张时，shotCount 必须
      // 如实报 3 —— UI 据此显示「相机 3 张 · 只存下 2 张 · 缺的可在
      // 相册里补收」。真机 10-17 反馈「拍 3 张只存 1 张」时，就是因为
      // 这个差额对用户不可见，照片留在相册里而 App 里没有。
      expect(shotCount, 3);
      expect(shotCount, greaterThan(ids.length));
      final rows = await db.select(db.photos).get();
      expect(rows, hasLength(2));
      // 顺序回填：两张有效图按 shots 原顺序（takenAt 10:09:01 / 10:09:03）
      final byTaken = rows.map((p) => p.takenAt).toList()..sort();
      expect(byTaken.first,
          DateTime(2026, 10, 15, 10, 9, 1).millisecondsSinceEpoch);
      expect(byTaken.last,
          DateTime(2026, 10, 15, 10, 9, 3).millisecondsSinceEpoch);
    });
  });

  testWidgets('问题1钉子：owned 一次性服务 ingest 完不等派生（立刻回 App）',
      (tester) async {
    // 慢派生 mock：缩略图要 4 秒。organize 组内补拍走的是 owned 一次性
    // 服务（svc 不传，runSystemCameraSession 自建）—— ingest 完 finally
    // 里 owned.dispose(awaitDerived: false) 必须立即返回，不等 4 秒的
    // 缩略图派生（老板反馈「一次拍多张，很久才进 App」）。
    mockPerf(thumbDelay: const Duration(seconds: 4));
    late WidgetRef got;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appDatabaseProvider.overrideWithValue(db),
          galleryServiceProvider.overrideWithValue(gallery),
          systemCameraServiceProvider.overrideWithValue(fake),
        ],
        child: Consumer(
          builder: (context, r, _) {
            got = r;
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    await tester.runAsync(() async {
      final shot = await makeShot('slow.jpg');
      fake.shots = [
        SystemSessionShot(
            path: shot.path, takenAt: DateTime(2026, 10, 15, 10, 12)),
      ];

      final sw = Stopwatch()..start();
      final (outcome, ids, shotCount) = await runSystemCameraSession(
        ref: got,
        projectId: projectId,
      );
      sw.stop();
      expect(outcome, SystemShotOutcome.shot);
      expect(shotCount, 1, reason: '单张会话：原生 1 张 = 入库 1 张，差额不触发提示');
      expect(sw.elapsedMilliseconds, lessThan(2000),
          reason: 'owned 一次性服务不许等派生（拍完很久才进 App）');

      // 主链已完成：照片行在库（返回不靠派生）
      final before = await capture.getPhoto(ids.single);
      expect(before, isNotNull);
      expect(before!.thumbPath, isNull, reason: '派生还没跑完（mock 4s）');

      // 派生没被丢弃：等它跑完，缩略图落库（DB 更新触发整理页自动刷新）
      await Future<void>.delayed(const Duration(milliseconds: 4500));
      final after = await capture.getPhoto(ids.single);
      expect(after!.thumbPath, isNotNull,
          reason: 'dispose 放手后派生必须继续跑完落库');
    });
  });

  testWidgets('进程被杀恢复：pending 存在 → 补收入库 → 标记消费掉', (tester) async {
    // 老板 10-20「拍照后回到项目列表页、没看到照片」：拍照期间进程被
    // 杀，重启后靠 Dart 侧的项目归属 + 原生侧的收图三要素补收。
    // 这里钉 Dart 侧闭环：恢复收图 → 入库到**正确的项目** → 标记消费。
    SharedPreferences.setMockInitialValues({});
    final prefs = CameraPreferences();
    await prefs.savePendingSession(projectId);
    // 恢复路径内部要读 db/gallery 两个 provider —— 用与真实装配一致的
    // override（fake 相机 + 测试库 + 假相册）。
    late WidgetRef got;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          systemCameraServiceProvider.overrideWithValue(fake),
          appDatabaseProvider.overrideWithValue(db),
          galleryServiceProvider.overrideWithValue(gallery),
        ],
        child: Consumer(
          builder: (context, r, _) {
            got = r;
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    await tester.runAsync(() async {
      fake.recoveryShots = [
        SystemSessionShot(
          path: (await makeShot('recovered.jpg')).path,
          takenAt: DateTime(2026, 10, 20, 11, 0, 0),
        ),
      ];

      // app.dart 启动流程：先消费 pending（读后即清），再把归属交给恢复。
      final pending = await prefs.takePendingSession();
      expect(pending, isNotNull);
      await recoverPendingCameraSession(
        got,
        pending!.projectId,
        pending.launchedAt,
      );

      final rows = await db.select(db.photos).get();
      expect(rows, hasLength(1), reason: '被杀会话的照片必须补收入库');
      expect(
        DateTime.fromMillisecondsSinceEpoch(rows.single.takenAt),
        DateTime(2026, 10, 20, 11, 0, 0),
      );
      // 「读后即清」：恢复只发生一次，不会被下一次启动重复触发。
      expect(await prefs.takePendingSession(), isNull);
    });
  });

  testWidgets('正常会话收完图：挂起标记由 sweep 收尾清（被杀窗口内保留）',
      (tester) async {
    // v0.24.9 的反面 + v0.24.11 的新语义：sweep 在跑期间被杀风险窗口
    // 还没关（相机可能还在写盘），挂起标记必须**保留**给恢复用；
    // 收尾推送（isFinal）到达才算会话真正结束，此刻才清。
    final prefs = CameraPreferences();
    // isFinal 会顺带结束相机批次（读 captureRepositoryProvider），
    // 必须挂与真实装配同构的 override，否则会去开真库。
    final ref = await warmFullRef(tester);
    await tester.runAsync(() async {
      final shot = await makeShot('normal.jpg');
      fake.shots = [
        SystemSessionShot(
          path: shot.path,
          takenAt: DateTime(2026, 10, 20, 11, 5, 0),
        ),
      ];
      // 真实 Native 首批非空即启动 sweep；测试桩要如实模拟。
      fake.sweeping = true;

      final (outcome, ids, shotCount) = await runSystemCameraSession(
        ref: ref,
        projectId: projectId,
        svc: svc,
      );
      expect(outcome, SystemShotOutcome.shot);
      expect(ids, hasLength(1));
      expect(shotCount, 1);
      expect(await prefs.takePendingSession(), isNotNull,
          reason: 'sweep 窗口内挂起标记必须保留（收图中途被杀要靠它恢复）');

      // sweep 收尾：挂起标记 + 已入库登记一起清
      await handleLateShots(
          ref, const SystemLateShots(shots: [], isFinal: true));
      expect(await prefs.takePendingSession(), isNull,
          reason: 'isFinal = 会话真正结束，挂起标记此刻才清');
    });
  });

  // ═══════════════════════════════════════════════════════════════
  // v0.24.11 渐进式收图（首批快交 + sweep 晚到推送）
  // ═══════════════════════════════════════════════════════════════

  testWidgets('晚批 ingest：sweep 推送的照片进同一批次、seq 不撞、收尾清登记',
      (tester) async {
    // 渐进式收图的核心钉子：首批交回即开始入库，相机还在写的照片由
    // sweep 推送进来。晚批服务是另建实例 —— seq 与批次必须和首批无缝。
    SharedPreferences.setMockInitialValues({});
    final prefs = CameraPreferences();
    final ref = await warmFullRef(tester);
    await tester.runAsync(() async {
      final a = await makeShot('late_a.jpg');
      final b = await makeShot('late_b.jpg');
      fake.shots = [
        SystemSessionShot(
            path: a.path, takenAt: DateTime(2026, 10, 21, 9, 0, 1)),
        SystemSessionShot(
            path: b.path, takenAt: DateTime(2026, 10, 21, 9, 0, 2)),
      ];
      fake.sweeping = true;
      final (outcome, ids, shotCount) = await runSystemCameraSession(
        ref: ref,
        projectId: projectId,
        svc: svc,
      );
      expect(outcome, SystemShotOutcome.shot);
      expect(ids, hasLength(2));
      expect(shotCount, 2);

      // sweep 推送一批晚到照片（1 张新的）
      final c = await makeShot('late_c.jpg', width: 16, height: 16);
      await handleLateShots(
        ref,
        SystemLateShots(shots: [
          SystemSessionShot(
              path: c.path, takenAt: DateTime(2026, 10, 21, 9, 0, 3)),
        ]),
      );

      final rows = await db.select(db.photos).get();
      expect(rows, hasLength(3), reason: '晚到照片必须兜底入库');
      expect(rows.map((p) => p.seq).toSet(), hasLength(3),
          reason: '首批与晚批共用串行链，seq 不许撞');
      expect(rows.map((p) => p.sessionId).toSet(), hasLength(1),
          reason: '晚到照片进同一批次（5 分钟续接窗口）');
      expect(
        rows.map((p) => DateTime.fromMillisecondsSinceEpoch(p.takenAt)),
        contains(DateTime(2026, 10, 21, 9, 0, 3)),
        reason: '晚到照片的 DATE_TAKEN 覆盖要生效',
      );

      // 收尾推送（isFinal）：清会话归属 + 登记表
      await handleLateShots(
          ref, const SystemLateShots(shots: [], isFinal: true));
      expect(await prefs.takeIngestedSessionPaths(), isEmpty,
          reason: '收尾必须清已入库登记，否则恢复路径会对老照片误过滤');
    });
  });

  testWidgets('修复路径：sweep 报大小变了 → 重拷覆盖，不重复入库', (tester) async {
    // 渐进式收图唯一的数据风险：首批交早了，相机后来把这张补写完
    // （文件变大）。修复 = 覆盖项目里的原图 + 修 bytes，绝不能再插一行。
    SharedPreferences.setMockInitialValues({});
    final ref = await warmFullRef(tester);
    await tester.runAsync(() async {
      final a = await makeShot('fix_a.jpg');
      fake.shots = [
        SystemSessionShot(
            path: a.path, takenAt: DateTime(2026, 10, 21, 9, 5, 1)),
      ];
      fake.sweeping = true;
      final (outcome, ids, _) = await runSystemCameraSession(
        ref: ref,
        projectId: projectId,
        svc: svc,
      );
      expect(outcome, SystemShotOutcome.shot);
      expect(ids, hasLength(1));

      // 相机把同一张补写完：源文件内容变大（模拟半成品 → 完整 JPEG）
      final bigger = await makeShot('fix_a.jpg', width: 40, height: 40);
      final newBytes = await bigger.readAsBytes();

      await handleLateShots(
        ref,
        SystemLateShots(shots: [
          SystemSessionShot(
            path: a.path,
            takenAt: DateTime(2026, 10, 21, 9, 5, 1),
            changed: true,
          ),
        ]),
      );

      final rows = await db.select(db.photos).get();
      expect(rows, hasLength(1), reason: '修复是覆盖不是再插一行');
      expect(rows.single.id, ids.single);
      final projBytes = await File(rows.single.filePath).readAsBytes();
      expect(projBytes, newBytes, reason: '项目里的原图必须换成相机补写后的完整版');
      expect(rows.single.bytes, newBytes.length, reason: '媒体信息 bytes 同步修正');
    });
  });

  testWidgets('首批 ingest 进度回调：onProgress 逐张上报 (已处理, 总数)',
      (tester) async {
    // 照片页进度卡的数据源：没这个回调，卡片就只剩转圈没有数字。
    final ref = await warmRef(tester);
    await tester.runAsync(() async {
      final a = await makeShot('prog_a.jpg');
      final b = await makeShot('prog_b.jpg');
      final c = await makeShot('prog_c.jpg');
      fake.shots = [
        SystemSessionShot(
            path: a.path, takenAt: DateTime(2026, 10, 21, 9, 10, 1)),
        SystemSessionShot(
            path: b.path, takenAt: DateTime(2026, 10, 21, 9, 10, 2)),
        SystemSessionShot(
            path: c.path, takenAt: DateTime(2026, 10, 21, 9, 10, 3)),
      ];
      final records = <(int, int)>[];
      final (outcome, ids, shotCount) = await runSystemCameraSession(
        ref: ref,
        projectId: projectId,
        svc: svc,
        onProgress: (ingested, total) => records.add((ingested, total)),
      );
      expect(outcome, SystemShotOutcome.shot);
      expect(ids, hasLength(3));
      expect(shotCount, 3);
      expect(records, isNotEmpty, reason: '3 张的批次必须至少上报一次进度');
      expect(records.every((r) => r.$2 == 3), isTrue,
          reason: '总数恒等于原生收图张数');
      expect(records.last.$1, 3, reason: '最后一次上报 = 全部处理完');
      // 逐张递增（并发 ingest 完成有先后，但计数只增不减）
      final ingestedSeq = records.map((r) => r.$1).toList();
      expect(ingestedSeq, ingestedSeq.toList()..sort());
    });
  });

  testWidgets('sweep 期间被杀：恢复按已入库路径过滤，不重复入库', (tester) async {
    // 双保险钉子：首批已入库的路径持久化在 SP，恢复的全量重收要先滤掉
    // 它们 —— 否则「收图中途被杀 → 重启恢复」会把早批照片存两遍。
    SharedPreferences.setMockInitialValues({});
    final ref = await warmFullRef(tester);
    await tester.runAsync(() async {
      final a = await makeShot('kill_a.jpg');
      final c = await makeShot('kill_c.jpg', width: 16, height: 16);
      fake.shots = [
        SystemSessionShot(
            path: a.path, takenAt: DateTime(2026, 10, 21, 9, 15, 1)),
      ];
      final (outcome, ids, _) = await runSystemCameraSession(
        ref: ref,
        projectId: projectId,
        svc: svc,
      );
      expect(outcome, SystemShotOutcome.shot);
      expect(ids, hasLength(1));
      // unawaited 的 SP 登记要落盘（内存 mock，几十毫秒足够）
      await Future<void>.delayed(const Duration(milliseconds: 150));

      // 进程被杀重启：原生全量重收（含已入库的 a + 晚到的 c）
      fake.recoveryShots = [
        SystemSessionShot(
            path: a.path, takenAt: DateTime(2026, 10, 21, 9, 15, 1)),
        SystemSessionShot(
            path: c.path, takenAt: DateTime(2026, 10, 21, 9, 15, 2)),
      ];
      final recovered = await recoverPendingCameraSession(
        ref,
        projectId,
        DateTime.now(),
      );

      expect(recovered, 1, reason: '只有晚到的 c 需要补收');
      final rows = await db.select(db.photos).get();
      expect(rows, hasLength(2), reason: '已入库的 a 不得重复');
      final takenAts =
          rows.map((p) => DateTime.fromMillisecondsSinceEpoch(p.takenAt));
      expect(takenAts, containsAll(<DateTime>[
        DateTime(2026, 10, 21, 9, 15, 1),
        DateTime(2026, 10, 21, 9, 15, 2),
      ]));
    });
  });

  testWidgets('照片页进度卡：内置相机模式不弹卡直接放行', (tester) async {
    // 设置里选内置相机的用户照旧走全屏采集页 —— 进度卡弹了反而挡路。
    SharedPreferences.setMockInitialValues({'camera.capture_mode': 'builtin'});
    expect(await CameraPreferences().captureMode(), CameraCaptureMode.builtin);
    late WidgetRef got;
    BuildContext? ctx;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          systemCameraServiceProvider.overrideWithValue(fake),
          appDatabaseProvider.overrideWithValue(db),
          galleryServiceProvider.overrideWithValue(gallery),
        ],
        child: MaterialApp(
          home: Builder(
            builder: (context) {
              ctx = context;
              return Consumer(
                builder: (context, r, _) {
                  got = r;
                  return const SizedBox.shrink();
                },
              );
            },
          ),
        ),
      ),
    );
    await tester.runAsync(() async {
      final (outcome, ids, shotCount) = await runSystemCameraWithProgress(
        context: ctx!,
        ref: got,
        projectId: projectId,
      );
      expect(outcome, isNull, reason: 'null = 交给调用方 push 全屏采集页');
      expect(ids, isEmpty);
      expect(shotCount, 0);
    });
    expect(fake.sessionCalls, 0, reason: '内置相机模式不能拉起系统相机会话');
  });

  testWidgets('照片页进度卡：系统模式全链收图，首批完成即撤卡', (tester) async {
    SharedPreferences.setMockInitialValues({});
    late WidgetRef got;
    BuildContext? ctx;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          systemCameraServiceProvider.overrideWithValue(fake),
          appDatabaseProvider.overrideWithValue(db),
          galleryServiceProvider.overrideWithValue(gallery),
        ],
        child: MaterialApp(
          home: Builder(
            builder: (context) {
              ctx = context;
              return Consumer(
                builder: (context, r, _) {
                  got = r;
                  return const SizedBox.shrink();
                },
              );
            },
          ),
        ),
      ),
    );
    await tester.runAsync(() async {
      final a = await makeShot('card_a.jpg');
      final b = await makeShot('card_b.jpg');
      fake.shots = [
        SystemSessionShot(
            path: a.path, takenAt: DateTime(2026, 10, 21, 9, 20, 1)),
        SystemSessionShot(
            path: b.path, takenAt: DateTime(2026, 10, 21, 9, 20, 2)),
      ];
      final (outcome, ids, shotCount) = await runSystemCameraWithProgress(
        context: ctx!,
        ref: got,
        projectId: projectId,
      );
      expect(outcome, SystemShotOutcome.shot);
      expect(ids, hasLength(2));
      expect(shotCount, 2);
    });
    // 收尾：让进度卡的晚到订阅与 30s 兜底定时器收掉。
    SystemCameraService.debugPushLateShots(
        const SystemLateShots(shots: [], isFinal: true));
    await tester.pump();
    expect(find.byType(Dialog), findsNothing,
        reason: '首批 ingest 完必须撤卡（晚到照片用 SnackBar 补，不把人关在卡里）');
  });

  testWidgets('照片页：首批推送不当「晚到」——收尾只给「已收下 N 张」确认',
      (tester) async {
    // v0.24.12 起首批也走推送：第一次推送就是首批本身。旧口径把这一批
    // 又报一遍「又收下 N 张晚到」，用户以为同一批照片收了两遍（真机
    // 反馈 2026-10-21：拍 5 张 → 「又收下 5 张」→ 收尾又「晚到 5 张」）。
    SharedPreferences.setMockInitialValues({});
    late WidgetRef got;
    BuildContext? ctx;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          systemCameraServiceProvider.overrideWithValue(fake),
          appDatabaseProvider.overrideWithValue(db),
          galleryServiceProvider.overrideWithValue(gallery),
        ],
        child: MaterialApp(
          // SnackBar 要有 Scaffold 才渲染 —— 进度层走 root messenger。
          home: Scaffold(
            body: Builder(
              builder: (context) {
                ctx = context;
                return Consumer(
                  builder: (context, r, _) {
                    got = r;
                    return const SizedBox.shrink();
                  },
                );
              },
            ),
          ),
        ),
      ),
    );
    await tester.runAsync(() async {
      final a = await makeShot('push_first_a.jpg');
      final b = await makeShot('push_first_b.jpg');
      fake.shots = const [];
      fake.sweeping = true;

      final (outcome, ids, shotCount) = await runSystemCameraWithProgress(
        context: ctx!,
        ref: got,
        projectId: projectId,
      );
      expect(outcome, SystemShotOutcome.collecting);
      expect(ids, isEmpty, reason: '首批经推送交付，这里不该有同步 ids');
      expect(shotCount, 0);

      // 首批推送（2 张）。生产里 app.dart 的常驻订阅负责 ingest，进度层
      // 只记账；测试里两路都驱动，与真实订阅拓扑一致。
      final batch = SystemLateShots(shots: [
        SystemSessionShot(
            path: a.path, takenAt: DateTime(2026, 10, 21, 9, 50, 1)),
        SystemSessionShot(
            path: b.path, takenAt: DateTime(2026, 10, 21, 9, 50, 2)),
      ]);
      SystemCameraService.debugPushLateShots(batch);
      await handleLateShots(got, batch);

      // sweep 收尾（没有真晚到）。
      const finalPush =
          SystemLateShots(shots: [], isFinal: true, totalSeen: 2);
      SystemCameraService.debugPushLateShots(finalPush);
      await handleLateShots(got, finalPush);
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('已收下 2 张照片'), findsOneWidget,
        reason: '收尾给一句确认，别让「正在收图」悬着');
    expect(find.textContaining('又收下'), findsNothing,
        reason: '首批不是晚到 —— 不许出现「又收下 N 张」');
  });

  testWidgets('入库实测对账：推送 3 张只存下 2 张，必须报少片',
      (tester) async {
    // v0.24.15 走查 P0-A：旧口径拿「推送张数」冒充「入库张数」，
    // 复制失败会被算成已收下，「相机 N 张 · 只存下 M 张」永远不触发。
    SharedPreferences.setMockInitialValues({});
    late WidgetRef got;
    BuildContext? ctx;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          systemCameraServiceProvider.overrideWithValue(fake),
          appDatabaseProvider.overrideWithValue(db),
          galleryServiceProvider.overrideWithValue(gallery),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) {
                ctx = context;
                return Consumer(
                  builder: (context, r, _) {
                    got = r;
                    return const SizedBox.shrink();
                  },
                );
              },
            ),
          ),
        ),
      ),
    );
    await tester.runAsync(() async {
      final a = await makeShot('short_a.jpg');
      final b = await makeShot('short_b.jpg');
      fake.shots = const [];
      fake.sweeping = true;
      final (outcome, ids, _) = await runSystemCameraWithProgress(
        context: ctx!,
        ref: got,
        projectId: projectId,
      );
      expect(outcome, SystemShotOutcome.collecting);
      expect(ids, isEmpty, reason: '首批经推送交付，这里不该有同步 ids');

      // 原生推了 3 张，其中 c 这张磁盘上根本不存在（复制必失败）。
      final batch = SystemLateShots(shots: [
        SystemSessionShot(
            path: a.path, takenAt: DateTime(2026, 10, 21, 10, 1, 1)),
        SystemSessionShot(
            path: b.path, takenAt: DateTime(2026, 10, 21, 10, 1, 2)),
        SystemSessionShot(
            path: '${tempDir.path}/short_missing.jpg',
            takenAt: DateTime(2026, 10, 21, 10, 1, 3)),
      ]);
      SystemCameraService.debugPushLateShots(batch);
      await handleLateShots(got, batch);

      const finalPush =
          SystemLateShots(shots: [], isFinal: true, totalSeen: 3);
      SystemCameraService.debugPushLateShots(finalPush);
      await handleLateShots(got, finalPush);

      expect(await db.select(db.photos).get(), hasLength(2));
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(
      find.text('相机 3 张 · 只存下 2 张 · 缺的可在照片库用「从相册导入」补收'),
      findsOneWidget,
      reason: '失败的 1 张必须报出来 —— 拿推送数对账就会说「已收下 3 张」',
    );
  });

  testWidgets('旧场晚到不许干扰本场：提示按 sessionId 过滤', (tester) async {
    // v0.24.15 走查 P0-B：连续补拍两场时，旧场 sweep 的晚到会推过来；
    // 提示层不过滤就会把它当成本场首批，反过来把本场首批报成「晚到」。
    SharedPreferences.setMockInitialValues({});
    late WidgetRef got;
    BuildContext? ctx;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          systemCameraServiceProvider.overrideWithValue(fake),
          appDatabaseProvider.overrideWithValue(db),
          galleryServiceProvider.overrideWithValue(gallery),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) {
                ctx = context;
                return Consumer(
                  builder: (context, r, _) {
                    got = r;
                    return const SizedBox.shrink();
                  },
                );
              },
            ),
          ),
        ),
      ),
    );
    await tester.runAsync(() async {
      fake.shots = const [];
      fake.sweeping = true;
      final (outcome, ids, _) = await runSystemCameraWithProgress(
        context: ctx!,
        ref: got,
        projectId: projectId,
      );
      expect(outcome, SystemShotOutcome.collecting);
      expect(ids, isEmpty, reason: '首批经推送交付，这里不该有同步 ids');

      // 旧场（other-session）的晚到照片推过来 —— 本场提示层必须无视。
      SystemCameraService.debugPushLateShots(const SystemLateShots(
        shots: [SystemSessionShot(path: '/nowhere/old_session.jpg')],
        sessionId: 'other-session',
      ));
      await tester.pump();

      // 本场收尾（0 张）。
      const finalPush = SystemLateShots(
          shots: [], isFinal: true, totalSeen: 0, sessionId: 'test-session');
      SystemCameraService.debugPushLateShots(finalPush);
      await handleLateShots(got, finalPush);
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('又收下'), findsNothing,
        reason: '别的会话的照片不许报成本场「晚到」');
  });

  testWidgets('静默零必须提示：大概率拍了但一张没收到', (tester) async {
    // v0.24.16 走查：原生一轮什么都没收到（媒体库索引慢 / 目录没扫到）
    // 时，旧口径 totalSeen=0 → UI 什么都不提示，用户以为照片进了 App
    // （10-22 真机反馈「照片没进 App 且无任何提示」）。likely=true 时
    // 必须明说「没收到照片」并指补收路径。
    SharedPreferences.setMockInitialValues({});
    late WidgetRef got;
    BuildContext? ctx;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          systemCameraServiceProvider.overrideWithValue(fake),
          appDatabaseProvider.overrideWithValue(db),
          galleryServiceProvider.overrideWithValue(gallery),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) {
                ctx = context;
                return Consumer(
                  builder: (context, r, _) {
                    got = r;
                    return const SizedBox.shrink();
                  },
                );
              },
            ),
          ),
        ),
      ),
    );
    await tester.runAsync(() async {
      fake.shots = const [];
      fake.sweeping = true;
      final (outcome, ids, _) = await runSystemCameraWithProgress(
        context: ctx!,
        ref: got,
        projectId: projectId,
      );
      expect(outcome, SystemShotOutcome.collecting);
      expect(ids, isEmpty);

      // 原生收尾：什么都没看到，但停留时长判定「大概率拍了」。
      const finalPush = SystemLateShots(
        shots: [],
        isFinal: true,
        totalSeen: 0,
        likelyShot: true,
        diag: '媒体库 0/0 张 / 文件系统 0 张',
        sessionId: 'test-session',
      );
      SystemCameraService.debugPushLateShots(finalPush);
      await handleLateShots(got, finalPush);
      // 诊断摘要进「关于」面板（正常路径原生 diag 从此不空）。
      final prefs = CameraPreferences();
      expect(await prefs.sessionDiag(), contains('文件系统 0 张'));
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('没收到照片'), findsOneWidget,
        reason: '大概率拍了却一张没收到 —— 静默等于让用户以为照片进了 App');
  });

  // ═══════════════════════════════════════════════════════════════
  // 2026-10-21：空首批 / 全失败 / 收尾顺序 / 半成品修复
  // ═══════════════════════════════════════════════════════════════

  testWidgets('首批为空但原生 sweep 在跑：collecting 不是 cancelled，晚到照常入库',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = CameraPreferences();
    final ref = await warmFullRef(tester);
    await tester.runAsync(() async {
      fake.shots = const [];
      fake.sweeping = true;

      final (outcome, ids, shotCount) = await runSystemCameraSession(
        ref: ref,
        projectId: projectId,
        svc: svc,
      );
      expect(outcome, SystemShotOutcome.collecting,
          reason: '空首批 + sweep 在跑 ≠ 没拍；按 cancelled 会静默丢照片');
      expect(ids, isEmpty);
      expect(shotCount, 0);
      expect(await prefs.takePendingSession(), isNotNull,
          reason: 'sweep 窗口内挂起标记必须保留');

      // sweep 推来一张晚到照片 —— 归属必须还在，能入库
      final c = await makeShot('late_after_empty.jpg');
      await handleLateShots(
        ref,
        SystemLateShots(shots: [
          SystemSessionShot(
              path: c.path, takenAt: DateTime(2026, 10, 21, 9, 30, 1)),
        ]),
      );
      final rows = await db.select(db.photos).get();
      expect(rows, hasLength(1), reason: '空首批的晚到照片必须兜底入库');

      // 收尾：清标记 + 结束相机批次（一批一组的根基）
      await handleLateShots(ref,
          const SystemLateShots(shots: [], isFinal: true, totalSeen: 1));
      expect(await prefs.takePendingSession(), isNull);
      expect(await capture.findOpenSession(projectId), isNull,
          reason: 'isFinal 必须结束相机批次，否则整个项目永远只有一组');

      // 5 分钟内再拍 → 续接同一批次（不会裂成两组）
      final resumed = await capture.startSession(projectId);
      expect(resumed, rows.single.sessionId);
    });
  });

  testWidgets('首批有照片但全部入库失败：必须报 shot，不许伪装成 cancelled',
      (tester) async {
    final ref = await warmRef(tester);
    await tester.runAsync(() async {
      fake.shots = [
        SystemSessionShot(path: '${tempDir.path}/gone_missing.jpg'),
      ];
      final (outcome, ids, shotCount) = await runSystemCameraSession(
        ref: ref,
        projectId: projectId,
        svc: svc,
      );
      expect(outcome, SystemShotOutcome.shot,
          reason: '相机里确实有 1 张，只是没存下 —— 静默收场等于白拍');
      expect(ids, isEmpty);
      expect(shotCount, 1);
      expect((await db.select(db.photos).get()), isEmpty);
    });
  });

  testWidgets('收尾清理排在修复之后：changed 推送 + 立刻 final 不产生第二行',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final ref = await warmFullRef(tester);
    await tester.runAsync(() async {
      final shot = await makeShot('race_fix.jpg');
      fake.shots = [
        SystemSessionShot(
            path: shot.path, takenAt: DateTime(2026, 10, 21, 9, 40, 1)),
      ];
      fake.sweeping = true;
      final (outcome, ids, _) = await runSystemCameraSession(
        ref: ref,
        projectId: projectId,
        svc: svc,
      );
      expect(outcome, SystemShotOutcome.shot);
      expect(ids, hasLength(1));

      // 相机把同一张补写完（内容更大、EOI 完整）
      final bigger = await makeShot('race_fix.jpg', width: 40, height: 40);
      final newBytes = await bigger.readAsBytes();

      // 不 await 第一批，立刻推 final —— final 必须等修复跑完再清登记，
      // 否则修复找不到 known id，会退化成再插一行。
      final changed = handleLateShots(
        ref,
        SystemLateShots(shots: [
          SystemSessionShot(
            path: shot.path,
            takenAt: DateTime(2026, 10, 21, 9, 40, 1),
            changed: true,
          ),
        ]),
      );
      final fin = handleLateShots(ref,
          const SystemLateShots(shots: [], isFinal: true, totalSeen: 1));
      await Future.wait([changed, fin]);

      final rows = await db.select(db.photos).get();
      expect(rows, hasLength(1), reason: '修复是覆盖，不是再插一行');
      expect(await File(rows.single.filePath).readAsBytes(), newBytes,
          reason: '项目副本必须换成补写后的完整版');
      expect(rows.single.bytes, newBytes.length);
    });
  });

  testWidgets('修复拒绝半成品源：截断 JPEG 不许覆盖已入库的原图',
      (tester) async {
    final ref = await warmFullRef(tester);
    await tester.runAsync(() async {
      final shot = await makeShot('trunc_src.jpg');
      fake.shots = [
        SystemSessionShot(
            path: shot.path, takenAt: DateTime(2026, 10, 21, 9, 45, 1)),
      ];
      final (outcome, ids, _) = await runSystemCameraSession(
        ref: ref,
        projectId: projectId,
        svc: svc,
      );
      expect(outcome, SystemShotOutcome.shot);
      final id = ids.single;
      final before = await File((await capture.getPhoto(id))!.filePath)
          .readAsBytes();

      // 造一个"没写完"的源：JPEG 头 + 全零，末尾没有 FFD9
      final truncated = File('${tempDir.path}/trunc_half.jpg');
      await truncated.writeAsBytes(
        const [0xFF, 0xD8, 0, 0, 0, 0, 0, 0],
        flush: true,
      );

      final ok = await svc.recopyPhoto(projectId, id, truncated.path);
      expect(ok, isFalse, reason: '源不完整时必须拒绝修复');
      final after = await File((await capture.getPhoto(id))!.filePath)
          .readAsBytes();
      expect(after, before, reason: '拒绝修复时已入库的原图一个字节都不许动');
    });
  });

  testWidgets('两场会话重叠：旧场晚到照片按 sessionId 归旧项目', (tester) async {
    // 老板现场会「拍一轮 → 回 App 看 → 马上再拍一轮」。旧场 sweep 还在推
    // 晚到照片时，新场可能已经换到另一个项目 —— 必须按 sessionId 归属，
    // 不能写进新场。
    final ref = await warmFullRef(tester);
    await tester.runAsync(() async {
      final projectB = await projects.create(name: '会话B项目');
      final a = await makeShot('sess_a.jpg');
      final b = await makeShot('sess_b.jpg');
      final c = await makeShot('sess_c.jpg');

      fake
        ..sessionId = 'session-A'
        ..sweeping = true
        ..shots = [
          SystemSessionShot(
              path: a.path, takenAt: DateTime(2026, 10, 21, 10, 0, 1)),
        ];
      final (o1, ids1, _) = await runSystemCameraSession(
        ref: ref,
        projectId: projectId,
        svc: svc,
      );
      expect(o1, SystemShotOutcome.shot);
      expect(ids1, hasLength(1));

      fake
        ..sessionId = 'session-B'
        ..shots = [
          SystemSessionShot(
              path: b.path, takenAt: DateTime(2026, 10, 21, 10, 1, 1)),
        ];
      final (o2, ids2, _) = await runSystemCameraSession(
        ref: ref,
        projectId: projectB,
        svc: svc,
      );
      expect(o2, SystemShotOutcome.shot);
      expect(ids2, hasLength(1));

      // A 的晚到照片在 B 开始之后才推过来
      await handleLateShots(
        ref,
        SystemLateShots(sessionId: 'session-A', shots: [
          SystemSessionShot(
              path: c.path, takenAt: DateTime(2026, 10, 21, 10, 0, 2)),
        ]),
      );

      Future<List<Photo>> rowsOf(String pid) =>
          (db.select(db.photos)..where((p) => p.projectId.equals(pid))).get();

      final rowsA = await rowsOf(projectId);
      final rowsB = await rowsOf(projectB);
      expect(rowsA, hasLength(2), reason: 'A 的首批 + A 的晚到 = 2 张');
      expect(rowsB, hasLength(1), reason: 'B 只有自己的首批，旧场晚到不许串进来');
      expect(rowsB.single.id, ids2.single);
    });
  });
}
