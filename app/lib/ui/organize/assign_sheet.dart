import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../app/theme.dart';
import '../../domain/assign/assign_service.dart';
import '../../domain/model/enums.dart';
import '../../domain/model/item_with_shot.dart';
import '../../domain/model/open_group.dart';
import '../widgets/stage_progress.dart';

/// 整组指派面板（§5.4 S4）。
///
/// 只做一件事：把「这一组照片」对上「一件货品」。
/// 确认动作最终走 [AssignService.confirmGroup] —— 归属写入的唯一入口，
/// 这里**绝不直接写数据库**（架构规则 3）。
///
/// 「已有一组归属」的货品在这里被置灰（一货一组在 UI 上就挡住），
/// 而不是等报告员在交付对照表里发现重复。
Future<void> showAssignSheet(
  BuildContext context,
  OpenGroup group, {
  required String projectId,
}) {
  return showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
    ),
    builder: (_) => _AssignSheet(group: group, projectId: projectId),
  );
}

class _AssignSheet extends ConsumerStatefulWidget {
  const _AssignSheet({required this.group, required this.projectId});

  final OpenGroup group;
  final String projectId;

  @override
  ConsumerState<_AssignSheet> createState() => _AssignSheetState();
}

class _AssignSheetState extends ConsumerState<_AssignSheet> {
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final items = ref.watch(allItemsProvider(widget.projectId));
    // AsyncValue 直接取值：加载中/失败时按"无占用"处理，
    // 不挡住指派 —— 占用集合只是 UI 前置拦截，真正的防线在 AssignService。
    final taken = ref
        .watch(assignedItemIdsProvider(widget.projectId))
        .valueOrNull ??
        const <String>{};
    final n = widget.group.photos.length;

    return Padding(
      padding: EdgeInsets.only(
        bottom: MediaQuery.of(context).viewInsets.bottom,
      ),
      child: SizedBox(
        height: MediaQuery.of(context).size.height * 0.78,
        child: Column(
          children: [
            // ── 头部 ──
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Text(
                        '指派这组照片',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w800,
                          color: AppTheme.navy,
                        ),
                      ),
                      const Spacer(),
                      StageBadge(text: '$n 张', color: AppTheme.blue),
                    ],
                  ),
                  const SizedBox(height: 5),
                  const Text(
                    '确认后整组照片都会归属到所选货品。选错了可以撤销，会留痕。',
                    style: TextStyle(
                      fontSize: 12,
                      color: AppTheme.textMuted,
                      height: 1.5,
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    autofocus: true,
                    onChanged: (v) => setState(() => _query = v),
                    decoration: InputDecoration(
                      hintText: '搜编码或品名…',
                      prefixIcon: const Icon(Icons.search, size: 20),
                      isDense: true,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(9),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 6),
            // ── 候选列表 ──
            Expanded(
              child: items.when(
                loading: () =>
                    const Center(child: CircularProgressIndicator()),
                error: (e, st) => StageEmptyState(
                  icon: Icons.error_outline,
                  title: '清单读取失败',
                  hint: '$e',
                ),
                data: (list) {
                  final q = _query.trim();
                  var rows = list;
                  if (q.isNotEmpty) {
                    rows = list
                        .where((it) =>
                            it.code.contains(q) ||
                            (it.name ?? '').contains(q) ||
                            // 按箱号搜 —— 现场是"我知道它在哪个箱"的动线
                            (it.containerSummary ?? '').contains(q))
                        .toList();
                  }
                  if (rows.isEmpty) {
                    return StageEmptyState(
                      icon: Icons.search_off,
                      title: '没有匹配的货品',
                      hint: '换个关键词试试（编码 / 品名 / 箱号）。'
                          '清单共 ${list.length} 件。',
                    );
                  }

                  // ── 按箱号分段（M5.1 · 老板 09-26 拍板）──
                  // 清单里一件箱号都没有时保持平铺，不给老清单加无意义段头。
                  final hasCarton = rows.any(
                    (it) => (it.containerSummary ?? '').trim().isNotEmpty,
                  );
                  if (!hasCarton) {
                    return ListView.builder(
                      itemCount: rows.length,
                      itemBuilder: (_, i) =>
                          _candidateTile(rows[i], taken),
                    );
                  }

                  final byCarton = <String, List<ItemWithShot>>{};
                  for (final it in rows) {
                    byCarton
                        .putIfAbsent(
                          (it.containerSummary ?? '').trim(),
                          () => [],
                        )
                        .add(it);
                  }
                  final keys = byCarton.keys.toList()
                    ..sort((a, b) {
                      if (a.isEmpty) return 1; // 未标箱号排最后
                      if (b.isEmpty) return -1;
                      return a.compareTo(b);
                    });
                  final entries = <Object>[]; // String 段头 | ItemWithShot 行
                  for (final k in keys) {
                    entries.add(k);
                    entries.addAll(byCarton[k]!);
                  }

                  return ListView.builder(
                    itemCount: entries.length,
                    itemBuilder: (_, i) {
                      final e = entries[i];
                      if (e is String) {
                        return _CartonHeaderTile(label: e);
                      }
                      return _candidateTile(e as ItemWithShot, taken);
                    },
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 候选行（平铺与分箱两种布局共用同一份行样式）。
  Widget _candidateTile(ItemWithShot it, Set<String> taken) {
    final occupied = taken.contains(it.id);
    return ListTile(
      enabled: !occupied,
      dense: true,
      title: Row(
        children: [
          Text(
            it.code,
            style: const TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w800,
              fontFamily: 'monospace',
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              it.displayName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 13),
            ),
          ),
        ],
      ),
      subtitle: Text(
        occupied
            ? '已有一组归属（一货一组）'
            : '已拍 ${it.shotCount}/${it.requiredPhotos} 张'
                '${it.spec == null ? '' : ' · ${it.spec}'}',
        style: TextStyle(
          fontSize: 11.5,
          color: occupied
              ? AppTheme.textMuted
              : (it.reachedRequired ? AppTheme.green : AppTheme.textMuted),
        ),
      ),
      trailing: occupied
          ? const Icon(Icons.lock_outline,
              size: 17, color: AppTheme.textMuted)
          : const Icon(Icons.check_circle_outline,
              size: 19, color: AppTheme.accent),
      onTap: occupied ? null : () => _confirm(it.id, it.code),
    );
  }

  Future<void> _confirm(String itemId, String code) async {
    final messenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context);
    try {
      await ref.read(assignServiceProvider).confirmGroup(
            widget.group.groupId,
            itemId: itemId,
            source: AssignSource.manual,
          );
      navigator.pop();
      messenger.showSnackBar(
        SnackBar(
          content:
              Text('已指派给 $code（${widget.group.photos.length} 张）'),
        ),
      );
    } catch (e) {
      messenger.showSnackBar(
        SnackBar(content: Text('指派失败：$e')),
      );
    }
  }
}

/// 候选列表的箱号段头（M5.1）。空 label = 未标箱号。
class _CartonHeaderTile extends StatelessWidget {
  const _CartonHeaderTile({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final noCarton = label.isEmpty;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
      child: Row(
        children: [
          Icon(
            noCarton ? Icons.help_outline : Icons.inventory_2_outlined,
            size: 14,
            color: noCarton ? AppTheme.textMuted : AppTheme.blue,
          ),
          const SizedBox(width: 5),
          Text(
            noCarton ? '未标箱号' : label,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w800,
              color: noCarton ? AppTheme.textMuted : AppTheme.blue,
            ),
          ),
        ],
      ),
    );
  }
}
