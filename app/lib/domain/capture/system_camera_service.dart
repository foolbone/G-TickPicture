import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';

import '../../data/fs/project_paths.dart';

/// 系统相机拍照的平台通道（2026-10-14 v0.22.0）。
///
/// 与 [NativeGalleryService] 同款定位：`domain/capture` 里的薄通道封装 ——
/// 不持 context、不做决策。决策（ingest、错误口径）都在
/// `ui/capture/system_camera_actions.dart`（UI 层，同 import_actions 分工）。
///
/// 采集期零智能不受影响：本类只搬字节路径，不碰识别/网络。
///
/// ── v0.24.11 渐进式收图 ─────────────────────────────────────
/// 原生侧（SystemCameraBridge）把收图拆成「首批 + 后台 sweep」：首批
/// （文件稳定 800ms）由 [launchSession] 返回，晚到/写了一半的照片经
/// 同一条通道反向推送（native→Dart 的 `sessionLateShots` 调用）。
/// 本类构造时注册 handler，把推送转成进程级广播流 [lateShots] ——
/// ingest 与 UI 提示都挂在这条流上（app.dart 常驻订阅兜底 ingest，
/// 采集页/照片页订阅做进度提示）。
class SystemCameraService {
  SystemCameraService() {
    // native→Dart 反向调用（晚到照片推送）。注册一次：
    // 通道是进程级的，handler 后注册者覆盖先注册者 —— 生产里本类经
    // provider 单例化，只注册一次；测试里的 fake 子类同理。
    _channel.setMethodCallHandler(_onNativeCall);
  }

  static const MethodChannel _channel = MethodChannel('gtick/system_camera');

  /// 晚到照片的进程级广播（v0.24.11）。原生 sweep 每推一批（含收尾的
  /// 空批 `isFinal=true`）都广播一次；订阅方：app.dart（兜底 ingest）、
  /// 采集页 / 照片页（进度提示）。
  static final StreamController<SystemLateShots> _lateCtrl =
      StreamController<SystemLateShots>.broadcast();

  static Stream<SystemLateShots> get lateShots => _lateCtrl.stream;

  /// 入库实测进度（v0.24.15）。
  ///
  /// 与 [lateShots] 的区别：lateShots 是原生「**推**了几张」，这条是
  /// Dart「**真正入库**了几张」（账本口径去重、失败单独计数）。用户看到
  /// 的张数与少片对账必须用这一条 —— 复制失败 / 磁盘满时，推送数会把
  /// 失败算成已收下，让「相机 N 张 · 只存下 M 张」永远不触发。
  ///
  /// 由 `handleLateShots`（唯一知道会话归属的地方）在每批 ingest 后与
  /// 收尾时广播；UI 按 sessionId 过滤，只处理自己那一场。
  static final StreamController<SystemSessionProgress> _progCtrl =
      StreamController<SystemSessionProgress>.broadcast();

  static Stream<SystemSessionProgress> get sessionProgress => _progCtrl.stream;

  /// native→Dart 推送的入口（内部 + 测试桩共用）。
  static void emitSessionProgress(SystemSessionProgress progress) =>
      _progCtrl.add(progress);

  @visibleForTesting
  static void debugEmitSessionProgress(SystemSessionProgress progress) =>
      _progCtrl.add(progress);

  /// 测试入口：模拟原生推送（native→Dart 调用在单测里无法真的发生，
  /// 没有原生引擎；fake 子类与协调器测试都走这里）。
  @visibleForTesting
  static void debugPushLateShots(SystemLateShots late) => _lateCtrl.add(late);

  Future<dynamic> _onNativeCall(MethodCall call) async {
    if (call.method != 'sessionLateShots') return null;
    final args = call.arguments;
    final raw = args is Map ? args['shots'] : null;
    final shots = <SystemSessionShot>[];
    if (raw is List) {
      for (final item in raw) {
        final s = SystemSessionShot.fromMap(item);
        if (s != null) shots.add(s);
      }
    }
    _lateCtrl.add(SystemLateShots(
      shots: shots,
      isFinal: args is Map && args['final'] == true,
      sessionId: args is Map && args['sessionId'] is String
          ? args['sessionId'] as String
          : '',
      totalSeen: args is Map && args['totalSeen'] is int
          ? args['totalSeen'] as int
          : null,
      // v0.24.16：收尾批的「大概率拍了」（停留 ≥2.5s / 媒体库有新图）。
      // totalSeen=0 且 stored=0 且 likely=true 时，UI 必须明说「没收到
      // 照片」—— 10-22 真机反馈「照片没进 App 且无任何提示」正是这个
      // 静默零分支。
      likelyShot: args is Map && args['likely'] == true,
      // v0.24.16：收尾批带收图诊断（媒体库几张/文件系统几张/等了多久）。
      // 原来正常路径 diag 恒空，「关于」面板只剩恢复路径的旧值，现场
      // 排障只能抓 logcat。
      diag: args is Map && args['diag'] is String ? args['diag'] as String : '',
    ));
    return null;
  }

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

  /// 扫临时目录里 [since] 前后落盘的图片（v0.24.9 单张降级路径的补救）。
  ///
  /// 场景：单张往返（无读权限时的降级）期间进程被杀 —— EXTRA_OUTPUT
  /// 的文件留在 gt_temp/ 没人收。正常往返会把它 ingest 并移走，所以
  /// 这里能扫到的都是「拍了没入库」的。mtime 给 1 分钟容差（写入时间
  /// 与挂起时刻的钟差/顺序抖动）。
  Future<List<SystemSessionShot>> recentTempShots(DateTime since) async {
    final root = await ProjectPaths.filesRoot();
    final dir = Directory('${root.path}/gt_temp');
    if (!dir.existsSync()) return const [];
    final out = <SystemSessionShot>[];
    for (final e in dir.listSync()) {
      if (e is! File) continue;
      if (!e.path.toLowerCase().endsWith('.jpg')) continue;
      try {
        if (e.lengthSync() <= 0) continue;
        final mtime = e.lastModifiedSync();
        if (mtime.isBefore(since.subtract(const Duration(minutes: 1)))) {
          continue;
        }
        out.add(SystemSessionShot(path: e.path, takenAt: mtime));
      } catch (_) {}
    }
    out.sort((a, b) => (a.takenAt ?? DateTime.fromMillisecondsSinceEpoch(0))
        .compareTo(b.takenAt ?? DateTime.fromMillisecondsSinceEpoch(0)));
    return out;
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
  /// 基线、回来查增量；**再叠加一次文件系统扫描兜底**（v0.24.6：媒体的
  /// 可见性由相机 App 通知，几秒内不一定通知齐，真机出现过「拍 3 张只
  /// 收到 1 张」）。
  ///
  /// 返回 `(新图列表, 诊断摘要, 是否已启动后台 sweep, 会话 id)`：
  ///  · 新图列表**可能为空** = 首批里没有可交回的照片（用户没拍，或
  ///    相机还在写盘、首批文件尚未完整）；
  ///  · 第三项 `sweeping=true` 表示原生已在后台继续扫（2026-10-21）——
  ///    此时**空首批不等于没拍**，Dart 侧必须保留会话归属等晚到推送，
  ///    不能按 cancelled 收场。恢复路径（progressive=false）恒为 false。
  ///  · 第四项是本次会话的稳定身份（2026-10-21）：晚到推送/收尾都带它，
  ///    Dart 才能把两场重叠会话的照片分开归属。旧原生/测试桩没有时为空串。
  ///
  /// 每项带拍摄时刻（MediaStore DATE_TAKEN，文件系统兜底项用文件 mtime
  /// 近似）。诊断摘要是「收了几张 / 轮询快照 / 等待多久」，现场出问题时
  /// 在「关于」面板直接看，不用抓 logcat。
  ///
  /// 抛 [PlatformException]：
  /// `NO_CAMERA_APP` / `ALREADY_RUNNING` / `MEDIA_QUERY_FAILED`
  /// （读不了媒体库 —— 调用方应退回单张 [launch] 模式）。
  Future<(List<SystemSessionShot>, String, bool, String)> launchSession() async {
    final res = await _channel.invokeMethod<Map<Object?, Object?>>(
      'launchSession',
    );
    final raw = res?['shots'];
    final shots = <SystemSessionShot>[];
    if (raw is List) {
      for (final item in raw) {
        final s = SystemSessionShot.fromMap(item);
        if (s != null) shots.add(s);
      }
    }
    final diag = res?['diag'];
    final sid = res?['sessionId'];
    return (
      shots,
      diag is String ? diag : '',
      res?['sweeping'] == true,
      sid is String ? sid : '',
    );
  }

  /// 恢复被中断的连拍会话（2026-10-20 v0.24.9）。
  ///
  /// 场景：拍照期间 App 进程被系统杀掉（相机在前台，App 在后台），
  /// 用户按返回回到 App 时 Flutter 重启——内存里的收图上下文全丢，
  /// 表现为「回到项目列表页、照片没入库」。原生在 [launchSession] 成功
  /// 时已把收图三要素（媒体库基线 / 会话起点 / 相机目录集合）写进
  /// 持久化存储，这里用它把收图原样再跑一遍。
  ///
  /// `hasContext == false` = 没有可恢复的会话（正常收完过 / 从没拍过）。
  Future<SessionRecovery> recoverSession() async {
    final res = await _channel.invokeMethod<Map<Object?, Object?>>(
      'recoverSession',
    );
    if (res == null) {
      return const SessionRecovery(shots: [], hasContext: false);
    }
    final raw = res['shots'];
    final shots = <SystemSessionShot>[];
    if (raw is List) {
      for (final item in raw) {
        final s = SystemSessionShot.fromMap(item);
        if (s != null) shots.add(s);
      }
    }
    final diag = res['diag'];
    final sid = res['sessionId'];
    return SessionRecovery(
      shots: shots,
      hasContext: true,
      diag: diag is String ? diag : '',
      sessionId: sid is String ? sid : '',
    );
  }
}

/// 连拍会话收回的一张新图（2026-10-15 v0.24.2）。
///
/// 纯数据载体：[path] 是媒体库里的**原图绝对路径**（DCIM 等，归相册管），
/// ingest 侧只复制、绝不移动/改名（「原始文件永不改名」的边界在
/// 项目目录内；会话原图的主人是系统相册，动它等于偷用户的底片）。
class SystemSessionShot {
  const SystemSessionShot({
    required this.path,
    this.takenAt,
    this.changed = false,
  });

  /// 媒体库 DATA 列给出的原图绝对路径。
  final String path;

  /// MediaStore DATE_TAKEN（快门时刻）。个别图没有 → null。
  final DateTime? takenAt;

  /// v0.24.11 渐进式收图：true = 这张**已随首批交回并入库**，但 sweep
  /// 发现它的大小变了（首批交早了 / 相机补写）—— Dart 侧走修复
  /// （重拷覆盖 + 重算指纹/缩略图），而不是再插一行。
  final bool changed;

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
      changed: raw['changed'] == true,
    );
  }
}

/// 一次被中断的连拍会话的恢复结果（v0.24.9）。
class SessionRecovery {
  const SessionRecovery({
    required this.shots,
    required this.hasContext,
    this.diag = '',
    this.sessionId = '',
  });

  /// 恢复收到的图（可能为空 —— 原生收图窗口跑完没找到新文件）。
  final List<SystemSessionShot> shots;

  /// 是否存在被中断的会话上下文。false = 没有可恢复的（正常完成过）。
  final bool hasContext;

  /// 收图诊断摘要（「关于」面板展示用）。
  final String diag;

  /// 被杀会话的 id（2026-10-21）。原生从持久化上下文读回；
  /// 空串 = 旧版本没有该字段。
  final String sessionId;
}

/// 原生 sweep 推送的一批晚到照片（v0.24.11 渐进式收图）。
///
/// [isFinal] = 推送流收尾（sweep 结束，可能一张新的都没有）——
/// UI 据此把「相机还有照片在保存…」的挂起态收掉，把最终张数坐实。
class SystemLateShots {
  const SystemLateShots({
    required this.shots,
    this.isFinal = false,
    this.totalSeen,
    this.sessionId = '',
    this.likelyShot = false,
    this.diag = '',
  });

  /// 本批晚到的照片（[isFinal] 收尾批通常为空）。
  final List<SystemSessionShot> shots;

  /// 是否推送流收尾。
  final bool isFinal;

  /// 这批属于哪一场会话（2026-10-21）。空串 = 旧原生没回传。
  ///
  /// 为什么必须有：用户 30 秒内连开两场时，旧场的晚到照片照样会推；
  /// Dart 必须按这个 id 找回旧场的项目归属，而不是写进新场。
  final String sessionId;

  /// 收尾时原生看到过的**唯一原图路径总数**（2026-10-21）。
  ///
  /// 为什么需要：首批 `shotCount` 只是"首批几张"，晚到照片不在里面；
  /// 拿它对账会漏报"相机 5 张、只入库 4 张"。收尾批带上总看到数，
  /// UI 才能拿它和实际入库数比对。null = 旧原生没回传。
  final int? totalSeen;

  /// 收尾时原生对「用户大概率拍了」的判断（v0.24.16）。
  ///
  /// 依据 = 在相机里停留 ≥2.5s 或媒体库查到新图。totalSeen=0 且
  /// stored=0 且本字段为 true 时，UI 必须提示「没收到照片」—— 静默零
  /// 会让用户以为照片进了 App（10-22 真机反馈）。
  final bool likelyShot;

  /// 收尾批携带的收图诊断摘要（v0.24.16，进「关于」面板）。
  final String diag;
}

/// 一场会话的**入库实测进度**（v0.24.15）。
///
/// 真源 = 账本/内存登记的去重结果，不是原生推送张数：
///  · [stored]：本场已真正入库（落到 photos 行）的唯一原图数；
///  · [failed]：本场入库失败的唯一原图数（复制失败 / 磁盘满 / DB 写失败）；
///  · [totalSeen]：原生收尾回传的"看到过多少张唯一原图"；
///  · [isFinal]：本场收尾（此后不会再有本场的进度）。
///
/// UI 用 `stored` 做「已收下 N 张」，用 `totalSeen - stored` 判断少片。
/// 用推送张数代替它会把失败伪装成成功（v0.24.14 走查 P0-A）。
class SystemSessionProgress {
  const SystemSessionProgress({
    required this.sessionId,
    required this.stored,
    this.failed = 0,
    this.totalSeen,
    this.isFinal = false,
    this.likelyShot = false,
  });

  final String sessionId;
  final int stored;
  final int failed;
  final int? totalSeen;
  final bool isFinal;

  /// 收尾时原生对「用户大概率拍了」的判断（v0.24.16，见
  /// [SystemLateShots.likelyShot]）—— 静默零时 UI 据此决定要不要提示。
  final bool likelyShot;
}
