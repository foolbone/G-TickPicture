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
            await m.addColumn(items, items.containerSummary);
            await m.addColumn(items, items.sourceLineCount);
          }
          // v2 → v3（老板 2026-09-27 拍板）：
          //   · photos.category / photo_groups.category —— 预检 / 监装 两大部分
          //   · photo_groups.carton —— **用户指定**的箱号（交付分文件夹依据）
          //
          // 三列都是**默认 precheck / NULL**，老数据不需要回填：
          // 老照片按预检处理（交付不丢照片），箱号等人在整理页指定。
          // 这是语义正确的默认值，不是"先凑合" —— 见 enums.dart 的注释。
          if (from < 3) {
            await m.addColumn(photos, photos.category);
            await m.addColumn(photoGroups, photoGroups.category);
            await m.addColumn(photoGroups, photoGroups.carton);
          }
          // v3 → v4（老板 2026-10-04「照片不能重复」）：
          //   · photos.content_hash —— 内容指纹，查重的唯一依据。
          //
          // **只加列不回填**：老照片一律 NULL（= 还没算过，不是"不重复"）。
          // 现场项目动辄上千张，迁移里同步算指纹会把升级卡死几分钟；
          // 交给 backfillHashes 在进照片页时后台分批补算，补算完才开始提示。
          if (from < 4) {
            await m.addColumn(photos, photos.contentHash);
            // 索引名与 tables.dart 的 @TableIndex 必须一致，否则
            // 全新库（createAll 建的）与迁移库（这里建的）结构会漂。
            // 第二参是**列名字符串**（Index 的构造签名要 name，不是 Column）。
            await m.createIndex(
              Index('photos_content_hash', 'content_hash'),
            );
          }
        },
        beforeOpen: (details) async {
          // 外键约束：项目删除时级联清掉子表，避免孤儿数据
          await customStatement('PRAGMA foreign_keys = ON');
        },
      );
}
