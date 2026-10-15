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

  /// 连拍会话（2026-10-15 v0.24.2，老板反馈"拍完一张就退出来系统相机"）。
  ///
  /// `ACTION_IMAGE_CAPTURE` 一次一张、拍完必回是 Android 的 intent 契约；
  /// 会话模式换 `INTENT_ACTION_STILL_IMAGE_CAMERA` —— 系统相机以普通
  /// 模式拉起，想拍多少拍多少，按返回键才回来。原生侧记媒体库 max(_id)
  /// 基线、回来查增量，这里只负责把增量搬回 Dart。
  ///
  /// 返回新图列表（**可能为空** = 用户一张没拍就返回了）；每项带
  /// MediaStore DATE_TAKEN（可能为 null，由 ingest 侧按 EXIF/修改时间兜底）。
  ///
  /// 抛 [PlatformException]：
  /// `NO_CAMERA_APP` / `ALREADY_RUNNING` / `MEDIA_QUERY_FAILED`
  /// （读不了媒体库 —— 调用方应退回单张 [launch] 模式）。
  Future<List<SystemSessionShot>> launchSession() async {
    final res = await _channel.invokeMethod<Map<Object?, Object?>>(
      'launchSession',
    );
    final raw = res?['shots'];
    if (raw is! List) return const [];
    return [
      for (final item in raw)
        if (SystemSessionShot.fromMap(item) case final s?) s,
    ];
  }
}

/// 连拍会话收回的一张新图（2026-10-15 v0.24.2）。
///
/// 纯数据载体：[path] 是媒体库里的**原图绝对路径**（DCIM 等，归相册管），
/// ingest 侧只复制、绝不移动/改名（「原始文件永不改名」的边界在
/// 项目目录内；会话原图的主人是系统相册，动它等于偷用户的底片）。
class SystemSessionShot {
  const SystemSessionShot({required this.path, this.takenAt});

  /// 媒体库 DATA 列给出的原图绝对路径。
  final String path;

  /// MediaStore DATE_TAKEN（快门时刻）。个别图没有 → null。
  final DateTime? takenAt;

  /// 原生回传项解析。path 缺失/为空的项静默丢弃（原生侧已过滤，
  /// 这里是第二道防：坏项扔掉，不能让一张脏数据炸掉整批收图）。
  static SystemSessionShot? fromMap(Object? raw) {
    if (raw is! Map) return null;
    final p = raw['path'];
    if (p is! String || p.isEmpty) return null;
    final ms = raw['dateTakenMs'];
    return SystemSessionShot(
      path: p,
      takenAt: ms is int && ms > 0
          ? DateTime.fromMillisecondsSinceEpoch(ms)
          : null,
    );
  }
}
