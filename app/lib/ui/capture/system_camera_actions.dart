/// 系统相机拍照的编排（2026-10-14 v0.22.0「拍照委托系统相机」）。
///
/// 与 `import_actions.dart` 同款分工：拉起系统相机、把结果翻译成结局
/// 在 UI 层；临时路径在服务层（[SystemCameraService.newTempShotPath]，
/// 目录约定是 data 层的事）、ingest 也在服务层
/// （[CaptureService.captureFromFile]）。
library;

import 'dart:async';
import 'dart:io';

// visibleForTesting 由 material.dart 转出（foundation 显式 import 是冗余）。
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

  /// 首批为空，但原生后台 sweep 已在跑（2026-10-21）。
  ///
  /// 与 [cancelled] 的区别：照片可能只是还没写完盘，晚到推送会继续入库。
  /// 调用方必须**保留会话归属与挂起标记**，等 final 再下结论；界面应显示
  /// 「正在收图…」而不是静默/失败。
  collecting,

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

/// 一场系统相机会话的进程级状态（2026-10-21）。
///
/// 为什么按 sessionId 分表：用户 30 秒内连开两场时，旧场的 sweep 还在推
/// 晚到照片；单例 `_activeSessionProjectId` 会让它们写进新场（换项目时
/// 直接串项目）。现在每场会话各自持有归属、已入库登记与 photo 批次 id。
class _SystemSessionState {
  _SystemSessionState(this.projectId, {this.groupId});

  final String projectId;

  /// 组内补拍目标组（2026-10-21）：首批/晚到入库后都要挂回这个组。
  /// null = 普通采集。
  final String? groupId;

  /// 创建时刻：用于清理「旧场被新场取代、永远等不到 final」的残留状态。
  final DateTime createdAt = DateTime.now();

  /// 这场会话在 DB 里的 capture_session id（首批/晚批 startSession 后填）。
  String? captureSessionId;

  /// 原图路径 → 照片 id。sweep 推 changed=true 时走修复而不是再插一行。
  final Map<String, String> ingested = {};

  /// 入库失败的唯一原图路径（v0.24.15）。
  ///
  /// 与 [ingested] 一起构成「入库实测」：UI 的收尾对账只说真话 ——
  /// 推送了 5 张、失败 2 张，就必须提示「只存下 3 张」，
  /// 而不是拿推送数冒充入库数（走查 P0-A）。重试成功后从集合里移除。
  final Set<String> failed = {};
}

/// sessionId → 会话状态。sweep 收尾时只移除自己那一场。
final Map<String, _SystemSessionState> _sessions = {};

/// 测试用：清掉进程级会话状态（单测之间必须隔离）。
@visibleForTesting
void debugResetSystemSessions() => _sessions.clear();

/// 取会话状态；旧原生/测试桩没有 sessionId 时，若只有一场在跑就退给它。
///
/// 生产路径（v0.24.12+ 原生）一定带 sessionId；兜底只服务旧版本/单测。
_SystemSessionState? _resolveSession(String sessionId) {
  final direct = _sessions[sessionId];
  if (direct != null) return direct;
  if (sessionId.isEmpty && _sessions.length == 1) {
    return _sessions.values.first;
  }
  return null;
}

/// 反查状态对应的 key（收尾移除用）。
String? _keyOfSession(_SystemSessionState state) {
  for (final e in _sessions.entries) {
    if (identical(e.value, state)) return e.key;
  }
  return null;
}

/// 广播一场会话的**入库实测进度**（v0.24.15）。
///
/// 只在 [handleLateShots] 里调 —— 它是唯一知道 sessionId 归属的地方。
/// UI 订阅后按 sessionId 过滤：既要真数据，也不能把旧场的照片算进新场。
void _emitProgress(
  _SystemSessionState state, {
  required bool isFinal,
  int? totalSeen,
  bool likelyShot = false,
}) {
  final sid = _keyOfSession(state) ?? '';
  SystemCameraService.emitSessionProgress(SystemSessionProgress(
    sessionId: sid,
    stored: state.ingested.length,
    failed: state.failed.length,
    totalSeen: totalSeen,
    isFinal: isFinal,
    likelyShot: likelyShot,
  ));
}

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
    final state = _resolveSession(late.sessionId);
    final key = state == null ? null : _keyOfSession(state);
    // ⚠️ 2026-10-21：先把排队的晚批/修复跑完，再清登记。
    // 否则 `changed=true` 的修复任务在登记清空之后才执行，
    // 找不到已知 id → 退化成 captureFromFile 再插一行（重复照片）。
    try {
      await _lateChain;
    } catch (_) {}
    if (state == null) {
      // 不认识这场会话（例如旧原生没带 id、或已被清理）：不动任何全局
      // 状态 —— 宁可留一条挂起标记，也不许清掉新会话的恢复上下文。
      Log.w('Capture', 'final for unknown session dropped: '
          '${late.sessionId}');
      return;
    }
    // v0.24.15：收尾前用账本复核失败集 —— 失败的那张可能已被另一路
    // （旧场晚到 / 恢复 / in-flight 让路后对方写成功）补上，不能误报少片。
    if (state.failed.isNotEmpty) {
      for (final p in state.failed.toList()) {
        try {
          final id = await ref
              .read(captureRepositoryProvider)
              .systemShotPhotoId(projectId: state.projectId, sourcePath: p);
          if (id != null) {
            state.ingested[p] = id;
            state.failed.remove(p);
          }
        } catch (_) {}
      }
    }
    // v0.24.16：收尾批的诊断摘要进「关于」面板 —— 正常路径原生 diag
    // 从此不再恒空，现场「少收/没收」截图即可定位（走查 P1-B）。
    if (late.diag.isNotEmpty) {
      try {
        await ref.read(cameraPreferencesProvider).saveSessionDiag(late.diag);
      } catch (_) {}
    }
    // v0.24.15：收尾的入库实测进度必须在**移除状态之前**播出去
    // （_emitProgress 要靠 _sessions 里的 key 找到 sessionId）。
    // UI 用它做「相机 N 张 · 只存下 M 张」的真对账（走查 P0-A）。
    _emitProgress(state,
        isFinal: true, totalSeen: late.totalSeen, likelyShot: late.likelyShot);
    if (key != null) _sessions.remove(key);
    final groupId = state.groupId;
    if (groupId != null) {
      ref.read(organizeRepositoryProvider).unprotectGroup(groupId);
    }
    // 只有**没有别的会话在跑**时才清 SP 登记；两场重叠时清掉等于毁掉
    // 新会话的恢复链路。
    if (_sessions.isEmpty) {
      try {
        await ref.read(cameraPreferencesProvider).clearIngestedSessionPaths();
      } catch (_) {}
    }
    // 挂起标记按 sessionId 精确清：只清自己那场，绝不碰新场。
    // 旧原生/测试桩的推送没带 id 时，用状态表里的 key 兜底（本地
    // `local-` key 说明原生也没 id，按旧标记语义清）。
    final clearId = late.sessionId.isNotEmpty
        ? late.sessionId
        : (key != null && !key.startsWith('local-') ? key : '');
    try {
      await ref
          .read(cameraPreferencesProvider)
          .clearPendingSessionIfSession(clearId);
    } catch (_) {}
    // 只结束**这一场**的 capture_session；不碰可能正在进行的新场。
    final sid = state.captureSessionId;
    if (sid != null) {
      try {
        await ref.read(captureRepositoryProvider).endSession(sid);
        Log.i('Capture', 'camera session ended: $sid (${state.projectId})');
      } catch (e) {
        // 结束失败不影响照片：下一拍 startSession 会续用 open 批次。
        Log.w('Capture', 'end camera session failed :: $e');
      }
    }
    return;
  }
  if (late.shots.isEmpty) return;
  final state = _resolveSession(late.sessionId);
  if (state == null) {
    // 没有这场会话的归属（异常态）—— 丢批。照片仍在相册里，
    // 用户可从「从相册导入」补收。
    Log.w('Capture', 'late shots dropped: unknown session '
        '${late.sessionId} (${late.shots.length} shot(s))');
    return;
  }
  await _enqueueIngest(() => _ingestLateBatch(ref, state, late.shots));
  // 每收完一批就播一次实测进度（UI 的「已收下 N 张」用这个数，不是推送数）。
  _emitProgress(state, isFinal: false);
}

/// 晚批 ingest（v0.24.11）：新建的/大小变了的两类分开处理。
///
/// 一次性服务、ingest 完不等派生（与首批同口径）；seq 由 [_lateChain]
/// 的串行性保证不撞首批。
Future<void> _ingestLateBatch(
  WidgetRef ref,
  _SystemSessionState state,
  List<SystemSessionShot> shots,
) async {
  final projectId = state.projectId;
  final svc = CameraCaptureService(
    ref.read(captureRepositoryProvider),
    gallery: ref.read(galleryServiceProvider),
    prefs: ref.read(cameraPreferencesProvider),
  );
  try {
    await svc.startSession(projectId);
    state.captureSessionId ??= svc.activeSessionId;
    final newIds = <String>[];
    for (final s in shots) {
      var known = state.ingested[s.path];
      if (s.changed && known == null) {
        // 进程重启后内存登记丢了，但账本还记着 photo_id —— 仍走修复。
        try {
          known = await ref
              .read(captureRepositoryProvider)
              .systemShotPhotoId(projectId: projectId, sourcePath: s.path);
          if (known != null) state.ingested[s.path] = known;
        } catch (e) {
          Log.w('Capture', 'ledger lookup failed: ${s.path} :: $e');
        }
      }
      if (s.changed && known != null) {
        // 修复：首批交回后 sweep 发现大小变了 —— 重拷覆盖 + 重算派生。
        try {
          await svc.recopyPhoto(projectId, known, s.path);
          state.failed.remove(s.path);
          Log.i('Capture', 'late repair: $known <- ${s.path}');
        } catch (e) {
          state.failed.add(s.path);
          Log.w('Capture', 'late repair failed: ${s.path} :: $e');
        }
        continue;
      }
      if (!s.changed && known != null) {
        // 防重叠（v0.24.11）：旧 sweep 被新会话取代后其晚到批次照推，
        // 同一张也会出现在新会话首批里 —— 两路谁先到都只插一行，
        // 后到的复用已入库 id（原生收尾让位见 SystemCameraBridge 的 gen）。
        Log.i('Capture', 'late shot already ingested, reuse: ${s.path}');
        // 组内补拍：已入库但可能还没挂组（进程重启后内存登记丢失）。
        if (state.groupId != null) newIds.add(known);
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
          state.ingested[s.path] = id;
          state.failed.remove(s.path);
          if (state.groupId != null) newIds.add(id);
          // 持久化去重已由 captureFromFile 写 system_capture_shots 账本，
          // 不再往 SP 塞路径集合（读改写并发会丢更新）。
        } else {
          // 入库失败（复制失败 / 磁盘满 / DB 写失败）：记进失败集，
          // 收尾对账才能说真话「只存下 M 张」而不是按推送数报成功。
          state.failed.add(s.path);
        }
      } catch (e) {
        state.failed.add(s.path);
        Log.w('Capture', 'late shot failed: ${s.path} :: $e');
      }
    }
    // 组内补拍：晚到/首批照片收完统一挂组（2026-10-21）。
    final groupId = state.groupId;
    if (groupId != null && newIds.isNotEmpty) {
      try {
        await ref
            .read(organizeRepositoryProvider)
            .attachPhotosToGroup(projectId, groupId, newIds);
      } catch (e) {
        Log.w('Capture', 'attach late shots to group failed :: $e');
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
  String? intoGroupId,
  /// 会话身份回调（v0.24.15），见 [runSystemCameraSession]。
  void Function(String sessionId)? onSessionStart,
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
    intoGroupId: intoGroupId,
    onSessionStart: onSessionStart,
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
///
/// 会话状态（[SystemSessionState]）走私有的 [_ingestSessionShots] 通道：
/// 公开签名不暴露进程级内部类型（library_private_types_in_public_api）。
Future<List<String>> ingestSessionShots({
  required WidgetRef ref,
  required String projectId,
  required List<SystemSessionShot> shots,
  required CaptureService svc,
  void Function(int ingested, int total)? onIngested,
}) =>
    _ingestSessionShots(
      ref: ref,
      projectId: projectId,
      shots: shots,
      svc: svc,
      onIngested: onIngested,
    );

Future<List<String>> _ingestSessionShots({
  required WidgetRef ref,
  required String projectId,
  required List<SystemSessionShot> shots,
  required CaptureService svc,
  void Function(int ingested, int total)? onIngested,
  _SystemSessionState? state,
}) async {
  // 整批挂进串行链（v0.24.11）：晚批要排在本批之后，否则 seq 相撞。
  // 本批失败只记日志不断链（_enqueueIngest 的语义），调用方照常看到错。
  final run = _lateChain.then((_) => _ingestBatch(
        ref: ref,
        projectId: projectId,
        shots: shots,
        svc: svc,
        onIngested: onIngested,
        state: state,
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
  _SystemSessionState? state,
}) async {
  // 会话 ingest 前置开批次（v0.24.4）：并发 ingest 时，多张可能
  // 同时看到 _sessionId 为空、都去 startSession —— 两个
  // startSession 并发完成会把 _nextSeq 回写成旧值（后完成的
  // 覆盖先完成的），seq 就有重复风险。这里先开一次（幂等：
  // 命中当前 open 批次，与采集页同批），循环内全部命中
  // _sessionId，无竞态。
  await svc.startSession(projectId);
  state?.captureSessionId ??= svc.activeSessionId;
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
          final known = state?.ingested[s.path];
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
            state?.ingested[s.path] = id;
            state?.failed.remove(s.path);
          } else {
            // 空 id：复制/入库失败，或另一路正在收（in-flight）。
            // 先记失败，收尾时用账本复核（可能已被另一路补上）。
            state?.failed.add(s.path);
          }
        } catch (e) {
          // 单张失败不上报整批：继续收剩下的（错误已由
          // captureFromFile 内部走 errorStream 上报）。
          state?.failed.add(s.path);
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
  // 组内补拍（2026-10-21）：收图入口不再把 ids 带回页面（返回即回 App），
  // 所以首批也要在这里挂组；晚到照片由 _ingestLateBatch 挂。
  final groupId = state?.groupId;
  if (groupId != null && out.isNotEmpty) {
    try {
      await ref
          .read(organizeRepositoryProvider)
          .attachPhotosToGroup(projectId, groupId, out);
    } catch (e) {
      // 组被整理流程调整掉时照片仍在（按批次成组），只记日志。
      Log.w('Capture', 'attach first batch to group failed :: $e');
    }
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
    // 2026-10-21：已入库过滤改走 DB 账本（旧的 SP 路径集合有读改写竞态，
    // 且「先清后收」在恢复失败时会丢信息）。
    final done = await ref
        .read(captureRepositoryProvider)
        .storedSystemPaths(projectId);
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
      // 恢复 = 一次完整收尾：结束这次补收打开的批次（2026-10-21）。
      // 下一拍 5 分钟内仍会 resumable 复活，分组语义不变。
      try {
        await svc.endSession();
      } catch (e) {
        Log.w('Capture', 'end recovered session failed :: $e');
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
  String? intoGroupId,
  /// 会话身份回调（v0.24.15）：拿到本次会话 id 后立即回调。
  ///
  /// UI 层需要它来**过滤推送**：连续补拍两场时，旧场的晚到也会推过来，
  /// 不按 id 过滤就会顶掉新场的首批、把提示报成「晚到」（走查 P0-B）。
  void Function(String sessionId)? onSessionStart,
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
  _SystemSessionState? state;
  String? sessionKey;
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
      final (shots, diag, sweeping, sessionId) =
          await ref.read(systemCameraServiceProvider).launchSession();
      // 会话 id 拿到后补写一次挂起标记（2026-10-21）：两场重叠时，
      // 收尾只能清自己那场的标记，不能清掉新场刚写下的。
      if (sessionId.isNotEmpty) {
        try {
          await ref
              .read(cameraPreferencesProvider)
              .savePendingSession(projectId, sessionId: sessionId);
        } catch (_) {}
      }
      // 诊断留存：现场再出现「少存」，用户截图「关于」面板即可定位，
      // 不用抓 logcat（这是 v0.24.4/0.24.5 两次返工换来的）。
      if (diag.isNotEmpty) {
        try {
          await ref.read(cameraPreferencesProvider).saveSessionDiag(diag);
        } catch (_) {}
      }

      // 会话身份（2026-10-21）：旧原生/测试桩可能为空，给一个本地 key
      // 只为内存分表；真正的跨会话归因依赖原生回传的 id。
      sessionKey = sessionId.isEmpty
          ? 'local-${DateTime.now().microsecondsSinceEpoch}'
          : sessionId;
      state = _SystemSessionState(projectId, groupId: intoGroupId);
      _sessions[sessionKey] = state;
      // 会话身份回传（v0.24.15）：UI 用它过滤推送 / 只认自己的实测进度。
      onSessionStart?.call(sessionKey);
      if (intoGroupId != null) {
        // 补拍目标组保护到 final（页面那层会先释放；计数保护互不干扰）。
        ref.read(organizeRepositoryProvider).protectGroupFromRegroup(
              intoGroupId,
            );
      }
      _pruneStaleSessions(ref);

      if (shots.isEmpty) {
        if (sweeping) {
          // 2026-10-21：首批为空但后台 sweep 在跑 —— 很可能是相机还在
          // 写最后几张（或首批文件尚未完整）。**不能按 cancelled 收场**：
          // 保留会话归属与挂起标记，等晚到推送/收尾对账。
          sweepRunning = true;
          return (SystemShotOutcome.collecting, const <String>[], 0);
        }
        // 没有 sweep：用户真的一张没拍就返回了 —— 静默收场，不建批次
        // （空批次会在 5 分钟窗里被续上，添乱）。
        _sessions.remove(sessionKey);
        state = null;
        sessionKey = null;
        return (SystemShotOutcome.cancelled, const <String>[], 0);
      }
      // 首批非空：原生通常会同时启动 sweep；以原生回传为准（v0.24.11）。
      sweepRunning = sweeping;
      // ingest 抽成 [ingestSessionShots]（v0.24.9）：进程被杀的恢复路径
      // 要走同一条链，不能有两份「前置开批次 + 并发收图」各改各的。
      final CaptureService target = svc;
      final out = await _ingestSessionShots(
        ref: ref,
        projectId: projectId,
        shots: shots,
        svc: target,
        onIngested: onProgress,
        state: state,
      );
      // ⚠️ 2026-10-21：有 shots 就返回 shot（哪怕 out 为空）。
      // 旧实现 `out.isEmpty ? cancelled` 会把"3 张全部复制失败"伪装成
      // "用户没拍" —— 照片页静默、没有下一步，现场等于白拍。
      // 现在调用方能看到 shotCount=3 / ids=0，并按"只存下 0 张"提示。
      return (SystemShotOutcome.shot, out, shots.length);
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
    if (!sweepRunning) {
      // 没有 sweep = 这次往返已经彻底收口（没拍/失败/降级单张）。
      // 只移除**自己那一场**，并只结束自己的 capture_session；两场重叠时
      // 不许碰新场的状态/批次。
      if (sessionKey != null) _sessions.remove(sessionKey);
      final groupId = state?.groupId;
      if (groupId != null) {
        ref.read(organizeRepositoryProvider).unprotectGroup(groupId);
      }
      if (_sessions.isEmpty) {
        try {
          await ref.read(cameraPreferencesProvider).clearPendingSession();
        } catch (_) {}
      }
      final sid = state?.captureSessionId ??
          (state != null ? svc.activeSessionId : null);
      if (sid != null) {
        try {
          await ref.read(captureRepositoryProvider).endSession(sid);
          Log.d('Capture', 'camera session closed after roundtrip: $sid');
        } catch (e) {
          Log.w('Capture', 'close camera session failed :: $e');
        }
      }
    }
  }
}

/// 清掉「被新场取代、永远等不到 final」的残留会话（超过 2 分钟）。
///
/// 旧场 sweep 被 native gen 守卫抑制 final 后，Dart 侧不会再收到收尾 ——
/// 不清理会一直留着归属和 capture_session。这里只做兜底，正常路径
/// 仍然由 isFinal 精确收尾。
void _pruneStaleSessions(WidgetRef ref) {
  final cutoff = DateTime.now().subtract(const Duration(minutes: 2));
  final stale = _sessions.entries
      .where((e) => e.value.createdAt.isBefore(cutoff))
      .toList();
  for (final e in stale) {
    _sessions.remove(e.key);
    final groupId = e.value.groupId;
    if (groupId != null) {
      ref.read(organizeRepositoryProvider).unprotectGroup(groupId);
    }
    final sid = e.value.captureSessionId;
    if (sid != null) {
      unawaited(ref
          .read(captureRepositoryProvider)
          .endSession(sid)
          .catchError((Object err) {
        Log.w('Capture', 'prune stale session failed :: $err');
      }));
    }
    Log.w('Capture', 'stale session pruned: ${e.key}');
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
  String? intoGroupId,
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
  // 本场会话 id（v0.24.15）：推送与进度都按它过滤 —— 连续补拍两场时
  // 旧场的晚到也会推过来，不过滤就会顶掉新场首批、把提示报成「晚到」
  // （走查 P0-B）。
  var mySid = '';

  /// 这条推送是不是**本场**的（旧场 / 未知 id 都不算；空 id 兼容旧原生）。
  bool isMine(String sid) => mySid.isEmpty || sid.isEmpty || sid == mySid;
  var phase = _ProgressPhase.opening;
  var keepLate = false;
  final state = ValueNotifier<(String, int, int)>(
    ('正在打开系统相机…', 0, 0),
  );

  void refresh() {
    if (ingested > 0) {
      state.value = ('正在收图… 已 $ingested 张', ingested, total);
    }
  }

  // 晚到照片的 SnackBar 补充（进度卡撤了它们才到，见函数注释）。
  //
  // ⚠️ 2026-10-21：订阅**不能**在首批返回时就取消 —— sweep 的晚到推送
  // 绝大多数发生在首批之后。这里让它活到 final（或 30s 兜底）。
  StreamSubscription<SystemLateShots>? lateSub;
  StreamSubscription<SystemSessionProgress>? progSub;
  Timer? lateKill;
  var lateDone = false;
  var firstPushSeen = false;
  final lateSubLocal = SystemCameraService.lateShots.listen((l) {
    if (!isMine(l.sessionId)) return;
    if (l.isFinal) {
      // 收尾的**结论**交给 sessionProgress（入库实测）—— 这里只停订阅。
      // 用推送张数下结论会把「复制失败」说成「已收下」（走查 P0-A）。
      lateDone = true;
      lateKill?.cancel();
      unawaited(lateSub?.cancel());
      return;
    }
    if (l.shots.isEmpty) return;
    // 只把**新照片**算进"晚到张数"；changed=true 是对已入库照片的修复，
    // 算进去会让"已收下 N 张"虚高，掩盖真正的少片。
    final newShots = l.shots.where((s) => !s.changed).length;
    if (!firstPushSeen) {
      // 第一批推送 = 首批（v0.24.12 起首批经推送交付）：照片列表本身
      // 就是反馈，不再弹「又收下」。
      firstPushSeen = true;
      return;
    }
    if (newShots > 0) {
      try {
        messenger.showSnackBar(
          SnackBar(
            content: Text('又收下 $newShots 张 · 相机可能还有照片在保存'),
            duration: const Duration(seconds: 2),
          ),
        );
      } catch (_) {}
    }
    // 全是修复（changed=true）的批：静默 —— 修复不打扰用户。
  });
  lateSub = lateSubLocal;

  /// 入库实测进度（v0.24.15）：收尾用它说真话。
  ///
  /// 为什么不能用推送张数：`captureFromFile` 复制/入库失败会返回空，
  /// 推送照样算一张 —— 拿推送数对账，「相机 5 张 · 只存下 3 张」永远
  /// 不触发，少片被伪装成成功（走查 P0-A）。
  progSub = SystemCameraService.sessionProgress.listen((p) {
    if (!isMine(p.sessionId)) return;
    if (!p.isFinal) return;
    lateDone = true;
    lateKill?.cancel();
    unawaited(lateSub?.cancel());
    unawaited(progSub?.cancel());
    final seen = p.totalSeen;
    final short = seen != null && p.stored < seen;
    if (!short && p.stored == 0) {
      // 静默零（v0.24.16）：原生判断「大概率拍了」但一张都没收到 ——
      // 必须明说，不能让用户以为照片进了 App（10-22 真机反馈）。
      if (p.likelyShot) {
        try {
          messenger.showSnackBar(
            const SnackBar(
              content: Text('没收到照片 · 相机里拍的照片仍在系统相册，'
                  '可从「从相册导入」补收'),
              duration: Duration(seconds: 6),
            ),
          );
        } catch (_) {}
      }
      return;
    }
    final msg = short
        ? '相机 $seen 张 · 只存下 ${p.stored} 张'
            ' · 缺的可在照片库用「从相册导入」补收'
        : '已收下 ${p.stored} 张照片';
    try {
      messenger.showSnackBar(
        SnackBar(
          content: Text(msg),
          duration: Duration(seconds: short ? 6 : 2),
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
    final result = await openSystemCameraDirect(
      ref: ref,
      projectId: projectId,
      intoGroupId: intoGroupId,
      // v0.24.15：拿到本场 sessionId —— 推送与实测进度都按它过滤。
      onSessionStart: (sid) => mySid = sid,
      onProgress: (i, t) {
        ingested = i;
        total = t;
        if (phase != _ProgressPhase.ingesting) {
          phase = _ProgressPhase.ingesting;
        }
        refresh();
      },
    );
    // 拍到了（或首批为空但 sweep 在跑）→ 晚到订阅继续活着，等 final。
    keepLate = result.$1 == SystemShotOutcome.shot ||
        result.$1 == SystemShotOutcome.collecting;
    return result;
  } finally {
    tBack.cancel();
    tSlow.cancel();
    if (keepLate && !lateDone) {
      // sweep 上限 30s；到点强制收订阅（final 通常更早到）。
      lateKill = Timer(const Duration(seconds: 30), () {
        unawaited(lateSubLocal.cancel());
        unawaited(progSub?.cancel());
      });
    } else {
      unawaited(lateSubLocal.cancel());
      unawaited(progSub.cancel());
    }
    state.dispose();
    // 撤卡。页面可能在等待期间被销毁（极端情况）—— 防御式 try。
    try {
      if (context.mounted) Navigator.of(context).pop();
    } catch (_) {}
  }
}
