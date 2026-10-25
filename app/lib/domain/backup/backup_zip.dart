import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;

/// zip 内的备份清单条目名（解包侧先读它就知道这份备份是什么）。
const kZipManifestName = 'manifest.json';

/// 备份 zip 的打包 / 解包。
///
/// ── 为什么不用 ZipFileEncoder ─────────────────────────────
/// `ZipFileEncoder.addFile` 是 async（内部 `await fileStream.close()`），
/// 一个文件一个 await —— 现场几千张就是几千次事件循环往返。
/// `ZipEncoder.addFile` 是同步的，配合 `InputFileStream` /
/// `ArchiveFile.stream` 逐文件读→写，内存占用与照片总量无关。
/// 这是交付打包（export_service_impl.dart）验证过的路子。
///
/// STORED 直存不压缩：jpg 压不动，白费 CPU 还拖慢现场节奏。
class BackupZip {
  const BackupZip._();

  /// 打包。inputs 里的 rel 必须已用 `/` 分隔且不含 `..`。
  ///
  /// [onProgress] 的 done/total 以**文件数**计。
  /// 取消：返回前检查 [isCancelled]，粒度一个文件。
  static void packSync({
    required String outPath,
    required String manifestJson,
    required List<BackupZipInput> inputs,
    required void Function(int done, int total) onProgress,
    required bool Function() isCancelled,
  }) {
    final tmp = File('$outPath.part');
    if (tmp.existsSync()) tmp.deleteSync();
    tmp.parent.createSync(recursive: true);

    // manifest.json 打头：解包侧先读它就能知道这份备份是什么
    final manifestFile = File('${tmp.parent.path}/_bm_${p.basename(outPath)}.json')
      ..writeAsStringSync(manifestJson);

    final output = OutputFileStream(tmp.path);
    final encoder = ZipEncoder();
    encoder.startEncode(output, level: ZipFileEncoder.STORE);
    var cancelled = false;
    try {
      final mStat = manifestFile.statSync();
      final mInput = InputFileStream(manifestFile.path);
      try {
        encoder.addFile(
          ArchiveFile.stream(kZipManifestName, mInput.length, mInput)
            ..compress = false
            ..lastModTime = mStat.modified.millisecondsSinceEpoch ~/ 1000
            ..mode = mStat.mode,
        );
      } finally {
        mInput.closeSync();
      }

      final total = inputs.length;
      var done = 0;
      for (final input in inputs) {
        if (isCancelled()) {
          cancelled = true;
          break; // 不再往 zip 里加文件
        }
        final src = File(input.abs);
        final stat = src.statSync();
        final stream = InputFileStream(input.abs);
        try {
          encoder.addFile(
            ArchiveFile.stream(input.rel, stream.length, stream)
              ..compress = false
              ..lastModTime = stat.modified.millisecondsSinceEpoch ~/ 1000
              ..mode = stat.mode,
          );
        } finally {
          stream.closeSync();
        }
        done++;
        onProgress(done, total);
      }
    } finally {
      // ⚠️ 顺序不能反：endEncode 写中央目录记录（EOCD），
      // 只 close 输出流会得到一个没有目录的残zip ——
      // archive 解包时报 "Could not find End of Central Directory Record"。
      encoder.endEncode();
      output.closeSync();
      manifestFile.deleteSync();
    }

    if (cancelled || isCancelled()) {
      // 取消 = 什么都不留下。.part 也不能留：它和成品只差一个
      // rename，留着就是给下一次误用。
      if (tmp.existsSync()) tmp.deleteSync();
      throw const BackupCancelled();
    }

    // 原子落盘：先 .part 再 rename，崩了不会留下半个 zip 冒充备份
    final dst = File(outPath);
    if (dst.existsSync()) dst.deleteSync();
    tmp.renameSync(outPath);
  }

  /// 解包到 [dstDir]。返回解出的文件相对路径列表。
  ///
  /// 防目录穿越：zip 里的每一项都以 `/` 分隔后校验，拒掉 `..` 与绝对路径。
  static List<String> unpackSync({
    required String zipPath,
    required String dstDir,
    required void Function(int done, int total) onProgress,
    required bool Function() isCancelled,
  }) {
    final bytes = File(zipPath).readAsBytesSync();
    final archive = ZipDecoder().decodeBytes(bytes);

    final entries = archive.files
        .where((f) => f.isFile && f.name != 'manifest.json')
        .toList(growable: false);
    entries.sort((a, b) => a.name.compareTo(b.name));

    final total = entries.length;
    var done = 0;
    final written = <String>[];
    for (final entry in entries) {
      if (isCancelled()) throw const BackupCancelled();
      final rel = _sanitizeRel(entry.name);
      if (rel == null) {
        // 跳过而非失败：单个坏项不该让整份备份恢复不了
        done++;
        onProgress(done, total);
        continue;
      }
      final dst = File(p.join(dstDir, rel));
      dst.parent.createSync(recursive: true);
      // ArchiveFile.content 在 archive 3.x 是 dynamic（解压后为 List<int>）
      final data = entry.content as List<int>;
      if (data.isEmpty) {
        done++;
        onProgress(done, total);
        continue;
      }
      dst.writeAsBytesSync(data, flush: true);
      written.add(rel);
      done++;
      onProgress(done, total);
    }
    return written;
  }

  /// zip 内相对路径白名单化：只保留 `a/b/c` 形态，拒 `..` / 绝对 / 盘符。
  static String? _sanitizeRel(String raw) {
    final name = raw.replaceAll(r'\', '/');
    if (name.startsWith('/')) return null;
    final segs = <String>[];
    for (final seg in name.split('/')) {
      if (seg.isEmpty || seg == '.') continue;
      if (seg == '..') return null;
      if (seg.contains(':')) return null; // 盘符
      segs.add(seg);
    }
    if (segs.isEmpty) return null;
    return segs.join('/');
  }

  // ── isolate 包装 ────────────────────────────────────────

  /// 后台打包。消息协议：
  /// `['progress', done, total]` / `['done', bytes]` / `['error', msg]`。
  static Future<int> packIsolate({
    required String outPath,
    required String manifestJson,
    required List<BackupZipInput> inputs,
    required void Function(int done, int total) onProgress,
    required bool Function() isCancelled,
  }) async {
    final rp = ReceivePort();
    final completer = Completer<int>();
    Isolate? iso;
    late final StreamSubscription<dynamic> sub;

    void finish(Object? error, int? value) {
      if (completer.isCompleted) return;
      sub.cancel();
      rp.close();
      if (error != null) {
        completer.completeError(error);
      } else {
        completer.complete(value!);
      }
    }

    sub = rp.listen((dynamic msg) {
      if (completer.isCompleted) return;
      if (isCancelled()) {
        iso?.kill(priority: Isolate.immediate);
        finish(const BackupCancelled(), null);
        return;
      }
      final m = msg as List<dynamic>;
      switch (m[0] as String) {
        case 'progress':
          onProgress(m[1] as int, m[2] as int);
          break;
        case 'done':
          finish(null, (m[1] as num).toInt());
          break;
        case 'error':
          finish(StateError(m[1] as String), null);
          break;
      }
    });

    iso = await Isolate.spawn(
      _packEntry,
      _PackReq(
        send: rp.sendPort,
        outPath: outPath,
        manifestJson: manifestJson,
        inputs: inputs,
      ),
    );

    try {
      return await completer.future;
    } finally {
      iso.kill(priority: Isolate.beforeNextEvent);
    }
  }

  /// 后台解包。
  static Future<List<String>> unpackIsolate({
    required String zipPath,
    required String dstDir,
    required void Function(int done, int total) onProgress,
    required bool Function() isCancelled,
  }) async {
    final rp = ReceivePort();
    final completer = Completer<List<String>>();
    Isolate? iso;
    late final StreamSubscription<dynamic> sub;

    void finish(Object? error, List<String>? value) {
      if (completer.isCompleted) return;
      sub.cancel();
      rp.close();
      if (error != null) {
        completer.completeError(error);
      } else {
        completer.complete(value!);
      }
    }

    sub = rp.listen((dynamic msg) {
      if (completer.isCompleted) return;
      if (isCancelled()) {
        iso?.kill(priority: Isolate.immediate);
        finish(const BackupCancelled(), null);
        return;
      }
      final m = msg as List<dynamic>;
      switch (m[0] as String) {
        case 'progress':
          onProgress(m[1] as int, m[2] as int);
          break;
        case 'done':
          finish(null, (m[1] as List).cast<String>());
          break;
        case 'error':
          finish(StateError(m[1] as String), null);
          break;
      }
    });

    iso = await Isolate.spawn(
      _unpackEntry,
      _UnpackReq(
        send: rp.sendPort,
        zipPath: zipPath,
        dstDir: dstDir,
      ),
    );

    try {
      return await completer.future;
    } finally {
      iso.kill(priority: Isolate.beforeNextEvent);
    }
  }

  /// 进度推送节流：最多回 ~120 条，避免上千次 setState 淹掉 UI。
  static int progressStep(int total) =>
      total <= 120 ? 1 : math.max(1, total ~/ 120);
}

class BackupZipInput {
  const BackupZipInput({required this.rel, required this.abs});
  /// zip 内路径，`/` 分隔。
  final String rel;
  final String abs;
}

class BackupCancelled {
  const BackupCancelled();
}

class _PackReq {
  const _PackReq({
    required this.send,
    required this.outPath,
    required this.manifestJson,
    required this.inputs,
  });

  final SendPort send;
  final String outPath;
  final String manifestJson;
  final List<BackupZipInput> inputs;
}

class _UnpackReq {
  const _UnpackReq({
    required this.send,
    required this.zipPath,
    required this.dstDir,
  });

  final SendPort send;
  final String zipPath;
  final String dstDir;
}

void _packEntry(_PackReq req) {
  try {
    BackupZip.packSync(
      outPath: req.outPath,
      manifestJson: req.manifestJson,
      inputs: req.inputs,
      isCancelled: () => false, // 取消由主 isolate kill isolate 实现
      onProgress: (done, total) {
        final step = BackupZip.progressStep(total);
        if (done % step == 0 || done == total) {
          req.send.send(['progress', done, total]);
        }
      },
    );
    req.send.send(['done', File(req.outPath).lengthSync()]);
  } catch (e) {
    if (e is BackupCancelled) {
      req.send.send(['error', 'CANCELLED']);
    } else {
      req.send.send(['error', e.toString()]);
    }
  }
}

void _unpackEntry(_UnpackReq req) {
  try {
    final files = BackupZip.unpackSync(
      zipPath: req.zipPath,
      dstDir: req.dstDir,
      isCancelled: () => false,
      onProgress: (done, total) {
        final step = BackupZip.progressStep(total);
        if (done % step == 0 || done == total) {
          req.send.send(['progress', done, total]);
        }
      },
    );
    req.send.send(['done', files]);
  } catch (e) {
    if (e is BackupCancelled) {
      req.send.send(['error', 'CANCELLED']);
    } else {
      req.send.send(['error', e.toString()]);
    }
  }
}
