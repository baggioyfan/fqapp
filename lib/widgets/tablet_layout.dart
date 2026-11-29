import 'package:material_ui/material_ui.dart';

/// 平板模式的布局开关（同化上游 37c71a78）。
///
/// 两个条件同时成立才算开启：偏好里打开了「平板模式」，且当前窗口宽 ≥ 600、
/// 高 ≥ 480。窄窗口（分屏、竖屏手机）自动退回紧凑布局，不需要用户来回切。
///
/// ⚠️ 与书架列数**无关**：fork 的宫格/双列列数一律按可用宽度自动算
/// （`library_classic_views.dart`），不套这道门禁。上游版本把列数也挂在
/// `TabletLayout.activeOf` 上（只有手开开关才分列），那是 2026-11-23 换基底
/// 那一类回归，不要跟着抄。
class TabletLayout extends InheritedNotifier<ValueNotifier<bool>> {
  const TabletLayout({
    super.key,
    required ValueNotifier<bool> preference,
    required super.child,
  }) : super(notifier: preference);

  static bool activeOf(BuildContext context, {double minWidth = 600}) {
    if (context
            .dependOnInheritedWidgetOfExactType<TabletLayout>()
            ?.notifier
            ?.value !=
        true) {
      return false;
    }
    final size = MediaQuery.sizeOf(context);
    return size.width >= minWidth && size.height >= 480;
  }

  /// 把内容锁在一个可读宽度里并水平居中；未开启平板模式时原样返回。
  /// 必须走 [Align]：`SliverToBoxAdapter` 之类的父节点给的是**紧**约束，
  /// 裸 `ConstrainedBox(maxWidth:)` 会被抬成 min=max=父宽，等于没写。
  static Widget centered(
    BuildContext context, {
    required double maxWidth,
    required Widget child,
  }) => activeOf(context)
      ? Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: maxWidth),
            child: SizedBox(width: double.infinity, child: child),
          ),
        )
      : child;
}

/// 平板模式下的左侧导航栏，替代底部 dock。
class TabletNavigation extends StatelessWidget {
  const TabletNavigation({
    super.key,
    required this.selected,
    required this.onSelected,
    required this.showDrama,
  });

  /// 导航栏占的宽度。外壳用它从可用宽度里扣掉（页面栈的横向平移量必须与
  /// 自己实际拿到的宽度一致，否则翻页动画会露出一条空隙）。
  /// [NavigationRail] 的实际宽度是 max(minWidth, 标签宽度)，四个两字标签都在
  /// 72 以内，所以这里与 minWidth 取同一个值；改标签文案时要一起看。
  static const railWidth = 72.0;

  final int selected;
  final ValueChanged<int> onSelected;
  final bool showDrama;

  @override
  Widget build(BuildContext context) {
    const destinations = [
      (Icons.home_outlined, Icons.home, '首页'),
      (Icons.movie_outlined, Icons.movie, '短剧'),
      (Icons.local_library, Icons.local_library, '书架'),
      (Icons.person_outline, Icons.person, '我的'),
    ];
    final indexes = [0, if (showDrama) 1, 2, 3];
    return SafeArea(
      right: false,
      child: NavigationRail(
        key: const Key('tablet-navigation'),
        minWidth: railWidth,
        labelType: NavigationRailLabelType.all,
        scrollable: true,
        // 短剧关掉时 index 1 不在 destinations 里，按第一个目标兜底。
        selectedIndex: (indexes.contains(selected)
                ? indexes.indexOf(selected)
                : 0)
            .clamp(0, indexes.length - 1),
        onDestinationSelected: (index) => onSelected(indexes[index]),
        destinations: [
          for (final index in indexes)
            NavigationRailDestination(
              icon: Icon(destinations[index].$1),
              selectedIcon: Icon(destinations[index].$2),
              label: Text(destinations[index].$3),
            ),
        ],
      ),
    );
  }
}
