import 'package:drift/drift.dart';
import 'package:drift_flutter/drift_flutter.dart';

import 'tables.dart';

part 'database.g.dart';

/// 应用数据库。
///
/// 只在 `lib/data/` 下被 import —— 由 tools/check_architecture.ps1 强制。
/// domain 与 ui 层只能通过 Repository 访问（设计方案 §3.3）。
@DriftDatabase(
  tables: [
    Projects,
    Items,
    CaptureSessions,
    PhotoGroups,
    Photos,
    OcrTokens,
    Assignments,
    Deliveries,
    UploadTasks,
    ItemPhotoExtras,
    AppSettings,
  ],
)
class AppDatabase extends _$AppDatabase {
  AppDatabase() : super(driftDatabase(name: 'g_tick_picture'));

  /// 测试用：注入内存数据库
  AppDatabase.forTesting(super.e);

  @override
  int get schemaVersion => 4;

  /// 表 `table` 是否已有 `column` 列。
  ///
  /// **这个探测是 2026-10-05 一次真机事故逼出来的**，不要"优化"掉。
  Future<bool> _hasColumn(String table, String column) async {
    final cols = await customSelect('PRAGMA table_info($table)').get();
    return cols.any((r) => r.read<String>('name') == column);
  }

  /// 索引 `name` 是否已存在。
  Future<bool> _hasIndex(String name) async {
    final rows = await customSelect(
      "SELECT name FROM sqlite_master WHERE type = 'index' AND name = ?",
      variables: [Variable.withString(name)],
    ).get();
    return rows.isNotEmpty;
  }

  /// 加列；**已存在就跳过**。
  ///
  /// 为什么必须有这个幂等保护（2026-10-05 事故复盘）：
  /// drift 的 `onUpgrade` **不在事务里**（db_base.dart 里 `beforeOpen`
  /// 直接 await，没有 transaction 包裹），而 `user_version` 是在
  /// `beforeOpen` 返回**之后**才写的（engines.dart `_runMigrations`
  /// 的注释原话："We only update the schema version after migrations ran"）。
  ///
  /// 于是只要迁移执行到一半被中断 —— 用户杀进程、系统回收、崩溃，
  /// 或后一步 `createIndex` 抛错 —— 就留下「DDL 已落盘、版本号还是旧的」
  /// 这个中间态。**下次启动重跑同一条 ALTER，报 `duplicate column name`
  /// 直接卡死，点多少次重试都不会好。**
  ///
  /// 真机症状：`duplicate column name: content_hash, SQL logic error
  /// (code 1)`，`Causing statement: ALTER TABLE "photos" ADD COLUMN ...`。
  Future<void> _addColumnIfMissing(
    TableInfo table,
    GeneratedColumn column,
  ) async {
    if (await _hasColumn(table.entityName, column.name)) return;
    await createMigrator().addColumn(table, column);
  }

  @override
  MigrationStrategy get migration => MigrationStrategy(
        onCreate: (m) async {
          await m.createAll();
        },
        onUpgrade: (m, from, to) async {
          // v1 → v2（P4 诉求 1）：Items 增加箱号汇总额与原行数。
          // 纯增列，老数据补默认值即可 —— 已导入的清单没有箱号信息，
          // 留 NULL / 1 是**语义正确**的（那时确实没采集这个字段）。
          if (from < 2) {
            await _addColumnIfMissing(items, items.containerSummary);
            await _addColumnIfMissing(items, items.sourceLineCount);
          }
          // v2 → v3（老板 2026-09-27 拍板）：
          //   · photos.category / photo_groups.category —— 预检 / 监装 两大部分
          //   · photo_groups.carton —— **用户指定**的箱号（交付分文件夹依据）
          //
          // 三列都是**默认 precheck / NULL**，老数据不需要回填：
          // 老照片按预检处理（交付不丢照片），箱号等人在整理页指定。
          // 这是语义正确的默认值，不是"先凑合" —— 见 enums.dart 的注释。
          if (from < 3) {
            await _addColumnIfMissing(photos, photos.category);
            await _addColumnIfMissing(photoGroups, photoGroups.category);
            await _addColumnIfMissing(photoGroups, photoGroups.carton);
          }
          // v3 → v4（老板 2026-10-04「照片不能重复」）：
          //   · photos.content_hash —— 内容指纹，查重的唯一依据。
          //
          // **只加列不回填**：老照片一律 NULL（= 还没算过，不是"不重复"）。
          // 现场项目动辄上千张，迁移里同步算指纹会把升级卡死几分钟；
          // 交给 backfillHashes 在进照片页时后台分批补算，补算完才开始提示。
          if (from < 4) {
            await _addColumnIfMissing(photos, photos.contentHash);
            // 索引名与 tables.dart 的 @TableIndex 必须一致，否则
            // 全新库（createAll 建的）与迁移库（这里建的）结构会漂。
            //
            // ⚠️ 第二参是**完整的 CREATE INDEX 语句**，不是列名 ——
            // 写错会让 drift 把裸串当整条 SQL 执行，报
            // `near "content_hash": syntax error`（2026-10-05 踩过）。
            if (!await _hasIndex('photos_content_hash')) {
              await m.createIndex(
                Index(
                  'photos_content_hash',
                  'CREATE INDEX photos_content_hash ON photos (content_hash)',
                ),
              );
            }
          }
        },
        beforeOpen: (details) async {
          // 外键约束：项目删除时级联清掉子表，避免孤儿数据
          await customStatement('PRAGMA foreign_keys = ON');
        },
      );
}
