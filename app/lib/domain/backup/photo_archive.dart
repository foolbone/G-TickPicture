/// 从手机相册找回照片（2026-10-26 老板拍板「备份不备份图片」）。
///
/// ── 为什么能把照片找回来 ──────────────────────────────────
/// App 拍的照片会**同步镜像**进系统相册（`集刻-采集/<项目名>/`，
/// 见 GalleryService），相册导入的照片本来就在相册里、系统相机拍的
/// 落在 DCIM。也就是说：App 私有目录里那张图，在相册里几乎总有一份
/// 同字节的副本 —— 备份只要带走「哪张图属于哪个项目/哪件货」，
/// 恢复时再按指纹把它认回来即可。
///
/// ── 认图的三级判据（从严到宽）────────────────────────────
///   ① 文件名相同：App 内拍摄的照片在相册里保留原名，直接命中；
///   ② 字节数唯一：相册导入 / 系统相机的照片会改名，但字节不变；
///   ③ 内容指纹：字节数撞车时，读相册文件头 64KB 与入库时算的
///      `photos.content_hash` 比对（同一算法，见 PerfBridge.hashFiles）。
///
/// 相册里被用户删掉的照片找不回来 —— 这是这个方案的唯一硬代价，
/// 恢复结果里必须如实报数，不能假装成功。
library;
import 'dart:io';
import 'dart:math' as math;

import 'package:path/path.dart' as p;

import '../../core/logger.dart';
import '../../core/perf_bridge.dart';
import '../../data/fs/project_paths.dart';
import '../capture/native_gallery_service.dart';
import '../model/native_gallery_photo.dart';

/// 待找回的一张照片（来源：备份里的 `photos` 表）。
class ArchivedPhoto {
  const ArchivedPhoto({
    required this.relPath,
    this.contentHash,
    this.bytes,
  });

  /// 相对 App 数据根目录的路径，如 `projects/p1/raw/s1/x.jpg`。
  final String relPath;

  /// 入库时算的内容指纹（`<字节数>:<sha256 前 8 字节 hex>`）。NULL = 老照片没算过。
  final String? contentHash;

  /// 文件字节数（可为空）。
  final int? bytes;

  String get fileName => p.basename(relPath);
}

/// 相册里的一个候选条目（只取匹配需要的三列）。
class GalleryEntry {
  const GalleryEntry({
    required this.id,
    required this.name,
    required this.bytes,
  });

  final int id;
  final String name;
  final int bytes;
}

/// 一张照片的匹配结果。
class PhotoMatch {
  const PhotoMatch({
    required this.photo,
    this.hit,
    this.candidates = const [],
  });

  final ArchivedPhoto photo;

  /// 已确定命中的相册条目（文件名相同 / 字节数唯一）。
  final GalleryEntry? hit;

  /// 字节数撞车的候选，等指纹确认。
  final List<GalleryEntry> candidates;

  bool get resolved => hit != null;
}

class PhotoMatchPlan {
  const PhotoMatchPlan(this.matches);

  final List<PhotoMatch> matches;

  int get resolvedCount => matches.where((m) => m.resolved).length;
  int get pendingCount => matches.where((m) => !m.resolved && m.candidates.isNotEmpty).length;
  int get missingCount => matches.where((m) => !m.resolved && m.candidates.isEmpty).length;
}

/// 第一轮匹配：文件名 → 字节数。纯函数，单测直接钉。
///
/// 同一个相册条目不会被两张照片占用（[claimed]）—— 重复导入的照片
/// 在库里是两行、相册里只有一份，第二行只能报「没找到」。
PhotoMatchPlan planPhotoMatches({
  required List<ArchivedPhoto> photos,
  required List<GalleryEntry> gallery,
}) {
  final byName = <String, GalleryEntry>{};
  final bySize = <int, List<GalleryEntry>>{};
  for (final g in gallery) {
    byName.putIfAbsent(g.name, () => g);
    if (g.bytes > 0) bySize.putIfAbsent(g.bytes, () => []).add(g);
  }

  final claimed = <int>{};
  final matches = <PhotoMatch>[];
  for (final photo in photos) {
    final named = byName[photo.fileName];
    if (named != null && claimed.add(named.id)) {
      matches.add(PhotoMatch(photo: photo, hit: named));
      continue;
    }
    final size = photo.bytes;
    final sized = size == null ? null : bySize[size];
    if (sized == null || sized.isEmpty) {
      matches.add(PhotoMatch(photo: photo));
      continue;
    }
    final free = [for (final g in sized) if (!claimed.contains(g.id)) g];
    if (free.isEmpty) {
      matches.add(PhotoMatch(photo: photo));
      continue;
    }
    if (free.length == 1) {
      claimed.add(free.single.id);
      matches.add(PhotoMatch(photo: photo, hit: free.single));
      continue;
    }
    matches.add(PhotoMatch(photo: photo, candidates: free));
  }
  return PhotoMatchPlan(matches);
}

/// 相册读取的来源 —— 真实实现走原生，单测注入内存版。
abstract class GallerySource {
  /// 全部图片条目（按拍摄时间倒序，顺序无所谓）。
  Future<List<GalleryEntry>> entries();

  /// 把选中的图片复制到临时文件，返回 `id → 临时路径`（失败的不在表里）。
  Future<Map<int, String>> copyOut(List<int> ids);

  /// 算临时文件的指纹（与入库时同一算法）。
  Future<List<String?>> hashes(List<String> paths);
}

/// 生产实现：MediaStore 查询 + 原生流式复制 + SHA-256 头摘要。
class NativeGallerySource implements GallerySource {
  const NativeGallerySource({
    NativeGalleryService gallery = const NativeGalleryService(),
  }) : _gallery = gallery;

  final NativeGalleryService _gallery;

  static const _pageSize = 500;

  @override
  Future<List<GalleryEntry>> entries() async {
    final out = <GalleryEntry>[];
    var offset = 0;
    while (true) {
      final page = await _gallery.queryImages(limit: _pageSize, offset: offset);
      for (final NativeGalleryPhoto ph in page) {
        out.add(GalleryEntry(
          id: ph.id,
          name: ph.displayName,
          bytes: ph.sizeBytes,
        ));
      }
      if (page.length < _pageSize) break;
      offset += page.length;
    }
    return out;
  }

  @override
  Future<Map<int, String>> copyOut(List<int> ids) async {
    if (ids.isEmpty) return const {};
    // 一次通道往返复制一批 —— 恢复一千张照片时，逐张往返会多花几分钟。
    final out = <int, String>{};
    try {
      for (final r in await _gallery.readImages(ids)) {
        out[r.id] = r.tempPath;
      }
    } catch (e) {
      Log.w('PhotoRecovery', '批量复制相册照片失败 ${ids.length} 张 :: $e');
    }
    return out;
  }

  @override
  Future<List<String?>> hashes(List<String> paths) => PerfBridge.hashFiles(paths);
}

/// 找回结果。
class PhotoRecoveryResult {
  const PhotoRecoveryResult({
    required this.total,
    required this.restored,
    required this.missing,
    this.missingNames = const [],
  });

  final int total;
  final int restored;
  final int missing;

  /// 没找回的文件名（给用户看前几个，知道丢的是哪些）。
  final List<String> missingNames;
}

/// 编排：查相册 → 匹配 → 复制回项目目录。
class PhotoRecoveryService {
  PhotoRecoveryService(this._source);

  final GallerySource _source;

  /// 每批读回多少个候选做指纹确认（一张 2MB 图，20 张 40MB 峰值）。
  static const _hashBatch = 20;

  /// 把 [photos] 找回并落到 App 数据根目录下。
  ///
  /// 返回 null = 被取消。相册读取失败一律降级为「一张都没找回」，
  /// 绝不让照片问题挡住数据恢复 —— 数据才是不可再生的，照片还在相册里。
  Future<PhotoRecoveryResult?> recover(
    List<ArchivedPhoto> photos, {
    void Function(double ratio, String stage)? onProgress,
    bool Function()? isCancelled,
  }) async {
    if (photos.isEmpty) {
      return const PhotoRecoveryResult(total: 0, restored: 0, missing: 0);
    }

    bool cancelled() => isCancelled?.call() ?? false;

    List<GalleryEntry> gallery;
    try {
      onProgress?.call(0.0, '正在读取手机相册');
      gallery = await _source.entries();
    } catch (e) {
      Log.w('PhotoRecovery', '读取相册失败，照片跳过 :: $e');
      return PhotoRecoveryResult(
        total: photos.length,
        restored: 0,
        missing: photos.length,
        missingNames: [for (final ph in photos.take(5)) ph.fileName],
      );
    }
    if (cancelled()) return null;

    final plan = planPhotoMatches(photos: photos, gallery: gallery);
    if (cancelled()) return null;

    final root = await ProjectPaths.filesRoot();
    var restored = 0;
    final missingNames = <String>[];

    // ① 已确定的（文件名 / 字节数唯一）—— 一批复制回来。
    final direct = [
      for (final m in plan.matches)
        if (m.resolved) m,
    ];
    final pending = [
      for (final m in plan.matches)
        if (!m.resolved && m.candidates.isNotEmpty) m,
    ];
    final missing = [
      for (final m in plan.matches)
        if (!m.resolved && m.candidates.isEmpty) m,
    ];

    final total = plan.matches.length;
    var done = 0;
    void report(String stage) {
      onProgress?.call(total == 0 ? 1.0 : done / total, stage);
    }

    Future<void> copyResolved(List<PhotoMatch> batch) async {
      if (batch.isEmpty) return;
      final ids = [for (final m in batch) m.hit!.id];
      report('正在从相册取回照片 $done / $total');
      final temp = await _source.copyOut(ids);
      if (cancelled()) return;
      for (final m in batch) {
        final tempPath = temp[m.hit!.id];
        if (tempPath == null) {
          missingNames.add(m.photo.fileName);
          done++;
          continue;
        }
        if (_moveInto(tempPath, p.join(root.path, m.photo.relPath))) {
          restored++;
        } else {
          missingNames.add(m.photo.fileName);
        }
        done++;
      }
      report('正在从相册取回照片 $done / $total');
    }

    for (var i = 0; i < direct.length; i += _hashBatch) {
      if (cancelled()) return null;
      final end = math.min(i + _hashBatch, direct.length);
      await copyResolved(direct.sublist(i, end));
    }

    // ② 字节数撞车的：读回来算指纹，与入库时的 content_hash 对。
    var cursor = 0;
    while (cursor < pending.length) {
      if (cancelled()) return null;
      final batch = pending.sublist(
        cursor,
        math.min(cursor + _hashBatch, pending.length),
      );
      cursor += batch.length;

      final ids = [for (final m in batch) for (final c in m.candidates) c.id];
      report('正在核对相册照片 $done / $total');
      final temp = await _source.copyOut(ids);
      if (cancelled()) return null;

      final paths = [for (final id in ids) temp[id]];
      final hashes = await _source.hashes([
        for (final path in paths) path ?? '',
      ]);

      // 建 「指纹 → 临时路径」，逐张照片认领。
      final byHash = <String, String>{};
      for (var i = 0; i < ids.length; i++) {
        final h = hashes[i];
        final path = paths[i];
        if (h == null || h.isEmpty || path == null) continue;
        byHash.putIfAbsent(h, () => path);
      }
      final used = <String>{};
      for (final m in batch) {
        final want = m.photo.contentHash;
        String? got;
        if (want != null && want.isNotEmpty) {
          final path = byHash[want];
          if (path != null && used.add(path)) got = path;
        } else {
          // 老照片没有指纹：字节数撞车时退回「按文件名相似度」没有依据，
          // 只能取第一个没用过的候选（宁可给一张也不留碎图）。
          for (final c in m.candidates) {
            final path = temp[c.id];
            if (path != null && used.add(path)) {
              got = path;
              break;
            }
          }
        }
        if (got != null && _moveInto(got, p.join(root.path, m.photo.relPath))) {
          restored++;
        } else {
          missingNames.add(m.photo.fileName);
        }
        done++;
      }
      report('正在核对相册照片 $done / $total');
    }

    for (final m in missing) {
      missingNames.add(m.photo.fileName);
    }
    done = total;

    onProgress?.call(1.0, '照片找回完成');
    return PhotoRecoveryResult(
      total: total,
      restored: restored,
      missing: missingNames.length,
      missingNames: missingNames,
    );
  }

  /// 把临时副本搬到目标路径。目标已存在 = 不覆盖（恢复不该动本机已有文件）。
  bool _moveInto(String tempPath, String destPath) {
    try {
      final src = File(tempPath);
      if (!src.existsSync()) return false;
      final dst = File(destPath);
      if (dst.existsSync() && dst.lengthSync() > 0) {
        src.deleteSync();
        return true;
      }
      dst.parent.createSync(recursive: true);
      try {
        src.renameSync(destPath);
      } on FileSystemException {
        src.copySync(destPath);
        src.deleteSync();
      }
      return true;
    } catch (e) {
      Log.w('PhotoRecovery', '落盘失败 $destPath :: $e');
      return false;
    }
  }
}
