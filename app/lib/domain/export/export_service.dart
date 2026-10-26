import '../model/delivery_readiness.dart';

/// 打包导出服务 —— **M5 落地**。
///
/// 契约说明（老板 2026-09-26 拍板更新：交付**不设限制条件**）：
/// 归属完整性异常（orphanCount > 0）不再是打包的硬闸门 —— 打包继续，
/// 异常数经 manifest.json 留痕（toSummaryJson 含 orphanCount/canDeliver），
/// 供报告员知情核对。缺口与未指派项本来就只进汇总文件，不阻塞。
abstract interface class ExportService {
  /// 生成交付包。
  ///
  /// [onProgress] 回调 0.0~1.0，UI 上必须有可取消的进度条 ——
  /// 1.5GB 的打包可能要 5 分钟，不能是黑屏等待。
  Future<DeliveryResult> build({
    required String projectId,
    required ExportOptions options,
    void Function(double ratio, String stage)? onProgress,
    bool Function()? isCancelled,
  });

  /// 生成前的预检（§5.5 前置校验）。**不通过就不要开始打包**，
  /// 避免跑 5 分钟后才发现磁盘不够。
  Future<ExportPrecheck> precheck(String projectId, ExportOptions options);

  /// 交付包内各部分的预计体积，用于"生成前先算一遍"。
  Future<ExportEstimate> estimate(String projectId, ExportOptions options);
}

/// 打包选项。对应交付页上的勾选框（§4.3 P9）。
///
/// ⚠️ 2026-09-30：**PDF 联系表已整体移除**。旧实现（`_writeContactSheet`
/// 把 1000+ 张图的字节全攒进内存 + `buildContactSheetPdf` 的 `List<int>`
/// 展开 + `BytesBuilder` 多份副本）在 1000+ 张 / 70+ 组的项目上必然 OOM，
/// 直接让 APP 崩溃退出。老板拍板「不需要 PDF 联系表」→ 连选项一起删掉。
class ExportOptions {
  const ExportOptions({
    this.includeRaw = true,
    this.includeManifest = true,
    this.includeUnused = false,
    this.groupByCarton = true,
    this.compressPhotos = false,
    this.includeWatermark = false,
    this.splitVolumes = true,
    this.volumeLimitBytes = defaultVolumeLimitBytes,
    this.scope = DeliveryScope.all,
  });

  /// 自动分卷的单卷上限（老板 2026-09-30 拍板：500MB，微信单文件 1GB
  /// 上限留一半余量，弱网重传代价也小）。
  static const int defaultVolumeLimitBytes = 500 * 1024 * 1024;

  /// 原始照片（按货品命名）
  final bool includeRaw;

  /// manifest.json
  final bool includeManifest;

  /// 未使用的照片（进 `_未使用/`）
  final bool includeUnused;

  /// 按箱号分文件夹（老板 2026-09-26 拍板：打包时按箱号分文件夹）。
  ///
  /// 默认**开**。清单里一件箱号都没有时自动保持平铺（见
  /// DeliveryPlan.hasCartonData）—— 这个开关只决定"有箱号时是否用"，
  /// 不负责兜底。清掉箱号的旧清单照常出平铺包。
  final bool groupByCarton;

  /// 压缩交付照片。
  ///
  /// **默认关**（2026-10-20 老板拍板：交付默认不要压缩画质）—— 交付包
  /// 直接带原图，取证画质优先；需要发微信、嫌包大时才手动打开。
  ///
  /// 打开后：长边 2560px / JPEG 质量 85 —— 压到「标签、箱号文字依然
  /// 清晰」的程度（老板 09-30 拍板：压缩不能丢关键信息）。原图长边不超
  /// 目标时**原图直出**（零画质损失）；压缩失败的单张回退复制原图。
  /// **App 内的原图永远不被改动**，压坏了随时重打。
  final bool compressPhotos;

  /// 在交付副本上标注项目、箱号/部类和拍摄时间；原始照片不变。
  final bool includeWatermark;

  /// 超过单卷上限自动分卷（老板 2026-09-30 拍板：可选开关，默认开）。
  ///
  /// 每卷都是**独立可解压**的完整 ZIP（含 manifest.json），卷内按交付
  /// 顺序整文件分配，绝不把一张照片拆进两卷。关掉它就出单个 ZIP
  /// （走网盘等不限大小的渠道时用）。
  final bool splitVolumes;

  /// 单卷上限字节。放进选项而非写死常量：测试用小上限就能驱动
  /// 多卷路径，不需要造 500MB 数据。UI 不暴露。
  final int volumeLimitBytes;

  /// 本次要装哪一部分（老板 2026-10-26 拍板）。
  ///
  /// 现场常常不是「一次全交」：预检照片（对得上货品清单的那一半）
  /// 与监装照片（与清单无关）是两拨人收、两拨时间用。分开打，
  /// 收件人在微信里收到的包名也能一眼认出是哪一部分。
  final DeliveryScope scope;

  Map<String, Object?> toJson() => {
        'includeRaw': includeRaw,
        'includeManifest': includeManifest,
        'includeUnused': includeUnused,
        'groupByCarton': groupByCarton,
        'compressPhotos': compressPhotos,
        'includeWatermark': includeWatermark,
        'splitVolumes': splitVolumes,
        'volumeLimitBytes': volumeLimitBytes,
        'scope': scope.code,
      };
}

/// 交付包要装哪一部分（老板 2026-10-26 拍板）。
///
/// 语义边界：
///   · [precheck]  —— 与货品清单对应的那一半（含没对上编码的预检照片）。
///   · [supervision] —— 与清单无关的监装照片。
///   · [all] —— 两者都装（历史行为）。
///
/// 「本张不用」的照片属于预检那一半：它们原本就是预检照片被标了
/// 不用，所以 [supervision] 不含它们。
enum DeliveryScope {
  all('全部', '预检 + 监装一起打包'),
  precheck('只打预检', '只装与货品清单对应的那一半'),
  supervision('只打监装', '只装与清单无关的监装照片');

  const DeliveryScope(this.label, this.hint);

  /// UI 上的按钮文字。
  final String label;

  /// UI 上的补充说明。
  final String hint;

  /// 落进 manifest.json 的稳定值（不要用中文，也不要改已有值）。
  String get code => name;

  /// 交付包文件名里的类型段（老板 2026-10-26：包名 = 项目名 + 打包类型 + 日期）。
  ///
  /// 不能直接用 [label]（「只打预检」4 个字太占地方，微信里又要看不全了）。
  String get shortLabel => switch (this) {
        DeliveryScope.all => '全部',
        DeliveryScope.precheck => '预检',
        DeliveryScope.supervision => '监装',
      };

  /// 是否包含预检部分。
  bool get includesPrecheck => this != DeliveryScope.supervision;

  /// 是否包含监装部分。
  bool get includesSupervision => this != DeliveryScope.precheck;

  /// 从持久化的字符串还原（认不出来就回 [all]，绝不崩）。
  static DeliveryScope fromCode(String? code) {
    for (final s in DeliveryScope.values) {
      if (s.code == code) return s;
    }
    return DeliveryScope.all;
  }
}

/// 预检结果。
class ExportPrecheck {
  const ExportPrecheck({
    required this.readiness,
    required this.estimatedBytes,
    required this.freeBytes,
    required this.warnings,
  });

  /// 归属完整性等硬性校验（§6.3）
  final DeliveryReadiness readiness;

  final int estimatedBytes;
  final int freeBytes;

  /// 不阻塞交付、但需要显性提示的问题
  final List<String> warnings;

  /// 硬闸门：归属完整性被破坏 → 必须阻断。
  bool get blocked => !readiness.canDeliver;

  /// 空间不足 → 阻断（跑了 5 分钟才失败更糟）。
  bool get enoughSpace => freeBytes >= estimatedBytes * 1.5;
}

/// 体积估算。
class ExportEstimate {
  const ExportEstimate({
    required this.rawBytes,
    required this.totalBytes,
    required this.photoCount,
    required this.itemCount,
  });

  final int rawBytes;
  final int totalBytes;
  final int photoCount;
  final int itemCount;

  /// 超过这个体积就建议改走网盘（微信直传体验差）
  bool get shouldPreferWebdav => totalBytes > 200 * 1024 * 1024;
}

/// 一卷 ZIP（2026-09-30 分卷交付）。单卷交付时列表长度为 1。
class DeliveryVolume {
  const DeliveryVolume({required this.path, required this.bytes});

  final String path;
  final int bytes;

  /// 文件名（UI 显示用）。
  String get fileName => path.split('/').last.split('\\').last;
}

/// 打包产物。
class DeliveryResult {
  const DeliveryResult({
    required this.deliveryId,
    required this.zipPath,
    required this.folderPath,
    required this.bytes,
    required this.itemCount,
    required this.photoCount,
    this.volumes = const [],
    this.missingPhotoCount = 0,
  });

  final String deliveryId;

  /// ZIP 包路径（单卷 = 那个包；多卷 = 第一卷，DB 记录兼容用）
  final String zipPath;

  /// 未压缩的目录（可单独 SAF 导出）
  final String folderPath;

  /// 全部卷的字节总和
  final int bytes;
  final int itemCount;
  final int photoCount;

  /// 数据库中存在、但打包时源文件不可读而未进包的张数。
  final int missingPhotoCount;

  /// 分卷产物。空 = 旧记录（v0.11 及以前只有单 zip 字段）。
  final List<DeliveryVolume> volumes;

  /// 是否分了多卷（UI 显示「N 卷」用）。
  bool get isSplit => volumes.length > 1;
}
