// 重复照片的领域模型（2026-10-04「照片不能重复」）。
//
// 判定口径是**字节级完全一致**（见 PerfBridge.hashFiles 的算法注释）
// —— 同一张图无论从相册选几次、经几次微信转发，文件字节不变，所以
// 「同一张图出现两次」在这个口径下一张不漏；而连拍两张略不同的照片
// 不会被误判（宁可漏报不错报：现场误删一张真照片，比多留一张重复的
// 代价大得多）。

/// 一组重复照片：**同一内容指纹的多张**。
///
/// 跨组重复时 [photoIds] 会横跨多个组；同组内重复时它们同属一组。
class DuplicateSet {
  const DuplicateSet({
    required this.hash,
    required this.photoIds,
    required this.earliestPhotoId,
  });

  /// 内容指纹（相同即重复）。
  final String hash;

  /// 参与重复的全部照片 id（>= 2）。
  final List<String> photoIds;

  /// 建议保留的那张 —— **最早拍的**（seq 最小）。
  ///
  /// 为什么保留最早：重复多半是"同一张图选了两次"，第一张才是用户
  /// 真正按下快门的那次，后面的都是重复选择。
  final String earliestPhotoId;

  int get duplicateCount => photoIds.length;

  /// 要删的冗余张数（总数 - 保留 1 张）。
  int get redundantCount => photoIds.length - 1;

  List<String> get redundantIds =>
      photoIds.where((id) => id != earliestPhotoId).toList(growable: false);
}

/// 查重结果汇总。
class DuplicateReport {  const DuplicateReport({
    required this.sets,
    required this.hashedCount,
    required this.pendingCount,
  });

  const DuplicateReport.empty()
      : sets = const [],
        hashedCount = 0,
        pendingCount = 0;

  /// 每组重复一份。
  ///
  /// 用具体子类而不是 [DuplicateSet]：UI 要显示原图（thumbPaths）与
  /// 跨组与否（crossesGroups），这两个只在子类的扩展视图里。
  final List<DuplicateSetWithGroups> sets;

  /// 已算出指纹的照片数（分母，用于「还差几张没算」）。
  final int hashedCount;

  /// 还没算指纹的照片数。>0 时提示「正在核查」，此时不显示重复结论 ——
  /// 没算完就报「无重复」是骗人。
  final int pendingCount;

  /// 冗余照片总张数（要删掉的数量）。
  int get redundantTotal =>
      sets.fold(0, (sum, s) => sum + s.redundantCount);

  /// 涉及的重复组数（跨组重复会占多个组）。
  int get affectedGroupCount {
    final g = <String>{};
    for (final s in sets) {
      g.addAll(s.groupIds.where((id) => id.isNotEmpty));
    }
    return g.length;
  }

  /// 正在补算指纹（还没算完）。
  bool get isScanning => pendingCount > 0;

  /// 有已确认的重复。
  bool get hasDuplicate => sets.isNotEmpty;
}

/// [DuplicateSet] 的补充视图：带组归属与缩略图路径。
/// 仓储层查出来时一并附带 —— UI 靠 thumbPath 显示原图，
/// 不按 photoId 反推路径（缩略图是异步生成的，可能压根不存在）。
class DuplicateSetWithGroups extends DuplicateSet {
  const DuplicateSetWithGroups({
    required super.hash,
    required super.photoIds,
    required super.earliestPhotoId,
    required this.groupIds,
    required this.thumbPaths,
  });

  /// 涉及的组 id（空串 = 游离照片，还没进任何组）。
  final List<String> groupIds;

  /// 与 [photoIds] 顺序对齐：缩略图路径（null = 还没生成）。
  final List<String?> thumbPaths;

  /// 某张的缩略图路径（越界返回 null）。
  String? thumbAt(int index) =>
      index >= 0 && index < thumbPaths.length ? thumbPaths[index] : null;

  /// 是否跨组重复（同组内重复 = false）。
  bool get crossesGroups {
    final g = groupIds.where((id) => id.isNotEmpty).toSet();
    return g.length > 1;
  }
}
