/// 系统相机拍照的编排（2026-10-14 v0.22.0「拍照委托系统相机」）。
///
/// 与 `import_actions.dart` 同款分工：拉起系统相机、把结果翻译成结局
/// 在 UI 层；临时路径在服务层（[SystemCameraService.newTempShotPath]，
/// 目录约定是 data 层的事）、ingest 也在服务层
/// （[CaptureService.captureFromFile]）。
library;

import 'dart:async';
import 'dart:io';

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
/// 返回 `(null, [], 0)` = 内置相机模式，调用方 push 全屏采集页；
/// 否则返回系统直拍的完整结局（含 cancelled / noImage / failed，
/// 由调用方决定提示口径），`ids` 仅 shot 时非空，第三项是原生收图张数
/// （见 [runSystemCameraSession] 的 shotCount 说明）。
Future<(SystemShotOutcome?, List<String>, int)> openSystemCameraDirect({
  required WidgetRef ref,
  required String projectId,
}) async {
  // 模式分流：内置相机的用户照旧走全屏采集页。
  var mode = CameraCaptureMode.system;
  try {
    mode = await ref.read(cameraPreferencesProvider).captureMode();
  } catch (_) {}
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

  return runSystemCameraSession(ref: ref, projectId: projectId);
}

/// 会话收图入库（v0.24.9 从 [runSystemCameraSession] 抽出，恢复路径复用）。
///
/// 前置开批次（防并发 startSession 的 `_nextSeq` 竞态，v0.24.4）→
/// 上限 3 并发逐张复制入库 → 返回入库 id（顺序与 [shots] 对齐）。
Future<List<String>> ingestSessionShots({
  required WidgetRef ref,
  required String projectId,
  required List<SystemSessionShot> shots,
  required CaptureService svc,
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
  await Future.wait([
    for (var i = 0; i < shots.length; i++)
      gate.run(() async {
        final s = shots[i];
        try {
          final id = await target.captureFromFile(
            projectId,
            s.path,
            takenAtOverride: s.takenAt,
            move: false,
            galleryMirror: false,
          );
          if (id.isNotEmpty) ids[i] = id;
        } catch (e) {
          // 单张失败不上报整批：继续收剩下的（错误已由
          // captureFromFile 内部走 errorStream 上报）。
          Log.w('Capture', 'session shot failed: ${s.path} :: $e');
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

/// 进程被杀后的连拍会话恢复（v0.24.9）。
///
/// 现象（老板 10-20）：拍照期间 App 在系统相机的后台被杀，按返回回到
/// App 时 Flutter 重启 —— 回到项目列表页、照片也没入库。
///
/// 两份持久化让恢复成为可能：原生记着收图三要素（媒体库基线/起点/
/// 目录集合），Dart 记着这次会话归属哪个项目。恢复 = 原生把收图原样
/// 再跑一遍（照片最终一定在相机目录里，文件系统轮询不依赖内存状态），
/// Dart 走同一条 ingest 链。
///
/// 单张降级路径被杀时原生没有上下文 —— 扫临时目录兜底（EXTRA_OUTPUT
/// 的文件在 gt_temp/，正常往返会移走，留在那儿的都是没入库的）。
Future<void> recoverPendingCameraSession(
  WidgetRef ref,
  String projectId,
  DateTime launchedAt,
) async {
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
    if (shots.isEmpty) return;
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
Future<(SystemShotOutcome, List<String>, int)> runSystemCameraSession({
  required WidgetRef ref,
  required String projectId,
  CaptureService? svc,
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
        return (SystemShotOutcome.cancelled, const <String>[], 0);
      }
      // ingest 抽成 [ingestSessionShots]（v0.24.9）：进程被杀的恢复路径
      // 要走同一条链，不能有两份「前置开批次 + 并发收图」各改各的。
      final CaptureService target = svc;
      final out = await ingestSessionShots(
        ref: ref,
        projectId: projectId,
        shots: shots,
        svc: target,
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
    // 正常走完（拍了、没拍、降级、失败）都清挂起标记 —— 只有「收图中途
    // 进程被杀」时它才留着，给启动恢复用（v0.24.9）。
    try {
      await ref.read(cameraPreferencesProvider).clearPendingSession();
    } catch (_) {}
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
