import 'dart:io';

import 'package:flutter/services.dart';

import '../../data/fs/project_paths.dart';

/// 系统相机拍照的平台通道（2026-10-14 v0.22.0）。
///
/// 与 [NativeGalleryService] 同款定位：`domain/capture` 里的薄通道封装 ——
/// 不持 context、不做决策。决策（ingest、错误口径）都在
/// `ui/capture/system_camera_actions.dart`（UI 层，同 import_actions 分工）。
///
/// 采集期零智能不受影响：本类只搬字节路径，不碰识别/网络。
class SystemCameraService {
  const SystemCameraService();

  static const MethodChannel _channel = MethodChannel('gtick/system_camera');

  /// 生成一张系统相机照片的临时落点（外部私有 files 的 gt_temp 下）。
  ///
  /// 在服务层而不是 UI 层：临时目录必须与项目目录**同根**
  /// （都是 [ProjectPaths.filesRoot]，即 getExternalFilesDir），
  /// ingest 时 rename 才是同一卷原子移动；目录约定是 data 层的事
  /// （FileProvider 的 res/xml/file_paths.xml 与这里必须一致），
  /// UI 层不该知道（架构 R2：UI 不直连数据层）。
  Future<String> newTempShotPath() async {
    final root = await ProjectPaths.filesRoot();
    final dir = Directory('${root.path}/gt_temp');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return '${dir.path}/gt_shot_${DateTime.now().millisecondsSinceEpoch}.jpg';
  }

  /// 拉起系统相机，等用户拍完（或取消/返回）后返回。
  ///
  /// [tempPath] 临时文件**绝对路径**（App 外部私有目录 gt_temp 下）——
  /// 原生侧把它包成 FileProvider content URI 塞进
  /// `ACTION_IMAGE_CAPTURE` 的 EXTRA_OUTPUT。
  ///
  /// 返回 true = 用户拍了（RESULT_OK；**文件是否真落盘由调用方校验**——
  /// 个别 ROM 返回 OK 却不写 EXTRA_OUTPUT）；false = 取消/返回。
  ///
  /// 抛 [PlatformException]：
  /// `NO_CAMERA_APP`（没有能接相机 intent 的 App）/
  /// `BAD_PATH`（路径不在 provider 声明目录）/ `ALREADY_RUNNING`（重复启动）。
  Future<bool> launch(String tempPath) async {
    final res = await _channel.invokeMethod<Map<Object?, Object?>>(
      'launch',
      {'path': tempPath},
    );
    return res?['ok'] == true;
  }
}
