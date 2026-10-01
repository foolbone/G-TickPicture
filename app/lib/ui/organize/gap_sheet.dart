import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../app/router.dart';
import '../../app/theme.dart';
import '../../domain/model/item_with_shot.dart';
import '../widgets/stage_progress.dart';

/// 清单缺口面板：**清单里有、但还没有照片的货品**。
///
/// ═══════════════════════════════════════════════════════════════
/// 为什么这块必须留（2026-10-01 概览页下线时的取舍）
/// ═══════════════════════════════════════════════════════════════
/// 概览 Tab 整体删掉时，其余内容（三段式进度条、四个数字卡片、
/// 作业流程说明、换项目入口）都是"看一眼就没了"的装饰，唯独这份清单
/// 是**唯一能可靠回答"漏拍了哪件"的地方** —— 它不依赖 OCR 是否成功，
/// 直接拿清单和已有照片做差集。所以它不是被删掉，而是被搬到了
/// 干这活的页面：补拍就在这里发起。
///
/// 用法：照片页覆盖率头部点「缺口 N 件」→ [showGapSheet]。
void showGapSheet(BuildContext context, {required String projectId}) {
  showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (ctx) => DraggableScrollableSheet(
      initialChildSize: 0.62,
      minChildSize: 0.3,
      maxChildSize: 0.92,
      expand: false,
      builder: (_, controller) => _GapSheetBody(
        projectId: projectId,
        scrollController: controller,
      ),
    ),
  );
}

class _GapSheetBody extends ConsumerWidget {
  const _GapSheetBody({
    required this.projectId,
    required this.scrollController,
  });

  final String projectId;
  final ScrollController scrollController;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final async = ref.watch(gapItemsProvider(projectId));

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
          child: Row(
            children: [
              const Text(
                '清单缺口',
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                  color: AppTheme.navy,
                ),
              ),
              const SizedBox(width: 6),
              const Tooltip(
                message: '清单里有、但还没有照片的货品。\n'
                    '这是唯一能可靠回答「漏拍了哪件」的地方。',
                child: Icon(Icons.info_outline,
                    size: 15, color: AppTheme.textMuted),
              ),
              const Spacer(),
              async.maybeWhen(
                data: (list) => StageBadge(
                  text: '${list.length} 件',
                  color: list.isEmpty ? AppTheme.green : AppTheme.amber,
                ),
                orElse: () => const SizedBox.shrink(),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: async.when(
            loading: () =>
                const Center(child: CircularProgressIndicator()),
            error: (e, st) => Padding(
              padding: const EdgeInsets.all(20),
              child: Text('$e', style: const TextStyle(fontSize: 12.5)),
            ),
            data: (list) {
              if (list.isEmpty) {
                return const Center(
                  child: Padding(
                    padding: EdgeInsets.all(20),
                    child: Text(
                      '清单里的货品都已有照片。',
                      style: TextStyle(fontSize: 13, color: AppTheme.green),
                    ),
                  ),
                );
              }
              return ListView.separated(
                controller: scrollController,
                itemCount: list.length,
                separatorBuilder: (_, __) => const Divider(height: 1),
                itemBuilder: (_, i) => _GapTile(item: list[i]),
              );
            },
          ),
        ),
        // ── 底部主行动：直接去补拍 ──
        // 看缺口的唯一理由就是"还差哪件没拍"，所以出口必须是相机，
        // 而不是"知道了然后自己找入口"。
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
            child: SizedBox(
              width: double.infinity,
              height: 48,
              child: FilledButton.icon(
                onPressed: () {
                  Navigator.of(context).pop();
                  context.push(
                    '${AppRoutes.project}/$projectId/${AppRoutes.capture}',
                  );
                },
                style: FilledButton.styleFrom(
                  backgroundColor: AppTheme.accent,
                ),
                icon: const Icon(Icons.photo_camera, size: 19),
                label: const Text('去补拍'),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _GapTile extends StatelessWidget {
  const _GapTile({required this.item});

  final ItemWithShot item;

  @override
  Widget build(BuildContext context) {
    final name = item.name;
    final container = item.containerSummary;
    final multi = item.spansMultipleContainers;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
      child: Row(
        children: [
          Text(
            item.code,
            style: const TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              fontFamily: 'monospace',
              color: AppTheme.textMain,
            ),
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Text(
              name ?? '',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 12, color: AppTheme.textMuted),
            ),
          ),
          // 箱号只在清单提供时才出现 —— 多数清单没有这一列，
          // 界面必须能什么都不显示。
          if (container != null) ...[
            const SizedBox(width: 7),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: AppTheme.blueBg,
                borderRadius: BorderRadius.circular(4),
                border: Border.all(
                  color: AppTheme.blue.withValues(alpha: 0.25),
                ),
              ),
              child: Text(
                multi ? '$container 等' : container,
                style: const TextStyle(
                  fontSize: 11,
                  color: AppTheme.blue,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
