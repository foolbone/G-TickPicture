/// App 身份信息（2026-10-14 v0.23.0「关于」面板）的展示口径。
///
/// 只测纯函数那一半 —— 「版本号读出来长什么样」是关于面板唯一需要
/// 钉住的行为；读 pubspec 那一步靠 rootBundle，在单测里没有那份资产
/// （[AppInfo.version] 会按设计回落「版本未知」，不抛）。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:g_tick_picture/core/app_info.dart';

void main() {
  group('AppInfo.formatVersion（关于面板的展示口径）', () {
    test('pubspec 的 name+code → 「版本 (code)」', () {
      expect(AppInfo.formatVersion('0.23.0+34'), '0.23.0 (34)');
    });

    test('只有版本号时原样展示（不硬造括号）', () {
      expect(AppInfo.formatVersion('0.23.0'), '0.23.0');
    });

    test('尾部空白被吃掉（pubspec 行尾换行）', () {
      expect(AppInfo.formatVersion(' 0.23.0+34 \n'), '0.23.0 (34)');
    });

    test('读不到 / 空串 → 版本未知（关于面板不许崩）', () {
      expect(AppInfo.formatVersion(null), kUnknownVersion);
      expect(AppInfo.formatVersion(''), kUnknownVersion);
      expect(AppInfo.formatVersion('   '), kUnknownVersion);
    });

    test('只有 + 没有 code 时不显示空括号', () {
      expect(AppInfo.formatVersion('0.23.0+'), '0.23.0');
    });
  });

  test('App 名称与介绍非空（关于面板与主页标题共用同一口径）', () {
    expect(kAppName.trim(), isNotEmpty);
    expect(AppInfo.tagline.trim(), isNotEmpty);
    expect(AppInfo.intro.trim(), isNotEmpty);
  });
}
