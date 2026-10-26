import 'dart:convert';

/// 备份目录里的一份快照（一个 zip）。
///
/// 2026-10-26 起备份只含数据库快照，`type` 恒为 `full`；`inc` 只出现在
/// 旧版本留下的备份里，恢复时仍按 seq 升序套用（[BackupManifest.restoreOrder]）。
class BackupEntry {
  const BackupEntry({
    required this.seq,
    required this.type,
    required this.file,
    required this.bytes,
    required this.createdAtMs,
    required this.projectCount,
    required this.photoCount,
    required this.fileCount,
    required this.dbBytes,
  });

  final int seq;

  /// `full` | `inc`（`inc` 仅出现在旧备份里）
  final String type;

  /// 备份目录下的文件名，如 `backup_001_full.zip`。
  final String file;
  final int bytes;
  final int createdAtMs;
  final int projectCount;
  final int photoCount;
  final int fileCount;
  final int dbBytes;

  bool get isFull => type == 'full';

  Map<String, dynamic> toJson() => {
        'seq': seq,
        'type': type,
        'file': file,
        'bytes': bytes,
        'createdAtMs': createdAtMs,
        'projectCount': projectCount,
        'photoCount': photoCount,
        'fileCount': fileCount,
        'dbBytes': dbBytes,
      };

  static BackupEntry? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final seq = raw['seq'];
    final file = raw['file'];
    if (seq is! int || file is! String || file.isEmpty) return null;
    final type = raw['type'] == 'inc' ? 'inc' : 'full';
    return BackupEntry(
      seq: seq,
      type: type,
      file: file,
      bytes: (raw['bytes'] as num?)?.toInt() ?? 0,
      createdAtMs: (raw['createdAtMs'] as num?)?.toInt() ?? 0,
      projectCount: (raw['projectCount'] as num?)?.toInt() ?? 0,
      photoCount: (raw['photoCount'] as num?)?.toInt() ?? 0,
      fileCount: (raw['fileCount'] as num?)?.toInt() ?? 0,
      dbBytes: (raw['dbBytes'] as num?)?.toInt() ?? 0,
    );
  }
}

/// 备份目录根下的 `manifest.json`。
///
/// [backups] —— 备份序列。备份只含数据库快照（2026-10-26 起不再打包
/// 照片），所以恢复按 seq 升序套用即可（旧版 full + inc 的链也走同一条路）。
///
/// [index] 只用于读取旧版 manifest（老包里记过文件指纹表），新版不再写。
class BackupManifest {
  const BackupManifest({required this.backups, required this.index});

  const BackupManifest.empty()
      : backups = const [],
        index = const {};

  final List<BackupEntry> backups;

  /// 旧版遗留：`rel → [size, mtimeMs]`。新版为空。
  final Map<String, List<int>> index;

  BackupEntry? get latest {
    BackupEntry? best;
    for (final b in backups) {
      if (best == null || b.seq > best.seq) best = b;
    }
    return best;
  }

  int get nextSeq => (latest?.seq ?? 0) + 1;

  /// 恢复顺序：按 seq 升序（旧版的 full + inc 链必须按序套用）。
  List<BackupEntry> get restoreOrder {
    final sorted = [...backups]..sort((a, b) => a.seq.compareTo(b.seq));
    return sorted;
  }

  int get totalBytes => backups.fold(0, (sum, b) => sum + b.bytes);

  /// 解析失败一律回空 manifest —— 宁可重做一次备份，也不能让备份入口崩。
  static BackupManifest parse(Object? raw) {
    if (raw is! Map) return const BackupManifest.empty();
    final backupsRaw = raw['backups'];
    final backups = <BackupEntry>[];
    if (backupsRaw is List) {
      for (final b in backupsRaw) {
        final entry = BackupEntry.fromJson(b);
        if (entry != null) backups.add(entry);
      }
    }
    final indexRaw = raw['index'];
    final index = <String, List<int>>{};
    if (indexRaw is Map) {
      indexRaw.forEach((key, value) {
        if (key is! String || value is! List || value.length < 2) return;
        final size = value[0];
        final mtime = value[1];
        if (size is! num || mtime is! num) return;
        index[key] = [size.toInt(), mtime.toInt()];
      });
    }
    return BackupManifest(backups: backups, index: index);
  }

  Map<String, dynamic> toJson() => {
        'schema': 2,
        'backups': [for (final b in backups) b.toJson()],
        'index': index,
      };

  String encode() => jsonEncode(toJson());

  /// 追加一条备份记录（返回新 manifest，不修改自身）。
  BackupManifest withBackup(BackupEntry entry) {
    return BackupManifest(
      backups: [...backups, entry],
      index: index,
    );
  }
}
