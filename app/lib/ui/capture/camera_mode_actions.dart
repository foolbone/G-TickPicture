import 'package:flutter/material.dart';

import '../../app/theme.dart';
import '../../domain/capture/camera_preferences.dart';

/// 从任意工作台入口选择拍照方式。
///
/// 这个选择以前只藏在 CapturePage 的设置面板里；默认走系统相机时，
/// CapturePage 又会被系统相机入口绕过，形成用户永远找不到内置相机的
/// 入口死锁。把面板提到工作台层，入口和当前模式必须同时可见。
Future<CameraCaptureMode?> showCameraModePicker(
  BuildContext context, {
  CameraCaptureMode? selected,
}) {
  return showModalBottomSheet<CameraCaptureMode>(
    context: context,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 18),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '选择拍照方式',
              style: TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w700,
                color: AppTheme.navy,
              ),
            ),
            const SizedBox(height: 5),
            const Text(
              '系统相机使用手机原生的取景、夜景、对焦与变焦；'
              '内置相机适合系统相机不可用或需要 App 内连拍的机型。',
              style: TextStyle(
                fontSize: 12.5,
                color: AppTheme.textMuted,
                height: 1.55,
              ),
            ),
            const SizedBox(height: 12),
            ListTile(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
                side: const BorderSide(color: AppTheme.line),
              ),
              leading: const Icon(
                Icons.photo_camera_outlined,
                color: AppTheme.blue,
              ),
              title: const Text('系统相机'),
              subtitle: const Text('推荐：取景、夜景和变焦由系统相机接管'),
              trailing: selected == CameraCaptureMode.system
                  ? const Icon(Icons.check_circle, color: AppTheme.green)
                  : const Icon(Icons.chevron_right),
              onTap: () => Navigator.of(ctx).pop(CameraCaptureMode.system),
            ),
            const SizedBox(height: 8),
            ListTile(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
                side: const BorderSide(color: AppTheme.line),
              ),
              leading: const Icon(
                Icons.camera_alt_outlined,
                color: AppTheme.green,
              ),
              title: const Text('内置相机'),
              subtitle: const Text('App 内直接取景，支持按住连拍'),
              trailing: selected == CameraCaptureMode.builtin
                  ? const Icon(Icons.check_circle, color: AppTheme.green)
                  : const Icon(Icons.chevron_right),
              onTap: () => Navigator.of(ctx).pop(CameraCaptureMode.builtin),
            ),
          ],
        ),
      ),
    ),
  );
}
