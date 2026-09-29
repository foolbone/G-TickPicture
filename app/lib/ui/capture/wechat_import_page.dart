import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../app/providers.dart';
import '../../app/theme.dart';
import '../../domain/capture/wechat_import_service.dart';
import '../widgets/stage_progress.dart';

/// 「从微信导入」选择器（M5.1 · 老板 09-26 拍板：采集时可从微信聊天记录导入图片）。
///
/// ═══════════════════════════════════════════════════════════════
/// 能看到什么（诚实边界）：只列出**微信已写进公共媒体库**的图片
/// （微信里「保存」过的图 / 微信共享目录），聊天记录的原图缓存在
/// `Android/data/com.tencent.mm/` 私有区，系统层面谁都读不到 ——
/// 除非申请 MANAGE_EXTERNAL_STORAGE，本 App 明令禁止（原则 9）。
/// 页面文案按这个边界写，不把"聊天记录"四个字许诺过头。
///
/// 动线：微信长按图片 → 保存 → 回这里勾选 → 导入 → 走
/// [CaptureService.importFromGallery]（NewPhoto 无归属字段，架构规则不变）。
/// ═══════════════════════════════════════════════════════════════
class WechatImportPage extends ConsumerStatefulWidget {
  const WechatImportPage({super.key, required this.projectId});

  final String projectId;

  @override
  ConsumerState<WechatImportPage> createState() => _WechatImportPageState();
}

enum _Phase { checking, unsupported, denied, loading, ready, error }

class _WechatImportPageState extends ConsumerState<WechatImportPage> {
  var _phase = _Phase.checking;
  List<WechatImageItem> _items = const [];
  final Set<int> _selected = <int>{};
  String _error = '';
  var _importing = false;

  @override
  void initState() {
    super.initState();
    _boot();
  }

  Future<void> _boot() async {
    if (mounted) setState(() => _phase = _Phase.checking);
    final svc = ref.read(wechatImportServiceProvider);
    try {
      final st = await svc.status();
      if (!mounted) return;
      if (!st.supported) {
        setState(() => _phase = _Phase.unsupported);
        return;
      }
      if (!st.granted) {
        // 13+ 用细分媒体权限，12- 用传统存储权限 —— 原生侧告知 sdkInt，
        // 不在 Dart 端猜系统版本。
        final perm =
            st.sdkInt >= 33 ? Permission.photos : Permission.storage;
        final r = await perm.request();
        if (!mounted) return;
        if (!(r.isGranted || r.isLimited)) {
          setState(() => _phase = _Phase.denied);
          return;
        }
      }
      if (mounted) setState(() => _phase = _Phase.loading);
      final list = await svc.queryImages();
      if (!mounted) return;
      setState(() {
        _items = list;
        _selected.clear();
        _phase = _Phase.ready;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _phase = _Phase.error;
      });
    }
  }

  Future<void> _import() async {
    if (_selected.isEmpty || _importing) return;
    setState(() => _importing = true);
    final svc = ref.read(wechatImportServiceProvider);
    try {
      final results = await svc.readImages(_selected.toList());
      // dateMs 按 MediaStore id 建索引 —— 读出的每张临时副本都要找回
      // 它自己的 DATE_TAKEN（真实快门时刻）。这是「相隔 20 秒的照片
      // 不分组」BUG 的修复点：没有它，落库时间全是导入时刻，
      // 排序与交付命名失去真实先后（分组本身不受影响 —— 一批一组）。
      final dateMsById = {for (final it in _items) it.id: it.dateMs};
      final picks = <WechatPickedImage>[
        for (final r in results)
          if (r.tempPath != null)
            WechatPickedImage(
              tempPath: r.tempPath!,
              takenAt: (dateMsById[r.id] ?? 0) > 0
                  ? DateTime.fromMillisecondsSinceEpoch(dateMsById[r.id]!)
                  : null,
            ),
      ];
      if (!mounted) return;
      if (picks.isEmpty) {
        setState(() => _importing = false);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('没有能读取的微信图片（可能未授权或已被删除）'),
            duration: Duration(seconds: 3),
          ),
        );
        return;
      }
      // 把临时路径 + 真实拍摄时刻交回采集页，由它走 importFromGallery 主路径
      Navigator.of(context).pop(picks);
    } catch (e) {
      if (!mounted) return;
      setState(() => _importing = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('读取失败：$e'), duration: const Duration(seconds: 3)),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppTheme.bg,
      appBar: AppBar(
        title: const Text('从微信导入'),
        actions: [
          if (_phase == _Phase.ready)
            IconButton(
              icon: const Icon(Icons.refresh, size: 21),
              tooltip: '刚在微信里保存了图片？刷新一下',
              onPressed: _importing ? null : _boot,
            ),
        ],
      ),
      body: switch (_phase) {
        _Phase.checking || _Phase.loading =>
          const Center(child: CircularProgressIndicator()),
        _Phase.unsupported => const StageEmptyState(
            icon: Icons.phone_android,
            title: '这台手机读不到微信的图片',
            hint: '从微信导入需要 Android 10 及以上。\n'
                '可以改走「从相册导入」。',
          ),
        _Phase.denied => const StageEmptyState(
            icon: Icons.photo_library_outlined,
            title: '需要「照片和视频」权限',
            hint: '只有授权后才能列出微信保存过的图片。\n'
                '照片仍会复制进本 App 私有目录，随时可删。',
          ),
        _Phase.error => StageEmptyState(
            icon: Icons.error_outline,
            title: '读取失败',
            hint: _error,
          ),
        _Phase.ready => _items.isEmpty
            ? const StageEmptyState(
                icon: Icons.save_alt,
                title: '微信里还没有保存过的图片',
                hint: '在微信聊天里长按图片 → 「保存」，\n'
                    '然后点右上角刷新，这里就能看到它。',
              )
            : _buildGrid(),
      },
      bottomNavigationBar: _phase == _Phase.ready && _items.isNotEmpty
          ? _buildBottomBar()
          : null,
    );
  }

  Widget _buildGrid() {
    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(2, 2, 2, 12),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 3,
        crossAxisSpacing: 2,
        mainAxisSpacing: 2,
      ),
      itemCount: _items.length,
      itemBuilder: (_, i) {
        final item = _items[i];
        return _WechatTile(
          item: item,
          selected: _selected.contains(item.id),
          onToggle: _importing
              ? null
              : () => setState(() {
                    // 上限保护：一次导入过多会拖长复制时间（每张几百 ms）
                    if (_selected.contains(item.id)) {
                      _selected.remove(item.id);
                    } else if (_selected.length < 60) {
                      _selected.add(item.id);
                    }
                  }),
        );
      },
    );
  }

  Widget _buildBottomBar() {
    final n = _selected.length;
    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
        decoration: const BoxDecoration(color: AppTheme.bg, boxShadow: [
          BoxShadow(
            color: Color(0x14000000),
            blurRadius: 6,
            offset: Offset(0, -2),
          ),
        ]),
        child: Row(
          children: [
            Expanded(
              child: Text(
                n == 0 ? '点选要导入的图片（一次最多 60 张）' : '已选 $n 张',
                style: const TextStyle(
                  fontSize: 12.5,
                  color: AppTheme.textMuted,
                ),
              ),
            ),
            FilledButton.icon(
              onPressed: n == 0 || _importing ? null : _import,
              style: FilledButton.styleFrom(
                backgroundColor: AppTheme.accent,
                minimumSize: const Size(120, 46),
              ),
              icon: _importing
                  ? const SizedBox(
                      width: 15,
                      height: 15,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : const Icon(Icons.download, size: 18),
              label: Text(_importing ? '正在复制…' : '导入'),
            ),
          ],
        ),
      ),
    );
  }
}

/// 一格微信图片。缩略图按需加载（原生 loadThumbnail，256px），
/// 失败显示占位 —— 选择器里一张坏图不该变成一屏报错。
class _WechatTile extends StatefulWidget {
  const _WechatTile({
    required this.item,
    required this.selected,
    required this.onToggle,
  });

  final WechatImageItem item;
  final bool selected;
  final VoidCallback? onToggle;

  @override
  State<_WechatTile> createState() => _WechatTileState();
}

class _WechatTileState extends State<_WechatTile> {
  Uint8List? _bytes;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    const svc = WechatImportService();
    final b = await svc.thumbnail(widget.item.id);
    if (mounted && b != null) setState(() => _bytes = b);
  }

  @override
  Widget build(BuildContext context) {
    final selected = widget.selected;
    return InkWell(
      onTap: widget.onToggle,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (_bytes != null)
            Image.memory(_bytes!, fit: BoxFit.cover, gaplessPlayback: true)
          else
            const ColoredBox(
              color: Color(0x14236A57),
              child: Icon(Icons.image_outlined,
                  size: 26, color: AppTheme.textMuted),
            ),
          // 选中态：主色描边 + 右上角勾 —— 与整理页多选同一套视觉语言
          if (selected)
            DecoratedBox(
              decoration: BoxDecoration(
                border: Border.all(color: AppTheme.accent, width: 2.5),
              ),
              child: Align(
                alignment: Alignment.topRight,
                child: Padding(
                  padding: const EdgeInsets.all(4),
                  child: Container(
                    width: 20,
                    height: 20,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: AppTheme.accent,
                      border: Border.all(color: Colors.white, width: 1.2),
                    ),
                    child: const Icon(Icons.check,
                        size: 13, color: Colors.white),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
