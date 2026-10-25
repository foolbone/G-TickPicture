import 'dart:convert';

/// 备份目录里的一份快照（一个 zip）。
///
/// `type = full` 是自包含全量；`type = inc` 只含自上一份之后的增量，
/// 恢复时按 [seq] 升序依次套用。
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

  /// `full` | `inc`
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

/// 本地待备份文件。
class LocalFile {
  const LocalFile({
    required this.rel,
    required this.abs,
    required this.size,
    required this.mtimeMs,
  });

  /// 备份内的相对路径（`/` 分隔），如 `projects/p1/raw/s1/xxx.jpg`。
  final String rel;

  /// 本地绝对路径。
  final String abs;
  final int size;
  final int mtimeMs;

  /// 索引键：`[size, mtimeMs]`。两个都一致才认为「已备份过」。
  List<int> get indexKey => [size, mtimeMs];
}

/// 备份目录根下的 `manifest.json`。
///
/// 两份职责：
///  · [backups] —— 备份序列（恢复按序套用）
///  · [index] —— 已备份文件的指纹表（增量判定的唯一依据）
class BackupManifest {
  const BackupManifest({required this.backups, required this.index});

  const BackupManifest.empty()
      : backups = const [],
        index = const {};

  final List<BackupEntry> backups;

  /// `rel → [size, mtimeMs]`。
  final Map<String, List<int>> index;

  BackupEntry? get latest {
    BackupEntry? best;
    for (final b in backups) {
      if (best == null || b.seq > best.seq) best = b;
    }
    return best;
  }

  int get nextSeq => (latest?.seq ?? 0) + 1;

  /// 恢复顺序：full 优先，其后按 seq 升序（inc 之间有依赖，不能乱序）。
  List<BackupEntry> get restoreOrder {
    final sorted = [...backups]..sort((a, b) => a.seq.compareTo(b.seq));
    return sorted;
  }

  int get totalBytes =>
      backups.fold(0, (sum, b) => sum + b.bytes);

  /// 解析失败一律回空 manifest —— 宁可重做一次全量，也不能让备份入口崩。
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
        'schema': 1,
        'backups': [for (final b in backups) b.toJson()],
        'index': index,
      };

  String encode() => jsonEncode(toJson());

  /// 更新索引 + 追加备份条目（返回新 manifest，不修改自身）。
  BackupManifest withBackup(
    BackupEntry entry,
    Map<String, LocalFile> files,
  ) {
    final newIndex = Map<String, List<int>>.from(index);
    for (final f in files.values) {
      newIndex[f.rel] = f.indexKey;
    }
    return BackupManifest(
      backups: [...backups, entry],
      index: newIndex,
    );
  }
}

/// 增量判定：本地文件里有哪些是「上次备份之后新增或变更」的。
///
/// 纯函数 —— 判定逻辑是这套机制里最容易出错的一环（把没变的文件
/// 判成增量 = 每次备份都全量；把变了的判成没变 = 丢数据），
/// 因此单独可测。
List<LocalFile> selectForIncremental(
  Map<String, List<int>> index,
  List<LocalFile> locals,
) {
  final out = <LocalFile>[];
  for (final f in locals) {
    final key = index[f.rel];
    if (key == null || key.length < 2) {
      out.add(f); // 没见过
      continue;
    }
    if (key[0] != f.size || key[1] != f.mtimeMs) {
      out.add(f); // 大小或时间变了
    }
  }
  return out;
}
