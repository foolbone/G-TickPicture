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
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter/widgets.dart';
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
  Future<(List<SystemSessionShot>, String)> launchSession() async {
    sessionCalls++;
    return (shots, '测试桩：媒体库 ${shots.length} 张');
  }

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
  Future<File> makeShot(String name) async {
    final image = img.Image(width: 8, height: 8);
    final f = File('${tempDir.path}${Platform.pathSeparator}$name');
    await f.writeAsBytes(img.encodeJpg(image, quality: 80), flush: true);
    return f;
  }

  /// 挂上 provider override 的 WidgetRef（runSystemCameraSession 的 ref
  /// 只用于读 provider；权限确认在测试平台非 Android/iOS 直接放行，
  /// 无需 mock）。
  Future<WidgetRef> warmRef(WidgetTester tester) async {
    late WidgetRef got;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [systemCameraServiceProvider.overrideWithValue(fake)],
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

  testWidgets('正常会话收完图：挂起标记不残留', (tester) async {
    // 补收机制的反面：正常收尾必须把标记清掉，否则下次启动会对同一个
    // 项目重复补收（照片重复）。
    SharedPreferences.setMockInitialValues({});
    final prefs = CameraPreferences();
    final ref = await warmRef(tester);
    await tester.runAsync(() async {
      final shot = await makeShot('normal.jpg');
      fake.shots = [
        SystemSessionShot(
          path: shot.path,
          takenAt: DateTime(2026, 10, 20, 11, 5, 0),
        ),
      ];

      final (outcome, ids, shotCount) = await runSystemCameraSession(
        ref: ref,
        projectId: projectId,
        svc: svc,
      );
      expect(outcome, SystemShotOutcome.shot);
      expect(ids, hasLength(1));
      expect(shotCount, 1);
      expect(await prefs.takePendingSession(), isNull,
          reason: '正常收尾必须清挂起标记（v0.24.9）');
    });
  });
}
