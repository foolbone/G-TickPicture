import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../data/db/database.dart';
import '../../data/fs/photo_file_sink.dart';
import '../../data/fs/project_paths.dart';
import '../../data/repo/capture_repository.dart';
import '../export/volume_planner.dart';
import '../model/enums.dart';
import 'collab_models.dart';

/// 离线多人协作：把可往返的照片快照打成 ZIP，或导入其他成员发来的 ZIP。
///
/// 上传下载完全由微信负责，本服务只做本地文件与数据库操作。
class CollaborationService {
  CollaborationService(this._db) : _capture = CaptureRepository(_db);

  final AppDatabase _db;
  final CaptureRepository _capture;
  static const int defaultVolumeLimitBytes = 500 * 1024 * 1024;
  static const _uuid = Uuid();

  /// 导出当前项目可共享的照片。
  ///
  /// 默认排除 `unused`；照片原文件不修改，组、箱号、部类和拍摄时间随包。
  Future<CollabExportResult> exportProject({
    required String projectId,
    required String operator,
    int volumeLimitBytes = defaultVolumeLimitBytes,
    void Function(double ratio, String stage)? onProgress,
  }) async {
    onProgress?.call(0, '正在读取项目照片');
    final project = await _db
        .customSelect(
          'SELECT id, name, client FROM projects '
          'WHERE id = ? AND deleted_at IS NULL',
          variables: [Variable.withString(projectId)],
        )
        .getSingleOrNull();
    if (project == null) throw StateError('项目不存在');

    final rows = await _db
        .customSelect(
          'SELECT p.id, p.file_path, p.taken_at, p.bytes, '
          'p.category, p.group_id, g.seq AS group_seq, g.carton, '
          'g.category AS group_category '
          'FROM photos p '
          'LEFT JOIN photo_groups g ON g.id = p.group_id '
          "WHERE p.project_id = ? AND p.state != 'unused' "
          'ORDER BY p.taken_at ASC, p.seq ASC',
          variables: [Variable.withString(projectId)],
        )
        .get();

    final photos = <_ExportPhoto>[];
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      final sourcePath = row.read<String>('file_path');
      final file = File(sourcePath);
      if (!await _existsNonEmpty(file)) continue;
      final size = await file.length();
      // 以当前文件重新计算，而不是盲信数据库旧值：照片修复/覆盖后旧指纹
      // 可能过期，协作包必须携带与实际字节一致的指纹。
      final hash = await contentFingerprint(sourcePath);
      final sourcePhotoId = row.read<String>('id');
      final ext = _safeExtension(sourcePath);
      photos.add(
        _ExportPhoto(
          sourcePhotoId: sourcePhotoId,
          sourcePath: sourcePath,
          archivePath: 'photos/$sourcePhotoId.$ext',
          originalName: p.basename(sourcePath),
          takenAtMs: row.read<int>('taken_at'),
          bytes: size,
          contentHash: hash,
          category: PhotoCategory.fromCode(row.readNullable<String>('category')),
          sourceGroupId: row.readNullable<String>('group_id'),
          sourceSeq: row.readNullable<int>('group_seq') ?? 0,
          carton: _trimmed(row.readNullable<String>('carton')),
          groupCategory:
              PhotoCategory.fromCode(row.readNullable<String>('group_category')),
        ),
      );
      onProgress?.call(
        0.35 * (i + 1) / rows.length,
        '正在核对照片 ${i + 1} / ${rows.length}',
      );
    }
    if (photos.isEmpty) throw StateError('项目里没有可导出的照片');

    final groupMap = <String, _ExportGroup>{};
    for (final photo in photos) {
      final groupId = photo.sourceGroupId;
      if (groupId == null) continue;
      groupMap.putIfAbsent(
        groupId,
        () => _ExportGroup(
          sourceGroupId: groupId,
          sourceSeq: photo.sourceSeq,
          category: photo.groupCategory,
          carton: photo.carton,
        ),
      );
    }
    final groups = groupMap.values.toList()
      ..sort((a, b) => a.sourceSeq.compareTo(b.sourceSeq));

    final volumeIndexes = planVolumes(
      [for (final photo in photos) photo.bytes + 512],
      volumeLimitBytes <= 0 ? defaultVolumeLimitBytes : volumeLimitBytes,
    );
    final bundleId = _uuid.v4();
    final outputDir = await ProjectPaths.collaborationDir(projectId);
    final stamp = _stamp(DateTime.now());
    final baseName =
        '集刻协作_${_safe(project.read<String>('name'))}_${_safe(operator)}_$stamp';
    final parts = <_CollabPart>[];

    for (var v = 0; v < volumeIndexes.length; v++) {
      final included = volumeIndexes[v].map((i) => photos[i]).toList();
      final partGroups = <CollabGroupRecord>[
        for (final group in groups)
          if (included.any((photo) => photo.sourceGroupId == group.sourceGroupId))
            CollabGroupRecord(
              sourceGroupId: group.sourceGroupId,
              sourceSeq: group.sourceSeq,
              category: group.category,
              carton: group.carton,
              photoIds: [
                for (final photo in included)
                  if (photo.sourceGroupId == group.sourceGroupId)
                    photo.sourcePhotoId,
              ],
            ),
      ];
      final partId = _uuid.v4();
      final manifest = CollabManifest(
        bundleId: bundleId,
        partId: partId,
        partNumber: v + 1,
        partTotal: volumeIndexes.length,
        exportedAtMs: DateTime.now().millisecondsSinceEpoch,
        sourceProjectId: projectId,
        sourceProjectName: project.read<String>('name'),
        sourceClient: _trimmed(project.readNullable<String>('client')),
        operator: operator.trim().isEmpty ? '协作者' : operator.trim(),
        photos: [
          for (final photo in included)
            CollabPhotoRecord(
              sourcePhotoId: photo.sourcePhotoId,
              file: photo.archivePath,
              originalName: photo.originalName,
              takenAtMs: photo.takenAtMs,
              bytes: photo.bytes,
              contentHash: photo.contentHash,
              category: photo.category,
              sourceGroupId: photo.sourceGroupId,
            ),
        ],
        groups: partGroups,
      );
      manifest.validate();
      final volTotal = volumeIndexes.length;
      final suffix = volTotal == 1
          ? '.zip'
          : '_第${(v + 1).toString().padLeft(2, '0')}卷-'
              '共${volTotal.toString().padLeft(2, '0')}卷.zip';
      final path = p.join(outputDir.path, '$baseName$suffix');
      final request = _CollabPackRequest(
        outputPath: path,
        manifestJson: manifest.toJson(),
        files: [
          for (final photo in included)
            _PackFile(photo.sourcePath, photo.archivePath),
        ],
      );
      await Isolate.run(() => _writeCollabPart(request));
      parts.add(
        _CollabPart(
          path: path,
          bytes: await File(path).length(),
          manifest: manifest,
        ),
      );
      onProgress?.call(
        0.35 + 0.65 * (v + 1) / volumeIndexes.length,
        '正在生成协作包 ${v + 1} / ${volumeIndexes.length}',
      );
    }

    return CollabExportResult(
      bundleId: bundleId,
      volumes: [for (final part in parts) part.path],
      photoCount: photos.length,
      groupCount: groups.length,
      bytes: parts.fold(0, (sum, part) => sum + part.bytes),
    );
  }

  /// 预览一个或多个分卷；不会写数据库、不改照片。
  Future<List<CollabPackagePreview>> previewPackages({
    required List<String> zipPaths,
    required String targetProjectId,
    void Function(double ratio, String stage)? onProgress,
  }) async {
    final knownHashes = await _existingHashes(targetProjectId);
    final out = <CollabPackagePreview>[];
    for (var i = 0; i < zipPaths.length; i++) {
      final path = zipPaths[i];
      final sizeMb = await File(path).length() / 1024 / 1024;
      onProgress?.call(
        i / zipPaths.length,
        '正在读取第 ${i + 1}/${zipPaths.length} 卷 · '
            '${sizeMb.toStringAsFixed(1)} MB',
      );
      final manifest = await _readManifest(path);
      onProgress?.call(
        (i + 0.75) / zipPaths.length,
        '正在核对清单 · ${manifest.photos.length} 张照片',
      );
      final already = await _partAlreadyImported(
        targetProjectId,
        manifest.partId,
      );
      var duplicate = 0;
      var newCount = 0;
      for (final photo in manifest.photos) {
        if (photo.contentHash.isNotEmpty &&
            !knownHashes.add(photo.contentHash)) {
          duplicate++;
        } else {
          newCount++;
        }
      }
      out.add(
        CollabPackagePreview(
          path: path,
          manifest: manifest,
          newPhotoCount: already ? 0 : newCount,
          duplicateCount: already ? manifest.photos.length : duplicate,
          partAlreadyImported: already,
          idempotentDuplicateCount: already ? manifest.photos.length : 0,
          warnings: already ? const ['这一卷已经导入过，将直接跳过'] : const [],
        ),
      );
      onProgress?.call(
        (i + 1) / zipPaths.length,
        '已完成 ${i + 1}/${zipPaths.length} 卷',
      );
    }
    return out;
  }

  /// 导入协作包。每卷独立、可乱序；同一个 part 重复导入是 no-op。
  Future<CollabImportResult> importPackages({
    required List<String> zipPaths,
    required String targetProjectId,
    void Function(double ratio, String stage)? onProgress,
  }) async {
    var totalNew = 0;
    var totalDuplicates = 0;
    var totalGroups = 0;
    var alreadyParts = 0;
    final warnings = <String>[];

    for (var partIndex = 0; partIndex < zipPaths.length; partIndex++) {
      final path = zipPaths[partIndex];
      final partBase = partIndex / zipPaths.length;
      final partSpan = 1 / zipPaths.length;
      final sizeMb = await File(path).length() / 1024 / 1024;
      onProgress?.call(
        partBase,
        '正在解析第 ${partIndex + 1}/${zipPaths.length} 卷 · '
            '${sizeMb.toStringAsFixed(1)} MB',
      );
      final manifest = await _readManifest(path);
      onProgress?.call(
        partBase + partSpan * 0.08,
        '正在读取第 ${manifest.partNumber}/${manifest.partTotal} 卷照片',
      );
      if (await _partAlreadyImported(targetProjectId, manifest.partId)) {
        alreadyParts++;
        totalDuplicates += manifest.photos.length;
        continue;
      }

      final archive = await _openArchive(path);
      final temp = await Directory.systemTemp.createTemp('gt_collab_');
      final copied = <File>[];
      String? sessionId;
      try {
        _validateArchiveFiles(archive, manifest);
        final prepared = <_PreparedPhoto>[];
        final existingHashes = await _existingHashes(targetProjectId);
        for (var photoIndex = 0;
            photoIndex < manifest.photos.length;
            photoIndex++) {
          final photo = manifest.photos[photoIndex];
          if ((photoIndex + 1) % 5 == 0 ||
              photoIndex + 1 == manifest.photos.length) {
            onProgress?.call(
              partBase +
                  partSpan *
                      (0.10 +
                          0.40 *
                              (photoIndex + 1) /
                              manifest.photos.length),
              '正在校验照片 ${photoIndex + 1}/${manifest.photos.length}',
            );
          }
          final entry = archive.archive.findFile(photo.file);
          if (entry == null ||
              !entry.isFile ||
              (photo.bytes > 0 && entry.size != photo.bytes)) {
            warnings.add('${photo.originalName}：文件大小与清单不一致，已跳过');
            totalDuplicates++;
            continue;
          }
          final ext = _safeExtension(photo.file);
          final tempPath = p.join(
            temp.path,
            '${photo.sourcePhotoId}.$ext',
          );
          final output = OutputFileStream(tempPath);
          try {
            entry.writeContent(output);
          } finally {
            output.closeSync();
          }
          final actualHash = await contentFingerprint(tempPath);
          if (photo.contentHash.isNotEmpty &&
              actualHash != photo.contentHash) {
            warnings.add('${photo.originalName}：内容校验不一致，已跳过');
            totalDuplicates++;
            continue;
          }
          if (!existingHashes.add(actualHash)) {
            totalDuplicates++;
            continue;
          }
          prepared.add(_PreparedPhoto(photo, tempPath, actualHash));
        }

        if (prepared.isNotEmpty) {
          final sid = await _capture.startSession(
            targetProjectId,
            source: CaptureSource.collaboration,
            note:
                '协作导入 ${manifest.sourceProjectName} · '
                '${manifest.operator} · 第 ${manifest.partNumber}/${manifest.partTotal} 卷',
          );
          sessionId = sid;
          final seqs =
              await _capture.allocateSeqs(targetProjectId, prepared.length);
          for (var i = 0; i < prepared.length; i++) {
            final photo = prepared[i];
            onProgress?.call(
              partBase + partSpan * (0.52 + 0.40 * (i + 1) / prepared.length),
              '正在写入照片 ${i + 1}/${prepared.length}',
            );
            final written = await PhotoFileSink.copyRaw(
              projectId: targetProjectId,
              sessionId: sid,
              takenAt: DateTime.fromMillisecondsSinceEpoch(
                photo.record.takenAtMs,
              ),
              seq: seqs[i],
              sourcePath: photo.tempPath,
            );
            copied.add(File(written.filePath));
            photo
              ..localPath = written.filePath
              ..localBytes = written.bytes
              ..seq = seqs[i];
          }

          final result = await _db.transaction(() async {
            final mappedGroups = <String, String>{};
            final createdGroups = <String>{};
            var nextGroupSeq = await _nextGroupSeq(targetProjectId);
            for (final group in manifest.groups) {
              final hasNew = prepared.any(
                (photo) => photo.record.sourceGroupId == group.sourceGroupId,
              );
              if (!hasNew) continue;
              final mapped = await _mappedGroup(
                manifest.sourceProjectId,
                group.sourceGroupId,
                targetProjectId,
              );
              if (mapped != null) {
                mappedGroups[group.sourceGroupId] = mapped;
                continue;
              }
              final targetGroupId = _uuid.v4();
              await _db.into(_db.photoGroups).insert(
                    PhotoGroupsCompanion.insert(
                      id: targetGroupId,
                      projectId: targetProjectId,
                      sessionId: sid,
                      seq: nextGroupSeq++,
                      origin: Value(GroupOrigin.collaboration.code),
                      category: Value(group.category.code),
                      carton: Value(_trimmed(group.carton)),
                      createdAt: DateTime.now().millisecondsSinceEpoch,
                    ),
                  );
              mappedGroups[group.sourceGroupId] = targetGroupId;
              createdGroups.add(targetGroupId);
              await _db.customInsert(
                'INSERT OR REPLACE INTO collab_group_links '
                '(source_project_id, source_group_id, target_project_id, target_group_id) '
                'VALUES (?, ?, ?, ?)',
                variables: [
                  Variable.withString(manifest.sourceProjectId),
                  Variable.withString(group.sourceGroupId),
                  Variable.withString(targetProjectId),
                  Variable.withString(targetGroupId),
                ],
              );
            }

            final importedGroupIds = <String>{};
            for (final photo in prepared) {
              final photoId = _uuid.v4();
              final sourceGroupId = photo.record.sourceGroupId;
              final groupId = sourceGroupId == null
                  ? null
                  : mappedGroups[sourceGroupId];
              await _db.into(_db.photos).insert(
                    PhotosCompanion.insert(
                      id: photoId,
                      projectId: targetProjectId,
                      sessionId: sid,
                      groupId: Value(groupId),
                      filePath: photo.localPath,
                      seq: photo.seq,
                      takenAt: photo.record.takenAtMs,
                      bytes: Value(photo.localBytes),
                      category: Value(photo.record.category.code),
                      contentHash: Value(photo.contentHash),
                      createdAt: DateTime.now().millisecondsSinceEpoch,
                    ),
                  );
              if (groupId != null) importedGroupIds.add(groupId);
              await _db.customInsert(
                'INSERT OR REPLACE INTO collab_photo_links '
                '(part_id, source_photo_id, target_photo_id, content_hash) '
                'VALUES (?, ?, ?, ?)',
                variables: [
                  Variable.withString(manifest.partId),
                  Variable.withString(photo.record.sourcePhotoId),
                  Variable.withString(photoId),
                  Variable.withString(photo.contentHash),
                ],
              );
            }

            for (final groupId in importedGroupIds) {
              final row = await _db.customSelect(
                'SELECT COUNT(*) AS c, MIN(taken_at) AS t '
                'FROM photos WHERE group_id = ?',
                variables: [Variable.withString(groupId)],
              ).getSingle();
              await (_db.update(_db.photoGroups)
                    ..where((g) => g.id.equals(groupId)))
                  .write(
                PhotoGroupsCompanion(
                  photoCount: Value(row.read<int>('c')),
                  coverPhotoId: Value(
                    await _firstGroupPhotoId(groupId),
                  ),
                ),
              );
            }
            await (_db.update(_db.captureSessions)
                  ..where((s) => s.id.equals(sessionId!)))
                .write(
              CaptureSessionsCompanion(
                photoCount: Value(prepared.length),
                endedAt: Value(DateTime.now().millisecondsSinceEpoch),
              ),
            );
            await _db.customInsert(
              'INSERT INTO collab_imports '
              '(id, target_project_id, bundle_id, part_id, part_number, '
              'part_total, source_project_id, source_project_name, operator, '
              'imported_at, new_count, duplicate_count) '
              'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
              variables: [
                Variable.withString(_uuid.v4()),
                Variable.withString(targetProjectId),
                Variable.withString(manifest.bundleId),
                Variable.withString(manifest.partId),
                Variable.withInt(manifest.partNumber),
                Variable.withInt(manifest.partTotal),
                Variable.withString(manifest.sourceProjectId),
                Variable.withString(manifest.sourceProjectName),
                Variable.withString(manifest.operator),
                Variable.withInt(DateTime.now().millisecondsSinceEpoch),
                Variable.withInt(prepared.length),
                Variable.withInt(
                  manifest.photos.length - prepared.length,
                ),
              ],
            );
            await (_db.update(_db.projects)
                  ..where((t) => t.id.equals(targetProjectId)))
                .write(
              ProjectsCompanion(
                status: Value(ProjectStatus.organizing.code),
              ),
            );
            return (
              newPhotos: prepared.length,
              groups: createdGroups.length,
            );
          });
          totalNew += result.newPhotos;
          totalGroups += result.groups;
          totalDuplicates += manifest.photos.length - result.newPhotos;
        } else {
          await _recordEmptyImport(targetProjectId, manifest);
        }
      } catch (e) {
        for (final file in copied) {
          try {
            if (await file.exists()) await file.delete();
          } catch (_) {}
        }
        rethrow;
      } finally {
        archive.input.closeSync();
        if (sessionId != null) {
          try {
            await _capture.endSession(sessionId);
          } catch (_) {}
        }
        try {
          if (await temp.exists()) await temp.delete(recursive: true);
        } catch (_) {}
      }
      onProgress?.call(
        (partIndex + 1) / zipPaths.length,
        '已完成 ${partIndex + 1}/${zipPaths.length} 卷',
      );
    }

    return CollabImportResult(
      newPhotoCount: totalNew,
      duplicateCount: totalDuplicates,
      groupCount: totalGroups,
      alreadyImportedParts: alreadyParts,
      warnings: warnings,
    );
  }

  Future<Set<String>> _existingHashes(String projectId) async {
    final rows = await _db.customSelect(
      'SELECT content_hash FROM photos '
      'WHERE project_id = ? AND content_hash IS NOT NULL',
      variables: [Variable.withString(projectId)],
    ).get();
    return rows
        .map((row) => row.readNullable<String>('content_hash'))
        .whereType<String>()
        .toSet();
  }

  Future<bool> _partAlreadyImported(String projectId, String partId) async {
    final row = await _db.customSelect(
      'SELECT 1 AS found FROM collab_imports '
      'WHERE target_project_id = ? AND part_id = ? LIMIT 1',
      variables: [
        Variable.withString(projectId),
        Variable.withString(partId),
      ],
    ).getSingleOrNull();
    return row != null;
  }

  Future<int> _nextGroupSeq(String projectId) async {
    final row = await _db.customSelect(
      'SELECT COALESCE(MAX(seq), 0) + 1 AS n '
      'FROM photo_groups WHERE project_id = ?',
      variables: [Variable.withString(projectId)],
    ).getSingle();
    return row.read<int>('n');
  }

  Future<String?> _mappedGroup(
    String sourceProjectId,
    String sourceGroupId,
    String projectId,
  ) async {
    final row = await _db.customSelect(
      'SELECT target_group_id FROM collab_group_links '
      'WHERE source_project_id = ? AND source_group_id = ? '
      'AND target_project_id = ?',
      variables: [
        Variable.withString(sourceProjectId),
        Variable.withString(sourceGroupId),
        Variable.withString(projectId),
      ],
    ).getSingleOrNull();
    return row?.read<String>('target_group_id');
  }

  Future<String?> _firstGroupPhotoId(String groupId) async {
    final row = await _db.customSelect(
      'SELECT id FROM photos WHERE group_id = ? '
      'ORDER BY taken_at ASC, seq ASC LIMIT 1',
      variables: [Variable.withString(groupId)],
    ).getSingleOrNull();
    return row?.read<String>('id');
  }

  Future<void> _recordEmptyImport(
    String projectId,
    CollabManifest manifest,
  ) async {
    await _db.customInsert(
      'INSERT OR IGNORE INTO collab_imports '
      '(id, target_project_id, bundle_id, part_id, part_number, part_total, '
      'source_project_id, source_project_name, operator, imported_at, '
      'new_count, duplicate_count) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?)',
      variables: [
        Variable.withString(_uuid.v4()),
        Variable.withString(projectId),
        Variable.withString(manifest.bundleId),
        Variable.withString(manifest.partId),
        Variable.withInt(manifest.partNumber),
        Variable.withInt(manifest.partTotal),
        Variable.withString(manifest.sourceProjectId),
        Variable.withString(manifest.sourceProjectName),
        Variable.withString(manifest.operator),
        Variable.withInt(DateTime.now().millisecondsSinceEpoch),
        Variable.withInt(manifest.photos.length),
      ],
    );
  }

  Future<CollabManifest> _readManifest(String path) =>
      Isolate.run(() => _readManifestIsolate(path));

  Future<_OpenedCollabArchive> _openArchive(String path) async {
    final input = InputFileStream(path);
    try {
      final archive = ZipDecoder().decodeBuffer(input);
      return _OpenedCollabArchive(archive: archive, input: input);
    } catch (_) {
      input.closeSync();
      rethrow;
    }
  }

  void _validateArchiveFiles(
    _OpenedCollabArchive opened,
    CollabManifest manifest,
  ) {
    if (manifest.photos.length > 5000) {
      throw const FormatException('单卷照片超过 5000 张，拒绝导入');
    }
    for (final photo in manifest.photos) {
      final file = opened.archive.findFile(photo.file);
      if (file == null || !file.isFile) {
        throw FormatException('协作包缺少照片：${photo.file}');
      }
      if (photo.bytes > 0 && file.size != photo.bytes) {
        throw FormatException('照片大小与清单不一致：${photo.originalName}');
      }
    }
  }
}

/// 在后台 isolate 读取 ZIP 中央目录和 manifest，避免大包解析冻结 UI。
CollabManifest _readManifestIsolate(String path) {
  final input = InputFileStream(path);
  try {
    final archive = ZipDecoder().decodeBuffer(input);
    final collaborationFile = archive.findFile('collaboration.json');
    final deliveryFile = archive.findFile('manifest.json');
    final file = collaborationFile ?? deliveryFile;
    if (file == null || !file.isFile) {
      throw const FormatException('不是集刻交付包：缺少 manifest.json');
    }
    final bytes = file.content as List<int>;
    final json = jsonDecode(utf8.decode(bytes));
    if (json is! Map) throw const FormatException('协作包清单格式无效');
    final manifestJson = Map<String, dynamic>.from(json);
    final CollabManifest manifest;
    if (collaborationFile != null) {
      manifest = CollabManifest.fromJson(manifestJson);
    } else {
      if (manifestJson['collaboration'] is! Map) {
        throw const FormatException('交付包未包含协作分组信息');
      }
      final match = RegExp(r'_第(\d+)卷-共(\d+)卷\.zip$')
          .firstMatch(p.basename(path));
      final partNumber = match == null ? 1 : int.parse(match.group(1)!);
      final partTotal = match == null ? 1 : int.parse(match.group(2)!);
      manifest = CollabManifest.fromDeliveryManifest(
        manifestJson,
        partNumber: partNumber,
        partTotal: partTotal,
      );
    }
    final present = {
      for (final entry in archive.files)
        if (entry.isFile) entry.name,
    };
    final retained = manifest.retainFiles(present);
    for (final photo in retained.photos) {
      final entry = archive.findFile(photo.file);
      if (entry == null || !entry.isFile) {
        throw FormatException('交付包缺少照片：${photo.file}');
      }
      if (photo.bytes > 0 && entry.size != photo.bytes) {
        throw FormatException('照片大小与清单不一致：${photo.originalName}');
      }
    }
    return retained;
  } finally {
    input.closeSync();
  }
}

/// 与原生 PerfBridge.hashFile 同口径：文件长度 + 头 64KB SHA-256 前 16 位。
Future<String> contentFingerprint(String path) async {
  final file = File(path);
  final length = await file.length();
  if (length <= 0) throw const FormatException('照片文件为空');
  final handle = await file.open();
  try {
    final bytes = await handle.read(length < 64 * 1024 ? length : 64 * 1024);
    final digest = sha256.convert(bytes).toString().substring(0, 16);
    return '$length:$digest';
  } finally {
    await handle.close();
  }
}

class _OpenedCollabArchive {
  const _OpenedCollabArchive({required this.archive, required this.input});

  final Archive archive;
  final InputFileStream input;
}

class _ExportPhoto {
  const _ExportPhoto({
    required this.sourcePhotoId,
    required this.sourcePath,
    required this.archivePath,
    required this.originalName,
    required this.takenAtMs,
    required this.bytes,
    required this.contentHash,
    required this.category,
    required this.sourceGroupId,
    required this.sourceSeq,
    required this.carton,
    required this.groupCategory,
  });

  final String sourcePhotoId;
  final String sourcePath;
  final String archivePath;
  final String originalName;
  final int takenAtMs;
  final int bytes;
  final String contentHash;
  final PhotoCategory category;
  final String? sourceGroupId;
  final int sourceSeq;
  final String? carton;
  final PhotoCategory groupCategory;
}

class _ExportGroup {
  const _ExportGroup({
    required this.sourceGroupId,
    required this.sourceSeq,
    required this.category,
    required this.carton,
  });

  final String sourceGroupId;
  final int sourceSeq;
  final PhotoCategory category;
  final String? carton;
}

class _PreparedPhoto {
  _PreparedPhoto(this.record, this.tempPath, this.contentHash);

  final CollabPhotoRecord record;
  final String tempPath;
  final String contentHash;
  late final String localPath;
  late final int localBytes;
  late final int seq;
}

class _CollabPart {
  const _CollabPart({
    required this.path,
    required this.bytes,
    required this.manifest,
  });

  final String path;
  final int bytes;
  final CollabManifest manifest;
}

class _CollabPackRequest {
  const _CollabPackRequest({
    required this.outputPath,
    required this.manifestJson,
    required this.files,
  });

  final String outputPath;
  final Map<String, Object?> manifestJson;
  final List<_PackFile> files;
}

class _PackFile {
  const _PackFile(this.sourcePath, this.archivePath);
  final String sourcePath;
  final String archivePath;
}

int _writeCollabPart(_CollabPackRequest request) {
  final output = OutputFileStream(request.outputPath);
  final encoder = ZipEncoder();
  encoder.startEncode(output, level: ZipFileEncoder.STORE);
  try {
    encoder.addFile(
      ArchiveFile.string(
        'collaboration.json',
        jsonEncode(request.manifestJson),
      ),
    );
    for (final file in request.files) {
      final input = InputFileStream(file.sourcePath);
      try {
        encoder.addFile(
          ArchiveFile.stream(
            file.archivePath,
            input.length,
            input,
          )..compress = false,
        );
      } finally {
        input.closeSync();
      }
    }
  } finally {
    encoder.endEncode();
    output.closeSync();
  }
  return File(request.outputPath).lengthSync();
}

Future<bool> _existsNonEmpty(File file) async {
  try {
    return await file.exists() && await file.length() > 0;
  } catch (_) {
    return false;
  }
}

String? _trimmed(String? value) {
  final text = (value ?? '').trim();
  return text.isEmpty ? null : text;
}

String _safe(String raw) {
  final text = raw.trim().replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
  return text.isEmpty ? '未命名' : text;
}

String _safeExtension(String path) {
  final ext = p.extension(path).replaceFirst('.', '').toLowerCase();
  if (ext.isNotEmpty && RegExp(r'^[a-z0-9]{1,8}$').hasMatch(ext)) return ext;
  return 'jpg';
}

String _stamp(DateTime value) {
  String two(int n) => n.toString().padLeft(2, '0');
  return '${value.year}${two(value.month)}${two(value.day)}_'
      '${two(value.hour)}${two(value.minute)}${two(value.second)}';
}
