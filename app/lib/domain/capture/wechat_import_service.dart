import 'package:flutter/services.dart';

/// 「从微信导入」的数据条目（选择器网格用）。
///
/// 不含文件路径 —— 微信图片的实体文件在 Q+ 对我们不可直读，
/// 真正的字节只在导入时由原生侧经 ContentResolver 流式复制。
class WechatImageItem {
  const WechatImageItem({
    required this.id,
    required this.displayName,
    required this.dateMs,
    required this.sizeBytes,
    required this.relativePath,
  });

  /// MediaStore 行 id（导入时据此定位内容 URI）。
  final int id;
  final String displayName;

  /// DATE_TAKEN 优先，缺失退化 DATE_ADDED*1000。0 = 两者都缺。
  final int dateMs;
  final int sizeBytes;

  /// 相对目录（如 `Pictures/WeiXin/`）—— UI 上用来提示"这张图在哪个目录"。
  final String relativePath;
}

/// 单张微信图片的读取结果。error 非空 = 这一张失败（逐张容错，
/// 不让一张损坏图挡住整批导入）。
class WechatReadResult {
  const WechatReadResult({required this.id, this.tempPath, this.error});

  final int id;
  final String? tempPath;
  final String? error;
}

/// 一张选定的微信图片 + 它能拿到的最可信拍摄时刻。
///
/// ⚠️ 这是「相隔 20 秒的照片不分组」BUG 的修复载体（2026-09-27）：
/// 微信保存的图**没有 EXIF**，旧链路只传临时文件路径，落库 takenAt
/// 退化为临时副本的修改时间（=导入时刻）→ 整批时间戳挤在同一两秒
/// → 排序、交付命名失去真实先后（分组本身不受影响 —— 一批一组）。
/// 现在把 MediaStore 的 DATE_TAKEN 一路带进落库（[takenAt] 为 null
/// 表示 MediaStore 也没记时间，落库端退回 EXIF/mtime 老路）。
class WechatPickedImage {
  const WechatPickedImage({required this.tempPath, this.takenAt});

  /// 导入时由原生侧流式复制出的临时文件路径。
  final String tempPath;

  /// MediaStore DATE_TAKEN（真实快门时刻）；缺失（dateMs==0）为 null。
  final DateTime? takenAt;
}

/// 「从微信导入」服务（M5.1 · 老板 09-26 拍板：采集时可从微信聊天记录导入图片）。
///
/// ═══════════════════════════════════════════════════════════════
/// 能导到什么、导不到什么（诚实边界，给报告员的预期管理）：
///
///   Android 10+ 分区存储下，微信**聊天记录的原图缓存**在
///   `Android/data/com.tencent.mm/` 私有目录里 —— 系统层面任何
///   第三方 App（包括本 App）都不可见，除非申请「所有文件访问权限」
///   （MANAGE_EXTERNAL_STORAGE，本 App 明令禁止，§6.4 原则 9）。
///
///   所以本服务读的是**微信已写进公共媒体库**的图片：
///     · 用户在微信里「保存」过的图（Pictures/WeiXin/ 等）；
///     · 微信共享目录（Android/media/com.tencent.mm/）下的图。
///   实现手段：MediaStore 按 `owner_package_name = 'com.tencent.mm'`
///   过滤（Q+ 免权限查询，走 gtick/gallery 原生通道加方法，零新依赖）。
///
///   现场动线因此是：微信里长按图片 → 保存 → 回本 App「从微信导入」。
///   省掉了"去相册里翻 WeiXin 相册"这一步认知负担。
/// ═══════════════════════════════════════════════════════════════
class WechatImportService {
  const WechatImportService();

  static const MethodChannel _channel = MethodChannel('gtick/gallery');

  /// 平台能力与授权状态。native 侧返回：
  /// `Map{supported: bool, sdkInt: int, granted: bool}`。
  ///
  /// supported=false（Android 9 及以下）：OWNER_PACKAGE_NAME 列 Q 才有，
  /// 没有"按来源查"的能力，走相册导入兜底。
  Future<({bool supported, int sdkInt, bool granted})> status() async {
    final res = await _channel.invokeMapMethod<String, dynamic>('wechatStatus');
    return (
      supported: res?['supported'] == true,
      sdkInt: (res?['sdkInt'] as num?)?.toInt() ?? 0,
      granted: res?['granted'] == true,
    );
  }

  /// 微信贡献给公共媒体库的图片，按时间倒序，最多 500 张（选择器
  /// 不需要整库 —— 一天作业的相关图片远少于这个数）。
  Future<List<WechatImageItem>> queryImages() async {
    final res = await _channel.invokeListMethod<Object?>('queryWeChatImages');
    return [
      for (final row in res ?? const <Object?>[])
        if (row is Map)
          WechatImageItem(
            id: (row['id'] as num).toInt(),
            displayName: (row['displayName'] as String?) ?? '',
            dateMs: (row['dateMs'] as num?)?.toInt() ?? 0,
            sizeBytes: (row['sizeBytes'] as num?)?.toInt() ?? 0,
            relativePath: (row['relativePath'] as String?) ?? '',
          ),
    ];
  }

  /// 网格缩略图（256px，原生 loadThumbnail 走系统缩略图缓存，
  /// 绝不解码原图 —— §8.1 列表纪律对选择器同样适用）。
  /// 失败返回 null，格子显示占位图。
  Future<Uint8List?> thumbnail(int id, {int sizePx = 256}) async {
    try {
      return await _channel.invokeMethod<Uint8List>(
        'wechatThumb',
        {'id': id, 'sizePx': sizePx},
      );
    } on PlatformException {
      return null;
    }
  }

  /// 把选中的微信图片流式复制到 cache 临时目录，返回可被
  /// [CaptureService.importFromGallery] 消费的本地路径。
  Future<List<WechatReadResult>> readImages(List<int> ids) async {
    if (ids.isEmpty) return const [];
    final res = await _channel.invokeListMethod<Object?>(
      'readWeChatImages',
      {'ids': ids},
    );
    return [
      for (final row in res ?? const <Object?>[])
        if (row is Map)
          WechatReadResult(
            id: (row['id'] as num).toInt(),
            tempPath: row['tempPath'] as String?,
            error: row['error'] as String?,
          ),
    ];
  }

  /// 清理临时副本（导入完成后调用）。失败静默 —— cache 目录系统会兜底。
  Future<void> cleanupTemp() async {
    try {
      await _channel.invokeMethod('cleanupWeChatTemp');
    } on PlatformException {
      // 清理失败不值得打扰用户
    }
  }
}
