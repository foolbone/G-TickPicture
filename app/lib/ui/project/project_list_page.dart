import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';

import '../../app/providers.dart';
import '../../app/router.dart';
import '../../app/theme.dart';
import '../../domain/model/project_summary.dart';
import '../widgets/stage_progress.dart';

/// P1 · 项目列表页 —— App 首页。
///
/// 设计取舍：这里**不放"开始采集"这种全局按钮"。
/// 采集必须发生在某个项目里（否则照片没有归处），
/// 所以首页只做"选项目 / 建项目"这一件事，动作按钮放在工作台。
class ProjectListPage extends ConsumerWidget {
  const ProjectListPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final async = ref.watch(projectListProvider);

    return Scaffold(
      appBar: AppBar(
        title: const Text('预检拍照'),
        actions: [
          IconButton(
            tooltip: '刷新',
            onPressed: () => ref.invalidate(projectListProvider),
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => _createProject(context, ref),
        backgroundColor: AppTheme.accent,
        foregroundColor: Colors.white,
        icon: const Icon(Icons.add),
        label: const Text('新建项目'),
      ),
      body: async.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, st) => StageEmptyState(
          icon: Icons.error_outline,
          title: '读取项目失败',
          hint: '$e',
        ),
        data: (projects) {
          // 列表 + 回收站统一放进可滚动列：空列表时回收站仍可显示
          // （有可能"活跃项目为 0、但回收站里有项目"）。
          return SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 96),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (projects.isEmpty)
                  StageEmptyState(
                    icon: Icons.inventory_2_outlined,
                    title: '还没有项目',
                    hint: '一个项目 = 一次预检任务。\n新建项目后先导入客户给的货品清单，再去现场拍照。',
                    actionLabel: '新建项目',
                    onAction: () => _createProject(context, ref),
                  )
                else
                  ListView.separated(
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    itemCount: projects.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 10),
                    itemBuilder: (context, i) =>
                        _ProjectCard(summary: projects[i]),
                  ),
                const SizedBox(height: 18),
                const _RecycleBin(),
              ],
            ),
          );
        },
      ),
    );
  }

  Future<void> _createProject(BuildContext context, WidgetRef ref) async {
    final created = await showDialog<({String name, String? client})>(
      context: context,
      builder: (_) => const _NewProjectDialog(),
    );
    if (created == null || !context.mounted) return;

    final repo = ref.read(projectRepositoryProvider);
    final id = await repo.create(name: created.name, client: created.client);

    if (!context.mounted) return;
    // 建完直接进工作台，且停在"该导入清单"的状态 —— 少一次点击
    context.go('${AppRoutes.project}/$id');
  }
}

// ═══════════════════════════════════════════════════════════════

class _ProjectCard extends ConsumerWidget {
  const _ProjectCard({required this.summary});

  final ProjectSummary summary;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = summary;
    final dateStr = DateFormat('yyyy-MM-dd').format(s.createdAt);

    // 采集段的"比例"用"已拍照货品 / 清单总数"表达，
    // 因为用户心里的"拍完了没有"是按货品算的，不是按张数。
    final captureRatio = s.itemTotal == 0 ? 0.0 : (s.itemDone / s.itemTotal);

    return Card(
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: () => context.go('${AppRoutes.project}/${s.id}'),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 13, 14, 13),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      s.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        color: AppTheme.navy,
                      ),
                    ),
                  ),
                  StageBadge(
                    text: s.status.label,
                    color: _statusColor(s.status.code),
                  ),
                  // 删除菜单（软删入口）
                  PopupMenuButton<String>(
                    tooltip: '更多',
                    icon: const Icon(Icons.more_vert, size: 20),
                    onSelected: (v) {
                      if (v == 'delete') _confirmSoftDelete(context, ref, s);
                    },
                    itemBuilder: (_) => [
                      const PopupMenuItem(
                        value: 'delete',
                        child: Row(
                          children: [
                            Icon(Icons.delete_outline,
                                size: 18, color: AppTheme.red),
                            SizedBox(width: 8),
                            Text('删除项目',
                                style: TextStyle(color: AppTheme.red)),
                          ],
                        ),
                      ),
                    ],
                  ),
                ],
              ),
              const SizedBox(height: 3),
              Text(
                [
                  if (s.client != null && s.client!.isNotEmpty) s.client!,
                  dateStr,
                  '货品 ${s.itemTotal}',
                  '照片 ${s.photoTotal}',
                ].join('  ·  '),
                style: const TextStyle(fontSize: 12, color: AppTheme.textMuted),
              ),
              const SizedBox(height: 11),
              StageProgressBar(
                captureRatio: captureRatio,
                organizeRatio: s.organizeProgress,
                deliverDone: s.status.code == 'done',
                captureLabel: s.itemTotal == 0
                    ? '未导入清单'
                    : '已拍 ${s.itemDone}/${s.itemTotal}',
                organizeLabel: s.organizeDone ? '已清零' : '待处理 ${s.groupPending} 组',
                deliverLabel: s.status.code == 'done' ? '已完成' : '未交付',
                activeStage: s.itemTotal == 0
                    ? 0
                    : (!s.hasAnyPhoto ? 0 : (s.organizeDone ? 2 : 1)),
              ),
              const SizedBox(height: 9),
              Row(
                children: [
                  const Icon(Icons.arrow_forward, size: 13, color: AppTheme.accent),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Text(
                      s.nextActionLabel,
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: AppTheme.accent,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 软删：移到回收站（照片全部保留，可恢复）。
  Future<void> _confirmSoftDelete(
    BuildContext context,
    WidgetRef ref,
    ProjectSummary s,
  ) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除项目？'),
        content: Text(
          '「${s.name}」会先移到回收站，数据库和现场照片都还在，'
          '可随时从底部回收站恢复。\n\n'
          '若要彻底清空（含磁盘照片），在回收站里点「彻底删除」。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppTheme.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('移到回收站'),
          ),
        ],
      ),
    );
    if (ok != true || !context.mounted) return;

    await ref.read(projectRepositoryProvider).softDelete(s.id);
    if (!context.mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text('已把「${s.name}」移到回收站')));
  }

  Color _statusColor(String code) => switch (code) {
        'collecting' => AppTheme.navy,
        'organizing' => AppTheme.accent,
        'delivering' => AppTheme.green,
        _ => AppTheme.textMuted,
      };
}

// ═══════════════════════════════════════════════════════════════
// 回收站：软删的项目可恢复 / 彻底清盘
// ═══════════════════════════════════════════════════════════════

class _RecycleBin extends ConsumerWidget {
  const _RecycleBin();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final deleted = ref.watch(deletedProjectsProvider);

    return deleted.when(
      loading: () => const SizedBox.shrink(),
      error: (_, __) => const SizedBox.shrink(),
      data: (items) {
        if (items.isEmpty) return const SizedBox.shrink();
        return Container(
          decoration: BoxDecoration(
            color: AppTheme.redBg,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: AppTheme.red.withValues(alpha: 0.25)),
          ),
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(Icons.delete_sweep_outlined,
                      size: 16, color: AppTheme.red),
                  const SizedBox(width: 6),
                  Text(
                    '回收站（${items.length}）',
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: AppTheme.red,
                    ),
                  ),
                  const Spacer(),
                  TextButton(
                    onPressed: () => ref.invalidate(deletedProjectsProvider),
                    child: const Text('刷新', style: TextStyle(fontSize: 12)),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              ...items.map((s) => _RecycleTile(summary: s)),
            ],
          ),
        );
      },
    );
  }
}

class _RecycleTile extends ConsumerWidget {
  const _RecycleTile({required this.summary});

  final ProjectSummary summary;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = summary;
    final dateStr = DateFormat('yyyy-MM-dd').format(s.createdAt);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  s.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: AppTheme.navy,
                  ),
                ),
                Text(
                  '$dateStr · 货品 ${s.itemTotal} · 照片 ${s.photoTotal}',
                  style: const TextStyle(fontSize: 11, color: AppTheme.textMuted),
                ),
              ],
            ),
          ),
          TextButton(
            onPressed: () => _restore(context, ref, s),
            child: const Text('恢复'),
          ),
          const SizedBox(width: 4),
          TextButton(
            style: TextButton.styleFrom(foregroundColor: AppTheme.red),
            onPressed: () => _confirmPurge(context, ref, s),
            child: const Text('彻底删除'),
          ),        ],
      ),
    );
  }

  Future<void> _restore(
    BuildContext context,
    WidgetRef ref,
    ProjectSummary s,
  ) async {
    await ref.read(projectRepositoryProvider).restore(s.id);
    if (!context.mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text('已恢复「${s.name}」')));
  }

  /// 彻底清盘：强确认，删 DB + 磁盘照片。
  Future<void> _confirmPurge(
    BuildContext context,
    WidgetRef ref,
    ProjectSummary s,
  ) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('彻底删除？'),
        content: Text(
          '「${s.name}」及其全部数据库记录、磁盘上的原始照片与缩略图'
          '将被永久删除，无法恢复。\n\n'
          '如果还想保留，请点「取消」回回收站。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppTheme.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('彻底删除'),
          ),
        ],
      ),
    );
    if (ok != true || !context.mounted) return;

    await ref.read(projectRepositoryProvider).purge(s.id);
    if (!context.mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text('已彻底删除「${s.name}」')));
  }
}

// ═══════════════════════════════════════════════════════════════

class _NewProjectDialog extends StatefulWidget {
  const _NewProjectDialog();

  @override
  State<_NewProjectDialog> createState() => _NewProjectDialogState();
}

class _NewProjectDialogState extends State<_NewProjectDialog> {
  late final TextEditingController _name;
  final TextEditingController _client = TextEditingController();

  @override
  void initState() {
    super.initState();
    _name = TextEditingController(
      text: '预检-${DateFormat('yyyyMMdd').format(DateTime.now())}',
    );
  }

  @override
  void dispose() {
    _name.dispose();
    _client.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('新建项目'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _name,
            autofocus: true,
            decoration: const InputDecoration(
              labelText: '项目名称',
              hintText: '例：预检-20260922',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _client,
            decoration: const InputDecoration(
              labelText: '客户（可选）',
              border: OutlineInputBorder(),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () {
            final n = _name.text.trim();
            if (n.isEmpty) return;
            final c = _client.text.trim();
            Navigator.pop(context, (name: n, client: c.isEmpty ? null : c));
          },
          child: const Text('创建'),
        ),
      ],
    );
  }
}
