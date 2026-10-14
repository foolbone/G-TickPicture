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
import '../../core/logger.dart';
import '../../domain/capture/capture_service.dart';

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
/// 返回 `(结局, 照片 id)`；id 仅 [SystemShotOutcome.shot] 时有效。
Future<(SystemShotOutcome, String)> runSystemCameraShot({
  required WidgetRef ref,
  required String projectId,
  required CaptureService svc,
}) async {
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
