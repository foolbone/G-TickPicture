import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:share_plus/share_plus.dart';

import '../../app/providers.dart';
import '../../app/theme.dart';
import '../../core/logger.dart';
import '../../domain/collaboration/collab_models.dart';

class CollaborationExportPage extends ConsumerStatefulWidget {
  const CollaborationExportPage({super.key, required this.projectId});

  final String projectId;

  @override
  ConsumerState<CollaborationExportPage> createState() =>
      _CollaborationExportPageState();
}

class _CollaborationExportPageState
    extends ConsumerState<CollaborationExportPage> {
  final _operator = TextEditingController();
  var _busy = false;
  var _ratio = 0.0;
  String _stage = '';
  String? _error;
  CollabExportResult? _result;

  @override
  void dispose() {
    _operator.dispose();
    super.dispose();
  }

  Future<void> _build() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _ratio = 0;
      _stage = '准备中';
      _error = null;
      _result = null;
    });
    try {
      final result = await ref
          .read(collaborationServiceProvider)
          .exportProject(
            projectId: widget.projectId,
            operator: _operator.text,
            onProgress: (ratio, stage) {
              if (!mounted) return;
              setState(() {
                _ratio = ratio;
                _stage = stage;
              });
            },
          );
      if (!mounted) return;
      setState(() => _result = result);
    } catch (e, st) {
      Log.e('CollabExport', 'export failed', e, st);
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _shareVolume(int index) async {
    final result = _result;
    if (result == null || index >= result.volumes.length) return;
    try {
      await Share.shareXFiles(
        [XFile(result.volumes[index])],
        subject: '集刻协作照片',
        text: '集刻协作照片：${result.photoCount} 张 / '
            '${result.groupCount} 组，第 ${index + 1}/${result.volumes.length} 卷。'
            '请在本人的集刻-采集 APP 中导入。',
      );
    } catch (e) {
      if (mounted) setState(() => _error = '分享失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final result = _result;
    return Scaffold(
      appBar: AppBar(title: const Text('导出协作照片')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 28),
        children: [
          const _InfoCard(
            icon: Icons.groups_2_outlined,
            title: '多人协作包',
            body:
                '原图、拍摄时间、预检/监装部类、组关系和箱号会一起打包。'
                '生成后通过微信发送；照片原件不会被修改。',
          ),
          const SizedBox(height: 14),
          TextField(
            controller: _operator,
            enabled: !_busy,
            maxLength: 24,
            decoration: const InputDecoration(
              labelText: '成员标识（选填）',
              hintText: '例如：张三 / 现场 A 组',
              helperText: '仅写入协作包，用于接收方辨认来源',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 8),
          FilledButton.icon(
            onPressed: _busy ? null : _build,
            style: FilledButton.styleFrom(
              backgroundColor: AppTheme.accent,
              minimumSize: const Size(0, 50),
            ),
            icon: _busy
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white,
                    ),
                  )
                : const Icon(Icons.inventory_2_outlined),
            label: Text(_busy ? _stage : '生成协作包'),
          ),
          if (_busy) ...[
            const SizedBox(height: 14),
            LinearProgressIndicator(value: _ratio <= 0 ? null : _ratio),
            const SizedBox(height: 7),
            Text(
              _stage,
              style: const TextStyle(fontSize: 12, color: AppTheme.textMuted),
            ),
          ],
          if (_error != null) ...[
            const SizedBox(height: 14),
            _InfoCard(
              icon: Icons.error_outline,
              title: '生成失败',
              body: _error!,
              danger: true,
            ),
          ],
          if (result != null) ...[
            const SizedBox(height: 16),
            Card(
              color: AppTheme.greenBg,
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Row(
                      children: [
                        Icon(Icons.check_circle,
                            size: 20, color: AppTheme.green),
                        SizedBox(width: 7),
                        Text(
                          '协作包已生成',
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                            color: AppTheme.green,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '${result.photoCount} 张照片 · ${result.groupCount} 组 · '
                      '${(result.bytes / 1024 / 1024).toStringAsFixed(1)} MB · '
                      '${result.volumes.length} 卷',
                      style: const TextStyle(
                        fontSize: 12.5,
                        color: AppTheme.green,
                        height: 1.5,
                      ),
                    ),
                    const SizedBox(height: 10),
                    const Text(
                      '微信一次只接收一个文件，请逐卷发送。接收方先把 ZIP '
                      '保存到手机，再从项目菜单选择「导入协作照片」。',
                      style: TextStyle(
                        fontSize: 12,
                        color: AppTheme.textMain,
                        height: 1.55,
                      ),
                    ),
                    const SizedBox(height: 10),
                    for (var i = 0; i < result.volumes.length; i++)
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: OutlinedButton.icon(
                          onPressed: () => _shareVolume(i),
                          style: OutlinedButton.styleFrom(
                            minimumSize: const Size(double.infinity, 46),
                            alignment: Alignment.centerLeft,
                          ),
                          icon: const Icon(Icons.ios_share, size: 18),
                          label: Text(
                            '发送第 ${i + 1}/${result.volumes.length} 卷到微信',
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class CollaborationImportPage extends ConsumerStatefulWidget {
  const CollaborationImportPage({super.key, required this.projectId});

  final String projectId;

  @override
  ConsumerState<CollaborationImportPage> createState() =>
      _CollaborationImportPageState();
}

class _CollaborationImportPageState
    extends ConsumerState<CollaborationImportPage> {
  var _busy = false;
  var _pickerOpen = false;
  var _ratio = 0.0;
  String _stage = '';
  String? _error;
  List<CollabPackagePreview> _previews = const [];
  CollabImportResult? _result;

  Future<void> _pick() async {
    // pickFiles 返回前第二次点击必须也被挡住。否则 Android FilePicker
    // 会抛 already_active，界面显示失败，但第一个选择器稍后仍会返回文件。
    if (_busy || _pickerOpen) return;
    _pickerOpen = true;
    setState(() {
      _busy = true;
      _ratio = 0;
      _stage = '正在打开文件选择器…';
      _error = null;
    });
    try {
      // 先让这一帧画出来，再跨平台打开选择器。
      await WidgetsBinding.instance.endOfFrame;
      final picked = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: const ['zip'],
        allowMultiple: true,
        withData: false,
      );
      final paths = [
        for (final file in picked?.files ?? const <PlatformFile>[])
          if (file.path case final path?) path,
      ];
      if (paths.isEmpty) {
        if (mounted) setState(() => _stage = '');
        return;
      }
      setState(() {
        _previews = const [];
        _result = null;
        _stage = '已选择 ${paths.length} 卷，正在读取清单…';
      });
      final previews = await ref
          .read(collaborationServiceProvider)
          .previewPackages(
            zipPaths: paths,
            targetProjectId: widget.projectId,
            onProgress: (ratio, stage) {
              if (!mounted) return;
              setState(() {
                _ratio = ratio;
                _stage = stage;
              });
            },
          );
      if (!mounted) return;
      setState(() => _previews = previews);
    } catch (e, st) {
      if (e is PlatformException && e.code == 'already_active') {
        if (mounted) {
          setState(() => _stage = '文件选择器已打开，请完成选择');
        }
        return;
      }
      Log.e('CollabImport', 'preview failed', e, st);
      if (mounted) setState(() => _error = '交付包校验失败：$e');
    } finally {
      _pickerOpen = false;
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _import() async {
    if (_busy || _previews.isEmpty) return;
    setState(() {
      _busy = true;
      _ratio = 0;
      _stage = '正在导入';
      _error = null;
    });
    try {
      final result = await ref
          .read(collaborationServiceProvider)
          .importPackages(
            zipPaths: [for (final preview in _previews) preview.path],
            targetProjectId: widget.projectId,
            onProgress: (ratio, stage) {
              if (!mounted) return;
              setState(() {
                _ratio = ratio;
                _stage = stage;
              });
            },
          );
      if (!mounted) return;
      ref.invalidate(projectSummaryProvider(widget.projectId));
      ref.invalidate(projectPhotoCountProvider(widget.projectId));
      ref.invalidate(latestThumbsProvider(widget.projectId));
      ref.invalidate(openGroupsProvider(widget.projectId));
      ref.invalidate(ungroupedPhotosProvider(widget.projectId));
      ref.invalidate(supervisionPhotosProvider(widget.projectId));
      ref.invalidate(duplicateReportProvider(widget.projectId));
      setState(() => _result = result);
    } catch (e, st) {
      Log.e('CollabImport', 'import failed', e, st);
      if (mounted) setState(() => _error = '导入失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final result = _result;
    final newCount =
        _previews.fold<int>(0, (sum, p) => sum + p.newPhotoCount);
    final duplicateCount =
        _previews.fold<int>(0, (sum, p) => sum + p.duplicateCount);
    return Scaffold(
      appBar: AppBar(title: const Text('导入交付包')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 28),
        children: [
          const _InfoCard(
            icon: Icons.file_download_outlined,
            title: '导入其他成员发来的交付包',
            body:
                '交付包同时就是协作包。先把微信里的 .zip 保存到手机，'
                '再从这里选择；APP 会先显示新增和重复照片，确认后才写入项目。',
          ),
          const SizedBox(height: 14),
          OutlinedButton.icon(
            onPressed: _busy ? null : _pick,
            style: OutlinedButton.styleFrom(minimumSize: const Size(0, 50)),
            icon: const Icon(Icons.folder_zip_outlined),
            label: Text(_previews.isEmpty ? '选择交付包 ZIP' : '重新选择'),
          ),
          if (_busy) ...[
            const SizedBox(height: 14),
            LinearProgressIndicator(value: _ratio <= 0 ? null : _ratio),
            const SizedBox(height: 7),
            Text(
              _stage,
              style: const TextStyle(fontSize: 12, color: AppTheme.textMuted),
            ),
          ],
          if (_error != null) ...[
            const SizedBox(height: 14),
            _InfoCard(
              icon: Icons.error_outline,
              title: '无法导入',
              body: _error!,
              danger: true,
            ),
          ],
          if (_previews.isNotEmpty && result == null) ...[
            const SizedBox(height: 16),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '导入预检',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: AppTheme.navy,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        _Pill(text: '新增 $newCount 张', color: AppTheme.green),
                        _Pill(text: '重复 $duplicateCount 张', color: AppTheme.amber),
                        _Pill(
                          text: '${_previews.length} 卷',
                          color: AppTheme.blue,
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    for (final preview in _previews)
                      _PreviewRow(preview: preview),
                    for (final warning in _previewWarnings)
                      Padding(
                        padding: const EdgeInsets.only(top: 7),
                        child: Text(
                          warning,
                          style: const TextStyle(
                            fontSize: 11.5,
                            color: AppTheme.amber,
                            height: 1.5,
                          ),
                        ),
                      ),
                    if (_missingParts.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text(
                        '当前选择缺少：${_missingParts.join('、')}。'
                        '可以先导入已有分卷，稍后继续导入其余分卷。',
                        style: const TextStyle(
                          fontSize: 12,
                          color: AppTheme.amber,
                          height: 1.55,
                        ),
                      ),
                    ],
                    const SizedBox(height: 14),
                    FilledButton.icon(
                      onPressed:
                          _busy || newCount == 0 ? null : _import,
                      style: FilledButton.styleFrom(
                        backgroundColor: AppTheme.accent,
                        minimumSize: const Size(double.infinity, 50),
                      ),
                      icon: const Icon(Icons.merge_type),
                      label: Text('导入 $newCount 张到当前项目'),
                    ),
                    if (newCount == 0)
                      const Padding(
                        padding: EdgeInsets.only(top: 8),
                        child: Text(
                          '这些照片已在当前项目中或交付包已导入过，没有新增照片。',
                          style: TextStyle(
                            fontSize: 12,
                            color: AppTheme.textMuted,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ],
          if (result != null) ...[
            const SizedBox(height: 16),
            Card(
              color: AppTheme.greenBg,
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Row(
                      children: [
                        Icon(Icons.check_circle,
                            color: AppTheme.green, size: 20),
                        SizedBox(width: 7),
                        Text(
                          '协作照片已整合',
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                            color: AppTheme.green,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '新增 ${result.newPhotoCount} 张 · '
                      '跳过重复 ${result.duplicateCount} 张 · '
                      '新组 ${result.groupCount} 个',
                      style: const TextStyle(
                        fontSize: 12.5,
                        color: AppTheme.green,
                        height: 1.55,
                      ),
                    ),
                    if (result.alreadyImportedParts > 0)
                      Text(
                        '其中 ${result.alreadyImportedParts} 卷此前已导入。',
                        style: const TextStyle(
                          fontSize: 12,
                          color: AppTheme.textMuted,
                        ),
                      ),
                    for (final warning in result.warnings)
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Text(
                          warning,
                          style: const TextStyle(
                            fontSize: 11.5,
                            color: AppTheme.amber,
                            height: 1.5,
                          ),
                        ),
                      ),
                    const SizedBox(height: 12),
                    FilledButton(
                      onPressed: () => Navigator.of(context).pop(true),
                      style: FilledButton.styleFrom(
                        backgroundColor: AppTheme.green,
                        minimumSize: const Size(double.infinity, 46),
                      ),
                      child: const Text('返回照片页'),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  List<String> get _missingParts {
    if (_previews.isEmpty) return const [];
    final selected = <int>{};
    var total = 1;
    for (final preview in _previews) {
      selected.add(preview.manifest.partNumber);
      total = preview.manifest.partTotal;
    }
    return [
      for (var i = 1; i <= total; i++)
        if (!selected.contains(i)) '第 $i 卷',
    ];
  }

  List<String> get _previewWarnings => [
        for (final preview in _previews)
          for (final warning in preview.warnings) warning,
      ];
}

class _PreviewRow extends StatelessWidget {
  const _PreviewRow({required this.preview});

  final CollabPackagePreview preview;

  @override
  Widget build(BuildContext context) {
    final manifest = preview.manifest;
    return Container(
      margin: const EdgeInsets.only(top: 7),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: AppTheme.bg,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: AppTheme.line),
      ),
      child: Row(
        children: [
          const Icon(Icons.photo_library_outlined,
              size: 19, color: AppTheme.navy),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${manifest.sourceProjectName} · '
                  '${manifest.operator}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Text(
                  '第 ${manifest.partNumber}/${manifest.partTotal} 卷 · '
                  '${preview.totalPhotoCount} 张 · '
                  '${preview.groupCount} 组',
                  style: const TextStyle(
                    fontSize: 11.5,
                    color: AppTheme.textMuted,
                  ),
                ),
              ],
            ),
          ),
          Text(
            preview.partAlreadyImported
                ? '已导入'
                : '新增 ${preview.newPhotoCount}',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w700,
              color: preview.partAlreadyImported
                  ? AppTheme.textMuted
                  : AppTheme.green,
            ),
          ),
        ],
      ),
    );
  }
}

class _Pill extends StatelessWidget {
  const _Pill({required this.text, required this.color});

  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: color.withValues(alpha: 0.3)),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 11.5,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }
}

class _InfoCard extends StatelessWidget {
  const _InfoCard({
    required this.icon,
    required this.title,
    required this.body,
    this.danger = false,
  });

  final IconData icon;
  final String title;
  final String body;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final color = danger ? AppTheme.red : AppTheme.blue;
    final bg = danger ? AppTheme.redBg : AppTheme.blueBg;
    return Container(
      padding: const EdgeInsets.all(13),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color.withValues(alpha: 0.25)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, color: color, size: 20),
          const SizedBox(width: 9),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    color: color,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  body,
                  style: const TextStyle(
                    fontSize: 12,
                    color: AppTheme.textMain,
                    height: 1.55,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
