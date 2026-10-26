import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import '../domain/model/enums.dart';

import '../ui/capture/capture_page.dart';
import '../ui/checklist/checklist_import_page.dart';
import '../ui/project/collaboration_page.dart';
import '../ui/project/project_console_page.dart';
import '../ui/project/project_list_page.dart';
import '../ui/project/storage_page.dart';
import '../ui/search/photo_search_page.dart';
import '../ui/settings/backup_page.dart';
import '../ui/settings/settings_page.dart';
import '../ui/settings/storage_overview_page.dart';

/// 路由表。
///
/// 结构（§4.1，2026-10-01 改）：
///   /                     项目列表（App 首页）
///   /project/:id          项目工作台（两个 Tab：照片 / 交付）
///   /project/:id/import   清单导入向导
///   /project/:id/capture  全屏相机（**不在 Tab 内**）
///
/// 为什么相机是独立路由而不是工作台里的 Tab：
/// 它是**全屏相机**，必须能覆盖底部导航栏（沉浸式）。
/// 放在 Tab 里会被 NavigationBar 占掉一条，取景范围变小，
/// 而且底部手势区会和快门冲突。
///
/// 2026-10-01：工作台从「概览 / 采集 / 整理 / 交付」四个 Tab 收敛成
/// 「照片 / 交付」两个 —— 拍照入口并进了照片页（见 OrganizePage），
/// 但相机本身仍然是这条全屏路由。
class AppRoutes {
  const AppRoutes._();

  static const String projects = '/';
  static const String project = '/project';
  static const String import = 'import';
  static const String capture = 'capture';
  static const String collabImport = 'collab-import';
  static const String storage = 'storage';

  /// 按编码搜历史照片（2026-10-15 v0.24.0）。
  /// `?project=<id>` 可选 —— 有则只搜该项目，无则跨项目搜。
  static const String search = '/search';

  /// 备份与恢复（2026-10-25 v0.29.0）。
  /// 全局页面：App 私有目录卸载即删，备份必须落在用户自选的公共目录。
  static const String backup = '/backup';

  /// 设置（2026-10-26 老板：主页加设置入口，全局功能都收进来）。
  /// 存储空间 / 备份与恢复 / 关于集刻-采集 三样都属于 App 级，
  /// 不属于任何一个项目 —— 统一收在这里。
  static const String settings = '/settings';

  /// 全局存储空间（设置页里的第一个条目）。
  static const String storageOverview = '/settings/storage';
}

final GoRouter appRouter = GoRouter(
  initialLocation: AppRoutes.projects,
  routes: [
    GoRoute(
      path: AppRoutes.projects,
      name: 'projects',
      builder: (context, state) => const ProjectListPage(),
    ),
    // 字面量端点必须排在 `/project/:id` 之前（2026-10-14 纪律）：
    // 否则 `:id` 会把 `search` 当成项目 id 吃掉。
    GoRoute(
      path: AppRoutes.search,
      name: 'search',
      builder: (context, state) => PhotoSearchPage(
        projectId: state.uri.queryParameters['project'],
      ),
    ),
    // 备份与恢复：字面量端点，必须排在 `/project/:id` 之前。
    GoRoute(
      path: AppRoutes.backup,
      name: 'backup',
      builder: (context, state) => const BackupPage(),
    ),
    // 设置页与全局存储空间：同样必须排在 `/project/:id` 之前
    // （否则 `:id` 会把 settings 吃成项目 id）。
    GoRoute(
      path: AppRoutes.settings,
      name: 'settings',
      builder: (context, state) => const SettingsPage(),
    ),
    GoRoute(
      path: AppRoutes.storageOverview,
      name: 'storage-overview',
      builder: (context, state) => const StorageOverviewPage(),
    ),
    GoRoute(
      path: '${AppRoutes.project}/:id',
      name: 'project',
      builder: (context, state) => ProjectConsolePage(
        projectId: state.pathParameters['id']!,
        initialTab: int.tryParse(state.uri.queryParameters['tab'] ?? '') ?? 0,
      ),
      routes: [
        GoRoute(
          path: AppRoutes.import,
          name: 'import',
          builder: (context, state) => ChecklistImportPage(
            projectId: state.pathParameters['id']!,
          ),
        ),
        GoRoute(
          path: AppRoutes.capture,
          name: 'capture',
          builder: (context, state) => CapturePage(
            projectId: state.pathParameters['id']!,
            // 组内补拍（2026-09-30）：?group=<groupId>&gseq=<组序号>。
            // 两个都给才进补拍模式；退出时照片 id 随 pop 结果带回。
            intoGroupId: state.uri.queryParameters['group'],
            groupSeq: int.tryParse(state.uri.queryParameters['gseq'] ?? ''),
            category: state.uri.queryParameters['category'] == 'supervision'
                ? PhotoCategory.supervision
                : PhotoCategory.precheck,
          ),
        ),
        GoRoute(
          path: AppRoutes.collabImport,
          name: 'collab-import',
          builder: (context, state) => CollaborationImportPage(
            projectId: state.pathParameters['id']!,
          ),
        ),
        GoRoute(
          path: AppRoutes.storage,
          name: 'storage',
          builder: (context, state) => StoragePage(
            projectId: state.pathParameters['id']!,
          ),
        ),
      ],
    ),
  ],
  errorBuilder: (context, state) => Scaffold(
    appBar: AppBar(title: const Text('页面不存在')),
    body: Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Text(
          '找不到这个页面。\n${state.uri}',
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 14),
        ),
      ),
    ),
  ),
);
