import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:share_plus/share_plus.dart';

import '../../app/providers.dart';
import '../../app/router.dart';
import '../../app/theme.dart';
import '../../domain/capture/gallery_service.dart';
import '../../domain/export/export_service.dart';
import '../../domain/export/export_service_impl.dart';
import '../../domain/model/delivery_plan.dart';
import '../../domain/model/delivery_readiness.dart';
import '../../domain/model/photo_thumb.dart';
import '../../domain/model/project_summary.dart';
import '../organize/organize_page.dart';
import '../widgets/stage_progress.dart';

/// P2 · 项目工作台。
///
/// 三段式导航的落点：底部四个 Tab，用户永远知道自己在哪一段（§4.1）。
/// 红色角标只出现在「整理」上 —— 因为只有它是**行为驱动**的（§4.2 P6）。
class ProjectConsolePage extends ConsumerStatefulWidget {
  const ProjectConsolePage({
    super.key,
    required this.projectId,
    this.initialTab = 0,
  });

  final String projectId;
  final int initialTab;

  @override
  ConsumerState<ProjectConsolePage> createState() => _ProjectConsolePageState();
}

class _ProjectConsolePageState extends ConsumerState<ProjectConsolePage> {
  late int _tab;

  @override
  void initState() {
    super.initState();
    _tab = widget.initialTab.clamp(0, 3);
  }

  @override
  Widget build(BuildContext context) {
    final async = ref.watch(projectSummaryProvider(widget.projectId));

    return async.when(
      loading: () => Scaffold(
        appBar: AppBar(
          leading: const _BackToListButton(),
          title: const Text('项目'),
        ),
        body: const Center(child: CircularProgressIndicator()),
      ),
      error: (e, st) => Scaffold(
        appBar: AppBar(
          leading: const _BackToListButton(),
          title: const Text('项目'),
        ),
        body: StageEmptyState(
          icon: Icons.error_outline,
          title: '读取项目失败',
          hint: '$e',
        ),
      ),
      data: (summary) {
        if (summary == null) {
          return Scaffold(
            appBar: AppBar(
              leading: const _BackToListButton(),
              title: const Text('项目'),
            ),
            body: const StageEmptyState(
              icon: Icons.search_off,
              title: '项目不存在',
              hint: '它可能已被删除。',
            ),
          );
        }

        final pending = summary.groupPending + summary.photoUnassigned;

        return Scaffold(
          appBar: AppBar(
            // 老板诉求：进入项目后要能退出去换别的项目。
            // 不能依赖系统返回手势 —— 列表页可能是 go() 替换掉的，栈里未必有它。
            leading: const _BackToListButton(),
            title: Text(summary.name),
            actions: [
              if (summary.itemTotal == 0)
                // 「导入清单」是低频一次性动作（2026-09-30 老板拍板弱化）
                // —— 从常驻文字按钮收进 ⋯ 菜单，别在工作台顶栏抢视觉。
                // 未导入清单时主流程是"先拍先整理"，清单随时能补。
                PopupMenuButton<String>(
                  tooltip: '更多',
                  icon: const Icon(Icons.more_vert, color: Colors.white),
                  onSelected: (v) {
                    if (v == 'import') {
                      context.push('${AppRoutes.project}/'
                          '${widget.projectId}/${AppRoutes.import}');
                    }
                  },
                  itemBuilder: (_) => const [
                    PopupMenuItem(
                      value: 'import',
                      child: Row(
                        children: [
                          Icon(Icons.upload_file, size: 18),
                          SizedBox(width: 8),
                          Text('导入货品清单'),
                        ],
                      ),
                    ),
                  ],
                ),
            ],
          ),
          body: IndexedStack(
            index: _tab,
            children: [
              _OverviewTab(
                summary: summary,
                projectId: widget.projectId,
                onSwitchTab: (i) => setState(() => _tab = i),
              ),
              _CaptureTab(
                projectId: widget.projectId,
                summary: summary,
              ),
              OrganizePage(
                projectId: widget.projectId,
                summary: summary,
              ),
              _DeliverTab(projectId: widget.projectId),
            ],
          ),
          bottomNavigationBar: NavigationBar(
            selectedIndex: _tab,
            onDestinationSelected: (i) => setState(() => _tab = i),
            destinations: [
              const NavigationDestination(
                icon: Icon(Icons.dashboard_outlined),
                selectedIcon: Icon(Icons.dashboard),
                label: '概览',
              ),
              const NavigationDestination(
                icon: Icon(Icons.photo_camera_outlined),
                selectedIcon: Icon(Icons.photo_camera),
                label: '采集',
              ),
              NavigationDestination(
                icon: pending == 0
                    ? const Icon(Icons.checklist_outlined)
                    : Badge(
                        label: Text('$pending'),
                        child: const Icon(Icons.checklist_outlined),
                      ),
                selectedIcon: pending == 0
                    ? const Icon(Icons.checklist)
                    : Badge(
                        label: Text('$pending'),
                        child: const Icon(Icons.checklist),
                      ),
                label: '整理',
              ),
              const NavigationDestination(
                icon: Icon(Icons.ios_share_outlined),
                selectedIcon: Icon(Icons.ios_share),
                label: '交付',
              ),
            ],
          ),
        );
      },
    );
  }
}

// ═══════════════════════════════════════════════════════════════
// 返回项目列表（AppBar leading）
// ═══════════════════════════════════════════════════════════════

/// 左上角统一的「所有项目」出口。
///
/// 用 [context.go] 而不是 `pop` —— 工作台是列表页 `go()` 过来的替换式跳转，
/// 导航栈里不一定还留着列表页；`pop` 在那种情况下会直接退出 App。
class _BackToListButton extends StatelessWidget {
  const _BackToListButton();

  @override
  Widget build(BuildContext context) {
    return IconButton(
      icon: const Icon(Icons.arrow_back, color: Colors.white),
      tooltip: '所有项目',
      onPressed: () => context.go(AppRoutes.projects),
    );
  }
}

// ═══════════════════════════════════════════════════════════════
// Tab 1 · 概览
// ═══════════════════════════════════════════════════════════════

class _OverviewTab extends ConsumerWidget {
  const _OverviewTab({
    required this.summary,
    required this.projectId,
    required this.onSwitchTab,
  });

  final ProjectSummary summary;
  final String projectId;

  /// 切到指定 Tab。主按钮要让用户"继续做事"，切 Tab 比弹提示自然。
  final ValueChanged<int> onSwitchTab;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = summary;
    final captureRatio = s.itemTotal == 0 ? 0.0 : (s.itemDone / s.itemTotal);

    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 28),
      children: [
        // ── 三段式进度 ──
        Card(
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Text(
                      '进度',
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w700,
                        color: AppTheme.navy,
                      ),
                    ),
                    const Spacer(),
                    StageBadge(text: s.status.label, color: AppTheme.accent),
                  ],
                ),
                const SizedBox(height: 11),
                StageProgressBar(
                  captureRatio: captureRatio,
                  organizeRatio: s.organizeProgress,
                  deliverDone: s.status.code == 'done',
                  captureLabel: s.itemTotal == 0
                      ? '未导入清单'
                      : '已拍 ${s.itemDone}/${s.itemTotal}',
                  organizeLabel:
                      s.organizeDone ? '已清零' : '待处理 ${s.groupPending} 组',
                  deliverLabel: s.status.code == 'done' ? '已完成' : '未交付',
                  activeStage: s.itemTotal == 0
                      ? 0
                      : (!s.hasAnyPhoto ? 0 : (s.organizeDone ? 2 : 1)),
                ),
              ],
            ),
          ),
        ),

        const SizedBox(height: 10),

        // ── 主行动按钮：永远只给"下一步"这一个动作 ──
        FilledButton.icon(
          onPressed: () => _onPrimary(context),
          style: FilledButton.styleFrom(
            backgroundColor: AppTheme.accent,
            minimumSize: const Size(0, 52),
          ),
          icon: Icon(_primaryIcon(s), size: 19),
          label: Text(s.nextActionLabel),
        ),

        const SizedBox(height: 14),

        // ── 数字卡片 ──
        Row(
          children: [
            Expanded(
              child: _StatCard(
                label: '货品总数',
                value: '${s.itemTotal}',
                hint: s.itemTotal == 0 ? '待导入清单' : null,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: _StatCard(
                label: '已拍照',
                value: '${s.itemDone}',
                hint: s.itemTotal > 0 ? '缺口 ${s.itemGap}' : null,
                alert: s.itemGap > 0,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: _StatCard(
                label: '照片',
                value: '${s.photoTotal}',
                hint: s.photoConfirmed > 0 ? '已归 ${s.photoConfirmed}' : null,
              ),
            ),
          ],
        ),

        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: _StatCard(
                label: '待处理',
                value: '${s.groupPending + s.photoUnassigned}',
                hint: '组 ${s.groupPending} · 张 ${s.photoUnassigned}',
                alert: s.groupPending + s.photoUnassigned > 0,
              ),
            ),
            const SizedBox(width: 8),
            const Expanded(child: SizedBox()),
            const SizedBox(width: 8),
            const Expanded(child: SizedBox()),
          ],
        ),

        const SizedBox(height: 18),

        // ── 缺口摘要（§5.4 S5）──
        if (s.itemTotal > 0) _GapPreview(projectId: projectId),

        const SizedBox(height: 18),

        // ── 相册镜像（P4 · 老板诉求「拍照要进手机相册」）──
        _GalleryCard(projectId: projectId),

        const SizedBox(height: 18),

        // ── 三步流程回顾（帮新人快速上手）──
        const _FlowRecap(),

        const SizedBox(height: 18),

        // ── 换项目（放在最底，不抢主行动焦点，但永远可达）──
        const _SwitchProjectTile(),
      ],
    );
  }

  IconData _primaryIcon(ProjectSummary s) {
    if (s.itemTotal == 0) return Icons.upload_file;
    if (!s.hasAnyPhoto) return Icons.photo_camera;
    if (!s.organizeDone) return Icons.checklist;
    return Icons.ios_share;
  }

  void _onPrimary(BuildContext context) {
    final s = summary;
    if (s.itemTotal == 0) {
      context.push('${AppRoutes.project}/$projectId/${AppRoutes.import}');
      return;
    }
    // 主按钮永远指向"下一步该做的事"：还没拍 → 去采集；没整理完 → 去整理；
    // 都完成了 → 去交付。切换 Tab 而不是弹提示 —— 用户的意图就是"继续做事"。
    onSwitchTab(_nextTab(s));
  }

  int _nextTab(ProjectSummary s) {
    if (!s.hasAnyPhoto) return 1; // 采集
    if (!s.organizeDone) return 2; // 整理
    return 3; // 交付
  }
}

// ═══════════════════════════════════════════════════════════════
// Tab 2 · 采集
//
// ⚠️ 这个 Tab **不是**采集界面本身，它是"采集的入口与回执"。
//    真正的采集是全屏相机（独立路由 /project/:id/capture），
//    因为它必须覆盖底部导航栏才能拿到完整取景范围。
// ═══════════════════════════════════════════════════════════════

class _CaptureTab extends ConsumerWidget {
  const _CaptureTab({required this.projectId, required this.summary});

  final String projectId;
  final ProjectSummary summary;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = summary;
    final counts = ref.watch(projectPhotoCountProvider(projectId));
    final latest = ref.watch(latestThumbsProvider(projectId));
    final noChecklist = s.itemTotal == 0;

    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 28),
      children: [
        // ── 主入口：一个大按钮，没有别的选择 ──
        Card(
          child: Padding(
            padding: const EdgeInsets.all(15),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.photo_camera, size: 20, color: AppTheme.navy),
                    const SizedBox(width: 8),
                    const Text(
                      '批量采集',
                      style: TextStyle(
                        fontSize: 15.5,
                        fontWeight: FontWeight.w700,
                        color: AppTheme.navy,
                      ),
                    ),
                    const Spacer(),
                    counts.maybeWhen(
                      data: (n) => StageBadge(
                        text: '$n 张',
                        color: n == 0 ? AppTheme.textMuted : AppTheme.green,
                      ),
                      orElse: () => const SizedBox.shrink(),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Text(
                  noChecklist
                      ? '还没有导入货品清单。\n先拍也可以 —— 清单随时能补，'
                          '照片不会因此失效。'
                      : '走一圈，把货全拍完。全程只按快门，不需要选货品、不需要输入。',
                  style: const TextStyle(
                    fontSize: 13,
                    color: AppTheme.textMain,
                    height: 1.65,
                  ),
                ),
                const SizedBox(height: 14),
                // ── 采集页只留「进相机」这一个入口 ──
                // 老板 2026-09-29 拍板：
                //   ①「从手机相册导入」移到**整理页**（导入的图本来就是
                //      为了"对应货品"，在整理页补更顺手，采集页保持极简）；
                //   ②「从微信聊天记录导入」整体下线（安卓分区存储下只能读到
                //      已保存进媒体库的图，现场基本读不到，属于假可用的入口）。
                // 于是采集页只剩快门（§4.2 取景优先）。
                FilledButton.icon(
                  onPressed: () => context.push(
                    '${AppRoutes.project}/$projectId/${AppRoutes.capture}',
                  ),
                  style: FilledButton.styleFrom(
                    backgroundColor: AppTheme.accent,
                    minimumSize: const Size(double.infinity, 54),
                  ),
                  icon: const Icon(Icons.photo_camera, size: 20),
                  label: const Text('进入全屏相机'),
                ),
                if (s.photoTotal > 0) ...[
                  const SizedBox(height: 8),
                  OutlinedButton.icon(
                    onPressed: () => context.push(
                      '${AppRoutes.project}/$projectId/${AppRoutes.capture}',
                    ),
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(double.infinity, 46),
                    ),
                    icon: const Icon(Icons.play_arrow, size: 18),
                    label: Text('继续采集（已有 ${s.photoTotal} 张）'),
                  ),
                ],
                const SizedBox(height: 10),
                const Text(
                  '拍完的照片按时间排好，收工后在「整理」页统一处理；'
                  '要补手机里已有的照片，去「整理」页点「从相册导入」。',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: AppTheme.textMuted,
                    height: 1.6,
                  ),
                ),
              ],
            ),
          ),
        ),

        const SizedBox(height: 10),

        // ── 最近拍摄的几张（只用于"拍进去了没有"的确认）──
        if (s.photoTotal > 0) _RecentShots(projectId: projectId, stream: latest),

        const SizedBox(height: 10),

        const _CaptureDesignNote(),
      ],
    );
  }
}

/// 最近几张。**不显示任何归属信息** —— 这里不是整理页。
class _RecentShots extends StatelessWidget {
  const _RecentShots({required this.projectId, required this.stream});

  final String projectId;
  final AsyncValue<List<PhotoThumb>> stream;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Text(
                  '最近拍摄',
                  style: TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w700,
                    color: AppTheme.navy,
                  ),
                ),
                const SizedBox(width: 6),
                const Tooltip(
                  message: '只是确认"刚才拍进去了没有"。\n'
                      '归属、建议、置信度都在整理阶段处理，这里一概不显示。',
                  child: Icon(Icons.info_outline, size: 15, color: AppTheme.textMuted),
                ),
                const Spacer(),
                TextButton(
                  onPressed: () => context.push(
                    '${AppRoutes.project}/$projectId/${AppRoutes.capture}',
                  ),
                  child: const Text('去拍', style: TextStyle(fontSize: 13)),
                ),
              ],
            ),
            const SizedBox(height: 8),
            stream.when(
              loading: () => const SizedBox(
                height: 62,
                child: Center(child: LinearProgressIndicator(minHeight: 3)),
              ),
              error: (e, st) => Text('$e', style: const TextStyle(fontSize: 12)),
              data: (rows) {
                if (rows.isEmpty) {
                  return const Text(
                    '还没有照片。',
                    style: TextStyle(fontSize: 12.5, color: AppTheme.textMuted),
                  );
                }
                return SizedBox(
                  height: 62,
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    itemCount: rows.length,
                    separatorBuilder: (_, __) => const SizedBox(width: 7),
                    itemBuilder: (_, i) => _Thumb(photo: rows[i]),
                  ),
                );
              },
            ),
          ],
        ),
      ),
    );
  }

  // ignore: unused_element
  Widget _noop() => const SizedBox.shrink();
}

class _Thumb extends StatelessWidget {
  const _Thumb({required this.photo});

  final PhotoThumb photo;

  @override
  Widget build(BuildContext context) {
    final p = photo.thumbPath;
    return Container(
      width: 62,
      height: 62,
      decoration: BoxDecoration(
        color: AppTheme.bg,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: AppTheme.line),
      ),
      clipBehavior: Clip.antiAlias,
      // ⚠️ 性能（09-29 排查）：build 里不做同步 existsSync()，缺失由
      // errorBuilder 兜底。
      child: (p != null)
          ? Image.file(
              File(p),
              fit: BoxFit.cover,
              filterQuality: FilterQuality.low,
              gaplessPlayback: true,
              // 按显示尺寸解码（62dp）：源是 256px 缩略图，不降采样就要按
              // 256px 开纹理 —— 列表里几十个格子时低配机很吃紧。
              cacheWidth: 124,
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
  }
}

/// 采集前的小提示。放在 Tab 里而不是相机页 ——
/// 需要"阅读"的内容绝不能出现在采集现场（§1.5 的场景二元性）。
class _CaptureDesignNote extends StatelessWidget {
  const _CaptureDesignNote();

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(13),
      decoration: BoxDecoration(
        color: AppTheme.amberBg,
        borderRadius: BorderRadius.circular(9),
        border: Border.all(color: AppTheme.amber.withValues(alpha: 0.25)),
      ),
      child: const Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.tips_and_updates_outlined, size: 16, color: AppTheme.amber),
              SizedBox(width: 6),
              Text(
                '拍摄小贴士',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  color: AppTheme.amber,
                ),
              ),
            ],
          ),
          SizedBox(height: 8),
          Text(
            '· 每个货品拍两张：一张远景看清整体，一张近景拍清编码标签\n'
            '· 拍完一批就往下走，中间不用停下来选货品\n'
            '· 照片会按拍摄时间自动排好，收工后再统一对应\n\n'
            '拍摄过程不会弹窗打扰，也无需连网，安心拍完即可。',
            style: TextStyle(fontSize: 12, color: AppTheme.navy, height: 1.75),
          ),
        ],
      ),
    );
  }
}

// ═══════════════════════════════════════════════════════════════
// Tab 4 · 交付
// ═══════════════════════════════════════════════════════════════

class _DeliverTab extends ConsumerStatefulWidget {
  const _DeliverTab({required this.projectId});

  final String projectId;

  @override
  ConsumerState<_DeliverTab> createState() => _DeliverTabState();
}

class _DeliverTabState extends ConsumerState<_DeliverTab> {
  ExportOptions _options = const ExportOptions();

  /// 打包进行中。非空即表示正在跑 —— 此时禁用按钮、显示进度与取消。
  _PackProgress? _packing;

  DeliveryResult? _lastResult;

  @override
  Widget build(BuildContext context) {
    final async = ref.watch(deliveryReadinessProvider(widget.projectId));

    return async.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (e, st) => StageEmptyState(
        icon: Icons.error_outline,
        title: '校验失败',
        hint: '$e',
      ),
      data: (r) => _buildReady(context, r),
    );
  }

  Widget _buildReady(BuildContext context, DeliveryReadiness r) {
    final planAsync = ref.watch(deliveryPlanProvider(widget.projectId));
    final plan = planAsync.valueOrNull;
    final packing = _packing;

    // 三堆照片分别显示 —— 老板 09-27 拍板后「未对应」不再等于「不交付」，
    // 混成一个数字会让用户以为没对应的照片丢了。
    final matched = plan?.photos.length ?? (r.photoConfirmed - r.photoUnassigned);
    final unmatched = plan?.unmatchedPhotos.length ?? r.photoUnassigned;
    final supervision = plan?.supervisionPhotos.length ?? 0;

    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 28),
      children: [
        // ── 交付内容预览 ──
        // ⚠️ 没有自检卡片是刻意的：老板 09-27 拍板「交付时去掉原来的检查，
        //    直接按分组打包」。异常只在包内 manifest 留痕，不在现场打扰人。
        Card(
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '交付内容预览',
                  style: TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w700,
                    color: AppTheme.navy,
                  ),
                ),
                const SizedBox(height: 10),
                _Line('预检 · 已对应编码', '$matched 张'),
                _Line('预检 · 没对上编码（用原始文件名）', '$unmatched 张'),
                _Line('监装', '$supervision 张'),
                _Line('清单缺口', '${r.itemGap} / ${r.itemTotal} 件',
                    alert: r.itemGap > 0),
                _Line('标记不用的照片', '${r.photoUnused} 张'),
                const SizedBox(height: 10),
                const Text(
                  '没对上编码的照片照样交付 —— 跟着箱号走、保留原始文件名，'
                  '报告员还能按时间顺序对照。',
                  style: TextStyle(
                    fontSize: 12,
                    color: AppTheme.textMuted,
                    height: 1.6,
                  ),
                ),
              ],
            ),
          ),
        ),

        const SizedBox(height: 10),

        // ── 包内布局说明（09-23 平铺拍板 + 09-26 箱号拍板）──
        planAsync.maybeWhen(
          data: (plan) => _PackageLayoutCard(
            plan: plan,
            groupByCarton: _options.groupByCarton,
          ),
          orElse: () => const SizedBox.shrink(),
        ),

        const SizedBox(height: 10),

        // ── 勾选项（§4.3 P9）──
        Card(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
            child: Column(
              children: [
                _OptionSwitch(
                  title: '原始照片',
                  subtitle: '按货品命名平铺，每个货品一个序号前缀',
                  value: _options.includeRaw,
                  enabled: packing == null,
                  onChanged: (v) => setState(
                    () => _options = _copyOptions(includeRaw: v),
                  ),
                ),
                if (_options.includeRaw)
                  _OptionSwitch(
                    title: '按箱号分文件夹',
                    subtitle: '按整理时你指定的箱号分文件夹；'
                        '没指定箱号的进「_未分箱」',
                    value: _options.groupByCarton,
                    enabled: packing == null,
                    indent: true,
                    onChanged: (v) => setState(
                      () => _options = _copyOptions(groupByCarton: v),
                    ),
                  ),
                _OptionSwitch(
                  title: '照片清单文件',
                  subtitle: '给程序读的完整记录（不用于人工核对）',
                  value: _options.includeManifest,
                  enabled: packing == null,
                  onChanged: (v) => setState(
                    () => _options = _copyOptions(includeManifest: v),
                  ),
                ),
                _OptionSwitch(
                  title: '含未使用照片',
                  subtitle: '标记为「这张不用」的照片，放进「_未使用」文件夹',
                  value: _options.includeUnused,
                  enabled: packing == null,
                  onChanged: (v) => setState(
                    () => _options = _copyOptions(includeUnused: v),
                  ),
                ),
                _OptionSwitch(
                  title: '压缩画质（微信传输）',
                  subtitle: '长边 2560 / 质量 85，标签和箱号依然清晰；'
                      '原图不会被改动，关掉就交付原图',
                  value: _options.compressPhotos,
                  enabled: packing == null,
                  onChanged: (v) => setState(
                    () => _options = _copyOptions(compressPhotos: v),
                  ),
                ),
                if (_options.compressPhotos)
                  _OptionSwitch(
                    title: '自动分卷',
                    subtitle: '超过 500MB 自动拆成多个 ZIP（每卷都能独立解压），'
                        '适配微信单文件 1GB 上限；关掉就出单个包（走网盘用）',
                    value: _options.splitVolumes,
                    enabled: packing == null,
                    indent: true,
                    onChanged: (v) => setState(
                      () => _options = _copyOptions(splitVolumes: v),
                    ),
                  ),
              ],
            ),
          ),
        ),

        const SizedBox(height: 12),

        // ── 主按钮 / 进度 ──
        // 老板 09-27 拍板：交付不设检查 —— 点了就打包，没有任何确认框。
        if (packing == null) ...[
          FilledButton.icon(
            onPressed: _startPack,
            style: FilledButton.styleFrom(
              backgroundColor: AppTheme.accent,
              minimumSize: const Size(double.infinity, 52),
            ),
            icon: const Icon(Icons.inventory_2_outlined, size: 19),
            label: const Text('生成交付包'),
          ),
        ] else
          _PackingPanel(
            progress: packing,
            onCancel: _cancelPack,
          ),

        // ── 上一次的产物 ──
        if (_lastResult != null) ...[
          const SizedBox(height: 12),
          _DoneCard(
            result: _lastResult!,
            onShare: () => _share(_lastResult!),
          ),
        ],

        const SizedBox(height: 14),

        const _DeliverTips(),
      ],
    );
  }

  // ─────────────────────────────────────────────────────────

  ExportOptions _copyOptions({
    bool? includeRaw,
    bool? includeManifest,
    bool? includeUnused,
    bool? groupByCarton,
    bool? compressPhotos,
    bool? splitVolumes,
  }) =>
      ExportOptions(
        includeRaw: includeRaw ?? _options.includeRaw,
        includeManifest: includeManifest ?? _options.includeManifest,
        includeUnused: includeUnused ?? _options.includeUnused,
        groupByCarton: groupByCarton ?? _options.groupByCarton,
        compressPhotos: compressPhotos ?? _options.compressPhotos,
        splitVolumes: splitVolumes ?? _options.splitVolumes,
      );

  Future<void> _startPack() async {
    // 老板 2026-09-27 拍板：交付时去掉原来的检查，直接按分组打包。
    // 所以这里不再有任何前置校验与确认框 —— 点了就出包。
    _cancelledFlag = false;
    setState(() {
      _packing = const _PackProgress(ratio: 0, stage: '准备中');
      _lastResult = null;
    });

    try {
      final result = await ref.read(exportServiceProvider).build(
            projectId: widget.projectId,
            options: _options,
            onProgress: (ratio, stage) {
              if (!mounted) return;
              setState(
                () => _packing = _PackProgress(ratio: ratio, stage: stage),
              );
            },
            // ⚠️ 读的是 state 字段，不是局部变量 —— 取消按钮在
            //    build 里改的就是这个字段。用局部变量会让取消失效。
            isCancelled: () => _cancelledFlag,
          );
      if (!mounted) return;
      setState(() {
        _packing = null;
        _lastResult = result;
      });
    } on ExportCancelled {
      if (!mounted) return;
      setState(() => _packing = null);
      _toast('已取消');
    } catch (e) {
      if (!mounted) return;
      setState(() => _packing = null);
      _showError('$e');
    }
  }

  void _cancelPack() {
    // 只置标志，不 kill：文件写入必须走完当前一张，
    // 否则可能留下半张图（下一次 tick 时打包循环自己抛 ExportCancelled）。
    _cancelledFlag = true;
    setState(() {
      _packing = _packing?.copyWith(cancelling: true);
    });
  }

  bool _cancelledFlag = false;

  @override
  void initState() {
    super.initState();
    _cancelledFlag = false;
  }

  Future<void> _share(DeliveryResult result) async {
    try {
      // share_plus 10.x 的 API 是静态 `Share.shareXFiles`。
      // （11.x 改成了 `SharePlus.instance.share(ShareParams(...))`，
      //  本工程钉在 pubspec 的 `^10.0.2`，别按 11 的写法改。）
      //
      // 分卷交付：一次带上全部卷，收件端按文件名排序即可顺序解压。
      // 微信对一次多文件有自身限制时会回落成逐个转发 —— 卷名里带
      // 「第NN卷-共MM卷」，用户也能手动一卷一卷发。
      final files = result.volumes.isEmpty
          ? [XFile(result.zipPath)] // 兼容旧记录（v0.11 只存单 zip 路径）
          : [for (final v in result.volumes) XFile(v.path)];
      await Share.shareXFiles(
        files,
        subject: '预检照片交付包',
        text: '预检照片交付包：${result.itemCount} 件货品 / '
            '${result.photoCount} 张照片'
            '${result.isSplit ? '（分 ${result.volumes.length} 卷）' : ''}',
      );
    } catch (e) {
      if (!mounted) return;
      _showError('分享失败：$e');
    }
  }

  void _toast(String msg) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(seconds: 2)),
    );
  }

  void _showError(String msg) {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('打包失败'),
        content: Text(msg, style: const TextStyle(height: 1.6)),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }
}

/// 打包进度快照。
class _PackProgress {
  const _PackProgress({
    required this.ratio,
    required this.stage,
    this.cancelling = false,
  });

  final double ratio;
  final String stage;
  final bool cancelling;

  _PackProgress copyWith({double? ratio, String? stage, bool? cancelling}) =>
      _PackProgress(
        ratio: ratio ?? this.ratio,
        stage: stage ?? this.stage,
        cancelling: cancelling ?? this.cancelling,
      );
}

/// 打包进行中面板：进度条 + 阶段文字 + 取消。
///
/// 1.5GB 的包可能要几分钟 —— 不能是黑屏等待（§4.3 P9）。
class _PackingPanel extends StatelessWidget {
  const _PackingPanel({required this.progress, required this.onCancel});

  final _PackProgress progress;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const SizedBox(
                  width: 15,
                  height: 15,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: 9),
                Expanded(
                  child: Text(
                    progress.cancelling ? '正在取消…' : progress.stage,
                    style: const TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: AppTheme.navy,
                    ),
                  ),
                ),
                Text(
                  '${(progress.ratio * 100).round()}%',
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    color: AppTheme.accent,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: progress.ratio,
                minHeight: 7,
                backgroundColor: AppTheme.line,
              ),
            ),
            const SizedBox(height: 10),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: progress.cancelling ? null : onCancel,
                child: const Text('取消'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 包内布局说明 —— 让用户知道会得到什么，而不是打包完才惊讶。
class _PackageLayoutCard extends StatelessWidget {
  const _PackageLayoutCard({
    required this.plan,
    required this.groupByCarton,
  });

  final DeliveryPlan plan;

  /// 交付页当前勾选的「按箱号分文件夹」。实际是否分箱由
  /// [DeliveryPlan.hasCartonData]（清单里有没有箱号）共同决定。
  final bool groupByCarton;

  @override
  Widget build(BuildContext context) {
    // 取前两个货品做示例（真实文件名，不是编的）
    final samples = <String>[];
    for (final it in plan.items) {
      for (final ph in it.photos) {
        samples.add(ph.fileName);
        if (samples.length >= 2) break;
      }
      if (samples.length >= 2) break;
    }

    // 预览计划按默认选项（按箱号）构建；这里的「生效」判断与
    // ExportServiceImpl._manifestOf 的 layout 口径完全一致。
    final byCarton = groupByCarton && plan.hasCartonData;

    return Container(
      padding: const EdgeInsets.all(13),
      decoration: BoxDecoration(
        color: AppTheme.blueBg,
        borderRadius: BorderRadius.circular(9),
        border: Border.all(color: AppTheme.blue.withValues(alpha: 0.25)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(Icons.folder_outlined, size: 16, color: AppTheme.blue),
              SizedBox(width: 6),
              Text(
                '交付包里是什么',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  color: AppTheme.blue,
                ),
              ),
            ],
          ),
          const SizedBox(height: 9),
          Text(
            samples.isEmpty
                ? (byCarton
                    ? '照片先分「预检 / 监装」，预检再按你指定的箱号分文件夹。'
                    : '照片分「预检 / 监装」两个文件夹，预检内部平铺。')
                : byCarton
                    ? '预检按你指定的箱号分文件夹（没指定的进 _未分箱），例如：\n'
                        '${samples.map((s) => '   $s').join('\n')}'
                    : '预检平铺在一个文件夹里，例如：\n'
                        '${samples.map((s) => '   $s').join('\n')}',
            style: const TextStyle(
              fontSize: 11.5,
              color: AppTheme.navy,
              height: 1.7,
              fontFamily: 'monospace',
            ),
          ),
          const SizedBox(height: 9),
          Text(
            '监装/          — ${plan.supervisionPhotos.length} 张，'
            '与清单无关，用原始文件名\n'
            'manifest.json — 机器可读的交付清单',
            style: const TextStyle(
              fontSize: 11.5,
              color: AppTheme.navy,
              height: 1.7,
            ),
          ),
        ],
      ),
    );
  }
}

/// 打包完成卡片。
class _DoneCard extends StatelessWidget {
  const _DoneCard({required this.result, required this.onShare});

  final DeliveryResult result;
  final VoidCallback onShare;

  @override
  Widget build(BuildContext context) {
    final mb = result.bytes / (1024 * 1024);
    return Card(
      color: AppTheme.greenBg,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Icon(Icons.check_circle, size: 19, color: AppTheme.green),
                SizedBox(width: 7),
                Text(
                  '交付包已生成',
                  style: TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w700,
                    color: AppTheme.green,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 9),
            Text(
              '${result.itemCount} 件货品 · ${result.photoCount} 张照片 · '
              '${mb.toStringAsFixed(1)} MB'
              '${result.isSplit ? ' · 分 ${result.volumes.length} 卷' : ''}',
              style: const TextStyle(
                fontSize: 12.5,
                color: AppTheme.green,
                height: 1.6,
              ),
            ),
            const SizedBox(height: 13),
            Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    onPressed: onShare,
                    style: FilledButton.styleFrom(
                      backgroundColor: AppTheme.green,
                      minimumSize: const Size(0, 46),
                    ),
                    icon: const Icon(Icons.ios_share, size: 18),
                    label: const Text('发送交付包'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 交付页的说明区（不含里程碑代号 —— 用户看到的必须是业务语言）。
class _DeliverTips extends StatelessWidget {
  const _DeliverTips();

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(13),
      decoration: BoxDecoration(
        color: AppTheme.amberBg,
        borderRadius: BorderRadius.circular(9),
        border: Border.all(color: AppTheme.amber.withValues(alpha: 0.28)),
      ),
      child: const Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.info_outline, size: 16, color: AppTheme.amber),
              SizedBox(width: 6),
              Text(
                '关于交付',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  color: AppTheme.amber,
                ),
              ),
            ],
          ),
          SizedBox(height: 7),
          Text(
            '· 拍的照片原件永远不会被改名或移动，包里的是副本。\n'
            '· 照片按「预检 / 监装」分开；预检按你指定的箱号分文件夹。\n'
            '· 对上编码的用「序号_编码_张序」命名，对不上的保留原始文件名。\n'
            '· 清单有缺口也能交付（缺口在 App 内查看，不写进包）。\n'
            '· 缺口原因不用在现场填 —— 报告员线下确认更准确。',
            style: TextStyle(
              fontSize: 11.5,
              color: AppTheme.navy,
              height: 1.75,
            ),
          ),
        ],
      ),
    );
  }
}

class _Line extends StatelessWidget {
  const _Line(this.label, this.value, {this.alert = false});

  final String label;
  final String value;
  final bool alert;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: [
          Expanded(
            child: Text(label, style: const TextStyle(fontSize: 13, color: AppTheme.textMuted)),
          ),
          Text(
            value,
            style: TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w700,
              color: alert ? AppTheme.amber : AppTheme.textMain,
            ),
          ),
        ],
      ),
    );
  }
}

/// 打包选项的一行开关。
///
/// 用 SwitchListTile 而不是 Checkbox：现场是戴手套操作，
/// 开关的触控面积更大、状态更显眼（§4.2 的触控纪律）。
class _OptionSwitch extends StatelessWidget {
  const _OptionSwitch({
    required this.title,
    required this.subtitle,
    required this.value,
    required this.enabled,
    required this.onChanged,
    this.indent = false,
  });

  final String title;
  final String subtitle;
  final bool value;
  final bool enabled;
  final ValueChanged<bool> onChanged;

  /// 子选项缩进（如「按箱号分文件夹」挂在「原始照片」下）。
  final bool indent;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(left: indent ? 14 : 0),
      child: SwitchListTile(
        dense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 8),
        value: value,
        onChanged: enabled ? onChanged : null,
        title: Text(
          title,
          style: TextStyle(
            fontSize: indent ? 13 : 13.5,
            fontWeight: indent ? FontWeight.w500 : FontWeight.w600,
            color: enabled ? AppTheme.textMain : AppTheme.textMuted,
          ),
        ),
        subtitle: Text(
          subtitle,
          style: const TextStyle(
            fontSize: 11.5,
            color: AppTheme.textMuted,
            height: 1.5,
          ),
        ),
      ),
    );
  }
}


// ═══════════════════════════════════════════════════════════════

/// 箱号小标签（P4 诉求 1）。
///
/// [multi] = 这件货分布在多个箱子里 → 用强调色，因为它是个**需要留意**的
/// 事实：报告员看到它会知道"这件货的照片可能得分开找"。
class _ContainerChip extends StatelessWidget {
  const _ContainerChip({required this.text, this.multi = false});

  final String text;
  final bool multi;

  @override
  Widget build(BuildContext context) {
    final c = multi ? AppTheme.amber : AppTheme.textMuted;
    return Container(
      constraints: const BoxConstraints(maxWidth: 120),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
      decoration: BoxDecoration(
        color: c.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 10.5, color: c, fontWeight: FontWeight.w600),
      ),
    );
  }
}

class _StatCard extends StatelessWidget {
  const _StatCard({
    required this.label,
    required this.value,
    this.hint,
    this.alert = false,
  });

  final String label;
  final String value;
  final String? hint;
  final bool alert;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 10, 10, 10),
      decoration: BoxDecoration(
        color: AppTheme.card,
        border: Border.all(color: alert ? AppTheme.amber.withValues(alpha: 0.5) : AppTheme.line),
        borderRadius: BorderRadius.circular(9),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: const TextStyle(fontSize: 11.5, color: AppTheme.textMuted)),
          const SizedBox(height: 2),
          Text(
            value,
            style: TextStyle(
              fontSize: 21,
              fontWeight: FontWeight.w800,
              color: alert ? AppTheme.amber : AppTheme.navy,
              height: 1.25,
            ),
          ),
          if (hint != null)
            Text(
              hint!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 10.5, color: AppTheme.textMuted),
            ),
        ],
      ),
    );
  }
}

class _GapPreview extends ConsumerWidget {
  const _GapPreview({required this.projectId});

  final String projectId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final async = ref.watch(gapItemsProvider(projectId));

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Text(
                  '清单缺口',
                  style: TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w700,
                    color: AppTheme.navy,
                  ),
                ),
                const SizedBox(width: 6),
                const Tooltip(
                  message: '清单里有、但还没有照片的货品。\n'
                      '这是唯一能可靠回答"漏拍了哪件"的地方 —— 不依赖 OCR 是否成功。',
                  child: Icon(Icons.info_outline, size: 15, color: AppTheme.textMuted),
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
            const SizedBox(height: 8),
            async.when(
              loading: () => const Padding(
                padding: EdgeInsets.symmetric(vertical: 12),
                child: LinearProgressIndicator(minHeight: 3),
              ),
              error: (e, st) => Text('$e', style: const TextStyle(fontSize: 12)),
              data: (list) {
                if (list.isEmpty) {
                  return const Padding(
                    padding: EdgeInsets.symmetric(vertical: 6),
                    child: Text(
                      '全部货品都已有照片 ✅',
                      style: TextStyle(fontSize: 12.5, color: AppTheme.green),
                    ),
                  );
                }
                final head = list.take(5).toList();
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    ...head.map(
                      (it) => Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2.5),
                        child: Row(
                          children: [
                            Text(
                              it.code,
                              style: const TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w700,
                                fontFamily: 'monospace',
                                color: AppTheme.textMain,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                it.name ?? '',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 12,
                                  color: AppTheme.textMuted,
                                ),
                              ),
                            ),
                            // P4 诉求 1：箱号只在清单提供时才出现 ——
                            // 多数清单没有这一列，界面必须能什么都不显示。
                            if (it.containerSummary != null) ...[
                              const SizedBox(width: 6),
                              _ContainerChip(
                                text: it.containerSummary!,
                                multi: it.spansMultipleContainers,
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                    if (list.length > head.length)
                      Padding(
                        padding: const EdgeInsets.only(top: 5),
                        child: Text(
                          '还有 ${list.length - head.length} 件…（到「整理」里逐件处理）',
                          style: const TextStyle(fontSize: 11.5, color: AppTheme.textMuted),
                        ),
                      ),
                  ],
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}

class _FlowRecap extends StatelessWidget {
  const _FlowRecap();
  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(13),
      decoration: BoxDecoration(
        color: AppTheme.blueBg,
        borderRadius: BorderRadius.circular(9),
        border: Border.all(color: AppTheme.blue.withValues(alpha: 0.25)),
      ),
      child: const Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.route_outlined, size: 16, color: AppTheme.blue),
              SizedBox(width: 6),
              Text(
                '作业流程',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  color: AppTheme.blue,
                ),
              ),
            ],
          ),
          SizedBox(height: 7),
          Text(
            '① 采集 —— 现场走一圈，把所有货拍完\n'
            '② 整理 —— 坐下来把照片一一对应到货品\n'
            '③ 交付 —— 打包发给报告员',
            style: TextStyle(fontSize: 12, color: AppTheme.navy, height: 1.7),
          ),
        ],
      ),
    );
  }
}

/// 「换一个项目」。
///
/// 与 AppBar 左上角是同一个出口，但作用不同：AppBar 那个是"随手退出"，
/// 这个是**明确告诉用户"项目可以换"** —— 之前用户进项目后就以为出不去了。
class _SwitchProjectTile extends StatelessWidget {
  const _SwitchProjectTile();

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppTheme.card,
      borderRadius: BorderRadius.circular(9),
      child: InkWell(
        borderRadius: BorderRadius.circular(9),
        onTap: () => context.go(AppRoutes.projects),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(9),
            border: Border.all(color: AppTheme.line),
          ),
          child: const Row(
            children: [
              Icon(Icons.folder_copy_outlined, size: 17, color: AppTheme.textMuted),
              SizedBox(width: 9),
              Expanded(
                child: Text(
                  '换一个项目',
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: AppTheme.textMain,
                  ),
                ),
              ),
              Text(
                '所有项目',
                style: TextStyle(fontSize: 12.5, color: AppTheme.textMuted),
              ),
              SizedBox(width: 3),
              Icon(Icons.chevron_right, size: 18, color: AppTheme.textMuted),
            ],
          ),
        ),
      ),
    );
  }
}

// ═══════════════════════════════════════════════════════════════
// 相册镜像卡（P4 · 老板 2026-09-24 诉求「拍照要进手机相册」）
// ═══════════════════════════════════════════════════════════════

/// 「拍照同时存入手机相册」的开关 + 把已有照片补存进去的入口。
///
/// 为什么放在概览页而不是采集页：采集页是**取景优先**的全屏相机，
/// 任何设置项放进去都会变成拍完还得找地方关的东西（§4.2 纪律）。
/// 概览页是"出门前检查"的落点 —— 开关在这里拨一次，采集期零打扰。
///
/// ⚠️ **只管 App 内拍的照片**（老板 2026-09-29 拍板）：
/// 相册 / 微信导入的照片本来就在手机里，再抄一份进
/// `相册/集刻-采集/<项目>` 就是相册里的重复件。所以这里的张数、
/// 补存范围、入口显隐全部以「相机来源的照片」为准。
class _GalleryCard extends ConsumerStatefulWidget {
  const _GalleryCard({required this.projectId});

  final String projectId;

  @override
  ConsumerState<_GalleryCard> createState() => _GalleryCardState();
}

class _GalleryCardState extends ConsumerState<_GalleryCard> {
  /// null = 还没读到偏好（读到的瞬间才渲染开关，避免闪一下）。
  bool? _enabled;

  /// 补存进行中。补存可能要几十秒（几百张 × 100ms），必须给进度。
  bool _running = false;
  var _done = 0;
  String? _error;

  String? _album;

  /// 本项目 **App 内拍的** 照片数（null = 还没读到）。
  /// 导入的照片不计入 —— 它们本来就在手机相册里，不该再存一份。
  int? _captured;

  @override
  void initState() {
    super.initState();
    Future.microtask(() async {
      final gallery = ref.read(galleryServiceProvider);
      final on = await gallery.isEnabled;
      final repo = ref.read(captureRepositoryProvider);
      final name = await repo.projectName(widget.projectId);
      final captured = await repo.capturedPhotoCount(widget.projectId);
      if (!mounted) return;
      setState(() {
        _enabled = on;
        _album = GalleryService.safeFolderName(name);
        _captured = captured;
      });
    });
  }

  Future<void> _toggle(bool v) async {
    setState(() => _enabled = v);
    await ref.read(galleryServiceProvider).setEnabled(v);
  }

  /// 把项目里**已有**的照片补存进相册。
  ///
  /// 逐张调 save（而不是 saveAll 一次打包）的唯一理由：几百张的补存
  /// 要几十秒，不给"存到第几张"的进度，现场会以为卡死了。
  /// 去重在原生写入点做：已存过的照片原生直接跳过（skipped），
  /// 反复点补存**不会**在相册里重复保存 —— 跳过不算失败。
  Future<void> _exportAll() async {
    if (_running) return;
    final messenger = ScaffoldMessenger.of(context);
    setState(() {
      _running = true;
      _done = 0;
      _error = null;
    });

    var saved = 0;
    var skipped = 0;
    var failed = 0;
    String? reason;
    try {
      final repo = ref.read(captureRepositoryProvider);
      final gallery = ref.read(galleryServiceProvider);
      final album =
          GalleryService.safeFolderName(await repo.projectName(widget.projectId));
      final photos = await repo.capturedPhotos(widget.projectId);

      for (final ph in photos) {
        final r = await gallery.save(
          srcPath: ph.srcPath,
          displayName: ph.displayName,
          album: album,
          takenAt: ph.takenAt,
        );
        if (r.saved == 1) {
          saved++;
        } else if (r.skipped == 1) {
          skipped++;
        } else {
          failed++;
          reason = gallery.lastError;
        }
        if (!mounted) return;
        setState(() => _done = saved + skipped + failed);
      }
    } catch (e) {
      failed++;
      reason = '$e';
    }

    if (!mounted) return;
    setState(() {
      _running = false;
      if (failed > 0) _error = reason;
    });

    messenger.showSnackBar(
      SnackBar(
        content: Text(
          failed > 0
              ? '新存入 $saved 张，跳过 $skipped 张，失败 $failed 张'
                  '${reason == null ? '' : ' —— $reason'}'
              : saved > 0 && skipped > 0
                  ? '新存入 $saved 张，$skipped 张已在相册里，自动跳过'
                  : saved > 0
                      ? '已把 $saved 张照片存入相册'
                      : skipped > 0
                          ? '$skipped 张都已在相册里，未重复保存'
                          : '没有需要存入的照片',
        ),
        duration: const Duration(seconds: 4),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final enabled = _enabled;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.photo_library_outlined,
                    size: 17, color: AppTheme.accent),
                const SizedBox(width: 9),
                const Expanded(
                  child: Text(
                    '手机相册',
                    style: TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w700,
                      color: AppTheme.navy,
                    ),
                  ),
                ),
                if (enabled != null)
                  Switch(value: enabled, onChanged: _toggle),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              _album == null
                  ? '拍照后自动在系统相册里留一份备份，微信里直接就能发。'
                      '从相册或微信导入的照片不再重复存入 —— 它们本来就在手机里。'
                  : '拍照后自动存一份到 ${GalleryService.displayPath(_album!)}，'
                      '微信里直接就能发。App 里的原件不受影响。'
                      '导入的照片不重复存（本来就在手机里）；已存过的补存时自动跳过。',
              style: const TextStyle(
                fontSize: 12,
                color: AppTheme.textMuted,
                height: 1.55,
              ),
            ),
            if (_running) ...[
              const SizedBox(height: 10),
              LinearProgressIndicator(
                value: (_captured ?? 0) > 0
                    ? (_done / (_captured ?? 1)).clamp(0.0, 1.0)
                    : null,
                minHeight: 3,
              ),
              const SizedBox(height: 6),
              Text(
                '存入中 $_done 张…',
                style: const TextStyle(
                    fontSize: 11.5, color: AppTheme.textMuted),
              ),
            ] else if (enabled == true && _captured != null) ...[
              if (_captured! > 0) ...[
                const SizedBox(height: 4),
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton(
                    onPressed: _exportAll,
                    child: Text('把 $_captured 张 App 内拍的照片补存到相册'),
                  ),
                ),
              ] else ...[
                const SizedBox(height: 4),
                const Text(
                  '还没有 App 内拍的照片 —— 导入的照片本来就在手机里，'
                  '不会重复存入相册。',
                  style: TextStyle(
                      fontSize: 11.5, color: AppTheme.textMuted, height: 1.5),
                ),
              ],
            ],
            if (_error != null) ...[
              const SizedBox(height: 4),
              Text(
                '上次有照片没存成功：$_error',
                style: const TextStyle(
                    fontSize: 11.5, color: AppTheme.amber, height: 1.5),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
