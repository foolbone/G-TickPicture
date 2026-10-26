import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../app/router.dart';
import '../../app/theme.dart';
import '../../domain/storage/storage_usage.dart';

/// 全局存储空间（2026-10-26 老板：存储空间属于全局功能）。
///
/// 与项目级 [StoragePage] 的分工：
///   · 这里 = **总账**：这个 App 在手机上占了多少、哪些项目占了多少、
///     能清多少，一屏看完，还能一键全局清理。
///   · 项目级 = **明细**：单个项目的占用分类与逐个交付包的处理。
///
/// 原始照片在任何路径下都不会被自动清理 —— 现场照片是证据。
class StorageOverviewPage extends ConsumerStatefulWidget {
  const StorageOverviewPage({super.key});

  @override
  ConsumerState<StorageOverviewPage> createState() => _StorageOverviewPageState();
}

class _StorageOverviewPageState extends ConsumerState<StorageOverviewPage> {
  var _cleaning = false;
  Future<StorageOverview>? _overview;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
  }

  Future<void> _refresh() async {
    final projects = ref.read(projectListProvider).valueOrNull ?? const [];
    final refs = [
      for (final p in projects)
        ProjectStorageRef(id: p.id, name: p.name),
    ];
    final result =
        await ref.read(storageCleanupServiceProvider).scanAll(refs);
    if (!mounted) return;
    setState(() => _overview = Future.value(result));
  }

  @override
  Widget build(BuildContext context) {
    final projects = ref.watch(projectListProvider).valueOrNull ?? const [];
    return Scaffold(
      appBar: AppBar(
        title: const Text('存储空间'),
        actions: [
          IconButton(
            tooltip: '重新统计',
            onPressed: _cleaning ? null : _refresh,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: projects.isEmpty
          ? const Center(
              child: Padding(
                padding: EdgeInsets.all(24),
                child: Text(
                  '还没有项目，暂时没有可统计的占用。',
                  style: TextStyle(color: AppTheme.textMuted),
                ),
              ),
            )
          : FutureBuilder<StorageOverview>(
              future: _overview,
              builder: (context, snap) {
                if (!snap.hasData) {
                  return const Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        CircularProgressIndicator(),
                        SizedBox(height: 14),
                        Text('正在统计各项目的占用…'),
                      ],
                    ),
                  );
                }
                final overview = snap.data!;
                return RefreshIndicator(
                  onRefresh: _refresh,
                  child: ListView(
                    padding: const EdgeInsets.fromLTRB(14, 14, 14, 28),
                    children: [
                      _TotalCard(overview: overview),
                      const SizedBox(height: 12),
                      _CleanupCard(
                        overview: overview,
                        cleaning: _cleaning,
                        onCleanup: () => _confirmAndClean(overview),
                      ),
                      const SizedBox(height: 12),
                      _ProjectList(overview: overview),
                      const SizedBox(height: 12),
                      const _SafetyNotice(),
                    ],
                  ),
                );
              },
            ),
    );
  }

  Future<void> _confirmAndClean(StorageOverview overview) async {
    if (_cleaning || overview.reclaimableBytes <= 0) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清理可释放的空间？'),
        content: Text(
          '将清理全部项目里的：\n'
          '· 旧的交付包（每个项目保留最新一个）\n'
          '· 旧版协作包\n'
          '· 超过 24 小时的临时文件\n\n'
          '预计释放 ${_formatBytes(overview.reclaimableBytes)}。\n'
          '**原始照片不会被动。**',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('清理'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;

    setState(() => _cleaning = true);
    try {
      final projects = ref.read(projectListProvider).valueOrNull ?? const [];
      final refs = [
        for (final p in projects) ProjectStorageRef(id: p.id, name: p.name),
      ];
      final result =
          await ref.read(storageCleanupServiceProvider).cleanupAll(refs);
      if (!mounted) return;
      // 每个项目的单项目快照都得刷新，否则进项目页看到的是旧数字。
      for (final p in projects) {
        ref.invalidate(storageSnapshotProvider(p.id));
      }
      await _refresh();
      if (!mounted) return;
      setState(() => _cleaning = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            result.releasedBytes > 0
                ? '已释放 ${_formatBytes(result.releasedBytes)}'
                : '没有可清理的内容',
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _cleaning = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('清理失败：$e')),
      );
    }
  }
}

class _TotalCard extends StatelessWidget {
  const _TotalCard({required this.overview});

  final StorageOverview overview;

  @override
  Widget build(BuildContext context) {
    final free = overview.freeBytes;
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
                  '本 App 占用',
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
              _formatBytes(overview.totalBytes),
              style: const TextStyle(
                fontSize: 30,
                height: 1.05,
                fontWeight: FontWeight.w800,
                color: AppTheme.navy,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              '${overview.projectCount} 个项目'
              '${overview.reclaimableBytes > 0 ? ' · 可释放 ${_formatBytes(overview.reclaimableBytes)}' : ''}',
              style: const TextStyle(fontSize: 12.5, color: AppTheme.textMuted),
            ),
            const SizedBox(height: 4),
            Text(
              free == null ? '手机可用空间：未知' : '手机可用空间：${_formatBytes(free)}',
              style: const TextStyle(fontSize: 12.5, color: AppTheme.textMuted),
            ),
          ],
        ),
      ),
    );
  }
}

class _CleanupCard extends StatelessWidget {
  const _CleanupCard({
    required this.overview,
    required this.cleaning,
    required this.onCleanup,
  });

  final StorageOverview overview;
  final bool cleaning;
  final VoidCallback onCleanup;

  @override
  Widget build(BuildContext context) {
    final reclaimable = overview.reclaimableBytes;
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '清理',
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w700,
                color: AppTheme.navy,
              ),
            ),
            const SizedBox(height: 5),
            Text(
              reclaimable > 0
                  ? '可释放 ${_formatBytes(reclaimable)}'
                      '（${overview.cleanableProjectCount} 个项目有可清内容）'
                  : '目前没有可清理的内容',
              style: const TextStyle(fontSize: 12.5, color: AppTheme.textMuted),
            ),
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: cleaning || reclaimable <= 0 ? null : onCleanup,
                icon: cleaning
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.cleaning_services_outlined, size: 18),
                label: Text(cleaning ? '正在清理…' : '一键清理全部项目'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ProjectList extends StatelessWidget {
  const _ProjectList({required this.overview});

  final StorageOverview overview;

  @override
  Widget build(BuildContext context) {
    if (overview.projects.isEmpty) return const SizedBox.shrink();
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '各项目占用',
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w700,
                color: AppTheme.navy,
              ),
            ),
            const SizedBox(height: 4),
            for (final p in overview.projects)
              ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                title: Text(
                  p.projectName,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 14),
                ),
                subtitle: Text(
                  p.reclaimableBytes > 0
                      ? '占用 ${_formatBytes(p.bytes)} · 可释放 ${_formatBytes(p.reclaimableBytes)}'
                      : '占用 ${_formatBytes(p.bytes)}',
                  style: const TextStyle(
                      fontSize: 11.5, color: AppTheme.textMuted),
                ),
                trailing: const Icon(Icons.chevron_right,
                    size: 20, color: AppTheme.textMuted),
                onTap: () => context.push(
                  '${AppRoutes.project}/${p.projectId}/${AppRoutes.storage}',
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
        color: AppTheme.card,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: AppTheme.line),
      ),
      child: const Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.shield_outlined, size: 17, color: AppTheme.textMuted),
          SizedBox(width: 8),
          Expanded(
            child: Text(
              '原始照片永远不会被自动清理 —— 现场照片是证据。\n'
              '清理只动可再生的产物：旧交付包、旧协作包、过期临时文件。',
              style: TextStyle(
                fontSize: 11.5,
                color: AppTheme.textMuted,
                height: 1.6,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

String _formatBytes(int bytes) {
  if (bytes <= 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var value = bytes.toDouble();
  var i = 0;
  while (value >= 1024 && i < units.length - 1) {
    value /= 1024;
    i++;
  }
  return '${value.toStringAsFixed(value >= 100 || i == 0 ? 0 : 1)} ${units[i]}';
}
