import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../app/theme.dart';
import '../../domain/model/assigned_group.dart';
import '../../domain/model/bulk_confirm_candidate.dart';
import '../../domain/model/enums.dart';
import '../../domain/model/open_group.dart';
import '../../domain/model/project_summary.dart';
import '../../domain/ocr/ocr_engine.dart';
import '../../domain/ocr/ocr_engine_factory.dart';
import '../../domain/ocr/pp_ocr_v6_extractor.dart';
import '../../domain/suggest/suggest_service.dart';
import '../widgets/stage_progress.dart';
import 'assign_sheet.dart';
import 'photo_viewer_page.dart';

/// P3 · 整理工作台（M3 数据流 + M4 建议层 / §5.4）。
///
/// 只显示剩下的：确认过的组从待办流消失，列表只会越来越短。
/// 进页自动补一轮分组（幂等）——「现场随手清一段」回来，
/// 新拍的照片已经在等着了，不需要任何手动刷新动作。
///
/// M4：进页同时挂上 OCR 建议管道（幂等，只处理 pending 的照片）。
/// 识别在后台跑，**永不阻塞界面**（§5.3.3）——已识别完的组立即可操作。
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

  /// OCR 管道进度。null = 不在跑（没开始或已跑完）。
  SuggestProgress? _ocrProgress;
  StreamSubscription<SuggestProgress>? _ocrSub;

  @override
  void initState() {
    super.initState();
    // P4 · 诉求 3：分组补跑已经移到 `openGroupsProvider` 里（数据驱动）——
    // 这里不再手动调 regroupPending。原因见该 provider 的注释：
    // 「进页跑一次」在 IndexedStack 下只会执行一次，之后新拍的照片
    // 永远不会被分组，导致整理页看起来是空的。
    //
    // M4：OCR 建议管道。幂等（只处理 ocr_state = pending）、可中断续跑 ——
    // 中途退出页面再进来，已识别的不重算，剩下的接着跑。
    // 失败不打断整理：没有建议的组照样能手动指派（§3 原则 7）。
    //
    // P4 · 真机反馈：订阅改成管道的**广播流** —— 这样设置面板里
    // 「重试失败的照片」发起的新一轮识别，进度也能推到本页显示。
    Future.microtask(() {
      try {
        final pipeline = ref.read(suggestPipelineProvider);
        _ocrSub = pipeline.progressStream.listen((p) {
          if (!mounted) return;
          setState(() => _ocrProgress = p.finished ? null : p);
        });
        // 进页照旧先跑一轮（幂等；管道内排队锁防并发 —— 手动重跑
        // 与进页自动跑撞车时，两轮都会跑，不会互相吞）。
        unawaited(
          pipeline.ensurePendingProcessed(widget.projectId),
        );
      } catch (_) {/* 建议是锦上添花，绝不挡路 */}
    });
  }

  @override
  void dispose() {
    _ocrSub?.cancel();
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

  /// 采纳建议 —— 人点了按钮，机器的推荐才变成归属。
  ///
  /// 写入口仍然是 AssignService.confirmGroup（source: suggestionConfirmed），
  /// 决策记录里留下"这是采纳了置信度多少的建议"，供采纳率统计（§9.1 指标 4）。
  Future<void> _acceptSuggestion(OpenGroup g) async {
    final itemId = g.suggestedItemId;
    if (itemId == null) return;
    final messenger = ScaffoldMessenger.of(context);
    final code = g.suggestedCode ?? '';
    try {
      await ref.read(assignServiceProvider).confirmGroup(
            g.groupId,
            itemId: itemId,
            source: AssignSource.suggestionConfirmed,
            suggestedItemId: g.suggestedItemId,
            suggestionConf: g.suggestionConf,
          );
      messenger.showSnackBar(
        SnackBar(content: Text('已确认 → $code（处理完的组已从待办移除）')),
      );
    } on StateError {
      messenger.showSnackBar(
        const SnackBar(content: Text('该货品刚被其他组占用，请手动指派')),
      );
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('确认失败：$e')));
    }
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

  /// OCR 建议开关（§5.3.3）：关闭 = 不识别不显示，重开立即恢复。
  ///
  /// P4 诉求 4 起还要能换引擎。两件事在同一个面板里，
  /// 但**职责分开**：开关是"要不要建议"，引擎是"用哪种方式识别"。
  Future<void> _openOcrSettings() async {
    final pipeline = ref.read(suggestPipelineProvider);
    final current = await ref.read(ocrDisabledProvider.future);
    final engine = await pipeline.preferredEngine;
    final effective = ref.read(effectiveOcrEngineProvider);
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      builder: (_) => _OcrSettingsSheet(
        projectId: widget.projectId,
        initialDisabled: current,
        initialEngine: engine,
        effectiveEngine: effective,
        onToggle: (v) async {
          await pipeline.setDisabledByUser(v);
          // 开关是 FutureProvider 快照，切完必须失效；一键确认预览同理
          //（关闭后所有建议条消失，可确认组数归零）。
          ref.invalidate(ocrDisabledProvider);
          ref.invalidate(bulkConfirmPreviewProvider(widget.projectId));
        },
        onEngineChanged: (e) async {
          // ① 先落偏好（必须成功，否则用户下次进来又变回去）
          await pipeline.setPreferredEngine(e);
          // ② 再装配 —— 可能回退，所以装配完要**重新读一次**实际状态，
          //    并广播给 UI（effectiveOcrEngineProvider 是状态源）。
          final built = await OcrEngineFactory.build(preferred: e);
          pipeline.swapExtractor(built.extractor);
          ref.read(effectiveOcrEngineProvider.notifier).state = built.effective;
        },
      ),
    );
  }

  /// 重新识别一组（P4 · 老板诉求「支持手动重新 OCR」）。
  ///
  /// 触发点在组卡的提示条上（只在没给出建议时出现）。进度不用在这里
  /// 管 —— 管道广播流已经接到了页头的进度条。
  Future<void> _rerunGroup(String groupId) async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      final n = await ref
          .read(suggestPipelineProvider)
          .rerunGroup(widget.projectId, groupId);
      if (!mounted) return;
      messenger.showSnackBar(
        SnackBar(
          content: Text(n > 0 ? '正在重新识别这 $n 张照片…' : '这一组没有照片'),
          duration: const Duration(seconds: 2),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      messenger.showSnackBar(SnackBar(content: Text('重新识别失败：$e')));
    }
  }

  /// 「为什么这么建议」（§3 原则 7：建议必须可解释）。
  void _showEvidence(OpenGroup g) {    showModalBottomSheet<void>(
      context: context,
      builder: (_) => _EvidenceSheet(group: g),
    );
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
  /// 清单里的箱号列只作为对照表信息保留，不参与分箱。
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
    final ocrDisabled = ref.watch(ocrDisabledProvider).valueOrNull ?? false;
    final s = widget.summary;
    final isAssignedView = _viewIndex == 1;

    return Column(
      children: [
        _PartSwitch(
          index: _sectionIndex,
          onChanged: (i) => setState(() {
            _sectionIndex = i;
            if (_mergeMode) _exitMergeMode();
          }),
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
          summary: s,
          mergeMode: _mergeMode,
          onToggleMerge: _mergeMode ? _exitMergeMode : _enterMergeMode,
          ocrProgress: _ocrProgress,
          ocrDisabled: ocrDisabled,
          onOpenOcrSettings: _openOcrSettings,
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
                            onAccept: () => _acceptSuggestion(g),
                            onEvidence: () => _showEvidence(g),
                            onMoveOut: (photoId) => _moveOut(photoId),
                            onOpenPhoto: (index) => _openViewer(g, index),
                            onRerun: () => _rerunGroup(g.groupId),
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
    required this.summary,
    required this.mergeMode,
    required this.onToggleMerge,
    required this.ocrProgress,
    required this.ocrDisabled,
    required this.onOpenOcrSettings,
    required this.viewIndex,
    required this.onViewChanged,
    this.assignedCount = 0,
  });

  final ProjectSummary summary;
  final bool mergeMode;
  final VoidCallback onToggleMerge;

  /// OCR 识别进度。null = 不在跑。
  final SuggestProgress? ocrProgress;

  /// OCR 建议总开关（false = 建议功能开着）。
  final bool ocrDisabled;
  final VoidCallback onOpenOcrSettings;

  /// 当前页签（0 = 待处理，1 = 已指派）。
  final int viewIndex;

  /// 页签切换回调。
  final ValueChanged<int> onViewChanged;

  /// 已指派组数（页签上的计数）。
  final int assignedCount;

  @override
  Widget build(BuildContext context) {
    final s = summary;
    final ocr = ocrProgress;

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
                    '业务验收线 80%：缺口不阻塞交付，'
                    '会自动汇总进对照表。',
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
              // ── OCR 建议开关入口（§5.3.3）──
              Tooltip(
                message: ocrDisabled
                    ? 'OCR 建议：已关闭（点这里开启）'
                    : 'OCR 建议：开启中（点这里设置）',
                child: IconButton(
                  onPressed: onOpenOcrSettings,
                  padding: EdgeInsets.zero,
                  constraints:
                      const BoxConstraints(minWidth: 30, minHeight: 30),
                  icon: Icon(
                    ocrDisabled
                        ? Icons.auto_awesome_outlined
                        : Icons.auto_awesome,
                    size: 17,
                    color:
                        ocrDisabled ? AppTheme.textMuted : AppTheme.accent,
                  ),
                ),
              ),
              const SizedBox(width: 2),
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
          // ── M4：OCR 识别进度（§5.3.3 可中断，不阻塞操作）──
          if (ocr != null) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                const SizedBox(
                  width: 11,
                  height: 11,
                  child: CircularProgressIndicator(strokeWidth: 1.6),
                ),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    '正在识别照片文字 ${ocr.done}/${ocr.total} —— '
                    '不用等，识别好的组已经可以处理',
                    style: const TextStyle(
                        fontSize: 11.5, color: AppTheme.textMuted),
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: 5),
          Text(
            s.itemTotal == 0
                ? '尚未导入清单 —— 也可以先整理，清单随时能补。'
                : '待处理 ${s.groupPending} 组 · 缺口 ${s.itemGap} 件'
                    '（缺口不阻塞交付）',
            style: const TextStyle(
                fontSize: 11.5, color: AppTheme.textMuted),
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
    required this.onAccept,
    required this.onEvidence,
    required this.onMoveOut,
    required this.onOpenPhoto,
    required this.onRerun,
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
  final VoidCallback onAccept;
  final VoidCallback onEvidence;
  final void Function(String photoId) onMoveOut;

  /// 「重新识别本组」（P4 · 老板诉求）。只在没建议时出现。
  final VoidCallback onRerun;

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
              // ── 建议层（M4 / §5.3.2）—— 合并模式下收起，不干扰结构操作 ──
              if (!mergeMode) ...[
                const SizedBox(height: 9),
                if (g.isConflict)
                  _SuggestionBar(
                    group: g,
                    conflicted: true,
                    onAccept: onAccept,
                    onEvidence: onEvidence,
                  )
                else if (g.hasSuggestion)
                  _SuggestionBar(
                    group: g,
                    conflicted: false,
                    onAccept: onAccept,
                    onEvidence: onEvidence,
                  )
                else if (g.isNoSuggestion) ...[
                  // 三种"没有建议"必须说人话分开（P4 · 真机反馈）：
                  // 识别失败 ≠ 识别过但没匹配 ≠ 还在识别。
                  // 旧版全显示"未识别到清晰编码"，把"引擎崩了"
                  // 说成"照片里没有编码"，现场没法对症处理。
                  if (g.ocrFailedCount > 0)
                    _HintBar(
                      icon: Icons.error_outline,
                      text: '有照片识别失败 —— 打开右上角识别设置可重试',
                      actionLabel: '重新识别本组',
                      onAction: onRerun,
                    )
                  else if (g.ocrPendingCount > 0)
                    const _HintBar(
                      icon: Icons.hourglass_top,
                      text: '正在识别这一组 —— 也可以先手动指派',
                    )
                  else
                    _HintBar(
                      icon: Icons.search_off,
                      text: '未识别到清晰编码 —— 请手动指派',
                      // 给过建议但没匹配上 ≠ 没识别过：允许用当前
                      // 引擎再试一遍（手动重新 OCR）。
                      actionLabel: '重新识别本组',
                      onAction: onRerun,
                    ),
                ],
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
                // ── 次按钮行：归属（建议采纳 / 手动指派）──
                // 归属仍是整理的核心步骤，但视觉层级让位给箱号 ——
                // 现场节奏是「先定这组进哪个箱，再慢慢对应货品」。
                Row(
                  children: [
                    Expanded(
                      child: SizedBox(
                        height: 40,
                        child: g.hasSuggestion
                            ? FilledButton.tonalIcon(
                                onPressed: onAccept,
                                style: FilledButton.styleFrom(
                                  backgroundColor:
                                      AppTheme.accent.withValues(alpha: 0.13),
                                  foregroundColor: AppTheme.accent,
                                ),
                                icon: const Icon(Icons.check, size: 18),
                                label: const Text('采纳建议',
                                    style: TextStyle(fontSize: 13)),
                              )
                            : FilledButton.tonalIcon(
                                onPressed: onAssign,
                                style: FilledButton.styleFrom(
                                  backgroundColor:
                                      AppTheme.accent.withValues(alpha: 0.13),
                                  foregroundColor: AppTheme.accent,
                                ),
                                icon: const Icon(Icons.assignment_turned_in,
                                    size: 17),
                                label: const Text('指派货品',
                                    style: TextStyle(fontSize: 13)),
                              ),
                      ),
                    ),
                    // 采纳建议之外保留手动指派入口 —— 机器给建议，人做决定
                    if (g.hasSuggestion) ...[
                      const SizedBox(width: 7),
                      TextButton(
                        onPressed: onAssign,
                        style: TextButton.styleFrom(
                          minimumSize: Size.zero,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                        ),
                        child: const Text(
                          '手动指派',
                          style: TextStyle(
                              fontSize: 12, color: AppTheme.textMuted),
                        ),
                      ),
                    ],
                  ],
                ),
                // 「标为监装」是低频操作（一个项目标不了几次），从动作区
                // 收进右上角「更多」菜单，把按钮位让给箱号。
              ],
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
        //    清单箱号列仍然导入、仍然出现在对照表里，但不参与分箱。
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
// 建议条 / 提示条（M4）
// ═══════════════════════════════════════════════════════════════

/// 建议条：编码 + 品名 + 置信度 +「为什么」。
///
/// conflict 时配色转 amber 并改提示语 —— 建议照给
/// （人核对后仍可采纳），但必须先看见分歧（§5.3.2）。
class _SuggestionBar extends StatelessWidget {
  const _SuggestionBar({
    required this.group,
    required this.conflicted,
    required this.onAccept,
    required this.onEvidence,
  });

  final OpenGroup group;
  final bool conflicted;
  final VoidCallback onAccept;
  final VoidCallback onEvidence;

  @override
  Widget build(BuildContext context) {
    final g = group;
    final color = conflicted ? AppTheme.amber : AppTheme.green;
    final name = g.suggestedName;
    final conf = g.suggestionConf;

    return Container(
      padding: const EdgeInsets.fromLTRB(10, 7, 8, 7),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color.withValues(alpha: 0.45)),
      ),
      child: Row(
        children: [
          Icon(
            conflicted ? Icons.rule : Icons.auto_awesome,
            size: 15,
            color: color,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        g.suggestedCode ?? '',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w800,
                          color: color,
                        ),
                      ),
                    ),
                    if (name != null && name.isNotEmpty) ...[
                      const SizedBox(width: 5),
                      Flexible(
                        child: Text(
                          name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              fontSize: 11.5, color: AppTheme.textMain),
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 1),
                Text(
                  conflicted
                      ? '组内识别不一致 —— 请核对后再采纳'
                      : (conf == null
                          ? 'OCR 建议'
                          : 'OCR 建议 · 置信度 ${(conf * 100).toStringAsFixed(0)}%'),
                  style: const TextStyle(
                      fontSize: 10.5, color: AppTheme.textMuted),
                ),
              ],
            ),
          ),
          TextButton(
            onPressed: onEvidence,
            style: TextButton.styleFrom(
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              padding: const EdgeInsets.symmetric(horizontal: 6),
            ),
            child: const Text('为什么',
                style: TextStyle(fontSize: 11.5, color: AppTheme.textMuted)),
          ),
          const SizedBox(width: 2),
          SizedBox(
            height: 30,
            child: FilledButton.tonal(
              onPressed: onAccept,
              style: FilledButton.styleFrom(
                backgroundColor: color,
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: const Text('采纳', style: TextStyle(fontSize: 12)),
            ),
          ),
        ],
      ),
    );
  }
}

/// 无建议提示条 —— 灰、静、不吓人（「查不到」≠「错误」）。
class _HintBar extends StatelessWidget {
  const _HintBar({
    required this.icon,
    required this.text,
    this.actionLabel,
    this.onAction,
  });

  final IconData icon;
  final String text;

  /// 可选的行内动作（P4 · 老板诉求「支持手动重新 OCR」）——
  /// 只在"没给出建议"时出现「重新识别本组」，不给有建议的组
  /// 多放一个用不上的按钮。
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 7, 10, 7),
      decoration: BoxDecoration(
        color: AppTheme.bg,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: AppTheme.line),
      ),
      child: Row(
        children: [
          Icon(icon, size: 14, color: AppTheme.textMuted),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              text,
              style: const TextStyle(
                  fontSize: 11.5, color: AppTheme.textMuted),
            ),
          ),
          if (actionLabel != null && onAction != null)
            GestureDetector(
              onTap: onAction,
              behavior: HitTestBehavior.opaque,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(6, 2, 2, 2),
                child: Text(
                  actionLabel!,
                  style: const TextStyle(
                    fontSize: 11.5,
                    color: AppTheme.accent,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 「为什么这么建议」—— 命中依据逐条列出（§5.3.2 evidence）。
class _EvidenceSheet extends StatelessWidget {
  const _EvidenceSheet({required this.group});

  final OpenGroup group;

  @override
  Widget build(BuildContext context) {
    final g = group;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 18, 18, 14),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.auto_awesome,
                    size: 16, color: AppTheme.accent),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    '为什么建议 → ${g.suggestedCode ?? ''}',
                    style: const TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w800,
                      color: AppTheme.navy,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            const Text(
              '每张照片识别出的文字与清单编码的匹配情况 —— '
              '置信度是组内各张的平均分。建议仅供参考，'
              '是否采纳由你决定。',
              style: TextStyle(
                fontSize: 12,
                color: AppTheme.textMuted,
                height: 1.55,
              ),
            ),
            const SizedBox(height: 12),
            if (g.evidence.isEmpty)
              const Text(
                '没有留下命中依据（该组可能未经识别或记录已失效）。',
                style: TextStyle(fontSize: 12.5, color: AppTheme.textMain),
              )
            else
              ...g.evidence.map(
                (e) => Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Row(
                    children: [
                      const Icon(Icons.check_circle_outline,
                          size: 14, color: AppTheme.green),
                      const SizedBox(width: 7),
                      Expanded(
                        child: Text(
                          e,
                          style: const TextStyle(
                              fontSize: 12.5, color: AppTheme.textMain),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            const SizedBox(height: 4),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('知道了'),
              ),
            ),
          ],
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
                  : '还有 ${s.itemGap} 件货品缺口 —— 不阻塞交付，'
                      '会自动汇总进交付包的对照表。',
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
// OCR 建议开关面板（M4 / §5.3.3）
// ═══════════════════════════════════════════════════════════════

/// 开关语义（§5.3.3 原文）：
///  · 关闭 → 不识别、不显示建议，**全流程照常可用**（全部手动指派）
///  · 已识别的结果**保留**（suggestionJson 不清），重开立即恢复显示
///  · 面板里说人话，不用「禁用/启用」这种系统腔
///
/// P4 诉求 4 起，面板里多了一个**识别引擎**的选择。
/// 措辞一律用「标准识别 / 增强识别」，不出现 ML Kit / PP-OCRv6 /
/// ONNX 这类技术名词 —— 现场预检员不需要知道这些
///（§4.2 文案纪律：界面只说业务语言）。
///
/// P4 · 真机反馈（2026-09-24）再加两块：
///  · **识别状态统计**（待识别/已完成/失败）+ 失败重试入口 ——
///    旧版照片识别失败后被永久跳过，用户换回引擎也救不回来；
///  · 增强**不可用时给原因**（PpOcrV6Extractor.lastUnavailableReason）——
///    "不可用"三个字没有下文，等于把排查丢给现场。
// ═══════════════════════════════════════════════════════════════
// 「分组方式」面板已移除（2026-09-29 老板拍板：一批一组）
//
// 旧的开关（独立成组 / 按时序归组）、归组间隔与单组上限选择、
// 「把单张照片按时序归组一次」按钮全部退场 —— 分组规则不再是
// 可配置项，新照片由数据驱动自动按批次成组。想手动调整组结构，
// 用卡片上的合并（拖拽 / 勾选）与移出（长按缩略图）。
// ═══════════════════════════════════════════════════════════════

// ═══════════════════════════════════════════════════════════════
// OCR 设置面板（§5.3.3）
// ═══════════════════════════════════════════════════════════════

class _OcrSettingsSheet extends ConsumerStatefulWidget {
  const _OcrSettingsSheet({
    required this.projectId,
    required this.initialDisabled,
    required this.onToggle,
    required this.initialEngine,
    required this.effectiveEngine,
    required this.onEngineChanged,
  });

  final String projectId;

  final bool initialDisabled;
  final Future<void> Function(bool disabled) onToggle;

  /// 用户**选**的引擎。
  final OcrEngine initialEngine;

  /// 实际**在用**的引擎。与 [initialEngine] 不同 = 回退了。
  final OcrEngine effectiveEngine;

  final Future<void> Function(OcrEngine engine) onEngineChanged;

  @override
  ConsumerState<_OcrSettingsSheet> createState() => _OcrSettingsSheetState();
}

class _OcrSettingsSheetState extends ConsumerState<_OcrSettingsSheet> {
  late bool _disabled = widget.initialDisabled;
  late OcrEngine _engine = widget.initialEngine;
  bool _busy = false;

  Future<void> _change(bool disabled) async {
    setState(() {
      _disabled = disabled;
      _busy = true;
    });
    try {
      await widget.onToggle(disabled);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _changeEngine(OcrEngine e) async {
    if (e == _engine) return;
    setState(() {
      _engine = e;
      _busy = true;
    });
    try {
      await widget.onEngineChanged(e);
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          // 换完引擎后，上次的探测结论已过期 —— 重新读一次状态。
          _engine = e;
        });
      }
    }
  }

  /// 重试识别失败的照片（P4 · 真机反馈）。
  Future<void> _retryFailed() async {
    setState(() => _busy = true);
    final messenger = ScaffoldMessenger.of(context);
    final n = await ref
        .read(suggestPipelineProvider)
        .retryFailedPhotos(widget.projectId);
    if (!mounted) return;
    setState(() => _busy = false);
    messenger.showSnackBar(
      SnackBar(content: Text(n > 0 ? '已把 $n 张失败的照片重新排队识别' : '没有失败的照片')),
    );
  }

  /// 重新识别全部照片（P4 · 老板诉求「支持手动重新 OCR」）。
  ///
  /// 场景：换引擎（标准 → 增强）后想把所有照片用新引擎重跑一遍。
  /// 全量重跑是分钟级操作，先弹确认 —— 误触的代价太高。
  /// 只重跑**未归属**的照片：已指派的组是人确认过的，不折腾。
  Future<void> _rerunAll() async {
    final stats =
        ref.read(ocrPhotoStatsProvider(widget.projectId)).valueOrNull;
    final total = stats?.total ?? 0;
    if (total == 0) return;

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('重新识别全部照片？'),
        content: Text(
          '会把项目里 $total 张照片全部用当前引擎重跑一遍，'
          '已有的建议会被替换。\n\n'
          '· 已指派的组不受影响（不会动你确认过的归属）\n'
          '· 识别期间可以继续整理，不用等\n'
          '· 耗时和拍照张数有关，几百张大约要几分钟',
          style: const TextStyle(fontSize: 13, height: 1.6),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            style: FilledButton.styleFrom(
              backgroundColor: AppTheme.accent,
            ),
            child: const Text('重新识别'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;

    setState(() => _busy = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final n = await ref
          .read(suggestPipelineProvider)
          .rerunProject(widget.projectId);
      if (!mounted) return;
      messenger.showSnackBar(
        SnackBar(
          content: Text(n > 0 ? '已开始重新识别 $n 张照片' : '没有需要重新识别的照片'),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      messenger.showSnackBar(SnackBar(content: Text('重新识别失败：$e')));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 选了增强识别但实际在用标准识别 = 那台机器上增强识别没装上。
  /// 必须**明确告诉用户**，而不是让他以为"选了就生效了"。
  bool get _fellBack =>
      _engine == OcrEngine.ppOcrV6 && widget.effectiveEngine != OcrEngine.ppOcrV6;

  @override
  Widget build(BuildContext context) {
    // ⚠️ 开关关闭时**不显示**引擎选择 —— 关闭状态下它没有意义。
    final showEngine = !_disabled;
    final stats = ref.watch(ocrPhotoStatsProvider(widget.projectId)).valueOrNull;
    final failed = stats?.failed ?? 0;

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 16, 18, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.auto_awesome,
                    size: 16, color: AppTheme.accent),
                const SizedBox(width: 7),
                const Expanded(
                  child: Text(
                    'OCR 建议辅助',
                    style: TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w800,
                      color: AppTheme.navy,
                    ),
                  ),
                ),
                Switch(
                  value: !_disabled,
                  onChanged: _busy ? null : (on) => _change(!on),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              _disabled
                  ? '已关闭：不识别、不显示建议，全部手动指派 —— '
                      '整理流程本身不受任何影响。已识别的结果保留着，'
                      '重新打开立即恢复。'
                  : '已开启：识别在后台跑，不用等。识别出的编码'
                      '只是建议，采纳与否由你决定。哪张不对，'
                      '长按缩略图移出重新整理。',
              style: const TextStyle(
                fontSize: 12,
                color: AppTheme.textMuted,
                height: 1.55,
              ),
            ),
            // ── 识别状态 + 失败重试（P4 · 真机反馈）──
            if (!_disabled && stats != null && stats.total > 0) ...[
              const SizedBox(height: 12),
              Row(
                children: [
                  const Icon(Icons.inventory_outlined,
                      size: 14, color: AppTheme.textMuted),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '识别状态：已完成 ${stats.done} · 待识别 ${stats.pending}'
                      '${failed > 0 ? ' · 失败 $failed' : ''}',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: failed > 0 ? AppTheme.amber : AppTheme.textMuted,
                      ),
                    ),
                  ),
                  if (failed > 0)
                    SizedBox(
                      height: 30,
                      child: TextButton(
                        onPressed: _busy ? null : _retryFailed,
                        style: TextButton.styleFrom(
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          padding:
                              const EdgeInsets.symmetric(horizontal: 8),
                        ),
                        child: const Text(
                          '重试失败的照片',
                          style: TextStyle(
                              fontSize: 11.5, color: AppTheme.accent),
                        ),
                      ),
                    ),
                ],
              ),
            ],
            // ── 手动全量重跑（P4 · 老板诉求「支持手动重新 OCR」）──
            // 放在统计行下面：先看到"有多少没识别好"，再看到重跑入口。
            if (!_disabled) ...[
              Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  onPressed: _busy ? null : _rerunAll,
                  style: TextButton.styleFrom(
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                  icon: const Icon(Icons.refresh, size: 15),
                  label: const Text(
                    '重新识别全部照片',
                    style: TextStyle(fontSize: 11.5, color: AppTheme.accent),
                  ),
                ),
              ),
            ],
            if (showEngine) ...[
              const SizedBox(height: 14),
              const Divider(height: 1),
              const SizedBox(height: 12),
              const Text(
                '识别引擎',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  color: AppTheme.navy,
                ),
              ),
              const SizedBox(height: 8),
              for (final e in OcrEngine.values)
                _EngineTile(
                  engine: e,
                  selected: _engine == e,
                  enabled: !_busy,
                  onTap: () => _changeEngine(e),
                ),
              if (_fellBack) ...[
                const SizedBox(height: 8),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: AppTheme.amberBg,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: AppTheme.amber.withValues(alpha: 0.3),
                    ),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Icon(Icons.info_outline,
                          size: 14, color: AppTheme.amber),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          '这台设备上增强识别还不可用，已自动改用标准识别。'
                          '\n原因：${PpOcrV6Extractor.lastUnavailableReason ?? '原生引擎初始化失败'}'
                          '\n标准识别的建议照样能用，不影响整理；'
                          '换回增强识别前建议先重试失败的照片。',
                          style: const TextStyle(
                            fontSize: 11.5,
                            color: AppTheme.navy,
                            height: 1.5,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ],
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('完成'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 引擎选项的一行。
///
/// 用 Radio 而不是 Switch：这是**互斥单选**，用开关会让用户
/// 以为可以同时开两个。
class _EngineTile extends StatelessWidget {
  const _EngineTile({
    required this.engine,
    required this.selected,
    required this.enabled,
    required this.onTap,
  });

  final OcrEngine engine;
  final bool selected;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: enabled ? onTap : null,
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          children: [
            Radio<bool>(
              value: true,
              groupValue: selected,
              onChanged: enabled ? (_) => onTap() : null,
              visualDensity: VisualDensity.compact,
            ),
            const SizedBox(width: 2),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    engine.label,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: enabled ? AppTheme.textMain : AppTheme.textMuted,
                    ),
                  ),
                  const SizedBox(height: 1),
                  Text(
                    engine.hint,
                    style: const TextStyle(
                      fontSize: 11.5,
                      color: AppTheme.textMuted,
                      height: 1.4,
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
                ),
              ),
            ),
          ],
        );
      },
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
  const _SupervisionTile({required this.photo, this.onDelete});

  final GroupPhotoThumb photo;

  /// 逐张删除（M7）：非 null 时在右上角显示删除按钮。
  final VoidCallback? onDelete;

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
      child: Container(
        color: AppTheme.bg,
        child: img,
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
