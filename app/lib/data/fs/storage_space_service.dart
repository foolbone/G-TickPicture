import 'package:flutter/services.dart';

/// Android 文件系统剩余空间。
///
/// Flutter/Dart 标准库没有可用的“可用字节”API，而且现有磁盘空间插件与
/// 项目 SDK 不兼容，所以这里只通过项目已经使用的 MethodChannel 读取
/// `StatFs.availableBytes`。拿不到时返回 null，绝不把未知误报成空间不足。
class StorageSpaceService {
  const StorageSpaceService();

  static const MethodChannel _channel = MethodChannel('gtick/storage');

  Future<int?> usableBytes() async {
    try {
      final value = await _channel.invokeMethod<Object?>('usableBytes');
      if (value is int && value >= 0) return value;
      if (value is num && value >= 0) return value.toInt();
    } catch (_) {
      // 桌面调试或旧安装包没有这个通道；空间页显示“未知”即可。
    }
    return null;
  }
}
