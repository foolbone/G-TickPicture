import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../app/router.dart';
import '../../app/theme.dart';
import '../../domain/model/assigned_group.dart';
import '../../domain/model/bulk_confirm_candidate.dart';
import '../../domain/model/enums.dart';
import '../../domain/model/open_group.dart';
import '../../domain/model/project_summary.dart';
import '../capture/import_actions.dart';
import '../widgets/stage_progress.dart';
import 'assign_sheet.dart';
import 'gap_sheet.dart';
import 'photo_viewer_page.dart';

/// P3 · **照片**页（工作台底部导航第一项，2026-10-01 改名 + 合并采集）。
///
/// ═══════════════════════════════════════════════════════════════
/// 这一页现在同时管两件事：**往里加照片** 和 **把照片对上货品**。
/// ═══════════════════════════════════════════════════════════════
/// 2026-10-01 之前：拍照在「采集」Tab、对货品在「整理」Tab。问题是
/// 「采集」Tab 里**只有一个**进相机的按钮 —— 为一个按钮占一条底部导航位
/// 是纯浪费；而真正干活的「整理」页却拿不到相机，拍完还得先切 Tab。
/// 现在合成一页，顶部常驻「拍照入库 / 相册导入」，下面是待处理与已指派。
///
/// 相机本身**保留为独立全屏路由**（见 [_openCamera]）：取景必须占满整屏，
/// 内嵌到列表上方只剩半屏，且相机生命周期会和列表刷新互相牵扯。
///
/// 只显示剩下的：确认过的组从待办流消失，列表只会越来越短。
/// 进页自动补一轮分组（幂等）——「现场随手清一段」回来，
/// 新拍的照片已经在等着了，不需要任何手动刷新动作。
///
/// 说明：OCR 建议功能已按老板 2026-09-29 决定移除（识别从未成功过），
/// 归属改回纯手动指派；识别引擎 / 管道代码保留在 domain/ocr、domain/suggest，
/// 日后要恢复只需重新接回入口。
///
/// P4 · 真机反馈（2026-09-24）新增「已指派」页签：v3.1「只显示缺口」
/// 让已确认的组从待办流消失是对的（列表越干越短），但副作用是
/// 指派错了的人**找不到那组照片在哪** —— 真机原话：
/// 「在整理时，无法看到已经指派的照片，导致无法修改」。
/// 修法是并行的第二条流（见 AssignedGroup），不动待办流的语义。
class OrganizePage extends ConsumerStatefulWidget {
  const OrganizePage({
    super.key,
    required this.projectId,
    required this.summary,
  });

  final String projectId;
  final ProjectSummary summary;

  @override
  ConsumerState<OrganizePage> createState() => _OrganizePageState();
}

class _OrganizePageState extends ConsumerState<OrganizePage> {
  bool _mergeMode = false;
  final _picked = <String>{};

  /// 当前页签：0 = 待处理（默认，保持"只看缺口"），1 = 已指派。
  int _viewIndex = 0;

  /// 当前部类：0 = 预检（默认），1 = 监装（老板 2026-09-27 拍板）。
  ///
  /// 与 [_viewIndex] 是两层：部类回答"这批照片是什么"，页签回答
  /// "预检这一段还剩什么没干"。监装没有待处理/已指派之分 ——
  /// 它不与清单对应，也就没有"待办"。
  int _sectionIndex = 0;

  @override
  void initState() {
    super.initState();
    // P4 · 诉求 3：分组补跑已经移到 `openGroupsProvider` 里（数据驱动）——
    // 这里不再手动调 regroupPending。原因见该 provider 的注释：
    // 「进页跑一次」在 IndexedStack 下只会执行一次，之后新拍的照片
    // 永远不会被分组，导致整理页看起来是空的。

    // 缩略图补齐（2026-09-29「整理页缩略图显示不出来」）：
    // 缩略图是**入库之后**才异步生成的（不阻塞快门、不阻塞导入）。用户导入
    // 完马上进本页时，列表读到的 thumbPath 还是 null，而列表**不会自己刷新**
    // —— 看上去就是一整片空白。进页先补一轮，补完 invalidate 让列表重读。
    // 历史项目里因为失败 / 中断而缺缩略图的照片也一并救回（photosMissingThumb
    // 只挑 thumbPath IS NULL 的那些）。
    Future.microtask(() async {
      try {
        final n = await ref
            .read(captureServiceProvider)
            .backfillThumbnails(widget.projectId);
        if (n <= 0 || !mounted) return;
        ref.invalidate(openGroupsProvider(widget.projectId));
        ref.invalidate(assignedGroupsProvider(widget.projectId));
        ref.invalidate(supervisionPhotosProvider(widget.projectId));
      } catch (_) {/* 缩略图只影响观感，绝不挡路 */}
    });
  }

  @override
  void dispose() {
    super.dispose();
  }

  /// 下拉刷新（P4 · 诉求 3 的手动兜底）。
  ///
  /// 先补一轮分组（把刚拍还没入组的照片聚起来），再让待办流重新读一次。
  /// `regroupPending` 有重入锁，与自动路径并发也不会重复建组。
  Future<void> _manualRefresh() async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      final n = await ref
          .read(organizeRepositoryProvider)
          .regroupPending(widget.projectId);
      // provider 是 family 流的，补组写库后 watchOpenGroups 会自动推新值；
      // 但 invalidate 一次能确保「下拉」这个动作有确定的反馈。
      ref.invalidate(openGroupsProvider(widget.projectId));
      if (!mounted) return;
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            n > 0 ? '已整理出 $n 组新照片' : '已是最新 —— 没有待整理的照片',
          ),
          duration: const Duration(seconds: 2),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      messenger.showSnackBar(SnackBar(content: Text('刷新失败：$e')));
    }
  }

  void _enterMergeMode() => setState(() => _mergeMode = true);
  void _exitMergeMode() => setState(() {
        _mergeMode = false;
        _picked.clear();
      });

  void _togglePick(String groupId) {
    setState(() {
      if (_picked.contains(groupId)) {
        _picked.remove(groupId);
      } else {
        _picked.add(groupId);
      }
    });
  }

  Future<void> _assign(OpenGroup g) async {
    await showAssignSheet(context, g, projectId: widget.projectId);
  }

  /// 一键确认高置信（§5.4 S3）：先弹可复核列表，人看完再执行。
  Future<void> _bulkConfirm() async {
    final messenger = ScaffoldMessenger.of(context);
    final projectId = widget.projectId;

    // 现算一份最新预览（provider 快照可能落后于刚完成的确认）。
    final List<BulkConfirmCandidate> list;
    try {
      list = await ref.read(bulkConfirmPreviewProvider(projectId).future);
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('预览失败：$e')));
      return;
    }
    if (!mounted) return;
    if (list.isEmpty) {
      messenger.showSnackBar(
        const SnackBar(content: Text('目前没有可以一键确认的建议')),
      );
      return;
    }

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (_) => _BulkConfirmDialog(candidates: list),
    );
    if (confirmed != true || !mounted) return;

    final after = ScaffoldMessenger.of(context);
    try {
      final n = await ref
          .read(assignServiceProvider)
          .bulkConfirmHighConfidence(projectId);
      after.showSnackBar(
        SnackBar(content: Text('已批量确认 $n 组 —— 每一组都有决策记录可查')),
      );
    } on StateError {
      after.showSnackBar(
        const SnackBar(content: Text('部分货品刚被占用，未全部确认 —— 稍后刷新再看')),
      );
    } catch (e) {
      after.showSnackBar(SnackBar(content: Text('批量确认失败：$e')));
    } finally {
      // 预览是 autoDispose 快照，执行后必须失效重算
      ref.invalidate(bulkConfirmPreviewProvider(projectId));
    }
  }

  /// 把一张照片移出组（长按缩略图）。它会落进新的独立组，仍在待办流里。
  Future<void> _moveOut(String photoId) async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      await ref
          .read(organizeRepositoryProvider)
          .movePhotoOut(widget.projectId, photoId);
      messenger.showSnackBar(
        const SnackBar(content: Text('已移出 —— 它现在自成一组')),
      );
    } on StateError {
      messenger.showSnackBar(
        const SnackBar(content: Text('这张刚被确认过，稍后再试')),
      );
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('移出失败：$e')));
    }
  }

  /// 合并所选：先选中的是目标组，其余并进去。
  Future<void> _merge() async {
    if (_picked.length < 2) return;
    final messenger = ScaffoldMessenger.of(context);
    final ids = _picked.toList();
    try {
      await ref.read(organizeRepositoryProvider).mergeGroups(
            widget.projectId,
            targetGroupId: ids.first,
            otherGroupIds: ids.sublist(1),
          );
      setState(_exitMergeMode);
      messenger.showSnackBar(
        SnackBar(content: Text('已合并 ${ids.length} 组')),
      );
    } on StateError {
      messenger.showSnackBar(
        const SnackBar(content: Text('其中一组刚被确认过，稍后再试')),
      );
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('合并失败：$e')));
    }
  }

  /// 打开全屏查看（P4 诉求 2）。
  ///
  /// ⚠️ 全屏页是**唯一**允许解码原图的地方（见 `GroupPhotoThumb.originalPath`）。
  Future<void> _openViewer(OpenGroup g, int index) async {
    if (g.photos.isEmpty) return;
    await Navigator.of(context).push<int>(
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => PhotoViewerPage(
              projectId: widget.projectId,
              group: g,
              initialIndex: index,
            ),
      ),
    );
  }

  /// 删除一张照片（组内逐张删 / 监装墙逐张删共用入口，M7）。
  ///
  /// 走 [photoDeletionServiceProvider] —— 事务内连带清理 OCR token /
  /// 一照多货附加关联 / 照片级归属记录，并维护所在组的封面与计数
  /// （删空则连组一起删）；磁盘文件尽力而为删。不碰 itemId。
  Future<void> _deletePhoto(String photoId) async {
    final messenger = ScaffoldMessenger.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除这张照片？'),
        content: const Text(
          '照片与它的缩略图、OCR 缓存会从本项目中删除。\n'
          '若它是所在组的最后一张，该组也会被移除。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppTheme.red),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;

    try {
      await ref.read(photoDeletionServiceProvider).deletePhoto(photoId);
    } catch (e) {
      if (!mounted) return;
      messenger.showSnackBar(SnackBar(content: Text('删除失败：$e')));
      return;
    }
    if (!mounted) return;
    // 三条流都靠 drift watch 自动刷新，这里显式 invalidate 一次确保即时
    ref.invalidate(openGroupsProvider(widget.projectId));
    ref.invalidate(assignedGroupsProvider(widget.projectId));
    ref.invalidate(supervisionPhotosProvider(widget.projectId));
    messenger.showSnackBar(const SnackBar(content: Text('已删除照片')));
  }

  /// 删除整组（含组内全部照片、从属数据、磁盘文件、组级归属记录，M7）。
  Future<void> _deleteGroup(String groupId, int seq) async {
    final messenger = ScaffoldMessenger.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除整组？'),
        content: Text('第 $seq 组及其全部照片会一并删除，且不可恢复。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppTheme.red),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('删除整组'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;

    try {
      await ref.read(photoDeletionServiceProvider).deleteGroup(groupId);
    } catch (e) {
      if (!mounted) return;
      messenger.showSnackBar(SnackBar(content: Text('删除失败：$e')));
      return;
    }
    if (!mounted) return;
    ref.invalidate(openGroupsProvider(widget.projectId));
    ref.invalidate(assignedGroupsProvider(widget.projectId));
    ref.invalidate(supervisionPhotosProvider(widget.projectId));
    messenger.showSnackBar(SnackBar(content: Text('已删除第 $seq 组')));
  }

  // ── 组内添加照片（2026-09-30）──────────────────────────────

  /// 给一个**待处理**组补照片：从相册选，或现场补拍。
  ///
  /// 两条路殊途同归：照片先照常入库（source=album 批次 / 相机批次），
  /// 再由 [OrganizeRepository.attachPhotosToGroup] 挂进目标组 ——
  /// 挂组是移动语义，即便自动分组抢先收走了照片也能搬回来。
  ///
  /// 只在待处理视图提供入口：已指派组不再收人（confirmGroup 按组回填
  /// 照片 itemId，事后加进来的照片会漏出交付计划），要补先撤销归属。
  /// 打开全屏相机拍照入库（2026-10-01：采集 Tab 下线后的入口）。
  ///
  /// 相机**保留为独立全屏路由**而不是内嵌在本页：取景必须占满整屏 ——
  /// 内嵌只剩半屏，且相机的生命周期（初始化 / 释放 / 前后台切换）会和
  /// 列表的流刷新互相牵扯，风险明显更高。
  ///
  /// 组内补拍走另一条链路（[_addPhotosToGroup]，路由带 `?group=`），
  /// 那条不变；这里是"往项目里加照片"的通用入口。
  Future<void> _openCamera() async {
    final projectId = widget.projectId;
    await context.push(
      '${AppRoutes.project}/$projectId/${AppRoutes.capture}',
    );
    if (!mounted) return;
    // 拍完回来：照片入库时分好组，流推送本身会更新；这里再 invalidate
    // 一次，是为了让"回来就能看见"这件事有确定反馈，而不是等下一次推送。
    ref.invalidate(openGroupsProvider(projectId));
    ref.invalidate(supervisionPhotosProvider(projectId));
    ref.invalidate(projectSummaryProvider(projectId));
  }

  Future<void> _addPhotosToGroup(OpenGroup g) async {
    final projectId = widget.projectId;
    final label = '第 ${g.seq} 组';

    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 6),
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: Text('从相册选择 → 加入$label'),
              subtitle: const Text('在手机相册里选中照片补进这组',
                  style: TextStyle(fontSize: 12)),
              onTap: () => Navigator.of(ctx).pop('gallery'),
            ),
            ListTile(
              leading: const Icon(Icons.photo_camera_outlined),
              title: Text('相机拍摄 → 加入$label'),
              subtitle: const Text('打开相机补拍，拍完自动加入这组',
                  style: TextStyle(fontSize: 12)),
              onTap: () => Navigator.of(ctx).pop('camera'),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (choice == null || !mounted) return;

    if (choice == 'gallery') {
      await runGalleryImport(
        context,
        ref,
        projectId,
        intoGroupId: g.groupId,
        groupLabel: label,
      );
      return;
    }

    // 相机补拍：路由带 ?group=<id>&gseq=<seq>；退出时带回本会话照片 id
    final messenger = ScaffoldMessenger.of(context);
    final shots = await context.push<List<String>>(
      '${AppRoutes.project}/$projectId/${AppRoutes.capture}'
      '?group=${Uri.encodeComponent(g.groupId)}&gseq=${g.seq}',
    );
    if (shots == null || shots.isEmpty || !mounted) return;

    try {
      await ref
          .read(organizeRepositoryProvider)
          .attachPhotosToGroup(projectId, g.groupId, shots);
      ref.invalidate(openGroupsProvider(projectId));
      messenger.showSnackBar(
        SnackBar(content: Text('已把 ${shots.length} 张照片加入$label')),
      );
    } catch (e) {
      messenger.showSnackBar(SnackBar(
        content: Text('照片已拍，但加入组失败：$e\n可在待处理列表里手动合并。'),
        duration: const Duration(seconds: 4),
      ));
    }
  }

  // ── 已指派视图（P4 · 真机反馈修复）──────────────────────────

  /// 撤销一组的归属。确认弹窗是刻意的：撤销会把整组照片从
  /// "已完成"退回"待处理"，误触一次就要重新指派一遍。
  ///
  /// 写入口仍然是 AssignService.revokeGroup（决策记录只吊销不删除，
  /// "谁在什么时候改过什么"永远查得到 —— 架构规则 3）。
  Future<void> _revoke(AssignedGroup g) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('撤销这组归属？'),
        content: Text(
          '第 ${g.seq} 组（${g.photoCount} 张）目前指派给 '
          '「${g.itemCode}」。\n\n撤销后这组照片回到待处理列表，'
          '可以重新指派。撤销记录会留痕，随时可查。',
          style: const TextStyle(fontSize: 13.5, height: 1.6),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            style: FilledButton.styleFrom(backgroundColor: AppTheme.accent),
            child: const Text('撤销归属'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;

    final messenger = ScaffoldMessenger.of(context);
    try {
      await ref.read(assignServiceProvider).revokeGroup(g.groupId);
      messenger.showSnackBar(
        SnackBar(content: Text('已撤销 → ${g.itemCode}（回到待处理）')),
      );
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('撤销失败：$e')));
    }
  }

  /// 改派 = 撤销 + 立即打开指派面板。
  ///
  /// 两步合一步的原因：用户在已指派视图里点"改派"时意图已经明确
  /// （这组指错了），让他"先撤销、再找到那组、再点指派"是三步冤枉路。
  Future<void> _reassign(AssignedGroup g) async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      await ref.read(assignServiceProvider).revokeGroup(g.groupId);
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('撤销失败：$e')));
      return;
    }
    if (!mounted) return;
    // 撤销成功后组已回到待办流 —— 用纯展示的 OpenGroup 打开指派面板
    //（面板只需要 groupId 和照片数，见 toOpenGroup 的注释）。
    await showAssignSheet(context, g.toOpenGroup(), projectId: widget.projectId);
  }

  /// 拖拽合并（P4 诉求 2）：把 [draggedGroupId] 并进 [targetGroupId]。
  ///
  /// 与 [_merge] 走同一个仓储方法 —— 拖拽只是换了种**输入方式**，
  /// 落库路径完全一致（同样要过「已确认组不可合并」的校验）。
  ///
  /// 确认弹窗是刻意的：合并会让整组照片换归属对象，误拖一次就要
  /// 重新拆开。给一次"看清楚了再点"的机会，成本远低于返工。
  Future<void> _mergeByDrag({
    required String draggedGroupId,
    required String targetGroupId,
    required List<OpenGroup> allGroups,
  }) async {
    if (draggedGroupId == targetGroupId) return;

    final dragged = allGroups.firstWhere(
      (g) => g.groupId == draggedGroupId,
      orElse: () => allGroups.first,
    );
    final target = allGroups.firstWhere(
      (g) => g.groupId == targetGroupId,
      orElse: () => allGroups.first,
    );
    // 兜底：万一 id 都没匹配上（列表已刷新），直接放弃而不是乱合并
    if (dragged.groupId != draggedGroupId || target.groupId != targetGroupId) {
      return;
    }

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('合并这两组？'),
        content: Text(
          '把「第 ${dragged.seq} 组（${dragged.photoCount} 张）」'
          '并进「第 ${target.seq} 组（${target.photoCount} 张）」。\n\n'
          '合并后是第 ${target.seq} 组，共 '
          '${dragged.photoCount + target.photoCount} 张照片。',
          style: const TextStyle(fontSize: 13.5, height: 1.6),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            style: FilledButton.styleFrom(backgroundColor: AppTheme.accent),
            child: const Text('合并'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;

    final messenger = ScaffoldMessenger.of(context);
    try {
      await ref.read(organizeRepositoryProvider).mergeGroups(
            widget.projectId,
            targetGroupId: target.groupId,
            otherGroupIds: [dragged.groupId],
          );
      messenger.showSnackBar(
        SnackBar(content: Text('已并入第 ${target.seq} 组')),
      );
    } on StateError {
      messenger.showSnackBar(
        const SnackBar(content: Text('其中一组刚被确认过，不能再合并了')),
      );
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('合并失败：$e')));
    }
  }

  // ── 箱号 / 部类（老板 2026-09-27 拍板）────────────────────
  //
  // ⚠️ 这两个动作**都不碰归属**：箱号与部类只决定"交付包里放哪个
  // 文件夹"，与"这组照片属于哪件货"正交。所以它们走 OrganizeRepository
  // 而不是 AssignService —— 不需要决策凭据（那不是事实判断）。

  /// 指定 / 修改 / 清除一组照片的箱号。
  ///
  /// 箱号**由人输入**，不查清单（老板拍板原话：
  /// 「分组时，由用户输入或指定箱号，不依赖货品清单」）。
  /// 清单里的箱号列只作为清单信息保留，不参与分箱。
  Future<void> _setCarton(OpenGroup g) async {
    final result = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(14)),
      ),
      builder: (ctx) => _CartonSheet(
        projectId: widget.projectId,
        current: g.carton,
        photoCount: g.photos.length,
      ),
    );
    // null = 用户取消（面板 pop 时不带值）；'' = 明确要清除箱号
    if (result == null || !mounted) return;

    final messenger = ScaffoldMessenger.of(context);
    try {
      await ref
          .read(organizeRepositoryProvider)
          .setGroupCarton(g.groupId, result);
      ref.invalidate(cartonsProvider(widget.projectId));
      if (!mounted) return;
      messenger.showSnackBar(
        SnackBar(
          content: Text(result.isEmpty ? '已清除箱号' : '已归入「$result」箱'),
          duration: const Duration(seconds: 2),
        ),
      );
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('设置失败：$e')));
    }
  }

  /// 把一组照片标为**监装**（装柜过程，与清单无关）。
  Future<void> _markSupervision(String groupId, int seq) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('标为监装照片？'),
        content: Text(
          '第 $seq 组会被移到「监装」：\n\n'
          '· 不再需要对应货品编码\n'
          '· 不参与箱号分组，交付时全部进「监装」文件夹\n'
          '· 用原始文件名，不再按编码重命名\n\n'
          '标错了可以在监装页改回预检。',
          style: const TextStyle(fontSize: 13.5, height: 1.6),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            style: FilledButton.styleFrom(backgroundColor: AppTheme.accent),
            child: const Text('标为监装'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;

    final messenger = ScaffoldMessenger.of(context);
    try {
      await ref
          .read(organizeRepositoryProvider)
          .setGroupCategory(groupId, PhotoCategory.supervision);
      if (!mounted) return;
      messenger.showSnackBar(
        const SnackBar(
          content: Text('已标为监装 —— 在「监装」页可以看到，'
              '交付时进「监装」文件夹'),
          duration: Duration(seconds: 3),
        ),
      );
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('标记失败：$e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final groups = ref.watch(openGroupsProvider(widget.projectId));
    final assigned = ref.watch(assignedGroupsProvider(widget.projectId));
    final assignedCount = assigned.valueOrNull?.length ?? 0;
    final bulk = ref.watch(bulkConfirmPreviewProvider(widget.projectId));
    final bulkCount = bulk.valueOrNull?.length ?? 0;
    final s = widget.summary;
    final isAssignedView = _viewIndex == 1;

    return Column(
      children: [
        Row(
          children: [
            Expanded(
              child: _PartSwitch(
                index: _sectionIndex,
                onChanged: (i) => setState(() {
                  _sectionIndex = i;
                  if (_mergeMode) _exitMergeMode();
                }),
              ),
            ),
          ],
        ),

        // ── 主行动条：拍照入库 + 相册导入 ──
        // 2026-10-01：采集 Tab 下线，拍照入口并进本页。
        // 拍照是这一页最高频的动作，给最显眼的位置（实心 + 占 3/5 宽）；
        // 相册导入是补漏手段，次级样式。
        //
        // ⚠️ 只在**预检**部类下出现：入库的照片固定是预检（photos.category
        // 默认 precheck），在监装部类下按快门会拍出"这里看不见的照片"。
        // 监装照片的来源是：在预检里把整组标为监装 —— 见下面那行提示。
        if (_sectionIndex == 0)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 2),
            child: Row(
              children: [
                Expanded(
                  flex: 3,
                  child: SizedBox(
                    height: 46,
                    child: FilledButton.icon(
                      onPressed: _openCamera,
                      style: FilledButton.styleFrom(
                        backgroundColor: AppTheme.accent,
                      ),
                      icon: const Icon(Icons.photo_camera, size: 19),
                      label: const Text('拍照入库'),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  flex: 2,
                  child: SizedBox(
                    height: 46,
                    child: OutlinedButton.icon(
                      // 导入手机里已有的照片 —— 目的就是"补进这批去对应货品"，
                      // 放在干这活的页面最顺手。导入成功后待办流自动重读。
                      onPressed: () =>
                          runGalleryImport(context, ref, widget.projectId),
                      icon: const Icon(Icons.photo_library_outlined, size: 18),
                      label: const Text('相册导入'),
                    ),
                  ),
                ),
              ],
            ),
          )
        else
          const Padding(
            padding: EdgeInsets.fromLTRB(14, 8, 14, 4),
            child: Text(
              '监装照片在「预检」里拍 —— 拍完回到预检列表，'
              '把整组标为监装即可。',
              style: TextStyle(
                fontSize: 11.5,
                color: AppTheme.textMuted,
                height: 1.5,
              ),
            ),
          ),
        // 监装：一张照片墙就够（不与清单对应、不分箱、不指派）。
        if (_sectionIndex == 1)
          Expanded(
            child: _SupervisionWall(
              projectId: widget.projectId,
              onDeletePhoto: (id) => _deletePhoto(id),
            ),
          )
        else ...[
        _CoverageHeader(
          projectId: widget.projectId,
          summary: s,
          mergeMode: _mergeMode,
          onToggleMerge: _mergeMode ? _exitMergeMode : _enterMergeMode,
          viewIndex: _viewIndex,
          onViewChanged: (i) => setState(() {
            _viewIndex = i;
            // 切页签 = 换一种工作模式，合并模式只在待处理里有意义
            if (_mergeMode) _exitMergeMode();
          }),
          assignedCount: assignedCount,
        ),
        if (!isAssignedView)
          ...[
            // ── 一键确认入口（§5.4 S3：有可确认的组才出现）──
            if (!_mergeMode && bulkCount > 0)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                child: SizedBox(
                  width: double.infinity,
                  height: 44,
                  child: FilledButton.tonalIcon(
                    onPressed: _bulkConfirm,
                    style: FilledButton.styleFrom(
                      backgroundColor: AppTheme.green.withValues(alpha: 0.13),
                      foregroundColor: AppTheme.green,
                    ),
                    icon: const Icon(Icons.done_all, size: 18),
                    label: Text('一键确认 $bulkCount 组高置信建议'),
                  ),
                ),
              ),
          ],
        Expanded(
          child: isAssignedView
              ? _AssignedListView(
                  projectId: widget.projectId,
                  onRevoke: _revoke,
                  onReassign: _reassign,
                  onOpenPhoto: (g, index) =>
                      _openViewer(g.toOpenGroup(), index),
                  onDeleteGroup: (g) => _deleteGroup(g.groupId, g.seq),
                  onDeletePhoto: (g, id) => _deletePhoto(id),
                )
              : RefreshIndicator(
                  // P4 · 诉求 3 的手动兜底：万一自动补组因为某些原因没跟上，
                  // 下拉一下就能强制补一轮分组 + 重读待办流。
                  // 自动路径已由 openGroupsProvider 负责，这是"人的手指"这一层保险。
                  onRefresh: _manualRefresh,
                  child: groups.when(
                    loading: () =>
                        const Center(child: CircularProgressIndicator()),
                    error: (e, st) => StageEmptyState(
                      icon: Icons.error_outline,
                      title: '待处理组读取失败',
                      hint: '$e',
                    ),
                    data: (list) {
                      if (list.isEmpty) {
                        // 空态也要能下拉 —— 用 AlwaysScrollable 让它可滚动
                        return ListView(
                          physics: const AlwaysScrollableScrollPhysics(),
                          children: [
                            SizedBox(
                              height:
                                  MediaQuery.of(context).size.height * 0.5,
                              child: _AllDoneCard(summary: s),
                            ),
                          ],
                        );
                      }
                      return ListView.builder(
                        physics: const AlwaysScrollableScrollPhysics(),
                        padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
                        itemCount: list.length,
                        itemBuilder: (_, i) {
                          final g = list[i];
                          return _GroupCard(
                            group: g,
                            mergeMode: _mergeMode,
                            picked: _picked.contains(g.groupId),
                            onPick: () => _togglePick(g.groupId),
                            onAssign: () => _assign(g),
                            onAddPhotos: () => _addPhotosToGroup(g),
                            onMoveOut: (photoId) => _moveOut(photoId),
                            onOpenPhoto: (index) => _openViewer(g, index),
                            onSetCarton: () => _setCarton(g),
                            onMarkSupervision: () =>
                                _markSupervision(g.groupId, g.seq),
                            onDeletePhoto: (photoId) => _deletePhoto(photoId),
                            onDeleteGroup: () =>
                                _deleteGroup(g.groupId, g.seq),
                            // 拖拽合并：拖到本卡片上就并入本组。
                            // 合并模式下禁用（那时用的是"勾选 + 合并按钮"这套）。
                            onDroppedOn:
                                _mergeMode ? null : (draggedId) => _mergeByDrag(
                                      draggedGroupId: draggedId,
                                      targetGroupId: g.groupId,
                                      allGroups: list,
                                    ),
                          );
                        },
                      );
                    },
                  ),
                ),
        ),
        if (!isAssignedView && _mergeMode)
          _MergeBar(
            pickedCount: _picked.length,
            onMerge: _merge,
          ),
        ],
      ],
    );
  }
}

// ═══════════════════════════════════════════════════════════════
// 覆盖率仪表（§5.4 S5 —— 达标线看这里，缺口不阻塞交付）
// ═══════════════════════════════════════════════════════════════

class _CoverageHeader extends StatelessWidget {
  const _CoverageHeader({
    required this.projectId,
    required this.summary,
    required this.mergeMode,
    required this.onToggleMerge,
    required this.viewIndex,
    required this.onViewChanged,
    this.assignedCount = 0,
  });

  /// 打开清单缺口面板用（2026-10-01 概览 Tab 下线后搬来的那块）。
  final String projectId;

  final ProjectSummary summary;
  final bool mergeMode;
  final VoidCallback onToggleMerge;

  /// 当前页签（0 = 待处理，1 = 已指派）。
  final int viewIndex;

  /// 页签切换回调。
  final ValueChanged<int> onViewChanged;

  /// 已指派组数（页签上的计数）。
  final int assignedCount;

  @override
  Widget build(BuildContext context) {
    final s = summary;

    return Container(
      color: AppTheme.card,
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // ── 页签：待处理 / 已指派（P4 · 真机反馈）──
          // 已指派的组在待办流里不可见是"只看缺口"的设计，但人必须
          // 有地方能看到并修改它们 —— 这个页签就是那个地方。
          SizedBox(
            height: 34,
            child: SegmentedButton<int>(
              segments: [
                ButtonSegment(
                  value: 0,
                  icon: const Icon(Icons.inbox_outlined, size: 15),
                  label: Text('待处理 ${s.groupPending} 组',
                      style: const TextStyle(fontSize: 12.5)),
                ),
                ButtonSegment(
                  value: 1,
                  icon: const Icon(Icons.task_alt, size: 15),
                  label: Text('已指派 $assignedCount 组',
                      style: const TextStyle(fontSize: 12.5)),
                ),
              ],
              selected: {viewIndex},
              onSelectionChanged: (sel) => onViewChanged(sel.first),
              style: ButtonStyle(
                visualDensity: VisualDensity.compact,
                side: WidgetStatePropertyAll(
                  BorderSide(color: AppTheme.line.withValues(alpha: 0.8)),
                ),
                backgroundColor: WidgetStateProperty.resolveWith((states) =>
                    states.contains(WidgetState.selected)
                        ? AppTheme.accent.withValues(alpha: 0.13)
                        : AppTheme.bg),
              ),
              showSelectedIcon: false,
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              const Text(
                '清单覆盖率',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  color: AppTheme.navy,
                ),
              ),
              const SizedBox(width: 6),
              const Tooltip(
                message: '已有照片的货品 ÷ 清单货品。\n'
                    '业务验收线 80%：缺口不阻塞交付。',
                child: Icon(Icons.info_outline,
                    size: 14, color: AppTheme.textMuted),
              ),
              const Spacer(),
              if (s.itemTotal > 0) ...[
                Text(
                  '${((s.itemDone / s.itemTotal) * 100).toStringAsFixed(0)}%',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w800,
                    color: s.organizeProgress >= 0.8
                        ? AppTheme.green
                        : AppTheme.amber,
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  '${s.itemDone}/${s.itemTotal} 件',
                  style: const TextStyle(
                      fontSize: 12, color: AppTheme.textMuted),
                ),
              ],
              const SizedBox(width: 10),
              // 合并只在待处理页签有意义（已指派组被架构禁止合并 ——
              // 那会绕过决策记录），页签切走时入口一并收起。
              // （分组方式设置入口已随「按时序分组」一起移除 ——
              //  2026-09-29 拍板：一批一组，规则不再可配。）
              if (viewIndex == 0)
                TextButton.icon(
                  onPressed: onToggleMerge,
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 9, vertical: 4),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  icon: Icon(
                    mergeMode ? Icons.close : Icons.merge,
                    size: 16,
                  ),
                  label: Text(mergeMode ? '退出合并' : '合并',
                      style: const TextStyle(fontSize: 12.5)),
                ),
            ],
          ),
          if (s.itemTotal > 0) ...[
            const SizedBox(height: 6),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: (s.itemDone / s.itemTotal).clamp(0.0, 1.0),
                minHeight: 5,
                backgroundColor: AppTheme.bg,
                color: (s.itemDone / s.itemTotal) >= 0.8
                    ? AppTheme.green
                    : AppTheme.amber,
              ),
            ),
          ],
          const SizedBox(height: 5),
          // ── 这一行可点 → 打开「清单缺口」面板 ──
          // 概览 Tab 下线时，整页只有这块被留下（它是唯一能可靠回答
          // "漏拍了哪件"的地方），并且出口直接是补拍，而不是看一眼就完。
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: s.itemTotal == 0
                ? null
                : () => showGapSheet(context, projectId: projectId),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    s.itemTotal == 0
                        ? '尚未导入清单 —— 也可以先整理，清单随时能补。'
                        : '待处理 ${s.groupPending} 组 · 缺口 ${s.itemGap} 件'
                            '（不阻塞交付 · 点这里看漏了哪件）',
                    style: const TextStyle(
                        fontSize: 11.5, color: AppTheme.textMuted),
                  ),
                ),
                if (s.itemTotal > 0) ...[
                  const SizedBox(width: 3),
                  const Icon(Icons.chevron_right,
                      size: 14, color: AppTheme.textMuted),
                ],
              ],
            ),
          ),
          // 教一次就够了：长按卡片拖到另一张卡片上就能合并
          const SizedBox(height: 2),
          const Text(
            '小提示：点照片看大图 · 长按卡片拖到另一张卡片上可合并',
            style: TextStyle(fontSize: 11, color: AppTheme.textMuted),
          ),
        ],
      ),
    );
  }
}

// ═══════════════════════════════════════════════════════════════
// 组卡片
// ═══════════════════════════════════════════════════════════════

class _GroupCard extends StatelessWidget {
  const _GroupCard({
    required this.group,
    required this.mergeMode,
    required this.picked,
    required this.onPick,
    required this.onAssign,
    required this.onAddPhotos,
    required this.onMoveOut,
    required this.onOpenPhoto,
    required this.onSetCarton,
    required this.onMarkSupervision,
    required this.onDeletePhoto,
    required this.onDeleteGroup,
    this.onDroppedOn,
  });

  final OpenGroup group;
  final bool mergeMode;
  final bool picked;
  final VoidCallback onPick;
  final VoidCallback onAssign;

  /// 「添加照片」—— 给本组补拍 / 补导（2026-09-30）。
  final VoidCallback onAddPhotos;

  final void Function(String photoId) onMoveOut;

  /// 点缩略图看全图（P4 诉求 2），参数是组内索引。
  final void Function(int index) onOpenPhoto;

  /// 有别的组被拖到本卡片上时触发（P4 诉求 2），参数是**被拖来**的组 id。
  /// null = 当前不允许拖拽合并（合并模式下用勾选那套）。
  final void Function(String draggedGroupId)? onDroppedOn;

  /// 「指定箱号」（老板 2026-09-27 拍板：箱号由人输入，不依赖清单）。
  final VoidCallback onSetCarton;

  /// 「这组是监装」—— 装柜过程的照片，与货品清单无关、不对应编码。
  final VoidCallback onMarkSupervision;

  /// 删除这一张照片（缩略图右上角的删除按钮，M7）。
  final void Function(String photoId) onDeletePhoto;

  /// 删除整组（卡片右上角菜单「删除整组」，M7）。
  final VoidCallback onDeleteGroup;

  @override
  Widget build(BuildContext context) {
    final g = group;
    final n = g.photos.length;
    final taken = DateTime.fromMillisecondsSinceEpoch(g.takenAtMs);
    final hh = taken.hour.toString().padLeft(2, '0');
    final mm = taken.minute.toString().padLeft(2, '0');
    final underShot = n < 2; // §5.3.1：单张组提示"可能漏拍"
    final cartonLabel = (g.carton ?? '').trim();
    final hasCarton = cartonLabel.isNotEmpty;

    final card = Card(
      // margin 放在外层 Padding 里（见下方拖拽分支）——
      // 否则拖拽时的 AnimatedContainer 边框会把 Card 的
      // bottom margin 也一起框进来，视觉上多出 9px 空隙。
      margin: EdgeInsets.zero,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(11),
        side: BorderSide(
          color: picked ? AppTheme.accent : AppTheme.line,
          width: picked ? 2 : 1,
        ),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(11),
        onTap: mergeMode ? onPick : null,
        child: Padding(
          padding: const EdgeInsets.all(11),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // ── 头行 ──
              Row(
                children: [
                  if (mergeMode)
                    Icon(
                      picked
                          ? Icons.check_box
                          : Icons.check_box_outline_blank,
                      size: 19,
                      color: picked ? AppTheme.accent : AppTheme.textMuted,
                    )
                  else
                    const Icon(Icons.photo_library_outlined,
                        size: 17, color: AppTheme.textMuted),
                  const SizedBox(width: 7),
                  Text(
                    '第 ${g.seq} 组',
                    style: const TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w700,
                      color: AppTheme.navy,
                    ),
                  ),
                  const SizedBox(width: 7),
                  Text(
                    '$n 张',
                    style: const TextStyle(
                        fontSize: 12, color: AppTheme.textMain),
                  ),
                  if (underShot) ...[
                    const SizedBox(width: 6),
                    const StageBadge(
                        text: '可能漏拍', color: AppTheme.amber),
                  ],
                  const Spacer(),
                  Text(
                    '$hh:$mm',
                    style: const TextStyle(
                        fontSize: 12, color: AppTheme.textMuted),
                  ),
                  // 拖拽提示：只有在能拖的时候才显示，
                  // 否则一个不能用的手柄是纯噪声
                  if (!mergeMode) ...[
                    const SizedBox(width: 4),
                    const Icon(Icons.drag_indicator,
                        size: 16, color: AppTheme.textMuted),
                    const SizedBox(width: 2),
                    // 删除整组入口（M7）：非合并模式下可见
                    PopupMenuButton<String>(
                      tooltip: '更多',
                      icon: const Icon(Icons.more_vert, size: 18),
                      padding: EdgeInsets.zero,
                      constraints:
                          const BoxConstraints(minWidth: 28, minHeight: 28),
                      onSelected: (v) {
                        if (v == 'supervise') onMarkSupervision();
                        if (v == 'delete') onDeleteGroup();
                      },
                      itemBuilder: (_) => [
                        const PopupMenuItem(
                          value: 'supervise',
                          child: Row(
                            children: [
                              Icon(Icons.local_shipping_outlined, size: 18),
                              SizedBox(width: 8),
                              Text('标为监装'),
                            ],
                          ),
                        ),
                        const PopupMenuItem(
                          value: 'delete',
                          child: Row(
                            children: [
                              Icon(Icons.delete_outline,
                                  size: 18, color: AppTheme.red),
                              SizedBox(width: 8),
                              Text('删除整组',
                                  style: TextStyle(color: AppTheme.red)),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 9),
              // ── 缩略图行 ──
              SizedBox(
                height: 74,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  itemCount: g.photos.length,
                  separatorBuilder: (_, __) => const SizedBox(width: 7),
                  itemBuilder: (_, i) {
                    final p = g.photos[i];
                    return _GroupThumb(
                      thumbPath: p.thumbPath,
                      // 点一下看全图（P4 诉求 2）
                      onTap: mergeMode ? null : () => onOpenPhoto(i),
                      // 多张组才允许"移出单张"—— 单张组移出没有意义
                      onLongPress:
                          (!mergeMode && n > 1) ? () => onMoveOut(p.id) : null,
                      // 逐张删除（M7）：缩略图右上角的删除按钮
                      onDelete: !mergeMode ? () => onDeletePhoto(p.id) : null,
                    );
                  },
                ),
              ),
              // 建议层已随 OCR 功能一并关闭（2026-09-29：OCR 识别从未成功过，
              // 老板决定去掉）。归属改回纯手动指派，整理流程不受影响。
              const SizedBox(height: 9),
                // ── 第一主按钮：指定箱号（2026-09-29 老板拍板）──
                // 箱号是每组的主要操作，从角标 chip 升级为卡片第一主按钮。
                // 未指定时 accent 高亮引导；已指定时换蓝底并带箱号名。
                SizedBox(
                  width: double.infinity,
                  height: 42,
                  child: FilledButton.icon(
                    onPressed: onSetCarton,
                    style: FilledButton.styleFrom(
                      backgroundColor:
                          hasCarton ? AppTheme.blue : AppTheme.accent,
                    ),
                    icon: const Icon(Icons.inventory_2, size: 17),
                    label: Text(
                      hasCarton ? '箱号：$cartonLabel · 点击修改' : '指定箱号',
                      style: const TextStyle(
                          fontSize: 13.5, fontWeight: FontWeight.w700),
                    ),
                  ),
                ),
                const SizedBox(height: 6),
                // ── 次按钮行（2026-09-30 弱化）：指派 + 添加照片 ──
                // 指派货品从整行主按钮降为半宽描边按钮（老板 09-30：
                // 不是常用功能），腾出的位置给「添加照片」—— 组内补拍
                // / 补导是更高频的整理动作。
                Row(
                  children: [
                    Expanded(
                      child: SizedBox(
                        height: 36,
                        child: OutlinedButton.icon(
                          onPressed: onAssign,
                          style: OutlinedButton.styleFrom(
                            foregroundColor: AppTheme.accent,
                            side: BorderSide(
                              color: AppTheme.accent.withValues(alpha: 0.4),
                            ),
                            padding: const EdgeInsets.symmetric(horizontal: 6),
                          ),
                          icon: const Icon(Icons.assignment_turned_in,
                              size: 15),
                          label: const Text('指派货品',
                              style: TextStyle(fontSize: 12)),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: SizedBox(
                        height: 36,
                        child: OutlinedButton.icon(
                          onPressed: onAddPhotos,
                          style: OutlinedButton.styleFrom(
                            foregroundColor: AppTheme.textMain,
                            side: BorderSide(
                              color: AppTheme.line.withValues(alpha: 0.9),
                            ),
                            padding: const EdgeInsets.symmetric(horizontal: 6),
                          ),
                          icon: const Icon(Icons.add_photo_alternate_outlined,
                              size: 15),
                          label: const Text('添加照片',
                              style: TextStyle(fontSize: 12)),
                        ),
                      ),
                    ),
                  ],
                ),
                // 「标为监装」是低频操作（一个项目标不了几次），从动作区
                // 收进右上角「更多」菜单，把按钮位让给箱号。
            ],
          ),
        ),
      ),
    );

    // 不能拖时不包任何手势层 —— 保持原来的样子
    if (onDroppedOn == null || mergeMode) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 9),
        child: card,
      );
    }

    // ── 拖拽合并（P4 诉求 2）──
    // 外层 DragTarget：接住拖到本卡片上的组。
    // 内层 LongPressDraggable：长按本卡片把它拖走。
    // 顺序不能反 —— DragTarget 要在外层，否则它的命中区域会被
    // Draggable 的 hit-test 行为影响。
    return Padding(
      padding: const EdgeInsets.only(bottom: 9),
      child: DragTarget<String>(
        // 只接受"另一个组"，拖到自己身上无意义
        onWillAcceptWithDetails: (d) => d.data != g.groupId,
        onAcceptWithDetails: (d) => onDroppedOn!(d.data),
        builder: (context, candidates, rejected) {
          final hovering = candidates.isNotEmpty;
          return LongPressDraggable<String>(
            data: g.groupId,
            // ⚠️ feedback **只能用缩略图** —— 它在拖动时一直挂在屏幕上，
            //    用原图会在几百张的量级上直接把内存吃掉（R1b 铁律）。
            feedback: _DragFeedback(group: g),
            // 拖走时原卡片半透明，让人看清"它被提起来了"
            childWhenDragging: Opacity(opacity: 0.35, child: card),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 120),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(11),
                // 悬停高亮：告诉人"松手会并到这里"
                border: Border.all(
                  color: hovering ? AppTheme.accent : Colors.transparent,
                  width: 2,
                ),
              ),
              child: card,
            ),
          );
        },
      ),
    );
  }
}

/// 拖拽时跟着手指走的浮层。
///
/// 刻意做得小：它是"我手里拿着第 N 组"的提示，不是内容预览 ——
/// 内容预览（整张大图）在拖动时会疯狂重绘，是卡顿的主要来源。
class _DragFeedback extends StatelessWidget {
  const _DragFeedback({required this.group});

  final OpenGroup group;

  @override
  Widget build(BuildContext context) {
    final p = group.coverThumbPath;
    return Material(
      color: Colors.transparent,
      child: Container(
        width: 116,
        padding: const EdgeInsets.all(7),
        decoration: BoxDecoration(
          color: AppTheme.card,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: AppTheme.accent, width: 2),
          boxShadow: const [
            BoxShadow(color: Color(0x33000000), blurRadius: 10),
          ],
        ),
        child: Row(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: SizedBox(
                width: 34,
                height: 34,
                // ⚠️ 性能（09-29 排查）：build 里的 `existsSync()` 是同步文件
                // IO —— 列表每重建一次就跑一遍（几百个格子时肉眼可见的卡顿）。
                // 文件缺失由 errorBuilder 兜底。
                child: (p != null)
                    ? Image.file(
                        File(p),
                        fit: BoxFit.cover,
                        filterQuality: FilterQuality.low,
                        gaplessPlayback: true,
                        // 34dp 的格子按 256px 解码是浪费（09-29 性能排查）
                        cacheWidth: 72,
                        errorBuilder: (_, __, ___) =>
                            const ColoredBox(color: AppTheme.bg),
                      )
                    : const ColoredBox(color: AppTheme.bg),
              ),
            ),
            const SizedBox(width: 7),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '第 ${group.seq} 组',
                    style: const TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      color: AppTheme.navy,
                    ),
                  ),
                  Text(
                    '${group.photoCount} 张',
                    style: const TextStyle(
                        fontSize: 11, color: AppTheme.textMuted),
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

// ═══════════════════════════════════════════════════════════════
// 已指派视图（P4 · 真机反馈修复：「无法看到已经指派的照片」）
// ═══════════════════════════════════════════════════════════════

/// 已指派列表：自己的流（[assignedGroupsProvider]）、自己的卡片。
///
/// 与待处理列表**共用缩略图组件与全屏查看页**，但动作完全不同：
/// 待处理是"确认建议 / 手动指派"，这里是"撤销 / 改派"。
/// 动作回调由页面 State 提供（撤销/改派都走 AssignService，
/// UI 不写库 —— 架构规则 3），本组件只管数据流与展示。
class _AssignedListView extends ConsumerWidget {
  const _AssignedListView({
    required this.projectId,
    required this.onRevoke,
    required this.onReassign,
    required this.onOpenPhoto,
    required this.onDeleteGroup,
    required this.onDeletePhoto,
  });

  final String projectId;

  /// 撤销归属（页面 State 里的 AssignService 调用）。
  final void Function(AssignedGroup group) onRevoke;

  /// 改派 = 撤销 + 立即打开指派面板。
  final void Function(AssignedGroup group) onReassign;

  /// 全屏查看第 [index] 张。
  final void Function(AssignedGroup group, int index) onOpenPhoto;

  /// 删除整组（M7）。
  final void Function(AssignedGroup group) onDeleteGroup;

  /// 删除组内某张照片（M7）。
  final void Function(AssignedGroup group, String photoId) onDeletePhoto;

  // ── 箱号 / 部类在本类内部闭环 ────────────────────────────
  // 它们不碰归属，不需要页面 State 里那套 AssignService 调用，
  // 所以直接在这里调仓储即可 —— 少传两个回调，少一层间接。

  Future<void> _setCarton(
    BuildContext context,
    WidgetRef ref,
    AssignedGroup g,
  ) async {
    final result = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(14)),
      ),
      builder: (ctx) => _CartonSheet(
        projectId: projectId,
        current: g.carton,
        photoCount: g.photoCount,
      ),
    );
    if (result == null || !context.mounted) return;

    final messenger = ScaffoldMessenger.of(context);
    try {
      await ref
          .read(organizeRepositoryProvider)
          .setGroupCarton(g.groupId, result);
      ref.invalidate(cartonsProvider(projectId));
      if (!context.mounted) return;
      messenger.showSnackBar(
        SnackBar(
          content: Text(result.isEmpty ? '已清除箱号' : '已归入「$result」箱'),
          duration: const Duration(seconds: 2),
        ),
      );
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('设置失败：$e')));
    }
  }

  Future<void> _markSupervision(
    BuildContext context,
    WidgetRef ref,
    AssignedGroup g,
  ) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('标为监装照片？'),
        content: Text(
          '第 ${g.seq} 组（已指派给 ${g.itemCode}）会被移到「监装」：\n\n'
          '· 交付时进「监装」文件夹，用原始文件名\n'
          '· 不再参与箱号分组\n\n'
          '标错了可以在监装页改回预检。',
          style: const TextStyle(fontSize: 13.5, height: 1.6),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            style: FilledButton.styleFrom(backgroundColor: AppTheme.accent),
            child: const Text('标为监装'),
          ),
        ],
      ),
    );
    if (ok != true || !context.mounted) return;

    final messenger = ScaffoldMessenger.of(context);
    try {
      await ref
          .read(organizeRepositoryProvider)
          .setGroupCategory(g.groupId, PhotoCategory.supervision);
      if (!context.mounted) return;
      messenger.showSnackBar(
        const SnackBar(content: Text('已标为监装 —— 在「监装」页可以看到')),
      );
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('标记失败：$e')));
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final assigned = ref.watch(assignedGroupsProvider(projectId));

    return assigned.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (e, st) => StageEmptyState(
        icon: Icons.error_outline,
        title: '已指派列表读取失败',
        hint: '$e',
      ),
      data: (list) {
        if (list.isEmpty) {
          return ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            children: [
              SizedBox(
                height: MediaQuery.of(context).size.height * 0.5,
                child: const StageEmptyState(
                  icon: Icons.task_alt,
                  title: '还没有已指派的组',
                  hint: '在「待处理」页签确认或指派后，会出现在这里。\n'
                      '指错了随时可以在这里撤销或改派。',
                ),
              ),
            ],
          );
        }

        // ── 按箱号分组（老板 2026-09-27 拍板）──
        //
        // ⚠️ 分箱依据已改为 **group.carton（人指定的箱号）**，
        //    不再看清单里写的 containerSummary：老板明确要求
        //    「分组时，由用户输入或指定箱号，不依赖货品清单」。
        //    清单箱号列仍然导入、仍然出现在 manifest 里，但不参与分箱。
        //
        // 一组箱号都没指定时保持平铺 —— 不给"还没整理"制造一个
        // 装着所有组的「未标箱号」段头。组内保持确认时间倒序。
        final hasCarton = list.any((g) => (g.carton ?? '').trim().isNotEmpty);
        if (!hasCarton) {
          return _flatAssignedList(context, ref, list);
        }

        final byCarton = <String, List<AssignedGroup>>{};
        for (final g in list) {
          byCarton
              .putIfAbsent((g.carton ?? '').trim(), () => [])
              .add(g);
        }
        final keys = byCarton.keys.toList()
          ..sort((a, b) {
            if (a.isEmpty) return 1; // 未标箱号排最后
            if (b.isEmpty) return -1;
            return a.compareTo(b);
          });
        final entries = <_AssignedEntry>[];
        for (final k in keys) {
          entries.add(_AssignedEntry.header(k));
          for (final g in byCarton[k]!) {
            entries.add(_AssignedEntry.group(g));
          }
        }

        return ListView.builder(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
          itemCount: entries.length,
          itemBuilder: (_, i) {
            final e = entries[i];
            final header = e.headerLabel;
            if (header != null) {
              return _CartonSectionHeader(
                label: header,
                groupCount: byCarton[header]?.length ?? 0,
              );
            }
            final g = e.group!;
            return _AssignedGroupCard(
              group: g,
              onRevoke: () => onRevoke(g),
              onReassign: () => onReassign(g),
              onOpenPhoto: (index) => onOpenPhoto(g, index),
              onSetCarton: () => _setCarton(context, ref, g),
              onMarkSupervision: () => _markSupervision(context, ref, g),
              onDeleteGroup: () => onDeleteGroup(g),
              onDeletePhoto: (id) => onDeletePhoto(g, id),
            );
          },
        );
      },
    );
  }

  /// 原平铺布局（一组箱号都没指定时走这里，行为与旧版一致）。
  ///
  /// [ref] 与 [context] 从 build 传进来：本类里 ref 拿不到（它是 build
  /// 的参数），而 context 在**非 build 方法**里也没有 —— 闭包要用的东西
  /// 必须显式带过来，不能指望作用域。
  Widget _flatAssignedList(
    BuildContext context,
    WidgetRef ref,
    List<AssignedGroup> list,
  ) {
    return ListView.builder(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
      itemCount: list.length,
      itemBuilder: (_, i) {
        final g = list[i];
        return _AssignedGroupCard(
          group: g,
          onRevoke: () => onRevoke(g),
          onReassign: () => onReassign(g),
          onOpenPhoto: (index) => onOpenPhoto(g, index),
          onSetCarton: () => _setCarton(context, ref, g),
          onMarkSupervision: () => _markSupervision(context, ref, g),
          onDeleteGroup: () => onDeleteGroup(g),
          onDeletePhoto: (id) => onDeletePhoto(g, id),
        );
      },
    );
  }
}

/// 已指派列表的扁平化条目：段头（箱号）或组卡片。
///
/// ListView.builder 需要"下标 → widget"的一维映射，而分组视图是
/// 二维的（箱号 → 组）—— 折平成条目流是最省事的可懒加载做法。
class _AssignedEntry {
  const _AssignedEntry.header(this.headerLabel) : group = null;
  const _AssignedEntry.group(this.group) : headerLabel = null;

  final String? headerLabel;
  final AssignedGroup? group;
}

/// 箱号段头：蓝色小字 + 组数。「未标箱号」段头带区分性灰字。
class _CartonSectionHeader extends StatelessWidget {
  const _CartonSectionHeader({
    required this.label,
    required this.groupCount,
  });

  /// 箱号汇总（如「箱A、箱B」）；空串 = 未标箱号。
  final String label;
  final int groupCount;

  @override
  Widget build(BuildContext context) {
    final noCarton = label.isEmpty;
    return Padding(
      padding: const EdgeInsets.only(top: 10, bottom: 8),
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
          const SizedBox(width: 6),
          Text(
            '$groupCount 组',
            style: const TextStyle(
                fontSize: 11.5, color: AppTheme.textMuted),
          ),
        ],
      ),
    );
  }
}

/// 一张已指派的组卡片。
///
/// 视觉约定：绿勾 + 货品编码做主标识（和待处理卡片的"待办"感区分开），
/// 撤销是低强调的文字按钮、改派是tonal按钮 —— 撤销是少见的操作，
/// 不该和主动作抢视觉权重。
class _AssignedGroupCard extends StatelessWidget {
  const _AssignedGroupCard({
    required this.group,
    required this.onRevoke,
    required this.onReassign,
    required this.onOpenPhoto,
    required this.onSetCarton,
    required this.onMarkSupervision,
    required this.onDeleteGroup,
    required this.onDeletePhoto,
  });

  final AssignedGroup group;
  final VoidCallback onRevoke;
  final VoidCallback onReassign;
  final void Function(int index) onOpenPhoto;

  /// 改这组照片的箱号（**用户指定**，与归属无关）。
  final VoidCallback onSetCarton;

  final VoidCallback onMarkSupervision;

  /// 删除整组（卡片右上角菜单「删除整组」，M7）。
  final VoidCallback onDeleteGroup;

  /// 删除这一张照片（缩略图右上角删除按钮，M7）。
  final void Function(String photoId) onDeletePhoto;

  @override
  Widget build(BuildContext context) {
    final g = group;
    final n = g.photoCount;
    final confirmed = DateTime.fromMillisecondsSinceEpoch(g.confirmedAtMs);
    final ch = confirmed.hour.toString().padLeft(2, '0');
    final cm = confirmed.minute.toString().padLeft(2, '0');

    return Padding(
      padding: const EdgeInsets.only(bottom: 9),
      child: Card(
        margin: EdgeInsets.zero,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(11),
          side: const BorderSide(color: AppTheme.line),
        ),
        child: Padding(
          padding: const EdgeInsets.all(11),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // ── 头行：组号 + 张数 + 归属时刻 ──
              Row(
                children: [
                  const Icon(Icons.check_circle,
                      size: 17, color: AppTheme.green),
                  const SizedBox(width: 7),
                  Text(
                    '第 ${g.seq} 组',
                    style: const TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w700,
                      color: AppTheme.navy,
                    ),
                  ),
                  const SizedBox(width: 7),
                  Text(
                    '$n 张',
                    style: const TextStyle(
                        fontSize: 12, color: AppTheme.textMain),
                  ),
                  const Spacer(),
                  Text(
                    '$ch:$cm 指派',
                    style: const TextStyle(
                        fontSize: 12, color: AppTheme.textMuted),
                  ),
                  // 删除整组入口（M7）
                  PopupMenuButton<String>(
                    tooltip: '更多',
                    icon: const Icon(Icons.more_vert, size: 18),
                    padding: EdgeInsets.zero,
                    constraints:
                        const BoxConstraints(minWidth: 28, minHeight: 28),
                    onSelected: (v) {
                      if (v == 'delete') onDeleteGroup();
                    },
                    itemBuilder: (_) => [
                      const PopupMenuItem(
                        value: 'delete',
                        child: Row(
                          children: [
                            Icon(Icons.delete_outline,
                                size: 18, color: AppTheme.red),
                            SizedBox(width: 8),
                            Text('删除整组',
                                style: TextStyle(color: AppTheme.red)),
                          ],
                        ),
                      ),
                    ],
                  ),
                ],
              ),
              const SizedBox(height: 9),
              // ── 归属条：指给了谁（绿底，与建议条同一套视觉语言）──
              Container(
                width: double.infinity,
                padding: const EdgeInsets.fromLTRB(10, 7, 10, 7),
                decoration: BoxDecoration(
                  color: AppTheme.green.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(8),
                  border:
                      Border.all(color: AppTheme.green.withValues(alpha: 0.45)),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.assignment_turned_in,
                        size: 15, color: AppTheme.green),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        g.itemCode,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w800,
                          color: AppTheme.green,
                          fontFamily: 'monospace',
                        ),
                      ),
                    ),
                    if (g.itemName != null && g.itemName!.isNotEmpty) ...[
                      const SizedBox(width: 5),
                      Flexible(
                        child: Text(
                          g.itemName!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              fontSize: 11.5, color: AppTheme.textMain),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 9),
              // ── 缩略图行（只读缩略图；点开进全屏看原图）──
              SizedBox(
                height: 74,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  itemCount: n,
                  separatorBuilder: (_, __) => const SizedBox(width: 7),
                  itemBuilder: (_, i) => _GroupThumb(
                    thumbPath: g.photos[i].thumbPath,
                    onTap: () => onOpenPhoto(i),
                    onDelete: () => onDeletePhoto(g.photos[i].id),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              // ── 箱号 / 部类 ──
              // 已指派之后仍然能改：箱号与归属是两件事 ——
              // 知道它是哪件货，不等于知道它该进哪个箱的文件夹。
              Row(
                children: [
                  _CartonChip(carton: g.carton, onTap: onSetCarton),
                  const Spacer(),
                  TextButton.icon(
                    onPressed: onMarkSupervision,
                    style: TextButton.styleFrom(
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 4),
                    ),
                    icon: const Icon(Icons.local_shipping_outlined,
                        size: 15, color: AppTheme.textMuted),
                    label: const Text(
                      '标为监装',
                      style:
                          TextStyle(fontSize: 12, color: AppTheme.textMuted),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              // ── 动作行 ──
              Row(
                children: [
                  Expanded(
                    child: SizedBox(
                      height: 40,
                      child: FilledButton.tonalIcon(
                        onPressed: onReassign,
                        style: FilledButton.styleFrom(
                          backgroundColor:
                              AppTheme.accent.withValues(alpha: 0.10),
                          foregroundColor: AppTheme.accent,
                        ),
                        icon: const Icon(Icons.swap_horiz, size: 17),
                        label:
                            const Text('改派', style: TextStyle(fontSize: 13)),
                      ),
                    ),
                  ),
                  const SizedBox(width: 9),
                  TextButton(
                    onPressed: onRevoke,
                    style: TextButton.styleFrom(
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                    ),
                    child: const Text(
                      '撤销归属',
                      style: TextStyle(
                          fontSize: 12.5, color: AppTheme.textMuted),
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
}

// ═══════════════════════════════════════════════════════════════
// 一键确认 · 可复核弹窗（§5.4 S3：必须先给用户看，再执行）
// ═══════════════════════════════════════════════════════════════

class _BulkConfirmDialog extends StatelessWidget {
  const _BulkConfirmDialog({required this.candidates});

  final List<BulkConfirmCandidate> candidates;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text('确认 ${candidates.length} 组归属'),
      content: SizedBox(
        width: double.maxFinite,
        height: 320,
        child: ListView.builder(
          itemCount: candidates.length,
          itemBuilder: (_, i) {
            final c = candidates[i];
            return ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: SizedBox(
                width: 20,
                child: Text(
                  '${i + 1}',
                  style: const TextStyle(
                      fontSize: 13, color: AppTheme.textMuted),
                ),
              ),
              title: Text(
                c.name.isEmpty ? c.code : '${c.code} · ${c.name}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                    fontSize: 13.5, fontWeight: FontWeight.w700),
              ),
              subtitle: Text(
                '${c.photoCount} 张照片 · 置信度 '
                '${(c.confidence * 100).toStringAsFixed(0)}%',
                style: const TextStyle(
                    fontSize: 11.5, color: AppTheme.textMuted),
              ),
              trailing: const Icon(Icons.check,
                  size: 16, color: AppTheme.green),
            );
          },
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('再看看'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(true),
          style: FilledButton.styleFrom(
            backgroundColor: AppTheme.accent,
          ),
          child: Text('确认 ${candidates.length} 组'),
        ),
      ],
    );
  }
}

// ═══════════════════════════════════════════════════════════════
// 缩略图 / 合并模式底栏 / 清零态（M3 原样保留）
// ═══════════════════════════════════════════════════════════════

class _GroupThumb extends StatelessWidget {
  const _GroupThumb({
    required this.thumbPath,
    this.onTap,
    this.onLongPress,
    this.onDelete,
  });

  final String? thumbPath;

  /// 点一下看全图（P4 诉求 2）。
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  /// 逐张删除（M7）：非 null 时在右上角显示删除按钮。
  final VoidCallback? onDelete;

  @override
  Widget build(BuildContext context) {
    final p = thumbPath;
    final content = Container(
      width: 74,
      height: 74,
      decoration: BoxDecoration(
        color: AppTheme.bg,
        borderRadius: BorderRadius.circular(7),
        border: Border.all(color: AppTheme.line),
      ),
      clipBehavior: Clip.antiAlias,
      // ⚠️ 性能（09-29 排查）：去掉 build 里的同步 existsSync()，缺失由
      // errorBuilder 兜底（照片墙几百格时，每帧几百次文件 IO 是掉帧主因）。
      child: (p != null)
          ? Image.file(
              File(p),
              fit: BoxFit.cover,
              filterQuality: FilterQuality.low,
              gaplessPlayback: true,
              // 74dp 的格子（09-29 性能排查）：按 2 倍显示尺寸解码足够
              cacheWidth: 160,
              errorBuilder: (_, __, ___) => const Icon(
                Icons.broken_image_outlined,
                size: 18,
                color: AppTheme.textMuted,
              ),
            )
          : const Icon(
              Icons.image_outlined,
              size: 18,
              color: AppTheme.textMuted,
            ),
    );

    final tappable = GestureDetector(
      onTap: onTap,
      onLongPress: onLongPress,
      child: content,
    );

    if (onDelete == null) return tappable;

    // 右上角叠一个红色删除按钮（M7）
    return SizedBox(
      width: 74,
      height: 74,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          tappable,
          Positioned(
            top: 2,
            right: 2,
            child: GestureDetector(
              onTap: onDelete,
              behavior: HitTestBehavior.opaque,
              child: Container(
                decoration: BoxDecoration(
                  color: AppTheme.red,
                  shape: BoxShape.circle,
                  border: Border.all(color: Colors.white, width: 1.5),
                ),
                padding: const EdgeInsets.all(2.5),
                child: const Icon(Icons.close, size: 13, color: Colors.white),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _MergeBar extends StatelessWidget {
  const _MergeBar({required this.pickedCount, required this.onMerge});

  final int pickedCount;
  final VoidCallback onMerge;

  @override
  Widget build(BuildContext context) {
    final ready = pickedCount >= 2;
    return Container(
      color: AppTheme.card,
      padding: EdgeInsets.only(
        left: 14,
        right: 14,
        top: 10,
        bottom: 10 + MediaQuery.of(context).padding.bottom,
      ),
      child: Row(
        children: [
          Text(
            '已选 $pickedCount 组（先选的为目标组）',
            style: const TextStyle(
                fontSize: 12, color: AppTheme.textMuted),
          ),
          const Spacer(),
          FilledButton(
            onPressed: ready ? onMerge : null,
            style: FilledButton.styleFrom(
              backgroundColor: AppTheme.accent,
            ),
            child: const Text('合并所选'),
          ),
        ],
      ),
    );
  }
}

class _AllDoneCard extends StatelessWidget {
  const _AllDoneCard({required this.summary});

  final ProjectSummary summary;

  @override
  Widget build(BuildContext context) {
    final s = summary;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              s.itemGap == 0 ? Icons.verified : Icons.check_circle_outline,
              size: 52,
              color: AppTheme.green,
            ),
            const SizedBox(height: 14),
            const Text(
              '待处理的都清完了',
              style: TextStyle(
                fontSize: 16.5,
                fontWeight: FontWeight.w800,
                color: AppTheme.navy,
              ),
            ),
            const SizedBox(height: 7),
            Text(
              s.itemGap == 0
                  ? '清单 ${s.itemTotal} 件全部有照片，覆盖率 100%。'
                  : '还有 ${s.itemGap} 件货品缺口 —— 不阻塞交付。',
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 13,
                color: AppTheme.textMuted,
                height: 1.65,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ═══════════════════════════════════════════════════════════════
// 预检 / 监装 部类切换（老板 2026-09-27 拍板）
// ═══════════════════════════════════════════════════════════════

/// 顶部两段切换：预检 / 监装。
///
/// 放在整理页最顶端而不是塞进设置：这是**整理的第一刀** ——
/// 拿到几百张照片，先分"哪些是预检、哪些是监装"，再往下做。
class _PartSwitch extends StatelessWidget {
  const _PartSwitch({required this.index, required this.onChanged});

  final int index;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 2),
      child: SegmentedButton<int>(
        segments: const [
          ButtonSegment<int>(
            value: 0,
            icon: Icon(Icons.fact_check_outlined, size: 17),
            label: Text('预检'),
          ),
          ButtonSegment<int>(
            value: 1,
            icon: Icon(Icons.local_shipping_outlined, size: 17),
            label: Text('监装'),
          ),
        ],
        selected: <int>{index},
        onSelectionChanged: (s) => onChanged(s.first),
        style: SegmentedButton.styleFrom(
          minimumSize: const Size(0, 38),
          textStyle: const TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}

// ═══════════════════════════════════════════════════════════════
// 监装照片墙
// ═══════════════════════════════════════════════════════════════

/// 监装照片：一张照片墙，没有别的。
///
/// 为什么不给它分组/指派/建议：监装照片与货品清单**无关**
/// （老板拍板原话：「监装照片与货品清单无关，放一个文件夹即可」）。
/// 任何"对应到哪件货"的入口出现在这里都是噪声 —— 它只需要被看见、
/// 被数清楚，然后打包时整体进「监装」文件夹。
class _SupervisionWall extends ConsumerWidget {
  const _SupervisionWall({
    required this.projectId,
    required this.onDeletePhoto,
  });

  final String projectId;

  /// 删除监装照片（M7）。参数是照片 id。
  final void Function(String photoId) onDeletePhoto;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final async = ref.watch(supervisionPhotosProvider(projectId));

    return async.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (e, st) => StageEmptyState(
        icon: Icons.error_outline,
        title: '监装照片读取失败',
        hint: '$e',
      ),
      data: (photos) {
        if (photos.isEmpty) {
          return ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 24),
            children: const [
              _SupervisionEmpty(),
            ],
          );
        }

        // 监装照片没有"组"的概念，但 [PhotoViewerPage] 以组为单位工作 ——
        // 构一个影子组把整面墙的照片装进去，点哪张从哪张开始翻。
        // groupLabel 覆盖页脚的「第 0 组」为「监装照片」（09-30）。
        final viewerGroup = OpenGroup(
          groupId: 'supervision-$projectId',
          seq: 0,
          takenAtMs: photos.first.takenAtMs,
          photos: photos,
          category: PhotoCategory.supervision,
        );

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 8),
              child: Row(
                children: [
                  const Icon(Icons.local_shipping_outlined,
                      size: 17, color: AppTheme.accent),
                  const SizedBox(width: 8),
                  Text(
                    '监装 ${photos.length} 张',
                    style: const TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w700,
                      color: AppTheme.navy,
                    ),
                  ),
                  const Spacer(),
                  TextButton.icon(
                    onPressed: () => _markAllBackToPrecheck(context, ref, photos),
                    icon: const Icon(Icons.undo, size: 15),
                    label: const Text('全部改回预检'),
                    style: TextButton.styleFrom(
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                  ),
                ],
              ),
            ),
            const Padding(
              padding: EdgeInsets.fromLTRB(14, 0, 14, 8),
              child: Text(
                '装柜过程的照片，与货品清单无关。'
                '交付时全部放进「监装」文件夹，用原始文件名。',
                style: TextStyle(
                  fontSize: 11.5,
                  color: AppTheme.textMuted,
                  height: 1.6,
                ),
              ),
            ),
            Expanded(
              child: GridView.builder(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 24),
                gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 3,
                  crossAxisSpacing: 6,
                  mainAxisSpacing: 6,
                ),
                itemCount: photos.length,
                itemBuilder: (_, i) => _SupervisionTile(
                  photo: photos[i],
                  onDelete: () => onDeletePhoto(photos[i].id),
                  // 点看大图（09-30）：复用全屏查看页，双指缩放看细节；
                  // 删除按钮在查看页右上角同样可用（M7 流已覆盖监装墙）。
                  onTap: () => _openViewer(context, viewerGroup, i),
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  /// 打开监装照片的大图查看（09-30）。
  ///
  /// 复用 [PhotoViewerPage]（与待处理/已指派组同一套交互：双指缩放、
  /// 左右翻页、右上角删除）。监装墙在 IndexedStack 下没有
  /// `_openViewer(OpenGroup, int)` 可用（那是 State 的方法，且参数语义
  /// 是"组"），所以这里是独立入口 —— 影子组在 build 时已备好。
  Future<void> _openViewer(
    BuildContext context,
    OpenGroup group,
    int index,
  ) async {
    await Navigator.of(context).push<int>(
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => PhotoViewerPage(
          projectId: projectId,
          group: group,
          initialIndex: index,
          groupLabel: '监装照片',
        ),
      ),
    );
  }

  static Future<void> _markAllBackToPrecheck(
    BuildContext context,
    WidgetRef ref,
    List<GroupPhotoThumb> photos,
  ) async {
    // messenger 必须在 await 之前取好 —— 跨 async 之后再碰 context
    // 会触发 use_build_context_synchronously，而且那时它可能已经失效。
    final messenger = ScaffoldMessenger.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('全部改回预检？'),
        content: Text(
          '${photos.length} 张监装照片会回到「预检」，'
          '重新参与编码对应与箱号分组。',
          style: const TextStyle(fontSize: 13.5, height: 1.6),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            style: FilledButton.styleFrom(backgroundColor: AppTheme.accent),
            child: const Text('改回预检'),
          ),
        ],
      ),
    );
    if (ok != true) return;

    try {
      await ref.read(organizeRepositoryProvider).setPhotosCategory(
            photos.map((p) => p.id).toList(),
            PhotoCategory.precheck,
          );
      if (!context.mounted) return;
      messenger.showSnackBar(
        SnackBar(content: Text('已把 ${photos.length} 张改回预检')),
      );
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('操作失败：$e')));
    }
  }
}

/// 监装空态 —— 说清楚"监装是什么、怎么来的"。
class _SupervisionEmpty extends StatelessWidget {
  const _SupervisionEmpty();

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppTheme.blueBg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppTheme.blue.withValues(alpha: 0.25)),
      ),
      child: const Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.local_shipping_outlined, size: 17, color: AppTheme.blue),
              SizedBox(width: 8),
              Text(
                '还没有监装照片',
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w700,
                  color: AppTheme.blue,
                ),
              ),
            ],
          ),
          SizedBox(height: 8),
          Text(
            '装柜时拍的照片（空箱 / 半载 / 满载 / 封条 / 车号）'
            '都属于这一类。\n\n'
            '怎么标：到「预检」页，在某一组照片上点「标为监装」—— '
            '整组就过来了。标错了随时能改回。\n\n'
            '监装照片不与货品编码对应，交付时全部放进「监装」文件夹。',
            style: TextStyle(
              fontSize: 12,
              color: AppTheme.navy,
              height: 1.7,
            ),
          ),
        ],
      ),
    );
  }
}

class _SupervisionTile extends StatelessWidget {
  const _SupervisionTile({required this.photo, this.onDelete, this.onTap});

  final GroupPhotoThumb photo;

  /// 逐张删除（M7）：非 null 时在右上角显示删除按钮。
  final VoidCallback? onDelete;

  /// 点按看大图（老板 2026-09-30 拍板：监装照片要允许查看大图）。
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final p = photo.thumbPath;
    final img = p == null
        ? const Icon(Icons.image_outlined, size: 22, color: AppTheme.textMuted)
        : Image.file(
            File(p),
            fit: BoxFit.cover,
            filterQuality: FilterQuality.low,
            gaplessPlayback: true,
            // 照片墙网格：按 2 倍显示宽度解码（09-29 性能排查）
            cacheWidth: 220,
            errorBuilder: (_, __, ___) => const Icon(
              Icons.broken_image_outlined,
              size: 20,
              color: AppTheme.textMuted,
            ),
          );

    final tile = ClipRRect(
      borderRadius: BorderRadius.circular(7),
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: Container(
          color: AppTheme.bg,
          child: img,
        ),
      ),
    );

    if (onDelete == null) return tile;

    // 右上角叠一个红色删除按钮（M7）
    return Stack(
      fit: StackFit.expand,
      clipBehavior: Clip.none,
      children: [
        tile,
        Positioned(
          top: 3,
          right: 3,
          child: GestureDetector(
            onTap: onDelete,
            behavior: HitTestBehavior.opaque,
            child: Container(
              decoration: BoxDecoration(
                color: AppTheme.red,
                shape: BoxShape.circle,
                border: Border.all(color: Colors.white, width: 1.5),
              ),
              padding: const EdgeInsets.all(2.5),
              child: const Icon(Icons.close, size: 12, color: Colors.white),
            ),
          ),
        ),
      ],
    );
  }
}

// ═══════════════════════════════════════════════════════════════
// 箱号（用户指定）
// ═══════════════════════════════════════════════════════════════

/// 组卡片上的箱号入口。
///
/// 已指定 → 显示箱号（可点改）；没指定 → 显示「指定箱号」引导。
/// 没指定的不显示占位横线 —— "空"要能被一眼看出来是待办，而不是噪声。
class _CartonChip extends StatelessWidget {
  const _CartonChip({required this.carton, required this.onTap});

  final String? carton;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final has = (carton ?? '').trim().isNotEmpty;
    final c = has ? AppTheme.accent : AppTheme.textMuted;

    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(14),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
        decoration: BoxDecoration(
          color: c.withValues(alpha: has ? 0.12 : 0.06),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: c.withValues(alpha: 0.35)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              has ? Icons.inventory_2 : Icons.add_box_outlined,
              size: 14,
              color: c,
            ),
            const SizedBox(width: 5),
            Text(
              has ? '箱号 $carton' : '指定箱号',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: c,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 「指定箱号」面板：输入新箱号 + 选已用过的箱号 + 清除。
///
/// 返回：新箱号字符串（'' = 清除），null = 取消。
class _CartonSheet extends ConsumerStatefulWidget {
  const _CartonSheet({
    required this.projectId,
    required this.current,
    required this.photoCount,
  });

  final String projectId;
  final String? current;
  final int photoCount;

  @override
  ConsumerState<_CartonSheet> createState() => _CartonSheetState();
}

class _CartonSheetState extends ConsumerState<_CartonSheet> {
  late final TextEditingController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: widget.current ?? '');
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final used = ref.watch(cartonsProvider(widget.projectId));
    final list = used.valueOrNull ?? const <String>[];
    final bottom = MediaQuery.of(context).viewInsets.bottom;

    return Padding(
      padding: EdgeInsets.fromLTRB(16, 14, 16, 16 + bottom),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.inventory_2_outlined,
                  size: 18, color: AppTheme.accent),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '指定箱号（${widget.photoCount} 张）',
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    color: AppTheme.navy,
                  ),
                ),
              ),
              IconButton(
                onPressed: () => Navigator.of(context).pop(),
                icon: const Icon(Icons.close, size: 20),
                visualDensity: VisualDensity.compact,
              ),
            ],
          ),
          const SizedBox(height: 6),
          const Text(
            '箱号由你指定，不看清单。交付时这组照片会放进这个箱号的文件夹。',
            style: TextStyle(
              fontSize: 11.5,
              color: AppTheme.textMuted,
              height: 1.6,
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _ctrl,
            autofocus: widget.current == null,
            textInputAction: TextInputAction.done,
            decoration: const InputDecoration(
              hintText: '例如：箱A / BOX-0012',
              isDense: true,
              border: OutlineInputBorder(),
            ),
            onSubmitted: (v) => Navigator.of(context).pop(v.trim()),
          ),
          if (list.isNotEmpty) ...[
            const SizedBox(height: 10),
            const Text(
              '本项目已用过的箱号',
              style: TextStyle(fontSize: 11.5, color: AppTheme.textMuted),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 7,
              runSpacing: 7,
              children: [
                for (final c in list)
                  ActionChip(
                    label: Text(c),
                    onPressed: () => Navigator.of(context).pop(c),
                  ),
              ],
            ),
          ],
          const SizedBox(height: 12),
          Row(
            children: [
              if (widget.current != null)
                TextButton(
                  onPressed: () => Navigator.of(context).pop(''),
                  child: const Text('清除箱号'),
                ),
              const Spacer(),
              FilledButton(
                onPressed: () => Navigator.of(context).pop(_ctrl.text.trim()),
                style: FilledButton.styleFrom(
                  backgroundColor: AppTheme.accent,
                ),
                child: const Text('确定'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
