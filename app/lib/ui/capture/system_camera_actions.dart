/// 系统相机拍照的编排（2026-10-14 v0.22.0「拍照委托系统相机」）。
///
/// 与 `import_actions.dart` 同款分工：拉起系统相机、把结果翻译成结局
/// 在 UI 层；临时路径在服务层（[SystemCameraService.newTempShotPath]，
/// 目录约定是 data 层的事）、ingest 也在服务层
/// （[CaptureService.captureFromFile]）。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/async_limiter.dart';
import '../../core/logger.dart';
import '../../domain/capture/camera_capture_service.dart';
import '../../domain/capture/camera_preferences.dart';
import '../../domain/capture/capture_service.dart';
import '../../domain/capture/system_camera_service.dart';
import 'import_actions.dart' show requestGalleryPermission;

/// 一次系统相机拍照的结局。
enum SystemShotOutcome {
  /// 拍了并入库（id 有效）。
  shot,

  /// 用户在系统相机里返回/取消 —— **静默收场**：不建批次、不计错、
  /// 不提示（用户反悔不是错误，弹提示才是打扰）。
  cancelled,

  /// 系统相机返回 OK 但没给原图（个别 ROM 不尊重 EXTRA_OUTPUT，
  /// 此时 intent 的 data 里只有一张缩略图，取证不够用，宁可不收）。
  noImage,

  /// 启动失败（没有相机 App / 重复启动 / 其他异常）。
  failed,
}

/// 进程级「已启动未回收」状态（方案 D7）。
///
/// App 在系统相机前台时被系统杀掉，Dart 侧调用链随之消失，但临时文件
/// 还在磁盘上。重进采集页时靠这里判断有没有一张「拍了没入库」的。
class SystemCameraLaunch {
  SystemCameraLaunch._();

  static String? pendingPath;
  static DateTime? launchedAt;

  static bool get hasPending => pendingPath != null;

  static void clear() {
    pendingPath = null;
    launchedAt = null;
  }
}

// ─────────────────────────────────────────────────────────────
// 渐进式收图的进程级协调（v0.24.11）
// ─────────────────────────────────────────────────────────────
//
// 原生侧把收图拆「首批 + 后台 sweep」后，Dart 侧多两件事要做：
//   ① 晚到照片的 ingest 兜底（页面可能已经退出，不能挂在页面上）；
//   ② 首批与晚批的 seq 防撞（晚批服务是另建的实例，startSession 时
//      从 DB 读 MAX(seq)+1 —— 不排队会和还在插的首批撞号）。
// 两者都是进程级的，放这个文件顶部由 app.dart 的常驻订阅驱动。

/// 当前正在进行（sweep 还没收尾）的连拍会话归属的项目。
///
/// 晚到推送只有路径没有归属 —— 项目 id 从这里取。sweep 的收尾推送
/// （isFinal）或会话作废（没拍 / 没拉起来）时清空。
String? _activeSessionProjectId;

/// 已入库照片的「原图路径 → 照片 id」登记（v0.24.11）。
///
/// sweep 推「大小变了」的同一条路径时走**修复**（重拷覆盖）而不是
/// 再插一行 —— 渐进式收图唯一的数据风险（首批交早了）由此闭环。
final Map<String, String> _ingestedPaths = {};

/// 会话 ingest 的串行链（首批与所有晚批共用一条）。
///
/// 为什么必须串行：晚批服务另建实例，`startSession` 从 DB 读
/// `MAX(seq)+1`。若早批还没插完，晚批读到的号会撞上早批在用的。
/// 每批 ingest 都挂进这条链，晚批自然排在最慢的早批之后。
Future<void> _lateChain = Future.value();

/// 把一批 ingest 挂进串行链（失败只记日志：链不能断，后面的批次照排）。
///
/// 返回这批的 future —— 调用方（测试 / 恢复路径）可以 await 它来确定
/// 「这批真收完了」，不用睡时长猜。
Future<void> _enqueueIngest(Future<void> Function() body) {
  final run = _lateChain.then((_) => body()).catchError((Object e) {
    Log.w('Capture', 'session ingest chain step failed :: $e');
  });
  _lateChain = run;
  return run;
}

/// 处理原生 sweep 推送的一批晚到照片（v0.24.11）。
///
/// 由 app.dart 常驻订阅 [SystemCameraService.lateShots] 调用 ——
/// **与页面无关**：用户拍完就可能退出页面，晚到照片照样要进项目。
/// 收尾推送（isFinal）只做清理（会话结束标志 + 登记表清空 + 挂起标记）。
/// 返回的 future 在**这批真收完**（或收尾清理完成）后才 resolve ——
/// 调用方要顺序性就 await 它。
Future<void> handleLateShots(WidgetRef ref, SystemLateShots late) async {
  if (late.isFinal) {
    _activeSessionProjectId = null;
    _ingestedPaths.clear();
    try {
      await ref.read(cameraPreferencesProvider).clearIngestedSessionPaths();
    } catch (_) {}
    // sweep 收尾 = 被杀风险窗口关闭，挂起标记此时才清（sweep 在跑期间
    // runSystemCameraSession 故意不清 —— 进程在收图中途被杀要靠它恢复）。
    try {
      await ref.read(cameraPreferencesProvider).clearPendingSession();
    } catch (_) {}
    return;
  }
  if (late.shots.isEmpty) return;
  final projectId = _activeSessionProjectId;
  if (projectId == null) {
    // 没有进行中的会话归属（异常态）—— 丢批。照片仍在相册里，
    // 用户可从「从相册导入」补收。
    Log.w('Capture', 'late shots dropped: no active session '
        '(${late.shots.length} shot(s))');
    return;
  }
  await _enqueueIngest(() => _ingestLateBatch(ref, projectId, late.shots));
}

/// 晚批 ingest（v0.24.11）：新建的/大小变了的两类分开处理。
///
/// 一次性服务、ingest 完不等派生（与首批同口径）；seq 由 [_lateChain]
/// 的串行性保证不撞首批。
Future<void> _ingestLateBatch(
  WidgetRef ref,
  String projectId,
  List<SystemSessionShot> shots,
) async {
  final svc = CameraCaptureService(
    ref.read(captureRepositoryProvider),
    gallery: ref.read(galleryServiceProvider),
    prefs: ref.read(cameraPreferencesProvider),
  );
  try {
    await svc.startSession(projectId);
    for (final s in shots) {
      final known = _ingestedPaths[s.path];
      if (s.changed && known != null) {
        // 修复：首批交回后 sweep 发现大小变了 —— 重拷覆盖 + 重算派生。
        try {
          await svc.recopyPhoto(projectId, known, s.path);
          Log.i('Capture', 'late repair: $known <- ${s.path}');
        } catch (e) {
          Log.w('Capture', 'late repair failed: ${s.path} :: $e');
        }
        continue;
      }
      if (!s.changed && known != null) {
        // 防重叠（v0.24.11）：旧 sweep 被新会话取代后其晚到批次照推，
        // 同一张也会出现在新会话首批里 —— 两路谁先到都只插一行，
        // 后到的复用已入库 id（原生收尾让位见 SystemCameraBridge 的 gen）。
        Log.i('Capture', 'late shot already ingested, reuse: ${s.path}');
        continue;
      }
      try {
        final id = await svc.captureFromFile(
          projectId,
          s.path,
          takenAtOverride: s.takenAt,
          move: false,
          galleryMirror: false,
        );
        if (id.isNotEmpty) {
          _ingestedPaths[s.path] = id;
          // 防御性吞错（与 _ingestBatch 同理）：SP 不可用不许变成
          // 未处理的 async 错误。
          unawaited(ref
              .read(cameraPreferencesProvider)
              .addIngestedSessionPath(s.path)
              .catchError((Object _) {}));
        }
      } catch (e) {
        Log.w('Capture', 'late shot failed: ${s.path} :: $e');
      }
    }
  } finally {
    try {
      await svc.dispose(awaitDerived: false);
    } catch (_) {}
  }
}

/// 启动系统相机拍一张，拍完收进当前采集批次。
///
/// v0.24.2 起为**内部单张路径**：只被 [runSystemCameraSession] 的降级
/// 分支（无读权限 / 会话启动失败）经 [_singleShotAsList] 调用 ——
/// 对外统一入口是 [runSystemCameraSession] / [openSystemCameraDirect]。
///
/// 返回 `(结局, 照片 id)`；id 仅 [SystemShotOutcome.shot] 时有效。
Future<(SystemShotOutcome, String)> _launchAndIngest(
  WidgetRef ref,
  String projectId,
  CaptureService svc,
) async {
  // 临时路径由服务层生成（与项目目录同根 + 与 FileProvider 声明一致）
  final tempPath =
      await ref.read(systemCameraServiceProvider).newTempShotPath();
  SystemCameraLaunch.pendingPath = tempPath;
  SystemCameraLaunch.launchedAt = DateTime.now();

  final sw = Stopwatch()..start();
  try {
    final ok = await ref.read(systemCameraServiceProvider).launch(tempPath);
    if (!ok) return (SystemShotOutcome.cancelled, '');

    // 系统相机回来了。先看文件真落下来了没有 —— 个别 ROM 返回 OK 但不
    // 写 EXTRA_OUTPUT（那种 ROM 的 data 里只有缩略图，这里不用它）。
    final f = File(tempPath);
    if (!f.existsSync() || f.lengthSync() == 0) {
      Log.w('Capture', 'system camera returned no image: $tempPath');
      // 诊断留存（v0.24.10）：华为鸿蒙 + 卓易通等兼容层上，相机桥写不进
      // App 私有目录是典型失败 —— 用户看到的是「拍完确认后照片消失」。
      // 把结果写进「关于」面板的收图诊断，截图即可定位，不用抓日志。
      try {
        await ref
            .read(cameraPreferencesProvider)
            .saveSessionDiag('单张直拍：相机确认后没有落盘（兼容层写不进'
                'App 目录的典型表现）· 建议改用普通 Android 手机拍');
      } catch (_) {}
      return (SystemShotOutcome.noImage, '');
    }

    final id = await svc.captureFromFile(projectId, tempPath);
    if (id.isEmpty) return (SystemShotOutcome.failed, '');
    return (SystemShotOutcome.shot, id);
  } on PlatformException catch (e) {
    Log.w('Capture', 'system camera launch failed: ${e.code} / ${e.message}');
    return (SystemShotOutcome.failed, '');
  } catch (e) {
    Log.e('Capture', 'system camera shot failed', e);
    return (SystemShotOutcome.failed, '');
  } finally {
    SystemCameraLaunch.clear();
    Log.d('Capture', 'system camera roundtrip: ${sw.elapsedMilliseconds}ms');
  }
}

/// 方案 D7 的补救：App 在系统相机前台时被杀 → 重进采集页，磁盘上可能有
/// 一张「拍了但没入库」的照片。有就补收，没有就静默清理。
///
/// 返回补收的照片 id（空 = 没有待收的）。
Future<String> recoverPendingSystemShot({
  required String projectId,
  required CaptureService svc,
}) async {
  final path = SystemCameraLaunch.pendingPath;
  SystemCameraLaunch.clear();
  if (path == null) return '';
  final f = File(path);
  if (!f.existsSync() || f.lengthSync() == 0) return '';
  Log.i('Capture', 'recovering pending system shot: $path');
  return svc.captureFromFile(projectId, path);
}

/// 拍照入口的统一编排（2026-10-14 v0.22.2，老板反馈
/// "经由内置相机到系统相机，整个路径是错误的"）。
///
/// 系统相机模式下**不经过 App 内相机页**：
///   点入口 → 先补收进程被杀留下的待收照片 → 直接拉起系统相机 →
///   拍完 ingest → 返回。全程没有发射台，没有内置相机的壳。
///
/// v0.24.2（老板反馈"拍完一张就退出来系统相机拍照界面"）：
/// 系统相机路径升级为**连拍会话**（[runSystemCameraSession]）——
/// 相机以普通模式拉起，想拍多少拍多少，按返回一次性收图；
/// 会话不可用（无相册读权限 / 原生不支持）时自动退回单张往返。
///
/// v0.24.11：[onProgress] 进度回调（照片页用它驱动进度卡；采集页有
/// 自己的 HUD，传 null 即可）。
///
/// 返回 `(null, [], 0)` = 内置相机模式，调用方 push 全屏采集页；
/// 否则返回系统直拍的完整结局（含 cancelled / noImage / failed，
/// 由调用方决定提示口径），`ids` 仅 shot 时非空，第三项是原生收图张数
/// （见 [runSystemCameraSession] 的 shotCount 说明）。
Future<(SystemShotOutcome?, List<String>, int)> openSystemCameraDirect({
  required WidgetRef ref,
  required String projectId,
  void Function(int ingested, int total)? onProgress,
}) async {
  // 模式分流：内置相机的用户照旧走全屏采集页。
  final mode = await _resolveCaptureMode(ref);
  if (mode == CameraCaptureMode.builtin) {
    return (null, const <String>[], 0);
  }

  // 进程被杀的待收照片：先收（一次性服务），再开新的快门。
  // （只覆盖单张往返模式；连拍会话被杀时基线丢失，照片仍在相册里，
  // 用户可走「从相册导入」补收 —— 见 runSystemCameraSession 注释。）
  try {
    final recoverSvc = CameraCaptureService(
      ref.read(captureRepositoryProvider),
      gallery: ref.read(galleryServiceProvider),
      prefs: ref.read(cameraPreferencesProvider),
    );
    String recovered = '';
    try {
      recovered = await recoverPendingSystemShot(
        projectId: projectId,
        svc: recoverSvc,
      );
    } finally {
      try {
        await recoverSvc.dispose();
      } catch (_) {}
    }
    if (recovered.isNotEmpty) {
      Log.i('Capture', 'entry recovered pending shot: $recovered');
    }
  } catch (e) {
    Log.w('Capture', 'recover at entry failed :: $e');
  }

  return runSystemCameraSession(
    ref: ref,
    projectId: projectId,
    onProgress: onProgress,
  );
}

/// 会话收图入库（v0.24.9 从 [runSystemCameraSession] 抽出，恢复路径复用；
/// v0.24.11 加进度回调、串行链、修复登记）。
///
/// 前置开批次（防并发 startSession 的 `_nextSeq` 竞态，v0.24.4）→
/// 上限 3 并发逐张复制入库 → 返回入库 id（顺序与 [shots] 对齐）。
///
/// [onIngested] 每处理完一张调一次 `(已处理张数, 总张数)` —— UI 的
/// 「正在收图… 已 N 张」进度（v0.24.11：等待期间唯一的确定性反馈）。
Future<List<String>> ingestSessionShots({
  required WidgetRef ref,
  required String projectId,
  required List<SystemSessionShot> shots,
  required CaptureService svc,
  void Function(int ingested, int total)? onIngested,
}) async {
  // 整批挂进串行链（v0.24.11）：晚批要排在本批之后，否则 seq 相撞。
  // 本批失败只记日志不断链（_enqueueIngest 的语义），调用方照常看到错。
  final run = _lateChain.then((_) => _ingestBatch(
        ref: ref,
        projectId: projectId,
        shots: shots,
        svc: svc,
        onIngested: onIngested,
      ));
  _lateChain = run.then((_) {}, onError: (Object e) {
    Log.w('Capture', 'session ingest chain step failed :: $e');
  });
  return run;
}

Future<List<String>> _ingestBatch({
  required WidgetRef ref,
  required String projectId,
  required List<SystemSessionShot> shots,
  required CaptureService svc,
  void Function(int ingested, int total)? onIngested,
}) async {
  // 会话 ingest 前置开批次（v0.24.4）：并发 ingest 时，多张可能
  // 同时看到 _sessionId 为空、都去 startSession —— 两个
  // startSession 并发完成会把 _nextSeq 回写成旧值（后完成的
  // 覆盖先完成的），seq 就有重复风险。这里先开一次（幂等：
  // 命中当前 open 批次，与采集页同批），循环内全部命中
  // _sessionId，无竞态。
  await svc.startSession(projectId);
  // flow analysis 的非空提升不穿透闭包 —— 落一个非空局部给
  // 下面的并发闭包用。
  final CaptureService target = svc;
  // 并发 ingest（v0.24.4，老板反馈「一次拍多张，很久才进 App」）：
  // 串行 copy N 张大图是会话收图的主要耗时；上限 3 并发 ——
  // 现代机 IO 队列吃得下，又不至于把低配机打满。ids 按 shots
  // 顺序回填（与 seq 解耦：seq 保证唯一，先后由 takenAt 说话）。
  final gate = AsyncLimiter(3);
  final ids = List<String?>.filled(shots.length, null);
  var ingested = 0;
  await Future.wait([
    for (var i = 0; i < shots.length; i++)
      gate.run(() async {
        final s = shots[i];
        try {
          // 防重叠（v0.24.11）：上一场 sweep 若还有一批在飞（新会话已
          // 开、旧推送晚到），同一张会同时出现在旧推送与新会话首批里
          // —— 已登记过的路径**复用已入库的 id**，不重复插行；直接跳过
          // 会让 ids 缺员、UI 误报「只存下 M 张」。原生侧 launchSession
          // 会取消旧 sweep，这里是最后一道闸。
          final known = _ingestedPaths[s.path];
          if (known != null && !s.changed) {
            Log.i('Capture', 'session shot already ingested, reuse: ${s.path}');
            ids[i] = known;
            ingested++;
            onIngested?.call(ingested, shots.length);
            return;
          }
          final id = await target.captureFromFile(
            projectId,
            s.path,
            takenAtOverride: s.takenAt,
            move: false,
            galleryMirror: false,
          );
          if (id.isNotEmpty) {
            ids[i] = id;
            // 登记原路径 → 照片 id：sweep 若推「大小变了」的同一条
            // 路径，走修复（重拷）而不是再插一行（v0.24.11）。
            _ingestedPaths[s.path] = id;
            // 落一份持久化：sweep 期间进程被杀 → 恢复的全量重收按
            // 这个集合过滤，首批不会重复入库（见 recoverPendingCameraSession）。
            // SP 理论上可能不可用（个别 ROM）——失败不能变成未处理的
            // async 错误炸掉进程，吞掉即可（内存登记还在，防重叠不受影响）。
            unawaited(ref
                .read(cameraPreferencesProvider)
                .addIngestedSessionPath(s.path)
                .catchError((Object _) {}));
          }
        } catch (e) {
          // 单张失败不上报整批：继续收剩下的（错误已由
          // captureFromFile 内部走 errorStream 上报）。
          Log.w('Capture', 'session shot failed: ${s.path} :: $e');
        } finally {
          // finally 里计数：失败的也往前走，进度条不会卡在 N-1。
          ingested++;
          onIngested?.call(ingested, shots.length);
        }
      }),
  ]);
  final out = ids.whereType<String>().toList();
  if (out.length != shots.length) {
    Log.w('Capture', 'session ingest incomplete: '
        'native=${shots.length} stored=${out.length}');
  }
  return out;
}

/// 进程被杀后的连拍会话恢复（v0.24.9；v0.24.11 加已入库过滤）。
///
/// 现象（老板 10-20）：拍照期间 App 在系统相机的后台被杀，按返回回到
/// App 时 Flutter 重启 —— 回到项目列表页、照片也没入库。
///
/// 两份持久化让恢复成为可能：原生记着收图三要素（媒体库基线/起点/
/// 目录集合），Dart 记着这次会话归属哪个项目。恢复 = 原生把收图原样
/// 再跑一遍（照片最终一定在相机目录里，文件系统轮询不依赖内存状态），
/// Dart 走同一条 ingest 链。
///
/// v0.24.11：渐进式收图下，被杀时首批可能已入库（sweep 还在跑）——
/// 原生全量重收会把它们再收一遍。用 [_kIngestedPaths] 持久化集合过滤
/// 「已入库路径」，恢复只补没收的那部分（读后即清）。
///
/// 单张降级路径被杀时原生没有上下文 —— 扫临时目录兜底（EXTRA_OUTPUT
/// 的文件在 gt_temp/，正常往返会移走，留在那儿的都是没入库的）。
/// 进程被杀后的待收会话恢复（v0.24.9）。
///
/// 返回本次补收入库的张数（0 = 没有可收的）—— 调用方（app.dart）据此
/// 给用户一个「照片补回来了」的可见反馈，别让恢复静默发生。
Future<int> recoverPendingCameraSession(
  WidgetRef ref,
  String projectId,
  DateTime launchedAt,
) async {
  var recovered = 0;
  try {
    final recovery = await ref.read(systemCameraServiceProvider).recoverSession();
    if (recovery.diag.isNotEmpty) {
      try {
        await ref.read(cameraPreferencesProvider).saveSessionDiag(recovery.diag);
      } catch (_) {}
    }
    var shots = recovery.shots;
    if (shots.isEmpty && !recovery.hasContext) {
      shots = await ref
          .read(systemCameraServiceProvider)
          .recentTempShots(launchedAt);
    }
    if (shots.isEmpty) return 0;
    // v0.24.11：过滤已入库的（sweep 期间被杀 → 全量重收会重复）。
    final done = await ref.read(cameraPreferencesProvider).takeIngestedSessionPaths();
    if (done.isNotEmpty) {
      final before = shots.length;
      shots = shots.where((s) => !done.contains(s.path)).toList();
      Log.i('Capture', 'recovery filter: $before -> ${shots.length} '
          '(${before - shots.length} already ingested)');
    }
    if (shots.isEmpty) return 0;
    final svc = CameraCaptureService(
      ref.read(captureRepositoryProvider),
      gallery: ref.read(galleryServiceProvider),
      prefs: ref.read(cameraPreferencesProvider),
    );
    try {
      final ids = await ingestSessionShots(
        ref: ref,
        projectId: projectId,
        shots: shots,
        svc: svc,
      );
      recovered = ids.length;
      if (ids.isNotEmpty) {
        Log.i('Capture', 'recovered ${ids.length}/${shots.length} shot(s) '
            'after process death into $projectId');
      }
    } finally {
      try {
        await svc.dispose(awaitDerived: false);
      } catch (_) {}
    }
  } catch (e) {
    Log.w('Capture', 'pending session recovery failed :: $e');
  }
  return recovered;
}

/// 连拍会话（2026-10-15 v0.24.2，老板反馈"拍完一张就退出来系统相机"）。
///
///   拉起系统相机（普通模式，想拍多少拍多少）→ 用户按返回 →
///   原生按媒体库增量收图 → Dart 逐张**复制**入库（一个相机批次，
///   与连拍/单拍同批次语义；不写相册镜像 —— 照片本来就在相册里）。
///
/// 降级路径（都在本函数内消化，调用方无感）：
///  · 没有相册读权限（收图靠它）→ 退回单张往返 [runSystemCameraShot]；
///  · 原生 `NO_CAMERA_APP` / `MEDIA_QUERY_FAILED` 等会话启动失败 →
///    同样退回单张往返（单张走 EXTRA_OUTPUT，不需要读权限）。
///
/// 返回 `(结局, 入库照片 id 列表)`：shot 时 ids 非空（≥1，含降级单张）；
/// cancelled = 一张都没拍就返回了（静默收场）；failed = 两条路都没走通。
///
/// v0.24.5 追加第三项 `shotCount` = 原生媒体库增量拿到的张数。用途：
/// 真机复测「拍 3 张只存 1 张」时，光看 ids 无法判断丢的是「原生没收
/// 到」还是「收图入库失败」。两者不等时 UI 必须**明说**「相机 N 张、
/// 只存下 M 张，缺的可在相册补收」—— 照片躺在系统相册而 App 里没有，
/// 现场等于白拍，用户不知道就等于没拍。
///
/// v0.24.11 渐进式收图：返回的 ids 是**首批**（原生文件稳定 800ms 即
/// 交回的那批）；相机若还在写盘，晚到的照片由 sweep 经
/// [SystemCameraService.lateShots] 推送、[handleLateShots] 兜底入库 ——
/// 与页面是否还在无关。因此 shotCount > ids.length **不再等于丢张**：
/// 最终对账要等 sweep 收尾（isFinal）后才能下结论，UI 文案见
/// capture_page / organize_page 的处理。
///
/// [onProgress] 首批 ingest 的逐张进度 `(已处理, 总数)`。
Future<(SystemShotOutcome, List<String>, int)> runSystemCameraSession({
  required WidgetRef ref,
  required String projectId,
  CaptureService? svc,
  void Function(int ingested, int total)? onProgress,
}) async {
  CameraCaptureService? owned;
  if (svc == null) {
    owned = CameraCaptureService(
      ref.read(captureRepositoryProvider),
      gallery: ref.read(galleryServiceProvider),
      prefs: ref.read(cameraPreferencesProvider),
    );
    svc = owned;
  }
  // sweep 是否在跑（v0.24.11）：跑了就不能清会话归属 —— 晚到推送
  // 还要靠它把照片送进这个项目。
  var sweepRunning = false;
  try {
    // 会话收图的前提是能读媒体库。没有就退回单张 —— 单张走
    // EXTRA_OUTPUT 文件直收，不需要读权限，永远可用。
    var canRead = false;
    try {
      canRead = await requestGalleryPermission(ref);
    } catch (_) {}
    if (!canRead) {
      Log.w('Capture', 'session fallback: no gallery read permission');
      return _singleShotAsList(ref, projectId, svc);
    }

    try {
      // ⚠️ 挂起标记**先写**（v0.24.9）：invoke 的 future 要等收图完成才
      // 回来，被杀发生在等的窗口里 —— 写晚了就等于没写。原生侧同时在
      // launchSession 成功时持久化收图三要素，两边合起来才可恢复。
      try {
        await ref.read(cameraPreferencesProvider).savePendingSession(projectId);
      } catch (_) {}
      // 会话归属先记（v0.24.11）：sweep 的晚到推送只有路径，项目 id
      // 从这取。launchSession 抛错（没拉起来）时下面 finally 清掉。
      _activeSessionProjectId = projectId;
      final (shots, diag) =
          await ref.read(systemCameraServiceProvider).launchSession();
      // 诊断留存：现场再出现「少存」，用户截图「关于」面板即可定位，
      // 不用抓 logcat（这是 v0.24.4/0.24.5 两次返工换来的）。
      if (diag.isNotEmpty) {
        try {
          await ref.read(cameraPreferencesProvider).saveSessionDiag(diag);
        } catch (_) {}
      }
      if (shots.isEmpty) {
        // 原生带收集窗口后仍为空 = 用户真的一张没拍就返回了 ——
        // 静默收场，不建批次（空批次会在 5 分钟窗里被续上，添乱）。
        // 没有 sweep 在跑，清掉会话归属。
        _activeSessionProjectId = null;
        return (SystemShotOutcome.cancelled, const <String>[], 0);
      }
      // 首批非空 = 原生 sweep 已在后台启动（v0.24.11）—— 之后无论
      // ingest 成败，晚到推送都要能进这个项目。
      sweepRunning = true;
      // ingest 抽成 [ingestSessionShots]（v0.24.9）：进程被杀的恢复路径
      // 要走同一条链，不能有两份「前置开批次 + 并发收图」各改各的。
      final CaptureService target = svc;
      final out = await ingestSessionShots(
        ref: ref,
        projectId: projectId,
        shots: shots,
        svc: target,
        onIngested: onProgress,
      );
      return (
        out.isEmpty ? SystemShotOutcome.cancelled : SystemShotOutcome.shot,
        out,
        shots.length,
      );
    } on PlatformException catch (e) {
      // 会话拉不起来（NO_CAMERA_APP / MEDIA_QUERY_FAILED / 双启）——
      // 退回单张往返，别让升级把人拍个精光。
      Log.w('Capture', 'session launch failed, fallback to single: '
          '${e.code} / ${e.message}');
      return _singleShotAsList(ref, projectId, svc);
    }
  } catch (e) {
    Log.e('Capture', 'system camera session failed', e);
    return (SystemShotOutcome.failed, const <String>[], 0);
  } finally {
    if (owned != null) {
      try {
        // v0.24.4：一次性会话服务**不等派生**（缩略图/指纹）——
        // 收完图立刻回 App（老板反馈「一次拍多张，很久才进 App」）。
        // 派生是独立 future，dispose 返回后继续跑完并落库（DB 更新
        // 触发整理页流查询自动刷新）；万一半路中断，backfillThumbnails /
        // backfillHashes 在整理页兜底。
        await owned.dispose(awaitDerived: false);
      } catch (_) {}
    }
    // 没有 sweep 在跑（没拍 / 没拉起来 / 权限就没给）才清会话归属；
    // sweep 在跑时由收尾推送（isFinal）清 —— 提前清了晚到照片就丢归属。
    if (!sweepRunning) _activeSessionProjectId = null;
    // 正常走完（拍了、没拍、降级、失败）都清挂起标记 —— 只有「收图中途
    // 进程被杀」时它才留着，给启动恢复用（v0.24.9）。
    // ⚠️ v0.24.11：sweep 在跑时**不能**清原生侧的持久化上下文（清了进程
    // 被杀就恢复不出晚到部分）—— 原生 sweep 收尾时自己会清，Dart 侧
    // 提前清只会让「恢复」与「sweep」两头落空。所以这里也看 sweepRunning。
    if (!sweepRunning) {
      try {
        await ref.read(cameraPreferencesProvider).clearPendingSession();
      } catch (_) {}
    }
  }
}

/// 当前相机模式。读失败按系统相机兜底（与 openSystemCameraDirect 的
/// 历史口径一致：偏好读不出来时按升级后的默认路径走）。
Future<CameraCaptureMode> _resolveCaptureMode(WidgetRef ref) async {
  try {
    return await ref.read(cameraPreferencesProvider).captureMode();
  } catch (_) {
    return CameraCaptureMode.system;
  }
}

/// 单张往返包一层列表返回（降级路径共用）。
///
/// v0.24.5：单张路径不存在「收到多张」的概念，shotCount 直接等于
/// 入库张数（UI 的「收到 N 张 = 只存下 M 张」提示对它天然不触发）。
Future<(SystemShotOutcome, List<String>, int)> _singleShotAsList(
  WidgetRef ref,
  String projectId,
  CaptureService svc,
) async {
  final (outcome, id) = await _launchAndIngest(ref, projectId, svc);
  final ids = id.isEmpty ? const <String>[] : <String>[id];
  return (outcome, ids, ids.length);
}

// ─────────────────────────────────────────────────────────────
// 带进度卡的系统相机拍照（v0.24.11，照片页 / 组内补拍入口）
// ─────────────────────────────────────────────────────────────

/// 进度卡的阶段文案（与采集页 HUD 同口径，两处不能各说各话）。
enum _ProgressPhase { opening, backHint, slowHint, ingesting }

/// 带进度卡的系统相机拍照（v0.24.11）。
///
/// 为什么需要：照片页（整理页）原来**干等** [openSystemCameraDirect]
/// 返回 —— 收图 + ingest 那几秒里界面毫无变化，老板反馈「等很久，
/// 以为拍照失败了」。采集页有常驻 HUD，照片页没有，就在这层补一张
/// **不可取消**的进度卡：
///   · 文案阶段与采集页 HUD 同口径：打开相机 → 提示按返回 → 等相机
///     保存 → 收图中已 N 张；
///   · 首批 ingest 完就撤卡（sweep 可能还在后台推晚到照片，那些用
///     SnackBar 补一句，不把人关在卡里）。
///
/// 返回结构与 [openSystemCameraDirect] 一致（null = 内置相机模式，
/// 调用方照旧 push 全屏采集页）。
Future<(SystemShotOutcome?, List<String>, int)> runSystemCameraWithProgress({
  required BuildContext context,
  required WidgetRef ref,
  required String projectId,
}) async {
  // messenger 先取（模式判定是个 await，之后再用 context 会触发
  // use_build_context_synchronously）。
  final messenger = ScaffoldMessenger.of(context);
  // 内置相机模式不弹卡（那批用户要走全屏采集页，弹卡反而挡住路）——
  // 与 [openSystemCameraDirect] 同口径先判模式，失败按系统相机兜底。
  if (await _resolveCaptureMode(ref) == CameraCaptureMode.builtin) {
    return (null, const <String>[], 0);
  }
  // 判定期间页面可能已被销毁（极端：用户立刻返回）—— 没人看卡就别拍。
  if (!context.mounted) {
    return (SystemShotOutcome.cancelled, const <String>[], 0);
  }
  var ingested = 0;
  var total = 0;
  var lateCount = 0;
  var phase = _ProgressPhase.opening;
  final state = ValueNotifier<(String, int, int)>(
    ('正在打开系统相机…', 0, 0),
  );

  void refresh() {
    if (ingested > 0) {
      state.value = ('正在收图… 已 $ingested 张', ingested, total);
    }
  }

  // 晚到照片的 SnackBar 补充（进度卡撤了它们才到，见函数注释）。
  final lateSub = SystemCameraService.lateShots.listen((l) {
    if (l.isFinal) {
      if (lateCount > 0) {
        try {
          messenger.showSnackBar(
            SnackBar(
              content: Text('又收下 $lateCount 张晚到的照片'),
              duration: const Duration(seconds: 2),
            ),
          );
        } catch (_) {}
      }
      return;
    }
    lateCount += l.shots.length;
    try {
      messenger.showSnackBar(
        SnackBar(
          content: Text('又收下 ${l.shots.length} 张 · 相机可能还有照片在保存'),
          duration: const Duration(seconds: 2),
        ),
      );
    } catch (_) {}
  });

  // 阶段文案定时器：与采集页 HUD 同款时机（2s 提示按返回、5s 明说
  // 相机保存可能偏慢）—— 用户看不到收图过程时，唯一的安抚就是这行字。
  final tBack = Timer(const Duration(seconds: 2), () {
    if (ingested == 0 && phase == _ProgressPhase.opening) {
      phase = _ProgressPhase.backHint;
      state.value = ('拍完请按返回键 · 照片会自动收进 App', 0, 0);
    }
  });
  final tSlow = Timer(const Duration(seconds: 5), () {
    if (ingested == 0 &&
        (phase == _ProgressPhase.opening ||
            phase == _ProgressPhase.backHint)) {
      phase = _ProgressPhase.slowHint;
      state.value = ('正在收照片，请稍候…（相机保存有时偏慢）', 0, 0);
    }
  });

  showDialog<void>(
    context: context, // 上面已做 mounted 守卫，此时用 context 安全。
    barrierDismissible: false,
    builder: (ctx) => PopScope(
      // 收图/ingest 中途不许被人为关掉 —— 关了这批照片就没人收了。
      canPop: false,
      child: Dialog(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 22, 20, 20),
          child: ValueListenableBuilder<(String, int, int)>(
            valueListenable: state,
            builder: (ctx, v, _) => Row(
              children: [
                const SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(strokeWidth: 2.4),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(v.$1, style: Theme.of(ctx).textTheme.titleSmall),
                      if (v.$3 > 0) ...[
                        const SizedBox(height: 4),
                        Text(
                          '已处理 ${v.$2} / ${v.$3} 张',
                          style: Theme.of(ctx).textTheme.bodySmall,
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );

  try {
    return await openSystemCameraDirect(
      ref: ref,
      projectId: projectId,
      onProgress: (i, t) {
        ingested = i;
        total = t;
        if (phase != _ProgressPhase.ingesting) {
          phase = _ProgressPhase.ingesting;
        }
        refresh();
      },
    );
  } finally {
    tBack.cancel();
    tSlow.cancel();
    unawaited(lateSub.cancel());
    state.dispose();
    // 撤卡。页面可能在等待期间被销毁（极端情况）—— 防御式 try。
    try {
      if (context.mounted) Navigator.of(context).pop();
    } catch (_) {}
  }
}
