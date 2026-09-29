/// 导入入口的共用动作（M6.2 · 老板 2026-09-27 拍板）。
///
/// 采集的三个入口现在**并排在采集 Tab 上**（进入全屏相机 / 从相册导入 /
/// 微信聊天记录导入），全屏采集页只负责拍。所以导入逻辑从采集页里抽出来，
/// 成为任何页面都能调的一段动作 —— 采集 Tab 用它，将来别处也能用。
///
/// ⚠️ 这些函数**刻意留在 UI 层**，不放进 CaptureService：
/// 它们需要 BuildContext（拉系统选择器、弹提示），而服务层不持有 context
/// —— 「服务层禁弹窗」因此是结构保证，不是靠自觉（§5.2）。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../app/providers.dart';
import '../../domain/capture/wechat_import_service.dart';
import '../../domain/model/native_gallery_photo.dart';
import 'gallery_picker_page.dart';
import 'wechat_import_page.dart';

/// 相册权限。
///
/// Android 13+ 用 READ_MEDIA_IMAGES；8~12 用 READ_EXTERNAL_STORAGE。
/// permission_handler 会自动按版本挑对的权限名。
///
/// 最终以**原生状态**为准（2026-09-29 真机空态教训）：Android 14 的
/// 「仅允许选中的照片」部分授权下，permission_handler 可能报未授予，
/// 但原生按 VISUAL_USER_SELECTED 算已授权 —— MediaStore 实际执行的
/// 就是那个口径，让它说了算。
///
/// 按需申请：用户不点导入入口就永远不会触发（§8.3）。
Future<bool> requestGalleryPermission(WidgetRef ref) async {
  if (!Platform.isAndroid && !Platform.isIOS) return true;
  final photos = await Permission.photos.request();
  if (photos.isGranted) return true;
  // Android 12 及以下：Permission.photos 可能返回 restricted/denied 但
  // storage 是可授权的（因为 READ_MEDIA_IMAGES 在那个版本不存在）。
  if (Platform.isAndroid) {
    final s = await Permission.storage.request();
    if (s.isGranted) return true;
    // 部分授权（Android 14「选中的照片」）：原生口径兜底。
    final st = await ref.read(nativeGalleryServiceProvider).galleryStatus();
    if (st.granted) return true;
  }
  return false;
}

/// 执行一批导入（相册 / 微信共用的尾段）。
///
/// 走的是与相机拍照**完全不同**的入口：不碰相机、不碰预览，
/// 但落盘路径一致（EXIF 时间戳 / 连续 seq / 缩略图 / source=album 批次），
/// 所以导入的照片在整理页与拍出来的照片没有区别。
///
/// [takenAts] 与 [paths] 按下标对齐的拍摄时刻覆盖值（见
/// [CaptureService.importFromGallery]）—— 微信导入传 MediaStore 的
/// DATE_TAKEN，相册导入传按「文件名+大小」回查媒体库的时间（2026-09-29；
/// 不回查，没有 EXIF 的图落库全是导入时刻，时序分组永远「不可信」）。
///
/// 少于这个张数就不弹进度框（几张而已，弹框比等待更烦人）。
const int _progressDialogThreshold = 8;

/// 返回成功导入的张数。
Future<int> importPaths(
  BuildContext context,
  WidgetRef ref,
  String projectId,
  List<String> paths, {
  required String note,
  List<DateTime?>? takenAts,
}) async {
  final messenger = ScaffoldMessenger.of(context);
  final svc = ref.read(captureServiceProvider);

  // 进度框（2026-09-29 性能排查）：耗时不变，但"系统还在动"这件事必须
  // 看得见 —— 现场选上百张时那几十秒，没有进度就是"点了没反应"。
  final progress = ValueNotifier<int>(0);
  BuildContext? dialogCtx;
  final showDialog_ = paths.length >= _progressDialogThreshold;
  if (showDialog_) {
    unawaited(showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        dialogCtx = ctx;
        return _ImportProgressDialog(
          total: paths.length,
          progress: progress,
          title: '正在导入',
        );
      },
    ));
  }

  final n = await svc.importFromGallery(
    projectId,
    paths,
    note: note,
    takenAts: takenAts,
    onProgress: (done, _) => progress.value = done,
  );

  final dc = dialogCtx;
  if (dc != null && dc.mounted) Navigator.of(dc).pop();
  progress.dispose();

  // 计数与"最近拍摄"都是流，写库后本会自动推新值；
  // 但 invalidate 一次能确保"我点了导入"这个动作有确定的反馈，
  // 也覆盖「导入的图时间戳很旧、排不进最近 5 张」的情况。
  ref.invalidate(projectPhotoCountProvider(projectId));
  ref.invalidate(latestThumbsProvider(projectId));

  if (!context.mounted) return n;
  messenger.showSnackBar(
    SnackBar(
      content: Text(
        n > 0
            ? '已导入 $n 张，它们会在整理页出现。'
            : '没有导入成功 —— 可能这些图片已被删除或无法读取。',
      ),
      duration: const Duration(seconds: 3),
    ),
  );
  return n;
}

/// 「从相册导入」。
///
/// 权限 → 进自建选择器（连选 / 时间定位 / 记忆位置 / 大图预览）→ 原生把
/// 选中原图复制进临时目录 → 带真实拍摄时刻导入 → 提示。全程在 UI 层，
/// 服务层不参与决策（服务层禁弹窗禁 context，见文件头）。
///
/// ⚠️ 导入路径**不写系统相册**：相册 / 微信导入的照片本来就在手机里，
/// 再抄进「集刻-采集/<项目>」就是重复件（老板 09-29 拍板 + 09-29 去重）。
/// 这里传的是原生直读的 DATE_TAKEN，时序分组也能正确归组。
Future<void> runGalleryImport(
  BuildContext context,
  WidgetRef ref,
  String projectId,
) async {
  final ok = await requestGalleryPermission(ref);
  if (!ok) {
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('未授予相册访问权限，无法导入已有照片。'),
        duration: Duration(seconds: 3),
      ),
    );
    return;
  }

  if (!context.mounted) return;
  final picked = await Navigator.of(context).push<List<NativeGalleryReadResult>>(
    MaterialPageRoute(
      builder: (_) => GalleryPickerPage(projectId: projectId),
    ),
  );
  if (picked == null || picked.isEmpty) return;
  if (!context.mounted) return;

  await importPaths(
    context,
    ref,
    projectId,
    [for (final p in picked) p.tempPath],
    note: '相册导入 ${picked.length} 张',
    takenAts: [for (final p in picked) p.dateTaken],
  );

  // 导入完成即清临时副本（已复制进项目私有目录，缓存不再需要）
  await ref.read(nativeGalleryServiceProvider).cleanupTemp();
}

/// 导入进度框。
///
/// 刻意做成**不可取消**：中途取消会让项目里留下半批照片（一批一组的语义
/// 下那就是一个残缺的组），与其事后收拾，不如让它跑完。
/// 张数不多时压根不弹（见 [_progressDialogThreshold]）。
class _ImportProgressDialog extends StatelessWidget {
  const _ImportProgressDialog({
    required this.total,
    required this.progress,
    required this.title,
  });

  final int total;
  final ValueNotifier<int> progress;
  final String title;

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      child: AlertDialog(
        title: Text(title),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ValueListenableBuilder<int>(
              valueListenable: progress,
              builder: (_, done, __) {
                final pct = total == 0 ? 0.0 : done / total;
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    LinearProgressIndicator(value: pct),
                    const SizedBox(height: 10),
                    Text('$done / $total 张'),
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

/// 「从微信聊天记录导入」。
///
/// 选择器页自己处理权限与查询，这里只接收它带回的临时路径与
/// 真实拍摄时刻（DATE_TAKEN），走与相册导入相同的主路径 ——
/// 但时间戳必须覆盖：没有它，整批照片的落库时间全是导入时刻，
/// 整理页的时序分组永远判定"不可信"而不归组。
///
/// 诚实边界：安卓分区存储下，**只有**微信"保存"过、已进公共媒体库的图
/// 才读得到；聊天记录里的原图缓存系统层面不可见（本 App 不申请全盘权限）。
/// 选择器页的空态文案会如实说明这一点。
Future<void> runWechatImport(
  BuildContext context,
  WidgetRef ref,
  String projectId,
) async {
  final picks = await Navigator.of(context).push<List<WechatPickedImage>>(
    MaterialPageRoute(
      builder: (_) => WechatImportPage(projectId: projectId),
    ),
  );
  if (!context.mounted || picks == null || picks.isEmpty) return;

  await importPaths(
    context,
    ref,
    projectId,
    [for (final p in picks) p.tempPath],
    note: '微信导入 ${picks.length} 张',
    takenAts: [for (final p in picks) p.takenAt],
  );

  // 导入完成即清临时副本（已 copy 进项目私有目录，缓存不再需要）
  await ref.read(wechatImportServiceProvider).cleanupTemp();
}
