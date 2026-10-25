import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../app/theme.dart';
import '../../domain/storage/storage_usage.dart';

/// 项目存储空间（v1.3.0）。
///
/// 页面只提供三类自动清理动作：旧交付包、旧协作包、超过 24 小时的临时
/// 残留。原始照片、数据库、缩略图和 OCR 缓存都不进入自动删除候选。
class StoragePage extends ConsumerStatefulWidget {
  const StoragePage({
    super.key,
    required this.projectId,
  });

  final String projectId;

  @override
  ConsumerState<StoragePage> createState() => _StoragePageState();
}

class _StoragePageState extends ConsumerState<StoragePage> {
  var _cleaning = false;

  @override
  Widget build(BuildContext context) {
    final async = ref.watch(storageSnapshotProvider(widget.projectId));
    return Scaffold(
      appBar: AppBar(
        title: const Text('存储空间'),
        actions: [
          IconButton(
            tooltip: '重新统计',
            onPressed: _cleaning
                ? null
                : () => ref.invalidate(
                      storageSnapshotProvider(widget.projectId),
                    ),
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: async.when(
        loading: () => const Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              CircularProgressIndicator(),
              SizedBox(height: 14),
              Text('正在统计照片、交付包和临时文件…'),
            ],
          ),
        ),
        error: (error, _) => Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.error_outline, color: AppTheme.red, size: 34),
                const SizedBox(height: 10),
                const Text('存储统计失败'),
                const SizedBox(height: 6),
                Text(
                  '$error',
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: AppTheme.textMuted),
                ),
                const SizedBox(height: 14),
                OutlinedButton(
                  onPressed: () => ref.invalidate(
                    storageSnapshotProvider(widget.projectId),
                  ),
                  child: const Text('重试'),
                ),
              ],
            ),
          ),
        ),
        data: (snapshot) => RefreshIndicator(
          onRefresh: () async {
            ref.invalidate(storageSnapshotProvider(widget.projectId));
            await ref.read(
              storageSnapshotProvider(widget.projectId).future,
            );
          },
          child: ListView(
            padding: const EdgeInsets.fromLTRB(14, 14, 14, 28),
            children: [
              _SummaryCard(snapshot: snapshot),
              const SizedBox(height: 12),
              _BreakdownCard(snapshot: snapshot),
              const SizedBox(height: 12),
              _CleanupCard(
                snapshot: snapshot,
                cleaning: _cleaning,
                onCleanup: () => _confirmAndClean(snapshot),
              ),
              if (snapshot.deliveries.isNotEmpty) ...[
                const SizedBox(height: 12),
                _DeliveryList(items: snapshot.deliveries),
              ],
              const SizedBox(height: 12),
              const _SafetyNotice(),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _confirmAndClean(StorageSnapshot snapshot) async {
    if (_cleaning || snapshot.reclaimableBytes <= 0) return;
    final oldPackages =
        snapshot.deliveries.where((e) => e.hasFiles && !e.retained).length;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('释放可清理空间'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '预计释放 ${_formatBytes(snapshot.reclaimableBytes)}',
                style: const TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                  color: AppTheme.navy,
                ),
              ),
              const SizedBox(height: 12),
              if (oldPackages > 0) Text('• 清理 $oldPackages 个旧交付包及其解压目录'),
              if (snapshot.breakdown.collaborationBytes > 0)
                const Text('• 清理旧版独立协作包目录'),
              if (snapshot.staleTempCount > 0)
                Text('• 清理 ${snapshot.staleTempCount} 份超过 24 小时的临时残留'),
              if (snapshot.deliveries.any(
                (e) => e.retained && e.folderBytes > 0,
              ))
                const Text('• 最新交付包保留 ZIP，只删可重新生成的解压目录'),
              const SizedBox(height: 12),
              const Text(
                '原始照片、照片数据库、箱号和分组都不会删除。',
                style: TextStyle(
                  color: AppTheme.green,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('开始清理'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;

    setState(() => _cleaning = true);
    try {
      final result = await ref
          .read(storageCleanupServiceProvider)
          .cleanupRecommended(widget.projectId);
      if (!mounted) return;
      ref.invalidate(deliveryHistoryProvider(widget.projectId));
      ref.invalidate(storageSnapshotProvider(widget.projectId));
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            result.releasedBytes > 0
                ? '已释放 ${_formatBytes(result.releasedBytes)}'
                    '${result.hasErrors ? '，部分文件受系统占用未能清理' : ''}'
                : result.hasErrors
                    ? '没有文件被删除，请稍后重试'
                    : '当前没有可清理的文件',
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('清理失败：$e')),
      );
    } finally {
      if (mounted) setState(() => _cleaning = false);
    }
  }
}

class _SummaryCard extends StatelessWidget {
  const _SummaryCard({required this.snapshot});

  final StorageSnapshot snapshot;

  @override
  Widget build(BuildContext context) {
    final free = snapshot.freeBytes;
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 18, 18, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Icon(Icons.storage_outlined, color: AppTheme.blue, size: 22),
                SizedBox(width: 8),
                Text(
                  '本机项目占用',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: AppTheme.navy,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 9),
            Text(
              _formatBytes(snapshot.breakdown.phoneFootprintBytes),
              style: const TextStyle(
                fontSize: 30,
                height: 1.05,
                fontWeight: FontWeight.w800,
                color: AppTheme.navy,
              ),
            ),
            const SizedBox(height: 9),
            Text(
              free == null ? '手机可用空间：未知' : '手机可用空间：${_formatBytes(free)}',
              style: const TextStyle(
                fontSize: 12.5,
                color: AppTheme.textMuted,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _BreakdownCard extends StatelessWidget {
  const _BreakdownCard({required this.snapshot});

  final StorageSnapshot snapshot;

  @override
  Widget build(BuildContext context) {
    final b = snapshot.breakdown;
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '占用明细',
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w700,
                color: AppTheme.navy,
              ),
            ),
            const SizedBox(height: 5),
            _StorageRow(
              icon: Icons.photo_library_outlined,
              color: AppTheme.green,
              label: '原始照片',
              note: '交付、查看和协作都依赖它，永不自动清理',
              bytes: b.originalBytes,
            ),
            _StorageRow(
              icon: Icons.grid_view_outlined,
              color: AppTheme.blue,
              label: '缩略图缓存',
              note: '用于快速预览',
              bytes: b.thumbnailBytes,
            ),
            _StorageRow(
              icon: Icons.text_snippet_outlined,
              color: AppTheme.violet,
              label: '识别缓存',
              note: '箱号/编码识别结果',
              bytes: b.ocrBytes,
            ),
            _StorageRow(
              icon: Icons.inventory_2_outlined,
              color: AppTheme.accent,
              label: '交付包',
              note: 'ZIP 与尚未删除的解压目录',
              bytes: b.deliveryBytes,
            ),
            _StorageRow(
              icon: Icons.folder_delete_outlined,
              color: AppTheme.amber,
              label: '旧协作包',
              note: '旧版本遗留，可从本页清理',
              bytes: b.collaborationBytes,
            ),
            _StorageRow(
              icon: Icons.cleaning_services_outlined,
              color: AppTheme.orange,
              label: '过期临时文件',
              note: '仅统计超过 24 小时的残留',
              bytes: b.temporaryBytes,
            ),
            if (b.otherProjectBytes > 0)
              _StorageRow(
                icon: Icons.description_outlined,
                color: AppTheme.textMuted,
                label: '其他项目文件',
                note: '项目清单和元数据',
                bytes: b.otherProjectBytes,
              ),
          ],
        ),
      ),
    );
  }
}

class _StorageRow extends StatelessWidget {
  const _StorageRow({
    required this.icon,
    required this.color,
    required this.label,
    required this.note,
    required this.bytes,
  });

  final IconData icon;
  final Color color;
  final String label;
  final String note;
  final int bytes;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 9),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.10),
              borderRadius: BorderRadius.circular(9),
            ),
            child: Icon(icon, size: 18, color: color),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: AppTheme.textMain,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  note,
                  style: const TextStyle(
                    fontSize: 11.5,
                    color: AppTheme.textMuted,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Text(
            _formatBytes(bytes),
            style: const TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: AppTheme.navy,
            ),
          ),
        ],
      ),
    );
  }
}

class _CleanupCard extends StatelessWidget {
  const _CleanupCard({
    required this.snapshot,
    required this.cleaning,
    required this.onCleanup,
  });

  final StorageSnapshot snapshot;
  final bool cleaning;
  final VoidCallback onCleanup;

  @override
  Widget build(BuildContext context) {
    final canClean = snapshot.reclaimableBytes > 0;
    return Card(
      color: canClean ? AppTheme.amberBg : AppTheme.greenBg,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(
          color: canClean ? const Color(0xFFEBD5A7) : const Color(0xFFCBE6D7),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  canClean
                      ? Icons.auto_delete_outlined
                      : Icons.verified_outlined,
                  color: canClean ? AppTheme.amber : AppTheme.green,
                  size: 22,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    canClean
                        ? '可安全释放 ${_formatBytes(snapshot.reclaimableBytes)}'
                        : '暂无可自动清理空间',
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: canClean ? AppTheme.amber : AppTheme.green,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            const Text(
              '默认保留最新交付包 ZIP；旧包只清文件，不改交付历史。',
              style: TextStyle(
                fontSize: 12.5,
                height: 1.5,
                color: AppTheme.textMain,
              ),
            ),
            if (canClean) ...[
              const SizedBox(height: 12),
              FilledButton.icon(
                onPressed: cleaning ? null : onCleanup,
                style: FilledButton.styleFrom(
                  minimumSize: const Size(double.infinity, 48),
                ),
                icon: cleaning
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : const Icon(Icons.cleaning_services_outlined),
                label: Text(cleaning ? '正在清理…' : '一键释放空间'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _DeliveryList extends StatelessWidget {
  const _DeliveryList({required this.items});

  final List<StorageDeliveryItem> items;

  @override
  Widget build(BuildContext context) {
    final visible = items.take(6).toList();
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Text(
                  '交付包',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: AppTheme.navy,
                  ),
                ),
                const Spacer(),
                Text(
                  '共 ${items.length} 个',
                  style: const TextStyle(
                    fontSize: 11.5,
                    color: AppTheme.textMuted,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            for (final item in visible)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 9),
                child: Row(
                  children: [
                    Icon(
                      item.retained
                          ? Icons.verified_outlined
                          : Icons.archive_outlined,
                      size: 19,
                      color:
                          item.retained ? AppTheme.green : AppTheme.textMuted,
                    ),
                    const SizedBox(width: 9),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            item.folderName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '${_shortTime(item.createdAt)} · '
                            '${_formatBytes(item.bytes)}'
                            '${item.folderBytes > 0 ? ' · 含解压目录' : ''}',
                            style: const TextStyle(
                              fontSize: 11.5,
                              color: AppTheme.textMuted,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Text(
                      item.retained ? '保留 ZIP' : '可清理',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: item.retained ? AppTheme.green : AppTheme.amber,
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _SafetyNotice extends StatelessWidget {
  const _SafetyNotice();

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(13),
      decoration: BoxDecoration(
        color: AppTheme.blueBg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0xFFC9DDF2)),
      ),
      child: const Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.shield_outlined, size: 19, color: AppTheme.blue),
          SizedBox(width: 9),
          Expanded(
            child: Text(
              '安全边界：本页不会删除原始照片或照片记录。拍照同步到手机相册'
              '会在系统相册中另存一份，已有副本需在手机相册中自行管理。',
              style: TextStyle(
                fontSize: 12,
                height: 1.55,
                color: AppTheme.textMain,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

String _shortTime(DateTime time) {
  String two(int n) => n.toString().padLeft(2, '0');
  return '${time.year}-${two(time.month)}-${two(time.day)} '
      '${two(time.hour)}:${two(time.minute)}';
}

String _formatBytes(int bytes) {
  if (bytes < 0) return '未知';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var value = bytes.toDouble();
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  return '${value.toStringAsFixed(value >= 100 || unit == 0 ? 0 : 1)} '
      '${units[unit]}';
}
