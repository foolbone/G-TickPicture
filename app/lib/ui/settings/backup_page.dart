import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../app/theme.dart';
import '../../domain/backup/backup_manifest.dart';
import '../../domain/backup/backup_service.dart';
import '../../domain/backup/backup_zip.dart' show BackupCancelled;
import '../capture/import_actions.dart' show requestGalleryPermission;

/// 自动备份开关的偏好键。
const _kAutoBackup = 'backup_auto_enabled';

/// 自动备份开关（默认开）。
///
/// 为什么默认开：这个功能的意义就是「卸载后数据还在」——
/// 要人记得手动点，等于没有。默认开 + 只在拍完照后跑增量，
/// 现场无感；不喜欢可以在本页关掉。
final autoBackupEnabledProvider =
    StateNotifierProvider<AutoBackupNotifier, bool>((ref) {
  return AutoBackupNotifier();
});

class AutoBackupNotifier extends StateNotifier<bool> {
  AutoBackupNotifier() : super(true) {
    _load();
  }

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    state = prefs.getBool(_kAutoBackup) ?? true;
  }

  Future<void> set(bool value) async {
    state = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kAutoBackup, value);
  }
}

String _fmtBytes(int bytes) {
  if (bytes >= 1024 * 1024 * 1024) {
    return '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(1)} GB';
  }
  if (bytes >= 1024 * 1024) return '${(bytes / 1024 / 1024).toStringAsFixed(0)} MB';
  return '${(bytes / 1024).toStringAsFixed(0)} KB';
}

/// 备份与恢复（2026-10-25「卸载后数据要还在」）。
///
/// App 私有目录（含 `/Android/data/<包名>/`）由系统托管，卸载即整树删除。
/// 本页把数据快照写进用户自己选定的公共目录 —— 卸载不删，重装后授权一次
/// 就能把项目、分组、照片、识别结果全部恢复回来。
class BackupPage extends ConsumerStatefulWidget {
  const BackupPage({super.key});

  @override
  ConsumerState<BackupPage> createState() => _BackupPageState();
}

class _BackupPageState extends ConsumerState<BackupPage> {
  bool _busy = false;
  double _ratio = 0;
  String _stage = '';
  bool _cancelled = false;
  String? _error;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final async = ref.watch(backupStatusProvider);

    return Scaffold(
      appBar: AppBar(
        title: const Text('备份与恢复'),
        actions: [
          IconButton(
            tooltip: '刷新',
            onPressed: _busy ? null : () => ref.invalidate(backupStatusProvider),
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: _busy
          ? _buildRunning(theme)
          : async.when(
              loading: () => const Center(child: CircularProgressIndicator()),
              error: (e, _) => _buildError(theme, '$e'),
              data: (status) => _buildBody(theme, status),
            ),
    );
  }

  // ── 运行中 ────────────────────────────────────────────

  Widget _buildRunning(ThemeData theme) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(_stage.isEmpty ? '正在处理…' : _stage,
                style: theme.textTheme.titleMedium),
            const SizedBox(height: 16),
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: LinearProgressIndicator(
                value: _ratio <= 0 || _ratio >= 1 ? null : _ratio,
                minHeight: 8,
              ),
            ),
            const SizedBox(height: 18),
            TextButton.icon(
              onPressed: () => _cancelled = true,
              icon: const Icon(Icons.close),
              label: const Text('取消'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildError(ThemeData theme, String message) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.error_outline, color: AppTheme.red, size: 34),
            const SizedBox(height: 10),
            Text('出错了', style: theme.textTheme.titleMedium),
            const SizedBox(height: 6),
            Text(message,
                textAlign: TextAlign.center,
                style: const TextStyle(color: AppTheme.textMuted)),
            const SizedBox(height: 14),
            OutlinedButton(
              onPressed: () {
                setState(() => _error = null);
                ref.invalidate(backupStatusProvider);
              },
              child: const Text('重试'),
            ),
          ],
        ),
      ),
    );
  }

  // ── 主体 ──────────────────────────────────────────────

  Widget _buildBody(ThemeData theme, BackupStatus status) {
    if (!status.supported) {
      return _buildNotice(
        theme,
        icon: Icons.phone_android,
        title: '仅支持 Android',
        text: '备份目录功能依赖 Android 的目录授权机制，'
            '当前平台无法使用。桌面端可直接拷贝项目目录做备份。',
      );
    }
    if (status.dir == null) {
      return _buildPickDir(theme);
    }
    return _buildBackupView(theme, status);
  }

  Widget _buildNotice(
    ThemeData theme, {
    required IconData icon,
    required String title,
    required String text,
  }) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 40, color: AppTheme.textMuted),
            const SizedBox(height: 12),
            Text(title, style: theme.textTheme.titleMedium),
            const SizedBox(height: 8),
            Text(text,
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: AppTheme.textMuted, height: 1.6)),
          ],
        ),
      ),
    );
  }

  Widget _buildPickDir(ThemeData theme) {
    return ListView(
      padding: const EdgeInsets.all(20),
      children: [
        const SizedBox(height: 8),
        const Icon(Icons.folder_open_outlined, size: 44, color: AppTheme.accent),
        const SizedBox(height: 14),
        Text('先选一个备份目录',
            textAlign: TextAlign.center, style: theme.textTheme.titleMedium),
        const SizedBox(height: 10),
        const Text(
          'App 的数据存在自己的私有目录里，卸载 App 时系统会把它一起删掉。'
          '选一个你自己能找到的目录（建议在「下载」或「文档」里新建'
          '「集刻备份」），备份就写在那里 —— 卸载不删、重装可恢复。',
          textAlign: TextAlign.center,
          style: TextStyle(color: AppTheme.textMuted, height: 1.7),
        ),
        const SizedBox(height: 20),
        FilledButton.icon(
          onPressed: _pickDir,
          icon: const Icon(Icons.create_new_folder_outlined),
          label: const Text('选择备份目录'),
        ),
      ],
    );
  }

  Widget _buildBackupView(ThemeData theme, BackupStatus status) {
    final dir = status.dir!;
    final manifest = status.manifest;
    final auto = ref.watch(autoBackupEnabledProvider);

    return RefreshIndicator(
      onRefresh: () async => ref.invalidate(backupStatusProvider),
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
        children: [
          // ── 目录卡片 ──
          Card(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(Icons.folder_outlined, color: AppTheme.accent),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '备份目录：${dir.displayPath}',
                          style: theme.textTheme.titleSmall,
                        ),
                      ),
                      TextButton(onPressed: _pickDir, child: const Text('更换')),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '本机数据 ${_fmtBytes(status.dbBytes)}'
                    '（${status.projectCount} 个项目 / '
                    '${status.photoCount} 张照片记录）'
                    ' · 已备份 ${_fmtBytes(status.backupBytes)}'
                    '（${manifest.backups.length} 份）',
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: AppTheme.textMuted),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '备份只存数据（项目、清单、分组、归属、备注、识别结果），'
                    '照片不打进备份包 —— 恢复时从手机相册自动找回。',
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: AppTheme.textMuted, height: 1.5),
                  ),
                  if (dir.freeBytes > 0) ...[
                    const SizedBox(height: 4),
                    Text(
                      '目录所在盘剩余 ${_fmtBytes(dir.freeBytes)}',
                      style: theme.textTheme.bodySmall
                          ?.copyWith(color: AppTheme.textMuted),
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),

          // ── 动作 ──
          FilledButton.icon(
            onPressed: () => _runBackup(),
            icon: const Icon(Icons.backup_outlined),
            label: Text(manifest.backups.isEmpty ? '立即备份数据' : '重新备份数据'),
          ),
          const SizedBox(height: 8),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('拍完照自动备份'),
            subtitle: const Text('每次拍完照或导完照片后，自动把最新数据存进备份目录'),
            value: auto,
            onChanged: (v) =>
                ref.read(autoBackupEnabledProvider.notifier).set(v),
          ),

          const Divider(height: 28),
          Text('备份记录', style: theme.textTheme.titleSmall),
          const SizedBox(height: 6),

          if (manifest.backups.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 18),
              child: Text('还没有备份。点上面的「立即备份」开始。',
                  style: TextStyle(color: AppTheme.textMuted)),
            )
          else
            for (final b in manifest.restoreOrder.reversed)
              _BackupRow(
                entry: b,
                onDelete: () => _deleteBackup(b),
              ),

          const Divider(height: 28),
          OutlinedButton.icon(
            style: OutlinedButton.styleFrom(foregroundColor: AppTheme.red),
            onPressed: manifest.backups.isEmpty ? null : _confirmRestore,
            icon: const Icon(Icons.restore_page_outlined),
            label: const Text('从备份恢复…'),
          ),
          const SizedBox(height: 6),
          Text(
            '恢复会用备份里的数据覆盖本机当前数据，并从手机相册把照片认回来'
            '（相册里已经删掉的照片会显示为缺失），恢复完成后需要重启 App。',
            style: theme.textTheme.bodySmall
                ?.copyWith(color: AppTheme.textMuted, height: 1.6),
          ),
          const SizedBox(height: 12),
          TextButton(
            onPressed: _forgetDir,
            child: const Text('取消此目录的备份授权'),
          ),
        ],
      ),
    );
  }

  // ── 动作 ──────────────────────────────────────────────

  Future<void> _pickDir() async {
    final service = ref.read(backupServiceProvider);
    try {
      await service.pickDir();
      ref.invalidate(backupStatusProvider);
    } catch (e) {
      _showError('选择目录失败：$e');
    }
  }

  Future<void> _forgetDir() async {
    final ok = await _confirm(
      title: '取消备份授权',
      message: '取消后 App 不再往这个目录写备份，已存在的备份文件不会被删除。'
          '卸载 App 前若没有别的备份，数据将无法恢复。',
      confirmLabel: '取消授权',
      danger: true,
    );
    if (!ok) return;
    final service = ref.read(backupServiceProvider);
    await service.forgetDir();
    ref.invalidate(backupStatusProvider);
  }

  Future<void> _runBackup() async {
    final service = ref.read(backupServiceProvider);
    setState(() {
      _busy = true;
      _cancelled = false;
      _ratio = 0;
      _stage = '正在准备';
      _error = null;
    });
    try {
      final result = await service.createBackup(
        onProgress: (ratio, stage) {
          if (!mounted) return;
          setState(() {
            _ratio = ratio;
            _stage = stage;
          });
        },
        isCancelled: () => _cancelled,
      );
      if (!mounted) return;
      ref.invalidate(backupStatusProvider);
      _showToast('备份完成：第 ${result.entry.seq} 份，'
          '${_fmtBytes(result.entry.bytes)}，'
          '${result.entry.projectCount} 个项目 / ${result.entry.photoCount} 张照片记录');
    } catch (e) {
      if (mounted) _showError(_friendlyError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _confirmRestore() async {
    final status = ref.read(backupStatusProvider).valueOrNull;
    final latest = status?.manifest.latest;
    if (latest == null) return;
    final ok = await _confirm(
      title: '恢复备份',
      message: '将用备份目录里的数据（最新一份：第 ${latest.seq} 份，'
          '${latest.projectCount} 个项目 / ${latest.photoCount} 张照片记录）'
          '覆盖本机当前数据。\n\n'
          '备份不含照片。恢复时会从手机相册里把照片认回来，'
          '所以需要相册读取权限 —— 相册里已经删掉的照片找不回来。\n\n'
          '本机现有的项目和照片记录会被替换，恢复完成后 App 会退出，请重新打开。',
      confirmLabel: '开始恢复',
      danger: true,
    );
    if (!ok) return;

    // 先要相册读权限：没有它就只能恢复数据、照片全部报缺失。
    // 拒绝也继续 —— 数据比照片重要，用户可以先恢复数据再重新授权。
    await requestGalleryPermission(ref);

    final service = ref.read(backupServiceProvider);
    setState(() {
      _busy = true;
      _cancelled = false;
      _ratio = 0;
      _stage = '正在准备';
      _error = null;
    });
    try {
      final result = await service.restore(
        onProgress: (ratio, stage) {
          if (!mounted) return;
          setState(() {
            _ratio = ratio;
            _stage = stage;
          });
        },
        isCancelled: () => _cancelled,
      );
      if (!mounted) return;
      _showRestartDialog(result);
    } catch (e) {
      if (mounted) _showError(_friendlyError(e));
    } finally {
      if (mounted && !(_busy && _error != null)) setState(() => _busy = false);
    }
  }

  Future<void> _showRestartDialog(RestoreResult result) async {
    final photos = result.photosTotal == 0
        ? ''
        : '\n\n照片：共 ${result.photosTotal} 张，'
            '从相册找回 ${result.photosRestored} 张'
            '${result.photosMissing > 0 ? '，${result.photosMissing} 张在相册里没找到' : ''}。'
            '${result.photosMissing > 0 ? '\n（没找到的照片在项目里会显示为缺失，'
                '不影响清单与归属数据）' : ''}';
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('恢复完成'),
        content: Text(
          '已套用 ${result.appliedBackups} 份备份'
          '${result.dbRestored ? '，数据库已替换' : ''}。$photos\n\n'
          'App 现在会退出，重新打开即可看到恢复后的数据。',
        ),
        actions: [
          FilledButton(
            onPressed: () {
              Navigator.of(ctx).pop();
              // 数据库文件已被替换，当前进程里的连接已失效 —— 必须重启。
              exit(0);
            },
            child: const Text('退出并重新打开'),
          ),
        ],
      ),
    );
  }

  Future<void> _deleteBackup(BackupEntry entry) async {
    final ok = await _confirm(
      title: '删除第 ${entry.seq} 份备份？',
      message: '删除后无法恢复这份备份里的数据。'
          '如果它是某次增量备份的基准，后续增量也会一并失效。',
      confirmLabel: '删除',
      danger: true,
    );
    if (!ok) return;
    final service = ref.read(backupServiceProvider);
    await service.deleteBackup(entry.seq);
    ref.invalidate(backupStatusProvider);
  }

  // ── 小工具 ────────────────────────────────────────────

  String _friendlyError(Object e) {
    if (e is BackupCancelled) return '已取消';
    return '$e';
  }

  Future<bool> _confirm({
    required String title,
    required String message,
    required String confirmLabel,
    bool danger = false,
  }) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            style: danger
                ? TextButton.styleFrom(foregroundColor: AppTheme.red)
                : null,
            child: Text(confirmLabel),
          ),
        ],
      ),
    );
    return ok ?? false;
  }

  void _showError(String message) {
    setState(() => _error = message);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), backgroundColor: AppTheme.red),
    );
  }

  void _showToast(String message) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }
}

class _BackupRow extends StatelessWidget {
  const _BackupRow({required this.entry, required this.onDelete});

  final BackupEntry entry;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final when = DateTime.fromMillisecondsSinceEpoch(entry.createdAtMs);
    final time = DateFormat('yyyy-MM-dd HH:mm').format(when);

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
            decoration: BoxDecoration(
              color: AppTheme.accent.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(5),
            ),
            child: Text(
              '数据',
              style: theme.textTheme.labelSmall?.copyWith(
                color: AppTheme.accent,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('第 ${entry.seq} 份 · $time',
                    style: theme.textTheme.bodyMedium),
                Text(
                  '${_fmtBytes(entry.bytes)} · '
                  '${entry.projectCount} 个项目 · '
                  '${entry.photoCount} 张照片记录',
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: AppTheme.textMuted),
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: '删除这份备份',
            onPressed: onDelete,
            icon: const Icon(Icons.delete_outline, size: 20),
            color: AppTheme.textMuted,
          ),
        ],
      ),
    );
  }
}

/// 备份页状态 provider（页面 watch 它）。
final backupStatusProvider = FutureProvider<BackupStatus>((ref) async {
  return ref.watch(backupServiceProvider).status();
});
