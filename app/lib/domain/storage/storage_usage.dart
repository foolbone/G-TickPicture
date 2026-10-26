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

// ─────────────────────────────────────────────────────────────
// 全局（跨项目）存储视图（2026-10-26 老板：存储空间属于全局功能）
//
// 现场不会只有一个项目：一个项目一个存储页，看不到"手机到底被这
// 个 App 占了多少"。全局页给出总账 + 每个项目的明细，点某个项目
// 还能进它的单项目存储页做精细清理。
// ─────────────────────────────────────────────────────────────

/// 参与全局统计的一个项目（id + 名字，名字只用于展示）。
class ProjectStorageRef {
  const ProjectStorageRef({required this.id, required this.name});

  final String id;
  final String name;
}

/// 单个项目在全局存储页里的一行。
class ProjectStorageEntry {
  const ProjectStorageEntry({
    required this.projectId,
    required this.projectName,
    required this.bytes,
    required this.reclaimableBytes,
    required this.deliveryCount,
  });

  final String projectId;
  final String projectName;

  /// 项目目录总占用（含原图、缩略图、交付包…）。
  final int bytes;

  /// 可以安全清掉的量（旧交付包 / 旧协作包 / 过期临时文件）。
  final int reclaimableBytes;

  /// 该项目里的交付包数量。
  final int deliveryCount;

  bool get hasReclaimable => reclaimableBytes > 0;
}

/// 全局存储总账。
class StorageOverview {
  const StorageOverview({
    required this.projects,
    required this.totalBytes,
    required this.reclaimableBytes,
    this.freeBytes,
  });

  final List<ProjectStorageEntry> projects;

  /// 所有项目占用之和。
  final int totalBytes;

  /// 所有项目可清量之和。
  final int reclaimableBytes;

  /// 手机当前可用空间；null = 平台没返回。
  final int? freeBytes;

  int get projectCount => projects.length;

  /// 有可清内容的项目数（UI 用它决定要不要提示"有 N 个项目可清理"）。
  int get cleanableProjectCount =>
      projects.where((p) => p.hasReclaimable).length;
}
