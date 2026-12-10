import 'package:flutter/services.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';

/// Installs an in-memory handler for the `flutter_secure_storage` method
/// channel and returns its backing map, so tests do not need a real
/// Keystore/Keychain and can assert what was persisted.
///
/// fork 用的是 flutter_secure_storage 插件（不是上游自带的
/// `SecureKeyPlugin`/`fqapp/secure_keys` 通道），所以 mock 必须落在
/// `plugins.it_nomads.com/flutter_secure_storage` 上；方法名与参数字段
/// （read/write/delete + key/value）恰好与上游通道同名，测试自装的
/// handler 只需换通道名即可复用。
Map<String, String> mockSecureKeyStorage([Map<String, String>? initial]) {
  TestWidgetsFlutterBinding.ensureInitialized();
  // 之前的用例一旦调过 FlutterSecureStorage.setMockInitialValues，平台实例
  // 就被整体换成 Test 平台、绕过方法通道 —— 这里强制复位，保证下面装在
  // 通道上的 handler 是唯一事实来源（故障注入与记账全靠它）。
  FlutterSecureStoragePlatform.instance = MethodChannelFlutterSecureStorage();
  final values = <String, String>{...?initial};
  const channel = MethodChannel(
    'plugins.it_nomads.com/flutter_secure_storage',
  );
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(channel, (call) async {
    final arguments = (call.arguments as Map?)?.cast<String, Object?>() ??
        const <String, Object?>{};
    final key = arguments['key'] as String?;
    switch (call.method) {
      case 'read':
        return values[key!];
      case 'write':
        values[key!] = arguments['value'] as String;
        return null;
      case 'delete':
        values.remove(key!);
        return null;
      case 'containsKey':
        return values.containsKey(key!);
      case 'readAll':
        return Map<String, String>.of(values);
      case 'deleteAll':
        values.clear();
        return null;
    }
    return null;
  });
  // No addTearDown: the helper is also used from setUpAll, where teardown
  // registration is not allowed, and each test file runs in its own isolate.
  return values;
}
