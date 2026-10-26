import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'backup_service.dart';

/// 拍完照后的自动备份（2026-10-25）。
///
/// 为什么自动：这个功能的意义就是「卸载后数据还在」。要人记得
/// 手动点备份，等于没有 —— 现场没人会在拍完 300 张后想起来
/// 去点一下。默认开、拍完就跑，人无感。
///
/// 三道闸门，任何一道不过就静默跳过（备份绝不能影响拍照主流程）：
///   ① 开关（本页可关）；
///   ② 已授权备份目录（没选目录 = 用户没这需求，不弹窗打扰）；
///   ③ 距上次备份 ≥10 分钟（连拍一场会调十几次，不能每批都打一次包）。
///
/// 每次都是完整数据快照（只有数据库，几 MB）—— 2026-10-26 起不再
/// 备份照片，所以「全量/增量」的区分失去意义，统一按全量跑。
class BackupAuto {
  const BackupAuto._();

  static const _prefsKey = 'backup_auto_enabled';
  static const minInterval = Duration(minutes: 10);

  static Future<bool> _enabled() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_prefsKey) ?? true;
  }

  /// 触发一次「必要时」的备份。任何异常都吞掉 —— 备份失败只该
  /// 出现在备份页，不该让拍照链路知道它存在过。
  static Future<void> maybeRun(WidgetRef ref) async {
    try {
      if (!await _enabled()) return;
      final service = ref.read(backupServiceProvider);
      if (!service.hasAuthorizedDir) return;
      final manifest = await service.readManifest();
      final latest = manifest.latest;
      final now = DateTime.now().millisecondsSinceEpoch;
      if (latest != null &&
          now - latest.createdAtMs < minInterval.inMilliseconds) {
        return;
      }
      await service.createBackup();
    } catch (_) {
      // 静默：备份是兜底，不是主链路
    }
  }
}
