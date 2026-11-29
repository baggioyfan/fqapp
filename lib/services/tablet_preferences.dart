import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 「平板模式」开关（同化上游 37c71a78）。
///
/// 默认关闭：打开后宽屏改用侧边导航栏与居中版心，窄窗口自动退回紧凑布局。
/// **书架列数不读这个开关** —— 那套一直按可用宽度自动算，见
/// `lib/pages/library_classic_views.dart` 的注释与
/// `test/shelf_columns_by_width_test.dart`。
class TabletPreferences {
  TabletPreferences._();
  static final instance = TabletPreferences._();
  static const _key = 'appearance_tablet_mode';

  final enabled = ValueNotifier(false);

  Future<void> load(SharedPreferences preferences) async {
    enabled.value = preferences.getBool(_key) ?? false;
  }

  Future<void> setEnabled(bool value) async {
    final preferences = await SharedPreferences.getInstance();
    if (!await preferences.setBool(_key, value)) {
      throw StateError('Could not save tablet mode');
    }
    enabled.value = value;
  }
}
