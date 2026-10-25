/// 项目存储空间的可展示快照。
///
/// 这里的分类只用于帮助现场判断“哪些能清、哪些不能动”，不会改变照片
/// 数据库。原始照片没有对应的清理入口，任何自动清理都必须绕开它。
library;

class StorageBreakdown {
  const StorageBreakdown({
    required this.originalBytes,
    required this.thumbnailBytes,
    required this.ocrBytes,
    required this.deliveryBytes,
    required this.collaborationBytes,
    required this.temporaryBytes,
    required this.otherProjectBytes,
  });

  final int originalBytes;
  final int thumbnailBytes;
  final int ocrBytes;
  final int deliveryBytes;
  final int collaborationBytes;

  /// 已超过保留期、可以从 App 临时目录安全删除的文件。
  final int temporaryBytes;

  final int otherProjectBytes;

  int get projectBytes =>
      originalBytes +
      thumbnailBytes +
      ocrBytes +
      deliveryBytes +
      collaborationBytes +
      otherProjectBytes;

  int get phoneFootprintBytes => projectBytes + temporaryBytes;
}

class StorageDeliveryItem {
  const StorageDeliveryItem({
    required this.id,
    required this.createdAt,
    required this.folderName,
    required this.folderPath,
    required this.volumePaths,
    required this.folderBytes,
    required this.zipBytes,
    required this.bytes,
    required this.retained,
  });

  final String id;
  final DateTime createdAt;
  final String folderName;
  final String folderPath;
  final List<String> volumePaths;
  final int folderBytes;
  final int zipBytes;
  final int bytes;

  /// 当前策略保留的最新一个实际存在的交付包。
  final bool retained;

  bool get hasFiles => bytes > 0;
}

class StorageSnapshot {
  const StorageSnapshot({
    required this.breakdown,
    required this.deliveries,
    required this.removableDeliveryBytes,
    required this.staleTempCount,
    this.freeBytes,
  });

  final StorageBreakdown breakdown;
  final List<StorageDeliveryItem> deliveries;
  final int removableDeliveryBytes;
  final int staleTempCount;

  /// 手机当前可用空间；null = 平台没有返回，界面显示“未知”。
  final int? freeBytes;

  int get reclaimableBytes =>
      removableDeliveryBytes +
      breakdown.collaborationBytes +
      breakdown.temporaryBytes;
}

class StorageCleanupResult {
  const StorageCleanupResult({
    required this.releasedBytes,
    required this.deliveryCount,
    required this.tempCount,
    required this.collaborationCount,
    this.errors = const <String>[],
  });

  final int releasedBytes;
  final int deliveryCount;
  final int tempCount;
  final int collaborationCount;
  final List<String> errors;

  bool get hasErrors => errors.isNotEmpty;
}
