import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

/// 备份存储的抽象。
///
/// 为什么抽象：备份服务（选择增量、打 zip、套用恢复）是这套机制里
/// 最该被单测的部分，而 SAF 只能在真机上跑。把「字节进出授权目录」
/// 收窄成这一个接口，测试用内存实现就能覆盖全部编排逻辑。
abstract class BackupStore {
  /// 已授权且可写的备份目录；没有返回 null。
  Future<BackupDirInfo?> savedDir();

  /// 打开系统目录选择器；用户取消返回 null。
  Future<BackupDirInfo?> pickDir();

  Future<void> forgetDir();

  /// 小文件读写（manifest / 索引）。写是覆盖语义。
  Future<bool> writeFile(String rel, Uint8List bytes);
  Future<Uint8List?> readFile(String rel);
  Future<bool> fileExists(String rel);
  Future<int> fileSize(String rel);
  Future<bool> deleteFile(String rel);
  Future<List<String>> listDir(String rel);

  /// 大文件流式拷贝（备份 zip）。
  Future<int> copyIn(String rel, String srcPath);
  Future<int> copyOut(String rel, String dstPath);

  /// 拷贝进度（`copied` / `total`，同一次调用内累计）。
  Stream<BackupCopyProgress> get progress;

  /// App 私有 databases 目录的文件清单（找 drift 主库真实路径）。
  Future<List<DbFileInfo>> databaseFiles();

  /// 平台是否支持（只有 Android 有 SAF 这条落地路径）。
  bool get isSupported;
}

class BackupDirInfo {
  const BackupDirInfo({
    required this.displayPath,
    required this.uri,
    required this.freeBytes,
  });

  final String displayPath;
  final String uri;
  final int freeBytes;
}

class BackupCopyProgress {
  const BackupCopyProgress({
    required this.rel,
    required this.copied,
    required this.total,
  });

  final String rel;
  final int copied;
  final int total;

  double get ratio => total <= 0 ? 0 : (copied / total).clamp(0.0, 1.0);
}

class DbFileInfo {
  const DbFileInfo({required this.name, required this.path, required this.size});

  final String name;

  /// 绝对路径（Kotlin 侧回传，避免 Dart 猜 databases 目录）。
  final String path;
  final int size;

  /// drift 主库：以主库名开头，且不是 WAL/SHM/journal 附属文件。
  bool get isMainDatabase =>
      name.startsWith('g_tick_picture') &&
      !name.endsWith('-wal') &&
      !name.endsWith('-shm') &&
      !name.endsWith('-journal');
}

/// Android 上的 SAF 实现（Kotlin: BackupBridge）。
class SafBackupStore implements BackupStore {
  SafBackupStore();

  static const _ch = MethodChannel('gtick/backup');
  static const _progress = EventChannel('gtick/backup_progress');

  @override
  bool get isSupported => Platform.isAndroid;

  @override
  Future<BackupDirInfo?> savedDir() async {
    final raw = await _ch.invokeMethod<Map<Object?, Object?>>('savedDir');
    return _parseDir(raw);
  }

  @override
  Future<BackupDirInfo?> pickDir() async {
    final raw = await _ch.invokeMethod<Map<Object?, Object?>>('pickDir');
    return _parseDir(raw);
  }

  @override
  Future<void> forgetDir() async {
    await _ch.invokeMethod<void>('forgetDir');
  }

  @override
  Future<bool> writeFile(String rel, Uint8List bytes) async =>
      await _ch.invokeMethod<bool>('writeFile', {
        'rel': rel,
        'bytes': bytes,
      }) ??
      false;

  @override
  Future<Uint8List?> readFile(String rel) async =>
      await _ch.invokeMethod<Uint8List?>('readFile', {'rel': rel});

  @override
  Future<bool> fileExists(String rel) async =>
      await _ch.invokeMethod<bool>('fileExists', {'rel': rel}) ?? false;

  @override
  Future<int> fileSize(String rel) async =>
      await _ch.invokeMethod<int>('fileSize', {'rel': rel}) ?? -1;

  @override
  Future<bool> deleteFile(String rel) async =>
      await _ch.invokeMethod<bool>('deleteFile', {'rel': rel}) ?? false;

  @override
  Future<List<String>> listDir(String rel) async {
    final raw = await _ch.invokeListMethod<String>('listDir', {'rel': rel});
    return raw ?? const [];
  }

  @override
  Future<int> copyIn(String rel, String srcPath) async =>
      (await _ch.invokeMethod<int>('copyIn', {'rel': rel, 'srcPath': srcPath})) ??
      0;

  @override
  Future<int> copyOut(String rel, String dstPath) async =>
      (await _ch.invokeMethod<int>('copyOut', {'rel': rel, 'dstPath': dstPath})) ??
      0;

  @override
  Stream<BackupCopyProgress> get progress =>
      _progress.receiveBroadcastStream().map((dynamic raw) {
        final m = raw as Map<Object?, Object?>;
        return BackupCopyProgress(
          rel: m['rel'] as String? ?? '',
          copied: (m['copied'] as num?)?.toInt() ?? 0,
          total: (m['total'] as num?)?.toInt() ?? 0,
        );
      });

  @override
  Future<List<DbFileInfo>> databaseFiles() async {
    final raw =
        await _ch.invokeListMethod<Map<Object?, Object?>>('databaseFiles');
    if (raw == null) return const [];
    return raw
        .map((m) => DbFileInfo(
              name: m['name'] as String? ?? '',
              path: m['path'] as String? ?? '',
              size: (m['size'] as num?)?.toInt() ?? 0,
            ))
        .where((f) => f.name.isNotEmpty && f.path.isNotEmpty)
        .toList(growable: false);
  }

  BackupDirInfo? _parseDir(Map<Object?, Object?>? raw) {
    if (raw == null) return null;
    return BackupDirInfo(
      displayPath: raw['displayPath'] as String? ?? '已选目录',
      uri: raw['uri'] as String? ?? '',
      freeBytes: (raw['freeBytes'] as num?)?.toInt() ?? -1,
    );
  }
}

/// 非 Android 平台：功能不可用，但不崩（桌面调试 / 测试）。
class UnsupportedBackupStore implements BackupStore {
  const UnsupportedBackupStore();

  @override
  bool get isSupported => false;

  @override
  Future<BackupDirInfo?> savedDir() async => null;

  @override
  Future<BackupDirInfo?> pickDir() async =>
      throw UnsupportedError('备份仅支持 Android');

  @override
  Future<void> forgetDir() async {}

  @override
  Future<bool> writeFile(String rel, Uint8List bytes) async => false;

  @override
  Future<Uint8List?> readFile(String rel) async => null;

  @override
  Future<bool> fileExists(String rel) async => false;

  @override
  Future<int> fileSize(String rel) async => -1;

  @override
  Future<bool> deleteFile(String rel) async => false;

  @override
  Future<List<String>> listDir(String rel) async => const [];

  @override
  Future<int> copyIn(String rel, String srcPath) async =>
      throw UnsupportedError('备份仅支持 Android');

  @override
  Future<int> copyOut(String rel, String dstPath) async =>
      throw UnsupportedError('备份仅支持 Android');

  @override
  Stream<BackupCopyProgress> get progress => const Stream.empty();

  @override
  Future<List<DbFileInfo>> databaseFiles() async => const [];
}

BackupStore createBackupStore() =>
    Platform.isAndroid ? SafBackupStore() : const UnsupportedBackupStore();
