import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
// 注意：`g_tick_picture` 排在 `go_router` 之前 —— '_'(0x5F) < 'o'，
// directives_ordering 按 ASCII 比，写反了 analyze 会报 info 并挡住发版。
import 'package:g_tick_picture/app/providers.dart';
import 'package:g_tick_picture/domain/model/item_with_shot.dart';
import 'package:g_tick_picture/ui/organize/gap_sheet.dart';
import 'package:go_router/go_router.dart';

/// 清单缺口面板（2026-10-01 概览 Tab 下线后唯一被保留下来的那块）。
///
/// 为什么要钉成测试：它是**唯一能可靠回答"漏拍了哪件"的地方**，
/// 而且是这次重构里唯一"搬家"的业务内容 —— 搬错或搬丢，现场就只能靠
/// 翻清单肉眼找。测试覆盖两件事：
///   ① 清单里有但没照片的货品确实被列出来；
///   ② 出口是补拍（点了真的进相机路由），而不是"看一眼就完"。
void main() {
  ItemWithShot item(
    String code, {
    String? name,
    String? container,
  }) =>
      ItemWithShot(
        id: code,
        seq: 0,
        code: code,
        codeSafe: code,
        name: name,
        spec: null,
        qty: null,
        unit: null,
        requiredPhotos: 2,
        state: 'pending',
        notFoundReason: null,
        shotCount: 0,
        containerSummary: container,
      );

  final pushed = <String>[];

  GoRouter buildRouter() => GoRouter(
        initialLocation: '/',
        routes: [
          GoRoute(
            path: '/',
            builder: (_, __) => const _Host(),
          ),
          GoRoute(
            path: '/project/:id/capture',
            builder: (_, __) {
              pushed.add('capture');
              return const Scaffold(body: Text('camera'));
            },
          ),
        ],
      );

  testWidgets('列出漏拍的货品，并把出口指向补拍', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          gapItemsProvider.overrideWith(
            (ref, projectId) => Stream<List<ItemWithShot>>.value([
              item('A-001', name: '深沟球轴承'),
              item('A-002', container: '箱 12'),
            ]),
          ),
        ],
        child: MaterialApp.router(routerConfig: buildRouter()),
      ),
    );

    // 初始页只有"打开缺口"的入口
    expect(find.text('清单缺口'), findsNothing);

    await tester.tap(find.text('打开缺口'));
    await tester.pumpAndSettle();

    // ① 缺口里的两件都被列出（编码 + 名称 + 箱号）
    expect(find.text('清单缺口'), findsOneWidget);
    expect(find.text('2 件'), findsOneWidget);
    expect(find.text('A-001'), findsOneWidget);
    expect(find.text('深沟球轴承'), findsOneWidget);
    expect(find.text('A-002'), findsOneWidget);
    expect(find.text('箱 12'), findsOneWidget);

    // ② 底部出口是补拍，点了真的进相机路由
    expect(find.text('去补拍'), findsOneWidget);
    await tester.tap(find.text('去补拍'));
    await tester.pumpAndSettle();
    expect(pushed, contains('capture'));
  });

  testWidgets('没有缺口时给的是"都拍到了"，仍然能去补拍', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          gapItemsProvider.overrideWith(
            (ref, projectId) => Stream<List<ItemWithShot>>.value(const []),
          ),
        ],
        child: MaterialApp.router(routerConfig: buildRouter()),
      ),
    );

    await tester.tap(find.text('打开缺口'));
    await tester.pumpAndSettle();

    expect(find.text('清单里的货品都已有照片。'), findsOneWidget);
    expect(find.text('去补拍'), findsOneWidget);
  });
}

class _Host extends StatelessWidget {
  const _Host();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: ElevatedButton(
          onPressed: () => showGapSheet(context, projectId: 'p1'),
          child: const Text('打开缺口'),
        ),
      ),
    );
  }
}
