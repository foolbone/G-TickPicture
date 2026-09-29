import 'package:flutter/services.dart';

/// 原生侧拿到的设备画像。
///
/// 这些值 Dart 侧**无从获取**，而它们直接决定"一次能干多少活"：
/// 低配机上按高配参数并发解码 20 张 4000×3000 的图 = 内存峰值翻倍 =
/// 卡顿或 OOM 重启。有了它，并发数 / 分页大小 / 缩略图尺寸都能按机器降级。
class DeviceProfile {
  const DeviceProfile({
    required this.totalMemMB,
    required this.memoryClassMB,
    required this.lowRam,
    required this.cpuCores,
    required this.sdkInt,
  });

  /// 不可用时的保守画像（按中低配处理，宁可保守也不冒险）。
  const DeviceProfile.unknown()
      : totalMemMB = 0,
        memoryClassMB = 0,
        lowRam = false,
        cpuCores = 2,
        sdkInt = 0;

  final int totalMemMB;

  /// 单进程可用内存上限（MB）—— 比 totalMem 更能反映"能开多大缓冲"。
  final int memoryClassMB;

  /// 系统自己判定的低内存设备。
  final bool lowRam;
  final int cpuCores;
  final int sdkInt;
}

/// 一个缩略图任务（原生侧串行执行）。
class ThumbJob {
  const ThumbJob({
    required this.srcPath,
    required this.dstPath,
    required this.longEdge,
    this.quality,
  });

  final String srcPath;
  final String dstPath;
  final int longEdge;

  /// JPEG 质量；null = 原生用默认（78）。
  final int? quality;

  Map<String, Object?> toMap() => {
        'src': srcPath,
        'dst': dstPath,
        'px': longEdge,
        if (quality != null) 'quality': quality,
      };
}

class ThumbResult {
  const ThumbResult({required this.ok, required this.width, required this.height});

  final bool ok;
  final int width;
  final int height;
}

/// `gtick/perf` 通道封装（2026-09-29 全 App 性能排查）。
///
/// 只做两件事：问设备档次、批量生成缩略图。都是"Dart 做不好、原生很便宜"的活。
class PerfBridge {
  const PerfBridge._();

  static const MethodChannel _channel = MethodChannel('gtick/perf');

  /// 设备画像。失败返回 [DeviceProfile.unknown]（保守值，绝不抛）。
  static Future<DeviceProfile> deviceProfile() async {
    try {
      final res = await _channel.invokeMapMethod<String, Object?>('deviceProfile');
      if (res == null) return const DeviceProfile.unknown();
      return DeviceProfile(
        totalMemMB: (res['totalMemMB'] as num?)?.toInt() ?? 0,
        memoryClassMB: (res['memoryClassMB'] as num?)?.toInt() ?? 0,
        lowRam: (res['lowRam'] as bool?) ?? false,
        cpuCores: (res['cpuCores'] as num?)?.toInt() ?? 2,
        sdkInt: (res['sdkInt'] as num?)?.toInt() ?? 0,
      );
    } on PlatformException catch (_) {
      return const DeviceProfile.unknown();
    } catch (_) {
      return const DeviceProfile.unknown();
    }
  }

  /// 批量生成缩略图（原生 inSampleSize 降采样 + RGB_565）。
  ///
  /// **失败返回空列表** —— 调用方据此回退到 Dart isolate 方案，
  /// 缩略图不是关键路径，绝不能因为通道问题让照片入库失败。
  static Future<List<ThumbResult>> makeThumbs(List<ThumbJob> jobs) async {
    if (jobs.isEmpty) return const [];
    try {
      final res = await _channel.invokeListMethod<Object?>(
        'makeThumbs',
        {'jobs': [for (final j in jobs) j.toMap()]},
      );
      if (res == null || res.length != jobs.length) return const [];
      return [
        for (final row in res)
          if (row is Map)
            ThumbResult(
              ok: (row['ok'] as bool?) ?? false,
              width: (row['w'] as num?)?.toInt() ?? 0,
              height: (row['h'] as num?)?.toInt() ?? 0,
            )
          else
            const ThumbResult(ok: false, width: 0, height: 0),
      ];
    } on PlatformException catch (_) {
      return const [];
    } catch (_) {
      return const [];
    }
  }
}
