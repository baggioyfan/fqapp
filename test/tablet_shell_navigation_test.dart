// 平板模式（侧边导航）的接线守卫。
//
// 同化上游 37c71a78 时 fork 只取「导航形态」，列数仍按可用宽度自动算。这两件
// 事分别在两处：外壳看 TabletLayout 决定用 NavigationRail 还是 ShellDock，
// 书架列数只看 constraints.maxWidth（见 test/shelf_columns_by_width_test.dart）。
//
// 这里钉外壳那一半：开关打开且窗口够宽时必须出现侧边导航、dock 收起；关掉开关
// 或窗口变窄（分屏）时自动回到 dock —— 后者是 2026-11-23 换基底那类回归的
// 高发点：宁可退回紧凑布局，也不要在 500dp 宽的窗口里塞一条导航栏。

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/main.dart';
import 'package:fqapp/services/tablet_preferences.dart';
import 'package:fqapp/widgets/shell_dock.dart';
import 'package:fqapp/widgets/tablet_layout.dart';

const _navKey = Key('tablet-navigation');

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    TabletPreferences.instance.enabled.value = false;
  });

  tearDown(() {
    TabletPreferences.instance.enabled.value = false;
  });

  /// 按真实外壳的层次挂载：TabletLayout 必须包在 RootShell 外层，外壳里的
  /// activeOf 才读得到开关。
  Future<void> pumpShell(
    WidgetTester tester, {
    required bool tablet,
    required Size size,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    TabletPreferences.instance.enabled.value = tablet;
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: TabletLayout(
            preference: TabletPreferences.instance.enabled,
            child: RootShell(backendStarter: () async {}),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
  }

  testWidgets('开关打开 + 宽屏：出现侧边导航，dock 收起', (tester) async {
    await pumpShell(tester, tablet: true, size: const Size(1600, 1200));
    expect(
      find.byKey(_navKey),
      findsOneWidget,
      reason: '平板模式没接上：外壳没有换成 NavigationRail',
    );
    expect(
      find.byType(ShellDock),
      findsNothing,
      reason: '两条导航同时出现：dock 应该随平板模式收起',
    );
  });

  testWidgets('开关关闭：仍是底部 dock，没有侧边导航', (tester) async {
    await pumpShell(tester, tablet: false, size: const Size(1600, 1200));
    expect(find.byKey(_navKey), findsNothing);
    expect(find.byType(ShellDock), findsOneWidget);
  });

  testWidgets('开关打开但窗口窄（分屏）：自动退回 dock', (tester) async {
    await pumpShell(tester, tablet: true, size: const Size(500, 900));
    expect(
      find.byKey(_navKey),
      findsNothing,
      reason: '500dp 宽的窗口不该硬塞侧边导航，应退回紧凑布局',
    );
    expect(find.byType(ShellDock), findsOneWidget);
  });

  testWidgets('书架列数不跟平板开关走：窄屏仍是自动列数', (tester) async {
    // 这条只校验开关不会把列数门禁带回来：TabletLayout.activeOf 在窄屏为
    // false，此时列数仍应由 library_classic_views 的宽度公式决定，而不是
    // 固定列。具体档位由 test/shelf_columns_by_width_test.dart 负责。
    await pumpShell(tester, tablet: true, size: const Size(500, 900));
    expect(TabletLayout.activeOf(tester.element(find.byType(ShellDock))), isFalse);
  });
}
