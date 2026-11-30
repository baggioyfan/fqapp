import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 短剧功能的开关（设置页「短剧 → 短剧功能」）。
///
/// 关闭后壳层收起短剧入口（手机 dock / 桌面导航栏）、书架收藏空态的
/// 「找短剧」按钮，播放页也不再起播放器实例；偏好本身保留，重新打开
/// 即恢复原状。
class DramaFeaturePreferences {
  DramaFeaturePreferences._();

  static final instance = DramaFeaturePreferences._();
  static const _key = 'drama_feature_enabled';

  /// 默认开启：老用户升级上来不该平白少一个 tab。
  final ValueNotifier<bool> enabled = ValueNotifier(true);

  /// 用启动链里已经读好的 [preferences] 同步套用，**不用再 await 一次读盘**。
  ///
  /// 必须在任何外壳页面挂载之前调用：否则关闭短剧的机器上首帧会先画出
  /// 短剧 tab、下一帧才收起来（闪一下）。启动链里已经是 `await spFuture`
  /// 之后，这里只是取个值，不构成新的启动阻塞。
  void load(SharedPreferences preferences) {
    enabled.value = preferences.getBool(_key) ?? true;
  }

  Future<void> setEnabled(bool value) async {
    final preferences = await SharedPreferences.getInstance();
    if (!await preferences.setBool(_key, value)) {
      throw StateError('Could not save short drama preference');
    }
    enabled.value = value;
  }
}
