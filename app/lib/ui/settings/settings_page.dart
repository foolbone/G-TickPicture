/// 「设置」页（2026-10-26 老板：主页加设置入口，全局功能都收进来）。
///
/// 为什么要有这一页：存储空间、备份、关于这三样**都属于 App 级**，
/// 不属于任何一个项目。原先它们散在两个地方 —— 备份图标在主页顶栏，
/// 存储空间与「关于」藏在项目工作台的 ⋯ 菜单里。现场找入口全靠试，
/// 而且「关于」这种一年看一次的东西占着项目页的菜单位。
///
/// 现在统一：主页顶栏一个齿轮 → 设置 → 三个条目。
/// 「关于」直接内嵌在设置页底部（不再弹第二个抽屉）——
/// 抽屉套抽屉是纯粹的层级浪费。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/router.dart';
import '../../app/theme.dart';
import '../project/about_section.dart';

class SettingsPage extends ConsumerWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('设置'),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
        children: [
          _Entry(
            icon: Icons.sd_storage_outlined,
            title: '存储空间',
            subtitle: '看手机被这个 App 占了多少，清理旧交付包与临时文件',
            onTap: () => context.push(AppRoutes.storageOverview),
          ),
          _Entry(
            icon: Icons.backup_outlined,
            title: '备份与恢复',
            subtitle: '把数据备份到手机公共目录，卸载重装后还能找回来',
            onTap: () => context.push(AppRoutes.backup),
          ),
          const SizedBox(height: 18),
          const AboutSection(),
        ],
      ),
    );
  }
}

class _Entry extends StatelessWidget {
  const _Entry({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: ListTile(
        leading: Icon(icon, color: AppTheme.accent),
        title: Text(
          title,
          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
        ),
        subtitle: Text(
          subtitle,
          style: const TextStyle(fontSize: 12, color: AppTheme.textMuted),
        ),
        trailing: const Icon(Icons.chevron_right, color: AppTheme.textMuted),
        onTap: onTap,
      ),
    );
  }
}
