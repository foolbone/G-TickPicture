import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../app/theme.dart';
import '../../domain/model/duplicate_photos.dart';

/// 重复照片面板（2026-10-04「照片不能重复」）。
///
/// 说清三件事，缺一件用户就没法判断：
///  1. **哪些重复了** —— 左右并排出原图，一眼看出是同一张；
///  2. **重复在哪** —— 同组内 or 跨组（跨组要写明「第 3 组 ↔ 第 7 组」，
///     因为"同一张图出现在两个组"意味着分组本身出了问题）；
///  3. **建议留哪张** —— 默认保留最早拍的那张（[DuplicateSet.earliestPhotoId]），
///     其余标为冗余。
///
/// 刻意**不自动删**：同组内的重复有可能是故意拍两张存档（不同角度/两张
/// 拼证据），机器分不清"重复"与"有意为之"，让人自己点一下。
void showDuplicateSheet(
  BuildContext context,
  WidgetRef ref, {
  required String projectId,
  required List<DuplicateSetWithGroups> sets,
}) {
  showModalBottomSheet<void>(
    context: context,
    // 内容可能很长（几十组重复），给一个可滚的高度而不是半屏。
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (_) => _DuplicateSheet(projectId: projectId, sets: sets),
  );
}

class _DuplicateSheet extends ConsumerStatefulWidget {
  const _DuplicateSheet({required this.projectId, required this.sets});

  final String projectId;
  final List<DuplicateSetWithGroups> sets;

  @override
  ConsumerState<_DuplicateSheet> createState() => _DuplicateSheetState();
}

class _DuplicateSheetState extends ConsumerState<_DuplicateSheet> {
  /// 已被处理掉的重复组 hash（本次会话内不再显示）。
  final _resolved = <String>{};

  /// 正在删的 hash（防连点）。
  final _busy = <String>{};

  @override
  Widget build(BuildContext context) {
    final remaining =
        widget.sets.where((s) => !_resolved.contains(s.hash)).toList();
    final redundantTotal =
        remaining.fold(0, (sum, s) => sum + s.redundantCount);

    return DraggableScrollableSheet(
      initialChildSize: 0.75,
      minChildSize: 0.4,
      maxChildSize: 0.95,
      builder: (context, scrollCtrl) => Container(
        decoration: const BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
        ),
        child: Column(
          children: [
            // 抓手
            Container(
              width: 38,
              height: 4,
              margin: const EdgeInsets.only(top: 9, bottom: 11),
              decoration: BoxDecoration(
                color: AppTheme.line,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
              child: Row(
                children: [
                  const Icon(Icons.copy_all_outlined,
                      size: 20, color: AppTheme.amber),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      remaining.isEmpty
                          ? '重复照片已处理完'
                          : '发现 $redundantTotal 张重复照片',
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w800,
                        color: AppTheme.navy,
                      ),
                    ),
                  ),
                  IconButton(
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close, size: 20),
                    color: AppTheme.textMuted,
                    tooltip: '关闭',
                  ),
                ],
              ),
            ),
            if (remaining.isEmpty)
              const Expanded(
                child: Center(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.check_circle_outline,
                          size: 46, color: AppTheme.green),
                      SizedBox(height: 10),
                      Text(
                        '本项目的照片已无重复',
                        style: TextStyle(
                            fontSize: 14, color: AppTheme.textMuted),
                      ),
                    ],
                  ),
                ),
              )
            else
              Expanded(
                child: ListView.separated(
                  controller: scrollCtrl,
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                  itemCount: remaining.length + 1,
                  separatorBuilder: (_, __) => const SizedBox(height: 12),
                  itemBuilder: (_, i) {
                    // 最后一项是说明文字，不参与操作
                    if (i == remaining.length) {
                      return const Padding(
                        padding: EdgeInsets.only(top: 4),
                        child: Text(
                          '判定口径：文件内容完全一致才算重复。'
                          '连拍两张角度不同的照片不会被算成重复。',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: AppTheme.textMuted,
                            height: 1.6,
                          ),
                        ),
                      );
                    }
                    final s = remaining[i];
                    return _DuplicateCard(
                      set: s,
                      busy: _busy.contains(s.hash),
                      onDeleteRedundant: () => _deleteRedundant(s),
                    );
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// 删掉这一组里的冗余张（保留最早那张），逐张走删除服务。
  ///
  /// 逐张删而不是批量 SQL：删除要一起清文件、缩略图与从属数据，
  /// 走 [photoDeletionServiceProvider] 才有这些保证。
  Future<void> _deleteRedundant(DuplicateSetWithGroups s) async {
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _busy.add(s.hash));
    final svc = ref.read(photoDeletionServiceProvider);
    var ok = 0;
    var failed = 0;
    for (final id in s.redundantIds) {
      try {
        await svc.deletePhoto(id);
        ok++;
      } catch (_) {
        failed++;
      }
    }
    if (!mounted) return;
    setState(() {
      _busy.remove(s.hash);
      _resolved.add(s.hash);
    });
    ref.invalidate(duplicateReportProvider(widget.projectId));
    ref.invalidate(openGroupsProvider(widget.projectId));
    ref.invalidate(supervisionPhotosProvider(widget.projectId));
    ref.invalidate(projectPhotoCountProvider(widget.projectId));

    messenger.showSnackBar(
      SnackBar(
        content: Text(
          failed == 0
              ? '已删除 $ok 张重复照片（保留了最早的一张）'
              : '删掉 $ok 张，$failed 张失败 —— 可稍后再试',
        ),
      ),
    );
  }
}

class _DuplicateCard extends StatelessWidget {
  const _DuplicateCard({
    required this.set,
    required this.busy,
    required this.onDeleteRedundant,
  });

  final DuplicateSetWithGroups set;
  final bool busy;
  final VoidCallback onDeleteRedundant;

  @override
  Widget build(BuildContext context) {
    final cross = set.crossesGroups;
    final keep = set.earliestPhotoId;

    return Card(
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(11),
        side: BorderSide(color: AppTheme.amber.withValues(alpha: 0.45)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(11),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // ── 重复位置：跨组是重点，必须显眼 ──
            Row(
              children: [
                Icon(
                  cross ? Icons.compare_arrows : Icons.copy_all_outlined,
                  size: 15,
                  color: AppTheme.amber,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    cross
                        ? '跨组重复 · 第 ${set.photoIds.length} 张出现在 ${set.groupIds.where((id) => id.isNotEmpty).length} 个组'
                        : '同组内重复 · 第 ${set.photoIds.length} 张',
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: AppTheme.navy,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 9),
            // ── 原图并排：让人自己确认「确实是同一张」──
            SizedBox(
              height: 78,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: set.photoIds.length,
                separatorBuilder: (_, __) => const SizedBox(width: 8),
                itemBuilder: (_, i) {
                  final id = set.photoIds[i];
                  final isKeep = id == keep;
                  final thumb = set.thumbAt(i);
                  return Column(
                    children: [
                      Stack(
                        children: [
                          ClipRRect(
                            borderRadius: BorderRadius.circular(7),
                            child: SizedBox(
                              width: 62,
                              height: 62,
                              // 与组卡片同一套缩略图纪律（09-29 性能排查）：
                              // build 里不做同步 existsSync，缺失交给
                              // errorBuilder；62dp 格子按 132px 解码足够。
                              child: thumb != null
                                  ? Image.file(
                                      File(thumb),
                                      fit: BoxFit.cover,
                                      filterQuality: FilterQuality.low,
                                      gaplessPlayback: true,
                                      cacheWidth: 132,
                                      errorBuilder: (_, __, ___) =>
                                          const ColoredBox(color: AppTheme.bg),
                                    )
                                  : const ColoredBox(color: AppTheme.bg),
                            ),
                          ),
                          if (isKeep)
                            Positioned(
                              left: 0,
                              bottom: 0,
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 4, vertical: 1),
                                decoration: const BoxDecoration(
                                  color: AppTheme.green,
                                  // 只有左下角跟着外层圆角走（标签压在
                                  // 缩略图左下角），其余三直角。
                                  borderRadius: BorderRadius.only(
                                    bottomLeft: Radius.circular(7),
                                  ),
                                ),
                                child: const Text(
                                  '保留',
                                  style: TextStyle(
                                    fontSize: 9,
                                    color: Colors.white,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 3),
                      Text(
                        isKeep ? '最早' : '冗余',
                        style: TextStyle(
                          fontSize: 10,
                          color: isKeep ? AppTheme.green : AppTheme.amber,
                          fontWeight: isKeep
                              ? FontWeight.w700
                              : FontWeight.w400,
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
            const SizedBox(height: 9),
            SizedBox(
              width: double.infinity,
              height: 38,
              child: OutlinedButton.icon(
                onPressed: busy ? null : onDeleteRedundant,
                style: OutlinedButton.styleFrom(
                  foregroundColor: AppTheme.red,
                  side: BorderSide(
                      color: AppTheme.red.withValues(alpha: 0.4)),
                ),
                icon: busy
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.delete_outline, size: 16),
                label: Text(
                  busy
                      ? '删除中…'
                      : '删掉 ${set.redundantCount} 张重复（保留最早一张）',
                  style: const TextStyle(fontSize: 12.5),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 照片页顶部的橙色重复提示横幅。
///
/// **显眼是刻意的**（老板 2026-10-04「显眼位置提示」）：橙色实底 +
/// 感叹号图标 + 直接写出「N 张重复」这个数字，不做成需要点开才发现的
/// 弱提示 —— 重复照片混进交付包是甲方的质量问题，现场必须第一眼看到。
///
/// 三种形态：
///  · [onScanning] —— 正在核查（**不是**"没问题"，是"还没查完"）；
///  · [duplicateCount] > 0 —— 发现重复，可点开处理；
///  · 其余 —— 收起来，不占任何空间。
class DuplicateBanner extends StatelessWidget {
  const DuplicateBanner({
    super.key,
    required this.loading,
    required this.duplicateCount,
    required this.onScanning,
    required this.onOpen,
  });

  final bool loading;

  /// 冗余张数（= 该删的数量）。
  final int duplicateCount;

  /// 还在核查：显示剩余张数。
  final int onScanning;

  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    // 三个条件全不成立才收起来 —— 不占空间。
    //
    // ⚠️ [loading] 必须算作「还没结论」（2026-10-04 修）：首帧 provider
    // 在飞，此刻 duplicateCount 还是 0，若照直渲染就是橙色
    // 「发现 0 张重复照片」—— 还没查就宣布"没有"，比不提示更糟，
    // 而且用户会以为 App 已经查清了。
    final hasDup = duplicateCount > 0;
    final scanning = onScanning > 0;
    if (!loading && !hasDup && !scanning) {
      return const SizedBox.shrink();
    }

    // loading 且还没有任何结论 → 与"核查中"同一种形态（灰色 + 转圈）
    final pending = scanning || (!hasDup && loading);
    final text = scanning
        ? '正在核查照片重复…（还剩 $onScanning 张）'
        : hasDup
            ? '发现 $duplicateCount 张重复照片'
            : '正在核查照片重复…';

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      child: Material(
        color: pending
            ? AppTheme.line.withValues(alpha: 0.35)
            : AppTheme.amberBg,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: hasDup ? onOpen : null,
          child: Container(
            padding: const EdgeInsets.fromLTRB(11, 9, 9, 9),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: pending
                    ? AppTheme.line
                    : AppTheme.amber.withValues(alpha: 0.5),
              ),
            ),
            child: Row(
              children: [
                if (pending)
                  const SizedBox(
                    width: 15,
                    height: 15,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                else
                  const Icon(Icons.warning_amber_rounded,
                      size: 18, color: AppTheme.amber),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    text,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight:
                          hasDup ? FontWeight.w700 : FontWeight.w500,
                      color:
                          pending ? AppTheme.textMuted : AppTheme.amber,
                    ),
                  ),
                ),
                if (hasDup) ...[
                  const Icon(Icons.chevron_right,
                      size: 18, color: AppTheme.amber),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
