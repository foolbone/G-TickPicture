import 'dart:async';

import 'package:flutter/services.dart';

import '../model/native_gallery_photo.dart';

/// 「相册选择器」原生服务（2026-09-29「优化从相册选择照片」）。
///
/// 与 [WechatImportService] 同构：只是对 `gtick/gallery` 通道几个新方法的薄封装，
/// 把原生返回的 `Map` 翻译成域模型。纯无状态、单例即可。
///
/// 为什么不用 file_picker：它的系统对话框不支持连选 / 时间定位 / 记忆位置 /
/// 大图预览，而这些是现场取证挑图的高频动作。原生直读 MediaStore +
/// 自建网格 UI 才能把这几点都做出来。
class NativeGalleryService {
  const NativeGalleryService();

  static const MethodChannel _channel = MethodChannel('gtick/gallery');

  /// 相册读取授权状态（进选择器先问这个，别拿查询异常当权限探测）。
  Future<NativeGalleryStatus> galleryStatus() async {
    final res = await _channel.invokeMapMethod<String, Object?>('galleryStatus');
    return NativeGalleryStatus(
      sdkInt: (res?['sdkInt'] as num?)?.toInt() ?? 0,
      granted: (res?['granted'] as bool?) ?? false,
      fullAccess: (res?['fullAccess'] as bool?) ?? false,
    );
  }

  /// 分页查询相册图片，按拍摄时间倒序（[ascending]=true 时正序）。
  ///
  /// [bucket] 非空 = 只看某个相册（顶部下拉）。[limit]/[offset] 用于滚动加载，
  /// 避免一次把整部手机几千张全拉进内存。
  Future<List<NativeGalleryPhoto>> queryImages({
    int limit = 120,
    int offset = 0,
    String? bucket,
    bool ascending = false,
  }) async {
    final res = await _channel.invokeListMethod<Object?>(
      'queryGalleryImages',
      {
        'limit': limit,
        'offset': offset,
        if (bucket != null) 'bucket': bucket,
        'ascending': ascending,
      },
    );
    return [
      for (final row in res ?? const <Object?>[])
        if (row is Map)
          NativeGalleryPhoto(
            id: (row['id'] as num).toInt(),
            displayName: (row['displayName'] as String?) ?? '',
            dateTaken: _toDate(row['dateTakenMs']),
            sizeBytes: (row['sizeBytes'] as num?)?.toInt() ?? 0,
            bucket: (row['bucket'] as String?) ?? '',
            mimeType: (row['mimeType'] as String?) ?? 'image/jpeg',
          ),
    ];
  }

  /// 相册分桶清单（顶部「只看某相册」下拉）。
  Future<List<NativeGalleryBucket>> queryBuckets() async {
    final res = await _channel.invokeListMethod<Object?>('queryGalleryBuckets');
    return [
      for (final row in res ?? const <Object?>[])
        if (row is Map)
          NativeGalleryBucket(
            name: (row['bucket'] as String?) ?? '',
            count: (row['count'] as num?)?.toInt() ?? 0,
          ),
    ];
  }

  /// 单张网格缩略图（原生走系统缩略图缓存，绝不解码原图）。
  /// 失败返回 null，格子显示占位图。
  Future<Uint8List?> thumbnail(int id, {int sizePx = 256}) async {
    try {
      return await _channel.invokeMethod<Uint8List>(
        'galleryThumb',
        {'id': id, 'sizePx': sizePx},
      );
    } on PlatformException {
      return null;
    }
  }

  /// 把选中的相册原图流式复制进 cache 临时目录，返回可被
  /// [CaptureService.importFromGallery] 直接消费的本地路径 + 真实拍摄时刻。
  ///
  /// 逐张容错：单张失败不会出现在结果里（被静默跳过），不挡整批导入。
  Future<List<NativeGalleryReadResult>> readImages(List<int> ids) async {
    if (ids.isEmpty) return const [];
    final res = await _channel.invokeListMethod<Object?>(
      'readGalleryImages',
      {'ids': ids},
    );
    return [
      for (final row in res ?? const <Object?>[])
        if (row is Map && row['tempPath'] != null)
          NativeGalleryReadResult(
            id: (row['id'] as num).toInt(),
            tempPath: row['tempPath'] as String,
            displayName: (row['displayName'] as String?) ?? '',
            sizeBytes: (row['sizeBytes'] as num?)?.toInt() ?? 0,
            dateTaken: _toDate(row['dateTakenMs']),
          ),
    ];
  }

  /// 清理导入产生的临时副本（导入完成后调用）。失败静默。
  Future<void> cleanupTemp() async {
    try {
      await _channel.invokeMethod('cleanupGalleryTemp');
    } on PlatformException {
      // cache 系统会兜底清理
    }
  }

  static DateTime? _toDate(Object? v) {
    final ms = (v as num?)?.toInt() ?? 0;
    return ms > 0 ? DateTime.fromMillisecondsSinceEpoch(ms) : null;
  }
}
