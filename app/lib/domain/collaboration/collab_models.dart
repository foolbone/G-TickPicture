import '../model/enums.dart';

/// 交付包中的协作元数据视图。
///
/// 标准交付包就是协作包；manifest.json 的 collaboration 段只承担
/// “恢复组、箱号、部类和拍摄时间”所需的最小往返信息。
class CollabManifest {
  const CollabManifest({
    required this.bundleId,
    required this.partId,
    required this.partNumber,
    required this.partTotal,
    required this.exportedAtMs,
    required this.sourceProjectId,
    required this.sourceProjectName,
    required this.sourceClient,
    required this.operator,
    required this.photos,
    required this.groups,
  });

  static const String schema = 'gtick.collaboration';
  static const int version = 1;

  final String bundleId;
  final String partId;
  final int partNumber;
  final int partTotal;
  final int exportedAtMs;
  final String sourceProjectId;
  final String sourceProjectName;
  final String? sourceClient;
  final String operator;
  final List<CollabPhotoRecord> photos;
  final List<CollabGroupRecord> groups;

  Map<String, Object?> toJson() => {
        'schema': schema,
        'version': version,
        'bundleId': bundleId,
        'part': {
          'id': partId,
          'number': partNumber,
          'total': partTotal,
        },
        'exportedAtMs': exportedAtMs,
        'source': {
          'projectId': sourceProjectId,
          'projectName': sourceProjectName,
          'client': sourceClient,
          'operator': operator,
        },
        'photos': [for (final photo in photos) photo.toJson()],
        'groups': [for (final group in groups) group.toJson()],
      };

  factory CollabManifest.fromJson(Map<String, dynamic> json) {
    if (json['schema'] != schema) {
      throw const FormatException('不是集刻协作包');
    }
    final v = _int(json['version'], 'version');
    if (v != version) {
      throw FormatException('协作包版本 $v 暂不支持，请升级 APP');
    }
    final part = _map(json['part'], 'part');
    final source = _map(json['source'], 'source');
    final photos = _list(json['photos'], 'photos')
        .map((e) => CollabPhotoRecord.fromJson(_map(e, 'photos[]')))
        .toList(growable: false);
    final groups = _list(json['groups'], 'groups')
        .map((e) => CollabGroupRecord.fromJson(_map(e, 'groups[]')))
        .toList(growable: false);
    final manifest = CollabManifest(
      bundleId: _string(json['bundleId'], 'bundleId'),
      partId: _string(part['id'], 'part.id'),
      partNumber: _int(part['number'], 'part.number'),
      partTotal: _int(part['total'], 'part.total'),
      exportedAtMs: _int(json['exportedAtMs'], 'exportedAtMs'),
      sourceProjectId: _string(source['projectId'], 'source.projectId'),
      sourceProjectName:
          _string(source['projectName'], 'source.projectName'),
      sourceClient: _nullableString(source['client']),
      operator: _string(source['operator'], 'source.operator'),
      photos: photos,
      groups: groups,
    );
    manifest.validate();
    return manifest;
  }

  /// 从标准交付包 manifest.json 的 collaboration 段恢复。
  factory CollabManifest.fromDeliveryManifest(
    Map<String, dynamic> json, {
    required int partNumber,
    required int partTotal,
  }) {
    final collab = _map(json['collaboration'], 'collaboration');
    final summary = _map(json['summary'], 'summary');
    final packageId = _string(collab['packageId'], 'packageId');
    final photos = _list(collab['photos'], 'collaboration.photos')
        .map((e) => CollabPhotoRecord.fromJson(
              _map(e, 'collaboration.photos[]'),
            ))
        .toList(growable: false);
    final groups = _list(collab['groups'], 'collaboration.groups')
        .map((e) => CollabGroupRecord.fromJson(
              _map(e, 'collaboration.groups[]'),
            ))
        .toList(growable: false);
    final manifest = CollabManifest(
      bundleId: packageId,
      partId: '$packageId:$partNumber',
      partNumber: partNumber,
      partTotal: partTotal,
      exportedAtMs: _int(summary['generatedAt'], 'summary.generatedAt'),
      sourceProjectId: _string(summary['projectId'], 'summary.projectId'),
      sourceProjectName:
          _string(summary['projectName'], 'summary.projectName'),
      sourceClient: _nullableString(summary['client']),
      operator: _nullableString(collab['operator']) ?? '交付包',
      photos: photos,
      groups: groups,
    );
    manifest.validate();
    return manifest;
  }

  void validate() {
    if (bundleId.isEmpty || partId.isEmpty) {
      throw const FormatException('协作包缺少标识');
    }
    if (partNumber < 1 || partTotal < 1 || partNumber > partTotal) {
      throw const FormatException('协作包分卷编号无效');
    }
    if (photos.isEmpty && groups.isNotEmpty) {
      throw const FormatException('协作包没有照片，却声明了分组');
    }
    final photoIds = <String>{};
    final files = <String>{};
    for (final photo in photos) {
      if (!photoIds.add(photo.sourcePhotoId)) {
        throw FormatException('协作包照片 ID 重复：${photo.sourcePhotoId}');
      }
      photo.validate();
      if (!files.add(photo.file)) {
        throw FormatException('协作包照片路径重复：${photo.file}');
      }
    }
    final groupIds = <String>{};
    for (final group in groups) {
      if (!groupIds.add(group.sourceGroupId)) {
        throw FormatException('协作包组 ID 重复：${group.sourceGroupId}');
      }
      final unknown =
          group.photoIds.where((id) => !photoIds.contains(id)).toList();
      if (unknown.isNotEmpty) {
        throw FormatException(
          '组 ${group.sourceGroupId} 引用了包里不存在的照片',
        );
      }
    }
  }

  /// 标准交付包的 manifest 是全量清单，分卷 ZIP 里只放本卷文件。
  /// 读取单卷时收敛成本卷实际照片，避免误报“缺文件”。
  CollabManifest retainFiles(Set<String> presentFiles) {
    final photos = this.photos
        .where((photo) => presentFiles.contains(photo.file))
        .toList(growable: false);
    final ids = photos.map((photo) => photo.sourcePhotoId).toSet();
    final groups = [
      for (final group in this.groups)
        if (group.photoIds.any(ids.contains))
          CollabGroupRecord(
            sourceGroupId: group.sourceGroupId,
            sourceSeq: group.sourceSeq,
            category: group.category,
            carton: group.carton,
            photoIds: [
              for (final id in group.photoIds)
                if (ids.contains(id)) id,
            ],
          ),
    ];
    return CollabManifest(
      bundleId: bundleId,
      partId: partId,
      partNumber: partNumber,
      partTotal: partTotal,
      exportedAtMs: exportedAtMs,
      sourceProjectId: sourceProjectId,
      sourceProjectName: sourceProjectName,
      sourceClient: sourceClient,
      operator: operator,
      photos: photos,
      groups: groups,
    );
  }
}

class CollabPhotoRecord {
  const CollabPhotoRecord({
    required this.sourcePhotoId,
    required this.file,
    required this.originalName,
    required this.takenAtMs,
    required this.bytes,
    required this.contentHash,
    required this.category,
    required this.sourceGroupId,
  });

  final String sourcePhotoId;
  final String file;
  final String originalName;
  final int takenAtMs;
  final int bytes;
  final String contentHash;
  final PhotoCategory category;
  final String? sourceGroupId;

  void validate() {
    if (sourcePhotoId.isEmpty || file.isEmpty) {
      throw const FormatException('照片条目缺少必要字段');
    }
    if (bytes < 0 || takenAtMs <= 0) {
      throw const FormatException('照片体积或拍摄时间无效');
    }
    final normalized = file.replaceAll('\\', '/');
    if (normalized.startsWith('/') ||
        normalized.contains('../') ||
        normalized == '..') {
      throw const FormatException('协作包包含非法文件路径');
    }
  }

  Map<String, Object?> toJson() => {
        'sourcePhotoId': sourcePhotoId,
        'file': file,
        'originalName': originalName,
        'takenAtMs': takenAtMs,
        'bytes': bytes,
        'contentHash': contentHash,
        'category': category.code,
        'sourceGroupId': sourceGroupId,
      };

  factory CollabPhotoRecord.fromJson(Map<String, dynamic> json) =>
      CollabPhotoRecord(
        sourcePhotoId:
            _string(json['sourcePhotoId'], 'photos[].sourcePhotoId'),
        file: _string(json['file'], 'photos[].file').replaceAll('\\', '/'),
        originalName: _string(json['originalName'], 'photos[].originalName'),
        takenAtMs: _int(json['takenAtMs'], 'photos[].takenAtMs'),
        bytes: _nonNegativeInt(json['bytes'], 'photos[].bytes'),
        // 交付文件可能被压缩/加水印，或来源库尚未补算指纹。空值是合法
        // 的“未知”，导入时以卷内实际文件重新计算，不能把整包判坏。
        contentHash: _nullableString(json['contentHash']) ?? '',
        category: PhotoCategory.fromCode(json['category'] as String?),
        sourceGroupId: _nullableString(json['sourceGroupId']),
      );
}

class CollabGroupRecord {
  const CollabGroupRecord({
    required this.sourceGroupId,
    required this.sourceSeq,
    required this.category,
    required this.carton,
    required this.photoIds,
  });

  final String sourceGroupId;
  final int sourceSeq;
  final PhotoCategory category;
  final String? carton;
  final List<String> photoIds;

  Map<String, Object?> toJson() => {
        'sourceGroupId': sourceGroupId,
        'sourceSeq': sourceSeq,
        'category': category.code,
        'carton': carton,
        'photoIds': photoIds,
      };

  factory CollabGroupRecord.fromJson(Map<String, dynamic> json) =>
      CollabGroupRecord(
        sourceGroupId:
            _string(json['sourceGroupId'], 'groups[].sourceGroupId'),
        sourceSeq: _nonNegativeInt(json['sourceSeq'], 'groups[].sourceSeq'),
        category: PhotoCategory.fromCode(json['category'] as String?),
        carton: _nullableString(json['carton']),
        photoIds: _list(json['photoIds'], 'groups[].photoIds')
            .map((e) => _string(e, 'groups[].photoIds[]'))
            .toList(growable: false),
      );
}

class CollabPackagePreview {
  const CollabPackagePreview({
    required this.path,
    required this.manifest,
    required this.newPhotoCount,
    required this.duplicateCount,
    required this.partAlreadyImported,
    required this.idempotentDuplicateCount,
    required this.warnings,
  });

  final String path;
  final CollabManifest manifest;
  final int newPhotoCount;
  final int duplicateCount;
  final bool partAlreadyImported;
  final int idempotentDuplicateCount;
  final List<String> warnings;

  int get totalPhotoCount => manifest.photos.length;
  int get groupCount => manifest.groups.length;
}

class CollabExportResult {
  const CollabExportResult({
    required this.bundleId,
    required this.volumes,
    required this.photoCount,
    required this.groupCount,
    required this.bytes,
  });

  final String bundleId;
  final List<String> volumes;
  final int photoCount;
  final int groupCount;
  final int bytes;
}

class CollabImportResult {
  const CollabImportResult({
    required this.newPhotoCount,
    required this.duplicateCount,
    required this.groupCount,
    required this.alreadyImportedParts,
    required this.warnings,
  });

  final int newPhotoCount;
  final int duplicateCount;
  final int groupCount;
  final int alreadyImportedParts;
  final List<String> warnings;
}

Map<String, dynamic> _map(Object? value, String field) {
  if (value is Map<String, dynamic>) return value;
  if (value is Map) return Map<String, dynamic>.from(value);
  throw FormatException('协作包字段 $field 无效');
}

List<dynamic> _list(Object? value, String field) {
  if (value is List) return value;
  throw FormatException('协作包字段 $field 无效');
}

String _string(Object? value, String field) {
  final s = value is String ? value.trim() : '';
  if (s.isEmpty) throw FormatException('协作包字段 $field 为空');
  return s;
}

String? _nullableString(Object? value) {
  final s = value is String ? value.trim() : '';
  return s.isEmpty ? null : s;
}

int _int(Object? value, String field) {
  final n = value is num ? value.toInt() : int.tryParse('$value');
  if (n == null || n <= 0) {
    throw FormatException('协作包字段 $field 无效');
  }
  return n;
}

int _nonNegativeInt(Object? value, String field) {
  final n = value is num ? value.toInt() : int.tryParse('$value');
  if (n == null || n < 0) {
    throw FormatException('协作包字段 $field 无效');
  }
  return n;
}
